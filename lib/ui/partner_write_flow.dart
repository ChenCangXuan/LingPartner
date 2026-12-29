/// 对话侧写入编排：提案 → 确认卡 → 确认 → 写链执行 → 回执（W1）。
///
/// ## 主体在哪
///
/// 这条链上每一段都有自己的权威实现，本文件只是把它们**按序串起来**：
/// - 冻结/确认/取消的状态机在 `writechain/proposal_store.dart`
///   （`freeze` / `confirm` / `cancel`，两阶段闸门）；
/// - 摘要的确定性生成在 `writechain/confirm_card.dart`（`ConfirmCardBuilder.build`，
///   纯函数，契约 `06:93`）；
/// - 认领→提交→回执的执行编排在 `writechain/write_chain.dart`（`execute`）；
/// - engine 步产物校验在 `writechain/precheck.dart`（由 `store.confirm` 内部调用，
///   本文件的前置 `EngineSteps.precheck` 只是**提前拿稳定码**，不是替代它）。
///
/// ## 本文件不做什么
///
/// - 不自建提案状态机（`plans`/`plan_steps_v2` 的迁移只有 `ProposalStore` 会写）；
/// - 不直接 insert 任何业务行（唯一业务写入入口是写链，契约 `06:56`）；
/// - 不渲染 Widget（回执卡片的呈现归 `widgets/common/confirm_card_view.dart`）。
///
/// ## jailRoot 口径（W1 任务书裁定，不得静默跳过）
///
/// - 任务/记录类提案：调用方传工作区根（`filesDir/workspace`）；
/// - **含 engine 步的提案拿不到 jailRoot 时必须拒绝确认**，返回稳定码
///   `jail_root_required`（`EngineSteps.jailRootViolation`）——不是「确认成功
///   但没校验」。`ProposalStore.confirm(jailRoot: null)` 会诚实跳过产物校验，
///   所以这道闸门必须建在调用侧。
library;

// 步骤行读取器已迁至 `lib/writechain/plan_step_spec_reader.dart`（2026-11-08）。
//
// **为什么迁走**：它只依赖 `ProposalStore` + `StepSpec`，不依赖任何 UI 类型；
// 而装配点 `lib/router/router_assembler.dart` 要把它注入 `WriteChain`，
// 若它留在 `lib/ui/` 就会让 `lib/router/` 反向依赖 `lib/ui/`。
//
// **为什么文件头有 export**：既有调用方（`test/present/*`、
// `test/writechain/*`、`lib/ui/partner_conversation_page.dart`）都是
// `import 'partner_write_flow.dart'` 之后用 `PlanStepSpecReader` 的。
// 用 export 转发让它们的 import 一行不用改——**迁移一个类不该连带改五个
// 无关文件的 import**。新代码请直接 import 写链包的那份。
export 'package:dshpartner/writechain/plan_step_spec_reader.dart';

import 'dart:async';

import '../app/runtime/observation_bootstrap.dart' as observation_bootstrap;
import '../business/task_domain_executor.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/present_result.dart';
import '../core/partner/todo_batch.dart';
import '../data/db/databases.dart';
import 'partner/partner_present_store.dart';
import '../services/reminder/reminder_service.dart';
import '../present/bridge_protocol.dart';
import '../present/short_event_bus.dart';
import '../present/short_event_publisher.dart';
import '../writechain/confirm_card.dart';
import '../writechain/engine_step.dart';
import '../writechain/payload_hash.dart';
import '../writechain/plan_state.dart';
import '../writechain/precheck.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';

/// 确认卡的状态机（与提案状态同构，不另建第二套事实）。
enum ConfirmCardPhase {
  /// 待用户处置（提案已冻结，`proposed`）。
  pending,

  /// 用户已点确认，闸门与写链在跑（瞬态）。
  confirming,

  /// 已确认并已执行完成（回执携带 `WriteChainResult`）。
  committed,

  /// 用户取消（提案 `cancelled`，已 committed 的事实保留——`cancel` 的既有语义）。
  cancelled,

  /// 确认被拒或执行被停（`failureCode` 说明是哪一步、为什么）。
  failed,
}

/// 一张确认卡的全部呈现状态（不可变；更新走 [copyWith]）。
class ConfirmCardState {
  const ConfirmCardState({
    required this.planId,
    required this.summary,
    required this.phase,
    this.receipt,
    this.results = const [],
    this.todoBatch,
    this.failureCode,
    this.bodyText = '',
  });

  final String planId;

  /// 七要素摘要（`ConfirmCardBuilder.build` 的产物，确定性）。
  final ConfirmCardSummary summary;

  final ConfirmCardPhase phase;

  /// 执行回执（`committed` / 部分提交的 `failed` 时非空）。
  final WriteChainResult? receipt;

  /// 仅来自本提案已提交步骤的真实对象，未确认时为空。
  final List<PresentResult> results;

  /// 保留电脑确认过的明细，暂停后也能原位逐项阅读。
  final TodoBatch? todoBatch;

  /// 稳定失败码（预校验拒绝 / 闸门拒绝 / 执行停止）。不含异常正文。
  final String? failureCode;

  /// 可展开的正文（从步骤 payload 抽取；折叠渲染由卡片组件决定）。
  final String bodyText;

  ConfirmCardState copyWith({
    ConfirmCardPhase? phase,
    WriteChainResult? receipt,
    String? failureCode,
    String? bodyText,
  }) => ConfirmCardState(
    planId: planId,
    summary: summary,
    phase: phase ?? this.phase,
    receipt: receipt ?? this.receipt,
    results: results,
    todoBatch: bodyText == null || bodyText == this.bodyText ? todoBatch : null,
    failureCode: failureCode ?? this.failureCode,
    bodyText: bodyText ?? this.bodyText,
  );
}

/// 提案 → 确认 → 执行的编排（对话页与未来的模型工具面共用，接口不含 UI）。
class PartnerWriteFlow {
  PartnerWriteFlow({
    required this.store,
    required this.chain,
    required this.domains,
    required this.personaKey,
    required this.sessionId,
    ShortEventPublisher? shortEvents,
  }) : shortEvents =
           shortEvents ??
           ShortEventPublisher(
             sink: const ChannelExtraAnimationSink(),
             bus: ShortEventBus.instance,
           );

  /// 提案存储（两阶段闸门的唯一状态机）。
  final ProposalStore store;

  /// 写链执行器。**必须以 `stepSpecReader` 构造**（`PlanStepSpecReader`），
  /// 否则 `execute` 会在还原步骤处停止——那是「不猜」的设计，不是缺陷。
  final WriteChain chain;

  /// 域键 → 提交器（`task` / `records` / `engine`）。
  final Map<String, DomainExecutor> domains;

  final String personaKey;
  final String sessionId;

  /// 短事件发布器（`07` §7.5.7；W6-1）。
  ///
  /// **默认值就是生产实现**（`ChannelExtraAnimationSink`：走 `dshpartner/present`
  /// 同一条通道），所以装配点不需要额外注入——`main.dart` 与对话页都不必改。
  /// 测试注入记录替身以断言「未发布」。
  ///
  /// **播不出去不影响写链**：下层吞掉平台异常，见 [ShortEventPublisher.publish]。
  ///
  /// 只有一处调用它：[confirm] 的 committed 分支。**成功只能由 committed
  /// 回执触发**（§7.5.7 后半），所以取消、预校验失败、部分失败都不到那里。
  final ShortEventPublisher shortEvents;

  Future<List<PresentResult>> _results(String planId) =>
      PartnerPresentStore.committed(
        store: store,
        planId: planId,
        persona: personaKey,
        session: sessionId,
        domains: domains,
      );

  /// 读取一条已持久化提案并构建确认卡状态（用于跨会话 / 冷启恢复确认卡）。
  Future<ConfirmCardState?> loadCard(String planId) async {
    final PlanRow? plan = await store.findPlan(planId);
    if (plan == null) return null;
    final List<FrozenStep> steps = await _readSteps(planId);
    if (steps.isEmpty) return null;
    final ConfirmCardSummary summary = ConfirmCardBuilder.build(steps);
    final String body = _extractBody(steps);
    final PlanStatus? status = PlanStatus.tryParse(plan.status);
    final ConfirmCardPhase phase = switch (status) {
      PlanStatus.proposed => ConfirmCardPhase.pending,
      PlanStatus.confirmed ||
      PlanStatus.executing => ConfirmCardPhase.confirming,
      PlanStatus.completed => ConfirmCardPhase.committed,
      PlanStatus.cancelled ||
      PlanStatus.superseded ||
      PlanStatus.abandoned ||
      PlanStatus.orphaned => ConfirmCardPhase.cancelled,
      PlanStatus.failed ||
      PlanStatus.partial ||
      null => ConfirmCardPhase.failed,
    };
    return ConfirmCardState(
      planId: planId,
      summary: summary,
      phase: phase,
      results: phase == ConfirmCardPhase.pending
          ? const []
          : await _results(planId),
      failureCode: phase == ConfirmCardPhase.failed ? plan.status : null,
      bodyText: body,
    );
  }

  /// 1. 冻结提案并生成待确认卡（不落任何业务事实）。
  ///
  /// [jailRoot] 被记在 planId 上：确认那一刻默认沿用它（工作区根在两次
  /// 点击之间不该变）。进程重启后记忆丢失属**预期降级方向**——含 engine
  /// 步的旧提案会因拿不到 jailRoot 被闸门拒绝，而不是「没校验就放行」。
  Future<ConfirmCardState> propose(
    List<FrozenStep> steps, {
    String? jailRoot,
  }) async {
    final FreezeResult freeze = await store.freeze(
      personaKey: personaKey,
      sessionId: sessionId,
      steps: steps,
    );
    if (jailRoot != null && jailRoot.isNotEmpty) {
      _jailRoots[freeze.planId] = jailRoot;
    }
    return ConfirmCardState(
      planId: freeze.planId,
      summary: ConfirmCardBuilder.build(steps),
      phase: ConfirmCardPhase.pending,
      bodyText: _extractBody(steps),
    );
  }

  /// 本进程内记住的工作区根（不持久化；口径见 [propose]）。
  final Map<String, String> _jailRoots = <String, String>{};

  /// 2. 确认（闸门）→ 执行（写链）→ 回执。
  ///
  /// 返回的 [ConfirmCardState.phase] 说明走到了哪：
  /// - `committed`：确认通过且执行 `completed`；
  /// - `failed` + `failureCode`：闸门拒绝（含 `jail_root_required`、
  ///   `precheck_*`）或执行被停（携带部分提交的 `receipt`）；
  /// - `confirming` 不会出现在返回值里（它是点击瞬间由调用方设置的瞬态）。
  Future<ConfirmCardState> confirm(String planId, {String? jailRoot}) async {
    final String? root = jailRoot ?? _jailRoots[planId];
    final List<FrozenStep> steps = await _readSteps(planId);
    final ConfirmCardSummary summary = ConfirmCardBuilder.build(steps);
    final String body = _extractBody(steps);

    if (steps.isEmpty) {
      return _failed(planId, summary, body, 'plan_not_found');
    }

    // ---- 闸门前置 1：engine 步必须有 jail 根（不得静默跳过校验） ----
    final String? violation = EngineSteps.jailRootViolation(
      steps: steps,
      jailRoot: root,
    );
    if (violation != null) {
      return _failed(planId, summary, body, violation);
    }

    // ---- 闸门前置 2：预校验提前跑一次，只为拿**具体**稳定码 ----
    //
    // `store.confirm` 内部同样会跑 `Precheck`（真正的闸门）。这里不是替代它——
    // 它只回 bool，用户需要知道「为什么不让确认」（契约 `06:93`：承诺必须可核对）。
    if (root != null) {
      final PrecheckResult pre = await EngineSteps.precheck(
        steps: steps,
        jailRoot: root,
      );
      if (!pre.ok) {
        return _failed(planId, summary, body, 'precheck_${pre.code.name}');
      }
    }

    // ---- 两阶段闸门第二段：proposed → confirmed ----
    final bool confirmed = await store.confirm(planId, jailRoot: root);
    if (!confirmed) {
      // 前置校验过了但闸门仍拒：状态机不允许（已取消/已确认/并发抢走）。
      return _failed(planId, summary, body, 'transition_rejected');
    }

    // ---- 执行 ----
    final WriteChainResult result = await chain.execute(
      planId,
      domains: domains,
    );
    if (result.ok) {
      // **短事件成功只能由 committed 回执触发**（`07` §7.5.7）：
      // 走到这里意味着 `ok == true`；闸门再要求 `committedSteps > 0`
      // （零步提交不是「完成」，见 `ShortEventPublisher.publishAfterCommit`）。
      // 取消 / 预校验失败 / 部分失败都在 return 之前，永远到不了这一行。
      await _publishCommittedShortEvent(result);
      // ---- 提醒排程的写入侧触发（W2b 补：`recomputeAndApply` 的第二个调用点）----
      //
      // ## 位置纪律：**必须在事务提交之后**
      //
      // 走到这一行意味着 `chain.execute` 已返回 `ok == true`，事务已提交。
      // **不能在事务里排闹钟**：事务回滚时会留下一条没有账本行的系统闹钟，
      // 而冷启动重算查不到它（账本里没有）→ 用户被叫两次。
      //
      // ## 为什么在这里而不是任务仓储
      //
      // `TaskRepository` 的写方法只持有 `TaskDatabase`，不持有提醒侧的 sink
      // 与伙伴库（账本在伙伴库）。硬接要在仓储里塞第二个库依赖，那会让
      // 「任务仓储」变成「任务 + 提醒编排」，职责越界。
      //
      // ## 只对任务域触发
      //
      // 记录域与文件域的写入不产生提醒；对它们重排是纯浪费
      // （`recomputeAndApply` 会重扫全表）。判据看**冻结步骤的域**
      // （`steps` 是本方法开头读出来的），而不是猜目标类型。
      final bool touchedTaskDomain = steps.any(
        (FrozenStep s) => s.domain == TaskDomainExecutor.domainKey,
      );
      if (touchedTaskDomain) {
        // **不 await**：提醒重排失败不该让确认卡显示失败——
        // 业务事实已经提交了，提醒是派生。
        unawaited(_recomputeReminders());
      }
      return ConfirmCardState(
        planId: planId,
        summary: summary,
        phase: ConfirmCardPhase.committed,
        results: await _results(planId),
        receipt: result,
        bodyText: body,
      );
    }
    // ---- 失败短事件（`07` §7.5.7「失败」类；W6-2A） ----
    //
    // **只在这一处发**：这是「确认已通过、写链真的跑了、结果是 ok=false」
    // 的唯一出口。它下面的四类拒绝（取消 / jail 根缺失 / 预校验拒绝 /
    // 状态机拒绝）都在 `chain.execute` 之前 return，**不是执行失败**，
    // 不得发失败演出——那会把「没开始」显示成「做砸了」。
    //
    // 与成功闸门不同：失败**没有** `committedSteps` 判据。部分提交的失败
    // （`ok=false && committedSteps>0`）同样要发——用户需要知道「这件事没成」。
    await _publishShortEvent(ShortEvent.failure);
    return ConfirmCardState(
      planId: planId,
      summary: summary,
      phase: ConfirmCardPhase.failed,
      receipt: result,
      results: await _results(planId),
      failureCode: result.code,
      bodyText: body,
    );
  }

  /// 任务写成功后重排提醒（`12` §12.4.2 的三路入口之一 `task-changed`）。
  ///
  /// **只做一件事**：把「任务时间变了」这个事实交给提醒域，由它重算并落系统闹钟。
  /// 不判断该不该提醒（那是 `ReminderCoordinator` 的判据），不读用户正文。
  ///
  /// 失败只记一行：提醒是派生能力，它失败不该让业务写入的确认卡显示失败。
  Future<void> _recomputeReminders() async {
    try {
      await ReminderService.instance?.onTaskChanged(now: DateTime.now());
      await observation_bootstrap.refreshPlannedWindowsIfAvailable();
    } catch (error) {
      // 只记异常类型，不记正文（`09` 证据纪律）。
      AppLogger.instance.w('提醒重排失败 type=${error.runtimeType}', tag: LogTag.db);
    }
  }

  /// 3. 取消（只终止未执行意图；已 committed 的事实保留——`store.cancel` 语义）。
  Future<ConfirmCardState> cancel(String planId) async {
    final List<FrozenStep> steps = await _readSteps(planId);
    final ConfirmCardSummary summary = ConfirmCardBuilder.build(steps);
    final bool ok = await store.cancel(planId, reason: 'user_cancelled');
    return ConfirmCardState(
      planId: planId,
      summary: summary,
      phase: ok ? ConfirmCardPhase.cancelled : ConfirmCardPhase.failed,
      failureCode: ok ? null : 'transition_rejected',
      bodyText: _extractBody(steps),
    );
  }

  /// 发布 committed 短事件（`07` §7.5.7；W6-1）。
  ///
  /// **这是全仓唯一调用 `publishAfterCommit` 的地方**：闸门只在这里，
  /// 不在别处再判一遍——两处判据必然分叉。
  ///
  /// 失败**不抛也不改回执**：短事件是表现层，它发不出去不能把「已 committed」
  /// 这个事实改写成失败（那会让用户看到「做成了但报错」）。
  Future<void> _publishCommittedShortEvent(WriteChainResult result) async {
    try {
      await shortEvents.publishAfterCommit(
        ok: result.ok,
        committedSteps: result.committedSteps,
      );
    } catch (error) {
      // 双保险：`publish` 自己已经吞过一层，这里只防「注入的实现抛」。
    }
  }

  /// 发布一条非成功类的短事件（当前只有 [ShortEvent.failure]）。
  ///
  /// **没有闸门**：失败演出不判断「该不该算失败」——调用点已经确定了它
  /// 就在 `ok == false` 的出口上。这里只防「注入的实现抛」。
  Future<void> _publishShortEvent(ShortEvent event) async {
    try {
      await shortEvents.publish(event);
    } catch (error) {
      // 同 `_publishCommittedShortEvent`：表现层异常不得改写业务回执。
    }
  }

  // ---- 私有：把步骤行读回来（重启后仍可对旧提案操作，不依赖内存态） ----
  Future<List<FrozenStep>> _readSteps(String planId) async {
    final List<PlanStepV2Row> rows = await (store.db.select(
      store.db.planStepsV2,
    )..where((t) => t.planId.equals(planId))).get();
    rows.sort(
      (PlanStepV2Row a, PlanStepV2Row b) => a.stepIndex.compareTo(b.stepIndex),
    );
    return <FrozenStep>[
      for (final PlanStepV2Row row in rows)
        FrozenStep(
          stepIndex: row.stepIndex,
          domain: row.domain,
          module: row.module,
          operation: row.operation,
          payload:
              CanonicalJson.decode(row.payloadJson) ??
              const <String, Object?>{},
          baseVersion: row.baseVersion,
        ),
    ];
  }

  static ConfirmCardState _failed(
    String planId,
    ConfirmCardSummary summary,
    String body,
    String code,
  ) => ConfirmCardState(
    planId: planId,
    summary: summary,
    phase: ConfirmCardPhase.failed,
    failureCode: code,
    bodyText: body,
  );

  /// 抽取可展开正文。
  ///
  /// **键集与 `confirm_card.dart` 的 `_bodyLengthOf` 相同**（`content`/`body`/
  /// `text`/`description`）——那个方法是私有的，这里复制键集是唯一的耦合点，
  /// 两处若漂移，摘要的「正文长度」与展开的正文会对不上（单测有判据）。
  static String _extractBody(List<FrozenStep> steps) {
    final List<String> parts = <String>[];
    for (final FrozenStep step in steps) {
      for (final String key in <String>[
        'content',
        'body',
        'text',
        'description',
      ]) {
        final Object? value = step.payload[key];
        if (value is String && value.isNotEmpty) parts.add(value);
      }
    }
    return parts.join('\n');
  }
}
