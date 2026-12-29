/// 写链执行器（契约 `06` §6.1.3、`06:56`；W1）。
///
/// ## 契约原文要点（`06:56`）
///
/// > 业务写入全部走 `MutationProposal` + **写链执行器**（`WriteChain`，
/// > 代码落点 `lib/writechain/`）+ 域账本。**不设第二条写入路径。**
///
/// ## 契约原文要点（`06:107`、`06:109`、`06:120`）
///
/// > 执行器原子认领步骤，按稳定顺序路由目标域。……每个步骤在本地事务中完成
/// > 账本检查、业务写入、读回快照和 `committed`。
/// >
/// > 事务内不得调用提醒调度、网络或系统通知等外部副作用。事务后只有在该代次的
/// > `committed` 写回成功后，才由回执驱动确定性后续处理。
/// >
/// > 我们有三套承载业务事实与账本的独立 SQLite 文件……**"域账本与业务行同事务"
/// > 只在同一文件内成立**……禁止任何实现声称"三个库一次提交"。
///
/// ## 本文件做什么、不做什么
///
/// **做**：认领 → 逐域提交 → 回执。域间**只保证顺序与可恢复**，不假装原子。
///
/// **不做**：
/// - 不做确认（那是 `ProposalStore.confirm`，冻结 ≠ 授权）
/// - 不直接碰任何域库（域写入由注入的 [DomainExecutor] 负责，它持有该域的库）
/// - 不在事务内调外部副作用（契约 `06:109` 明令禁止）
library;

import 'dart:convert';

import 'package:dshpartner/writechain/claim.dart';
import 'package:dshpartner/writechain/engine_ledger.dart';
import 'package:dshpartner/writechain/engine_step.dart';
import 'package:dshpartner/writechain/payload_hash.dart';
import 'package:dshpartner/writechain/plan_state.dart';
import 'package:dshpartner/writechain/proposal_store.dart';

/// engine 步的终态帧来源（由执行 engine 步的那一层提供）。
///
/// ## 为什么是「报告者」而不是让写链自己构造
///
/// 终态帧里的三件事只有执行层知道：**是否有终态**（拿不到就是 `unknown`）、
/// **副作用何时发起**（`side_effect_started_at` 的唯一来源）、
/// **产物引用与内容 hash**。写链若自己猜这三样，账本就会记下没有依据的结论。
///
/// 返回 null = 「这一帧不是终态，别写账本」——`AGENTS` §7 的硬约束由此
/// 落在类型上：**写链不会替任何人把非终态帧变成账本行**。
abstract class EngineTerminalReporter {
  /// 该 engine 步的终态帧。返回 null 表示没有终态可写。
  EngineStepFrame? terminalFrame({
    required String planId,
    required FrozenStep step,
    required bool ok,
    String? failureCode,
  });
}

/// 一个域的提交器（由各域自己实现，持有该域的库）。
///
/// **为什么接口在写链侧、实现在域侧**：契约 `06:120` 的「域账本与业务行同事务
/// 只在同一文件内成立」意味着提交必须在域自己的 SQLite 连接里做。
/// 写链若直接持有三个库，就很容易写出「跨库事务」的幻觉实现。
///
/// [commitStep] 的实现必须在一个本地事务里完成四件事（契约 `06:107`）：
/// 1. 账本检查（该 `operationId` 是否已 `committed`——幂等）
/// 2. 业务写入
/// 3. 读回快照
/// 4. 写 `committed`
abstract class DomainExecutor {
  /// 提交一步。成功返回该步产生的业务 ID；失败返回 null 并置 [lastFailure]。
  ///
  /// **必须幂等**：同一 `operationId` 重复调用不得产生第二行业务事实
  /// （契约 `06:107` 的「重放返回同一映射」）。
  Future<String?> commitStep(
    FrozenStep step, {
    required String operationId,
    required String planId,
  });

  /// 最近一次失败的稳定码（成功时为 null）。
  ///
  /// 契约 `06:109`：「失败如实标记，不宣称数据库回滚能撤销已发生的外部副作用」。
  String? get lastFailure;
}

/// **可选的批提交能力**（裁定 D-1 §3.2）。
///
/// 为什么是「可选实现的子接口」而不是把 [DomainExecutor] 改成批签名：
/// 既有单步实现（以及将来的 engine 域）不需要批语义，强制所有域实现
/// 批提交会逼它们写一个「把一步当一批」的空壳。
///
/// ## 批的边界（契约 `06:120`）
///
/// > 我们有三套承载业务事实与账本的独立 SQLite 文件……**"域账本与业务行
/// > 同事务"只在同一文件内成立**……禁止任何实现声称"三个库一次提交"。
///
/// 所以批**只在同一域内**成立：`commitBatch` 的实现必须在**该域自己的
/// 一个事务**里提交整批（`TaskBatchCommitter.commit` 就是这种实现）。
/// 跨域的步骤永远不会被合并进同一个批——写链按域切批。
abstract class BatchDomainExecutor implements DomainExecutor {
  /// 同一域的连续步骤在**该域自己的一个事务**里提交。
  ///
  /// 失败时整批回滚（不写半截），返回 [DomainBatchResult.failed]。
  Future<DomainBatchResult> commitBatch(
    List<FrozenStep> steps, {
    required String planId,
  });
}

/// 一次**批**提交的结果（如实回报）。
///
/// 与 [WriteChainResult] 的区别：这是**域侧**的回执，只有该域知道的
/// 真实 ID 与失败码；写链负责把它并进整次执行的回执。
class DomainBatchResult {
  const DomainBatchResult.ok({required this.ids, required this.committedSteps})
    : ok = true,
      code = null,
      failedStepIndex = null,
      detail = null;

  const DomainBatchResult.failed({
    required this.code,
    this.failedStepIndex,
    this.detail,
    this.ids = const <String>[],
    this.committedSteps = 0,
  }) : ok = false;

  final bool ok;

  /// 已 committed 的业务 ID（按提交顺序，与批内步骤一一对应）。
  final List<String> ids;

  /// 本批已 committed 的步数。
  final int committedSteps;

  /// 失败时的稳定码（成功时 null）。
  final String? code;

  /// 失败发生在批内第几步（成功时 null）。
  final int? failedStepIndex;

  /// 给模型看的稳定说明（不含用户正文）。
  final String? detail;
}

/// 本地提案 id 的**唯一生成器**（用户直编没有 Router 的 planId）。
///
/// ## 为什么抽到这里而不是各仓储各写一份
///
/// 2026-11-05 之前 `TaskRepository` 与 `RecordRepository` 各有一份
/// `_localPlanId()` + 各有一个 `static int _localPlanSeq`。两份实现
/// 语义相同、缺陷也相同（只靠微秒时间戳会在同毫秒两次写入时撞同一个
/// `operationId`，账本 upsert 覆盖前一行 → 业务行两行、账本一行）。
/// 抄两遍必然漂，所以计数器与格式只留一份。
///
/// **前缀 `local-` 的语义**：让审计能区分「模型提案」与「用户直编」——
/// 两者都要写账本，但只有前者进 `plans` 表。
abstract final class LocalPlanIds {
  /// 进程内单调序号。
  ///
  /// 计数器是进程内单调的，配合时间戳即可保证同进程内唯一。
  /// **跨进程不保证**——但跨进程的写入由 Router 的 planId 承担，
  /// 用户直编不会在两个进程里同时发生（编辑入口是单进程 UI）。
  static int _seq = 0;

  /// 铸一个本地提案 id：`local-<微秒>-<序号>`。
  static String next(DateTime Function() clock) =>
      'local-${clock().microsecondsSinceEpoch}-${_seq++}';

  /// 只测试用：复位计数器（单测要可重复）。
  static void resetForTest() => _seq = 0;
}

/// 一次执行的结果（**如实回报**，不美化）。
class WriteChainResult {
  const WriteChainResult.completed({
    required this.committedIds,
    required this.committedSteps,
  }) : ok = true,
       code = null,
       failedStepIndex = null,
       detail = null;

  const WriteChainResult.stopped({
    required this.code,
    required this.detail,
    required this.committedIds,
    required this.committedSteps,
    this.failedStepIndex,
  }) : ok = false;

  final bool ok;

  /// 停止时的稳定码（见 [WriteChainCodes]）。成功时 null。
  final String? code;

  /// 已 committed 的业务 ID（按提交顺序）。
  ///
  /// 契约 `06:107`：「批量回执必须包含全部真实 ID 与占位映射并持久化，
  /// 重放返回同一映射」。
  final List<String> committedIds;

  /// 已 committed 的步数。
  final int committedSteps;

  /// 失败发生在第几步（便于续办只重跑剩下的）。
  final int? failedStepIndex;

  /// 给模型看的稳定说明（不含用户正文）。
  final String? detail;
}

/// 一次**提案冻结**的结果（`WriteChain.propose` 的产物）。
///
/// ## 为什么它和 [WriteChainResult] 是两个类型
///
/// 这两件事的事实性完全不同，混成一个类型就会在调用方长出
/// `if (ok && !executed)` 这种要靠约定记住的分支：
///
/// | | [ProposalResult] | [WriteChainResult] |
/// |---|---|---|
/// | 含义 | 「有一件事等你确认」 | 「这件事已经写进库了」 |
/// | 业务行 | **零行** | 至少一行（或如实报失败） |
/// | 域账本 | **零行** | 每步一行 |
/// | 下一步 | 用户点确认（`ProposalStore.confirm`） | 无 |
///
/// 契约 `06:97` 原文把这条边界写死：
/// > **模型发起的写入生成总确认卡**；批量导入以 inspect 结果为摘要并在
/// > 同一次确认中冻结提案，不二次弹卡。
///
/// 所以模型侧拿到 [ProposalResult] 之后**不得**向用户报「已创建」——
/// 那会把「等你确认」说成「已经做了」。
class ProposalResult {
  const ProposalResult.proposed({
    required this.planId,
    required this.payloadHash,
    required this.stepCount,
    required this.requiresSeparateAuthorization,
  }) : ok = true,
       code = null,
       detail = null;

  const ProposalResult.rejected({required this.code, required this.detail})
    : ok = false,
      planId = null,
      payloadHash = null,
      stepCount = 0,
      requiresSeparateAuthorization = false;

  /// 冻结成功（提案已落 `plans`，状态 `proposed`）。
  final bool ok;

  /// 提案 id（壳铸；用户点确认时按它定位）。
  final String? planId;

  /// 冻结后的规范化 hash（确认后不可改 payload，§6.1.2）。
  final String? payloadHash;

  /// 步骤数（确认卡的「步骤数」要素）。
  final int stepCount;

  /// 是否需要**单独授权**（契约 `06:97` 末句）。
  ///
  /// > 模型发起或批量导入的删除、外部副作用仍单独授权，
  /// > 不能用直接编辑绕开权限。
  ///
  /// 删除提案为 true：普通写入的总确认卡**不能扩张**成删除授权。
  /// 这个标记是那句话在类型上的载体——由写链按步骤算出，不由调用方声明
  /// （调用方声明就等于让「谁要授权」变成可选项）。
  final bool requiresSeparateAuthorization;

  /// 拒绝时的稳定码（见 [WriteChainCodes]）。
  final String? code;

  /// 给模型看的稳定说明（不含用户正文、不含路径）。
  final String? detail;

  /// 回给工具面的 JSON 投影。
  Map<String, Object?> toJson() => <String, Object?>{
    if (ok) 'status': 'pending_confirmation',
    if (planId != null) 'proposalId': planId,
    if (payloadHash != null) 'payloadHash': payloadHash,
    if (ok) 'stepCount': stepCount,
    if (ok) 'requiresSeparateAuthorization': requiresSeparateAuthorization,
    if (code != null) 'code': code,
    if (detail != null) 'detail': detail,
  };
}

/// 稳定码闭集。
abstract final class WriteChainCodes {
  /// 计划不存在。
  static const String planNotFound = 'plan_not_found';

  /// 提案没有步骤（空提案不得进确认——确认卡上无内容可看）。
  static const String proposalEmptySteps = 'proposal_empty_steps';

  /// 计划状态不允许执行（`proposed` / 终态）。
  static const String planNotExecutable = 'plan_not_executable';

  /// 认领丢失（契约 `06:107` 点名）。
  static const String claimLost = ClaimRules.claimLost;

  /// 没有待执行步骤（已全部 committed）。
  static const String noPendingStep = 'no_pending_step';

  /// 步骤数超过单次执行上限（**一步都没执行**）。
  ///
  /// 与 [noPendingStep] 语义相反：后者是「全部做完了」的成功收尾前兆，
  /// 前者是「步骤太多，一步没执行」的拒绝。混用会让调用方无法判断
  /// 该不该重试（契约 `09` §9.3.4 第 2 条：不把没有待办步骤与
  /// 拒绝执行混成一个分支）。
  static const String tooManySteps = 'too_many_steps';

  /// 该步没有对应域的提交器。
  static const String noExecutorForDomain = 'no_executor_for_domain';

  /// engine 步缺账本写入面（装配缺口；**不假装已提交**）。
  static const String engineLedgerNotWired = 'engine_ledger_not_wired';

  /// engine 步报告者没给出终态帧（在途/非终态 → 不得写账本）。
  static const String engineFrameNotTerminal = 'engine_frame_not_terminal';

  /// 计划里有未处置的 `unknown` 引擎动作（`AGENTS` §7：不得自动重发）。
  static const String planNeedsHuman = 'plan_needs_human';

  /// 域提交器报告失败（具体码在 `DomainExecutor.lastFailure`）。
  static const String domainStepFailed = 'domain_step_failed';
}

/// 用户直编与批量导入的单次步数上限（[WriteChain.executeDirect] 的默认值）。
///
/// **与模型提案入口的 64 不是同一个数**：64 的本义是「防一个畸形计划无限跑」，
/// 它针对的是模型提案那一条路（[WriteChain.execute] 保持 64 不动）；批量导入的
/// 步数由包内对象数量决定，与畸形无关——60 个任务的包就是 68 步，200 个就是
/// 220 步。用一个数字同时管两件事，结果是要么防不住模型、要么装不下真实数据
/// （见 `docs/decisions/2026-11-17-四条导入缺陷裁定.md` §二 裁定一）。
const int kDirectMaxSteps = 4096;

/// 步骤行的非 payload 字段（来自 `plan_steps_v2` 的独立列）。
///
/// **为什么不直接用 Drift 的 `PlanStepV2Row`**：写链层不该依赖具体数据库实现，
/// 否则 `write_chain.dart` 只能跑在有 `PartnerDatabase` 的环境里，单测要开库。
class StepSpec {
  const StepSpec({
    required this.domain,
    required this.module,
    required this.operation,
    this.baseVersion,
  });

  final String domain;
  final String module;
  final String operation;
  final int? baseVersion;
}

/// 步骤行读取器（由调用方注入，通常包一层 `ProposalStore` 或直接查库）。
abstract class StepSpecReader {
  Future<StepSpec?> read(String planId, int stepIndex);
}

/// 写链执行器（契约 `06:56` 的唯一业务写入入口）。
///
/// ## 执行顺序（**不可换**）
///
/// 1. 认领一步（`ProposalStore.claimNext`）——原子、带代次
/// 2. 还原该步：payload 来自 `specJson`，domain/operation 来自步骤行
/// 3. 找该步 domain 的提交器；找不到即停（**不猜**、不降级成别的域）
/// 4. 由提交器在**该域自己的事务**里完成「账本检查 → 业务写入 → 读回 → committed」
/// 5. 收集真实 ID；继续下一步
///
/// **为什么一步一认领而不是整批认领**：契约 `06:107` 要求「按稳定顺序路由
/// 目标域」且「跨域只承诺逐步提交、逐步回执、可恢复」。整批认领会让
/// 「第 3 步失败」时前 2 步的认领状态无法表达。
class WriteChain {
  WriteChain({
    required this.store,
    this.stepSpecReader,
    this.engineLedger,
    this.engineTerminals,
  });

  final ProposalStore store;

  /// 步骤行读取器。为 null 时 `execute` 会在还原步骤处停止
  /// （**不猜**：没有步骤行就不执行，避免把 A 步当 B 步）。
  final StepSpecReader? stepSpecReader;

  /// 引擎动作账本的写入面（P8 §6.1 缺陷 2 的落点）。
  ///
  /// 为 null 时 engine 步照跑，但**不写账本**——那是装配缺口，调用方负责
  /// 补齐（`RouterAssembler` / 测试装配都传它）。**不静默伪造一行**：
  /// 没有账本比写一行假账本好。
  final EngineActionLedger? engineLedger;

  /// 终态帧来源。为 null 且 [engineLedger] 非空时，engine 步成功按
  /// `committed` 落一行（**产物 hash 取步骤 refs 的声明值**），失败按
  /// `failed` 落一行；`unknown` 永远只能由报告者显式给出。
  final EngineTerminalReporter? engineTerminals;

  /// 执行一个**已确认**的计划。
  ///
  /// [domains] 的键是 `FrozenStep.domain`（`task` / `records` / `partner` / `engine`）。
  ///
  /// [maxSteps] 是单次执行的步数上限（防一个畸形计划无限跑）。
  Future<WriteChainResult> execute(
    String planId, {
    required Map<String, DomainExecutor> domains,
    ExecutorGeneration? generation,
    int maxSteps = 64,
  }) async {
    // ---- 前置：未处置的 `unknown` 引擎动作不得自动重发（`AGENTS` §7）----
    //
    // 契约 `06` §6.7.5 的「恢复不 resume」与 `AGENTS` §7 的「未 committed
    // 的在途步骤不可自动重发」是同一件事：账本里 `unknown` 的行表示
    // **可能已经发生了副作用**，自动重跑就是重复副作用。所以执行前先问
    // `ProposalStore.planNeedsHuman`（它按 `EngineActionSnapshot.needsHuman`
    // 筛），有阻塞项就停，把决定权交回用户。
    //
    // **这是 `needsHuman` 的生产消费点之一**（另一处在 `_refreshPlanStatus`
    // 的终态判定里）：两处都必须存在，前者防「终态吞掉 unknown」，
    // 后者防「补一次执行把 unknown 覆盖成第二次副作用」。
    if (await _hasUnresolvedUnknown(planId)) {
      return WriteChainResult.stopped(
        code: WriteChainCodes.planNeedsHuman,
        detail: '计划里有未处置的引擎动作（unknown），需人工 resolve 后才能继续',
        committedIds: const <String>[],
        committedSteps: 0,
      );
    }

    final ExecutorGeneration current =
        generation ??
        ExecutorGeneration(
          engineBootId: 'boot-${DateTime.now().microsecondsSinceEpoch}',
          generation: 1,
        );

    final List<String> committedIds = <String>[];
    int committedSteps = 0;
    // 已认领但尚未提交的那一批（**同域**，见裁定 D-1 §3.2）。
    final List<_PendingStep> pending = <_PendingStep>[];

    // 把累积的这一批提交掉。成功返回 null；失败返回「该停在哪」。
    Future<WriteChainResult?> flush() async {
      if (pending.isEmpty) return null;
      final List<_PendingStep> batch = List<_PendingStep>.of(pending);
      pending.clear();
      final DomainBatchResult result = await _commitBatch(
        <FrozenStep>[for (final _PendingStep p in batch) p.step],
        planId: planId,
        domains: domains,
      );
      if (!result.ok) {
        // 域侧整批回滚：把认领标记成 failed（可重试），不留 claimed 僵尸行。
        for (final _PendingStep p in batch) {
          await store.failStep(
            planId: planId,
            stepIndex: p.step.stepIndex,
            claimedBy: p.claimedBy,
            code: result.code ?? WriteChainCodes.domainStepFailed,
            retryable: true,
          );
        }
        return WriteChainResult.stopped(
          code: result.code ?? WriteChainCodes.domainStepFailed,
          detail: result.detail ?? '域批提交失败',
          committedIds: committedIds,
          committedSteps: committedSteps,
          failedStepIndex: result.failedStepIndex ?? batch.first.step.stepIndex,
        );
      }

      // ---- 写回 committed（四元组 CAS，契约 `06:107`）----
      //
      // 域内已经落库了，这一步只把 `claimed → committed` 与 partner 账本
      // 写回。**`claim_lost` 不是失败也不是成功**：业务行已生效，但这一代
      // 认领已被回收——如实回报，不覆盖新代次。
      for (int i = 0; i < batch.length; i++) {
        final String? lost = await store.commitStep(
          planId: planId,
          stepIndex: batch[i].step.stepIndex,
          claimedBy: batch[i].claimedBy,
          recordIds: i < result.ids.length
              ? <String>[result.ids[i]]
              : const <String>[],
        );
        if (lost != null) {
          committedIds.addAll(result.ids);
          committedSteps += result.committedSteps;
          return WriteChainResult.stopped(
            code: WriteChainCodes.claimLost,
            detail: lost,
            committedIds: committedIds,
            committedSteps: committedSteps,
            failedStepIndex: batch[i].step.stepIndex,
          );
        }
      }

      committedIds.addAll(result.ids);
      committedSteps += result.committedSteps;
      return null;
    }

    for (int guard = 0; guard < maxSteps; guard++) {
      final ClaimResult claim = await store.claimNext(
        planId: planId,
        executorGeneration: current.wire,
      );

      if (!claim.granted) {
        final String reason = claim.reason ?? 'unknown';
        // 区分两种「没得做」：全部做完 vs 不允许做。
        //
        // **不能混**：前者是成功收尾（计划应进 `completed`），
        // 后者是拒绝（用户看到的是「为什么没执行」）。
        if (reason == 'no_pending_step') {
          // **先冲掉已认领的那一批**再收尾：否则最后一批会永远停在
          // `claimed`，而计划已被判 `completed`——那是账本与事实不一致。
          final WriteChainResult? stop = await flush();
          if (stop != null) return stop;
          return WriteChainResult.completed(
            committedIds: committedIds,
            committedSteps: committedSteps,
          );
        }
        // 拒绝执行：已认领的批仍要落库（它们已经认领成功，不能丢）。
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
        return WriteChainResult.stopped(
          code: reason.startsWith('plan_not_executable')
              ? WriteChainCodes.planNotExecutable
              : reason,
          detail: reason,
          committedIds: committedIds,
          committedSteps: committedSteps,
        );
      }

      final int stepIndex = claim.stepIndex!;

      // ---- 还原该步 ----
      //
      // **`specJson` 只是 payload**（`plan_steps_v2.payloadJson` 列）。
      // domain / operation / baseVersion 是独立列，必须从**步骤行**读。
      // 所以这里需要 `ProposalStore` 给出步骤行；本波先用一个窄接口
      // [StepSpecReader] 承载（避免让 WriteChain 直接依赖 Drift 行类型）。
      final Map<String, Object?>? payload = _payloadFromSpec(claim.specJson);
      if (payload == null) {
        // **早退也要收尾**（§6.1.4「账本与事实一致」）：这一步已经被认领，
        // 直接 return 会让它永远停在 `claimed`——计划再也推不动，用户看到的是
        // 「卡住了」而不是「失败了」。
        //
        // 顺序不可颠倒：先 `failStep` 再 `flush`。反过来的话，`flush` 失败
        // 会直接 `return stop`，这一句 `failStep` 就永远跑不到，claimed 照样留坑。
        // `retryable: false` 是刻意的：该步的输入本身坏掉（spec 解析不出），
        // 重试不会变好，整计划按失败收口，不再自动重来。
        await store.failStep(
          planId: planId,
          stepIndex: stepIndex,
          claimedBy: claim.claimedBy!,
          code: WriteChainCodes.domainStepFailed,
          retryable: false,
        );
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
        return WriteChainResult.stopped(
          code: WriteChainCodes.domainStepFailed,
          detail: 'spec 解析失败 step=$stepIndex',
          committedIds: committedIds,
          committedSteps: committedSteps,
          failedStepIndex: stepIndex,
        );
      }

      final StepSpec? spec = await stepSpecReader?.read(planId, stepIndex);
      if (spec == null) {
        // 同上一处：先失败收尾再 flush，顺序不可颠倒。
        await store.failStep(
          planId: planId,
          stepIndex: stepIndex,
          claimedBy: claim.claimedBy!,
          code: WriteChainCodes.domainStepFailed,
          retryable: false,
        );
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
        return WriteChainResult.stopped(
          code: WriteChainCodes.domainStepFailed,
          detail: '步骤行读不到 step=$stepIndex',
          committedIds: committedIds,
          committedSteps: committedSteps,
          failedStepIndex: stepIndex,
        );
      }

      final FrozenStep step = FrozenStep(
        stepIndex: stepIndex,
        domain: spec.domain,
        module: spec.module,
        operation: spec.operation,
        payload: payload,
        baseVersion: spec.baseVersion,
      );

      // ---- 切批（裁定 D-1 §3.2 第 2、3 条）----
      //
      // 连续的同一 `domain` 步骤合并成一次 `commitBatch`（一次事务），
      // 保住「完成 + 续环两步同一次提交」的原子性；遇到不同域就切批。
      if (pending.isNotEmpty && pending.first.step.domain != step.domain) {
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
      }

      // engine 步不需要域提交器（事实载体是产物 + 账本），只要求账本已装配。
      final DomainExecutor? executor = domains[step.domain];
      if (executor == null && step.domain != EngineSteps.domainKey) {
        // **不降级**：找不到该域提交器就停，不把 task 步丢给 records 提交器。
        // 同前两处：先失败收尾再 flush，顺序不可颠倒（否则该步永停 claimed）。
        await store.failStep(
          planId: planId,
          stepIndex: stepIndex,
          claimedBy: claim.claimedBy!,
          code: WriteChainCodes.noExecutorForDomain,
          retryable: false,
        );
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
        return WriteChainResult.stopped(
          code: WriteChainCodes.noExecutorForDomain,
          detail: '没有 ${step.domain} 的提交器',
          committedIds: committedIds,
          committedSteps: committedSteps,
          failedStepIndex: stepIndex,
        );
      }

      pending.add(_PendingStep(step: step, claimedBy: claim.claimedBy!));

      // 不是批提交器就**退化为逐 `commitStep`**（不静默改变语义，
      // 只是这一批没有批原子性）：攒一步就冲一步。
      if (executor is! BatchDomainExecutor) {
        final WriteChainResult? stop = await flush();
        if (stop != null) return stop;
      }
    }

    // 收尾：把最后一批提交掉。
    final WriteChainResult? tail = await flush();
    if (tail != null) return tail;

    // ---- 跑满上限之后：先分清「真触顶」与「正好全部做完」----
    //
    // **为什么收尾要多读一次**：主循环靠 `claimNext` 拿到 `no_pending_step`
    // 才知道计划已无待办；而循环条件是 `guard < maxSteps`，恰好跑满上限时
    // 第 `maxSteps + 1` 次认领永远不发生，于是「全部做完」与「真触顶」在循环
    // 里长得一模一样。两条路的结果却相反（前者该进 `completed`，后者是拒绝），
    // 只能靠一次**只读**查询区分：库里还有没有 `pending` 的步骤没被认领。
    //
    // **不再调一次 `claimNext`**：那会把下一步置成 `claimed` 并推进代次，
    // 是带副作用的「探测」；查状态就只用只读接口，不用认领当探针。
    // 契约 `09` §9.3.4：`too_many_steps` 只表示「确有步骤没做完」；
    // 全部提交完却报它，用户看到的是「计划全做完了但报失败」。
    final bool hasUnclaimedPending = (await store.stepsOf(planId)).any(
      (row) => StepStatus.tryParse(row.status)?.isRunnable ?? false,
    );
    if (!hasUnclaimedPending) {
      return WriteChainResult.completed(
        committedIds: committedIds,
        committedSteps: committedSteps,
      );
    }

    return WriteChainResult.stopped(
      code: WriteChainCodes.tooManySteps,
      detail: '达到单次执行步数上限 $maxSteps',
      committedIds: committedIds,
      committedSteps: committedSteps,
    );
  }

  /// 该计划是否有未处置的 `unknown` 引擎动作（`needsHuman` 的生产消费点）。
  Future<bool> _hasUnresolvedUnknown(String planId) async {
    final List<EngineActionSnapshot> blocking = await store.planNeedsHuman(
      planId,
    );
    return blocking.any((EngineActionSnapshot s) => s.needsHuman);
  }

  /// **模型发起的写入**的唯一入口：冻结提案，**不执行**。
  ///
  /// ## 为什么需要它（审计 A7-01 的落点）
  ///
  /// 契约 `06:56` 要求「业务写入全部走 `MutationProposal` + 写链执行器 +
  /// 域账本，不设第二条写入路径」；契约 `06:97` 进一步把两个来源分开：
  ///
  /// > **用户**在工作台、任务板和资料库内直接提交的新建、编辑、移动、
  /// > 重命名或删除，也是对该具体动作的显式确认，**不再弹总确认卡**……
  /// >
  /// > **模型发起的写入生成总确认卡**；批量导入以 inspect 结果为摘要并在
  /// > 同一次确认中冻结提案，不二次弹卡。模型发起或批量导入的删除、
  /// > 外部副作用**仍单独授权**，不能用直接编辑绕开权限。
  ///
  /// 于是「写入」在类型上是两类，不是一类：
  ///
  /// | 来源 | 入口 | 有无提案行 | 有无确认卡 |
  /// |---|---|---|---|
  /// | 用户直编 / 导入 | [executeDirect] | 无（`local-` planId 只进账本） | 无（动作即授权） |
  /// | **模型**（工具面） | **本方法** → 确认 → [execute] | 有（`proposed`） | **有** |
  ///
  /// 在 2026-11-08 之前模型工具复用 [executeDirect]，于是「模型直接写库、
  /// 用户毫不知情」——那是 A7-01 判定的 P0 断点。本方法把断点接上：
  /// 模型只能**产生待确认提案**，落库必须经用户确认后的 [execute]。
  ///
  /// ## 不做什么
  ///
  /// - **不落任何业务行、不写任何域账本**（`freeze` 只写 `plans` /
  ///   `plan_steps_v2`）；
  /// - **不做确认**（`proposed` 不是授权，确认是 `ProposalStore.confirm`）；
  /// - **不做预校验**（预校验在 `confirm` 那一刻跑，因为产物要那时还在，
  ///   见 `ProposalStore.confirm` 的注释）。
  ///
  /// [clientTurnId] 是 Router 一轮 function-calling 循环的标识（契约 §6.1.1
  /// v2 修订一：聚合窗口 = Router 一轮的工具循环结束）。同值多次冻结即
  /// 「同一轮的多个写意图」，聚合策略由调用方决定（本方法只如实记录）。
  Future<ProposalResult> propose(
    List<FrozenStep> steps, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    if (steps.isEmpty) {
      // **不静默成功**：空提案若返回 ok，工具面会回一句
      // 「已生成待确认提案」，而确认卡上什么都没有。
      return const ProposalResult.rejected(
        code: WriteChainCodes.proposalEmptySteps,
        detail: '提案没有步骤，不得进入确认',
      );
    }

    final FreezeResult freeze = await store.freeze(
      personaKey: personaKey,
      sessionId: sessionId,
      steps: steps,
      clientTurnId: clientTurnId,
    );

    return ProposalResult.proposed(
      planId: freeze.planId,
      payloadHash: freeze.payloadHash,
      stepCount: freeze.stepCount,
      requiresSeparateAuthorization: _needsSeparateAuthorization(steps),
    );
  }

  /// 这批步骤是否需要**单独授权**（契约 `06:97` 末句）。
  ///
  /// 两条判据，都由**冻结步骤本身**算出，不由调用方声明：
  ///
  /// 1. `operation == 'delete'`：删除是高风险的、不可逆（软删也要用户知情）；
  /// 2. `domain == 'engine'`：外部副作用（跑命令、动工作区文件）。
  ///
  /// 契约原文：「模型发起或批量导入的删除、外部副作用仍单独授权，
  /// 不能用直接编辑绕开权限。」普通写入的总确认卡**不能扩张**成这两类授权。
  static bool _needsSeparateAuthorization(List<FrozenStep> steps) {
    for (final FrozenStep step in steps) {
      if (step.operation == 'delete') return true;
      if (step.domain == EngineSteps.domainKey) return true;
    }
    return false;
  }

  /// 用户直编（工作台 / 任务板 / 资料库）的唯一入口（裁定 D-1 §3.1）。
  ///
  /// ## 与 [execute] 的区别**只有一处**：没有提案行
  ///
  /// 契约 `06:97` 原文：
  /// > 用户在工作台、任务板和资料库内直接提交的新建、编辑、移动、重命名或
  /// > 删除，也是对该具体动作的显式确认，不再弹总确认卡或另开授权；
  /// > **但仍必须经过写链执行器（`WriteChain`）、域账本、版本/冲突检查与完整回执。**
  ///
  /// 所以这里**不碰 `plans` / `plan_steps_v2`**：用户动作即授权，没有
  /// 待确认的提案要冻结、要认领、要恢复。硬造一行 `proposed → confirmed`
  /// 只是把用户的点击模拟成一次自我确认，反而制造出「谁确认的」这个假问题。
  ///
  /// ## 相同点（这才是「不设第二条写入路径」的实质）
  ///
  /// 同一组 [DomainExecutor]、同一套域账本、同一套版本/冲突检查
  /// （`baseVersion` 由 `FrozenStep` 带下去）、同一种回执结构、
  /// **同一个批提交逻辑**（[execute] 与这里都调 [_commitBatch]）。
  ///
  /// [planId] 省略时由 [LocalPlanIds.next] 铸一个 `local-` 前缀的 id。
  ///
  /// ## 谁可以调它（**硬边界**）
  ///
  /// **只有「用户动作即授权」的入口可以调**：工作台、任务板、资料库的
  /// 表单提交，以及批量导入（契约 `06:97` 第一句）。
  ///
  /// **模型工具面不得调用**——模型发起的写入必须先 [propose] 产生提案、
  /// 经用户确认（`ProposalStore.confirm`）后再走 [execute]。理由是契约
  /// `06:97` 第二句：「模型发起的写入生成总确认卡」。模型若走这里，
  /// 用户会在毫不知情的情况下被改库——那正是审计 A7-01 判定的 P0 断点。
  ///
  /// 这条边界在代码上的可查形式：`lib/router/tools/` 下**零** `executeDirect`
  /// 调用点（本注释所在文件之外）。
  Future<WriteChainResult> executeDirect(
    List<FrozenStep> steps, {
    required Map<String, DomainExecutor> domains,
    String? planId,
    int maxSteps = kDirectMaxSteps,
  }) async {
    if (steps.isEmpty) {
      return const WriteChainResult.completed(
        committedIds: <String>[],
        committedSteps: 0,
      );
    }
    if (steps.length > maxSteps) {
      return WriteChainResult.stopped(
        code: WriteChainCodes.tooManySteps,
        detail: '步骤数 ${steps.length} 超过单次执行上限 $maxSteps',
        committedIds: const <String>[],
        committedSteps: 0,
      );
    }

    final String localPlanId = planId ?? LocalPlanIds.next(DateTime.now);

    // **稳定顺序**（契约 `06:107`「按稳定顺序路由目标域」）：按 stepIndex 升序。
    final List<FrozenStep> ordered = List<FrozenStep>.of(steps)
      ..sort((FrozenStep a, FrozenStep b) => a.stepIndex.compareTo(b.stepIndex));

    final List<String> committedIds = <String>[];
    int committedSteps = 0;

    // 与 [execute] 同一套分批判据：连续同域合并，跨域切批。
    int cursor = 0;
    while (cursor < ordered.length) {
      final String domain = ordered[cursor].domain;
      final int start = cursor;
      while (cursor < ordered.length && ordered[cursor].domain == domain) {
        cursor++;
      }
      final List<FrozenStep> batch = ordered.sublist(start, cursor);

      final DomainBatchResult result = await _commitBatch(
        batch,
        planId: localPlanId,
        domains: domains,
      );
      if (!result.ok) {
        return WriteChainResult.stopped(
          code: result.code ?? WriteChainCodes.domainStepFailed,
          detail: result.detail ?? '域批提交失败',
          committedIds: committedIds,
          committedSteps: committedSteps,
          failedStepIndex: result.failedStepIndex ?? batch.first.stepIndex,
        );
      }
      committedIds.addAll(result.ids);
      committedSteps += result.committedSteps;
    }

    return WriteChainResult.completed(
      committedIds: committedIds,
      committedSteps: committedSteps,
    );
  }

  /// 把**同一域的一批步骤**交给该域的提交器（`execute` / `executeDirect` 共用）。
  ///
  /// **它是「不设第二条写入路径」的执行形式**：两个入口都走到这里，
  /// 差异只在入口有没有提案行。
  Future<DomainBatchResult> _commitBatch(
    List<FrozenStep> steps, {
    required String planId,
    required Map<String, DomainExecutor> domains,
  }) async {
    if (steps.isEmpty) {
      return const DomainBatchResult.ok(
        ids: <String>[],
        committedSteps: 0,
      );
    }
    final String domain = steps.first.domain;

    // engine 步**没有域提交器**：它的「业务写入」就是引擎那一次副作用，
    // 事实载体是产物 + 账本。所以先于「找不到提交器」的判定处理它，
    // 否则 engine 步会永远停在 `no_executor_for_domain`。
    if (domain == EngineSteps.domainKey) {
      return _commitEngineSteps(steps, planId: planId);
    }

    final DomainExecutor? executor = domains[domain];
    if (executor == null) {
      return DomainBatchResult.failed(
        code: WriteChainCodes.noExecutorForDomain,
        detail: '没有 $domain 的提交器',
        failedStepIndex: steps.first.stepIndex,
      );
    }

    if (executor is BatchDomainExecutor) {
      return executor.commitBatch(steps, planId: planId);
    }

    // 退化路径：逐 `commitStep`（无批原子性，但语义不变）。
    final List<String> ids = <String>[];
    for (final FrozenStep step in steps) {
      final String? id = await executor.commitStep(
        step,
        operationId: step.operationId(planId),
        planId: planId,
      );
      if (id == null) {
        return DomainBatchResult.failed(
          code: WriteChainCodes.domainStepFailed,
          detail: executor.lastFailure ?? '域提交失败',
          failedStepIndex: step.stepIndex,
          ids: ids,
          committedSteps: ids.length,
        );
      }
      ids.add(id);
    }
    return DomainBatchResult.ok(ids: ids, committedSteps: ids.length);
  }

  /// engine 步的「提交」：**只写账本，不产生业务行**。
  ///
  /// ## 为什么 engine 步不进域提交器
  ///
  /// 契约 `06:56` 的「不设第二条写入路径」说的是**业务事实**：engine 步的
  /// 业务事实落在它产出的工作区文件里，由引用它的后续业务步（引用 + hash
  /// 校验 + 域账本同事务 `committed`）落库（`AGENTS` §7「技能回执不是业务
  /// 事实」）。让 engine 步走一个「假域提交器」会凭空造出一条业务行。
  ///
  /// ## 三种收场
  ///
  /// - 有报告者且给出终态帧 → 按帧写（`committed` / `failed` / `unknown`）；
  /// - 有账本但无报告者 → 按「本步执行成功」写 `committed`（产物引用取
  ///   `FrozenStep.refs` 的声明值：步骤走到了终态，产物由预校验保证已存在
  ///   且 hash 相符）；
  /// - 无账本 → **不写**，但如实回报「账本未装配」（`engine_ledger_not_wired`），
  ///   不假装成功。
  Future<DomainBatchResult> _commitEngineSteps(
    List<FrozenStep> steps, {
    required String planId,
  }) async {
    final EngineActionLedger? ledger = engineLedger;
    if (ledger == null) {
      return DomainBatchResult.failed(
        code: WriteChainCodes.engineLedgerNotWired,
        detail: 'engine 步需要 EngineActionLedger（未装配时不得假装已提交）',
        failedStepIndex: steps.first.stepIndex,
      );
    }
    final List<String> ids = <String>[];
    for (final FrozenStep step in steps) {
      final EngineStepFrame? reported = engineTerminals?.terminalFrame(
        planId: planId,
        step: step,
        ok: true,
        failureCode: null,
      );
      // **没有终态帧就不写账本**（`AGENTS` §7）。这是负例的落点：
      // 在途/非终态帧在账本里必须零行。
      if (reported == null && engineTerminals != null) {
        return DomainBatchResult.failed(
          code: WriteChainCodes.engineFrameNotTerminal,
          detail: 'engine 步 ${step.stepIndex} 没有终态帧，不得写账本',
          failedStepIndex: step.stepIndex,
          ids: ids,
          committedSteps: ids.length,
        );
      }
      final EngineStepFrame frame =
          reported ?? _defaultEngineFrame(planId, step);
      final EngineLedgerWrite write = await ledger.record(frame);
      if (!write.written) {
        return DomainBatchResult.failed(
          code: write.code ?? 'engine_ledger_write_failed',
          detail: 'engine 步 ${step.stepIndex} 账本写入被拒',
          failedStepIndex: step.stepIndex,
          ids: ids,
          committedSteps: ids.length,
        );
      }
      // engine 步的「业务 ID」是它的 operationId：没有别的稳定 id 可用，
      // 而回执必须带真实 ID（契约 `06:107`）。
      ids.add(step.operationId(planId));
    }
    return DomainBatchResult.ok(ids: ids, committedSteps: ids.length);
  }

  /// 无报告者时的默认终态帧（**只有 `committed` 一种**）。
  ///
  /// 失败与 `unknown` 都**不**从这里产生：把它们默认出来就是替执行层
  /// 猜结论。失败路径由 [markEngineFailure] 显式写下。
  EngineStepFrame _defaultEngineFrame(String planId, FrozenStep step) {
    final String? artifactRef = step.refs.isEmpty
        ? null
        : step.refs.first.path;
    final String? contentHash = step.refs.isEmpty
        ? null
        : step.refs.first.sha256Hex;
    return EngineStepFrame(
      planId: planId,
      stepIndex: step.stepIndex,
      kind: EngineFrameKind.terminal,
      status: EngineStatus.committed,
      artifactRef: artifactRef,
      contentHash: contentHash,
    );
  }

  /// engine 步失败/无终态时**显式**写一条 `failed` 或 `unknown`。
  ///
  /// 由调用方（执行 engine 步的那一层）在拿到失败结论后调用：
  /// - 有明确失败结论 → `failureCode != null` → `failed`；
  /// - 已发起但拿不到结论 → `unknown`（§6.6.3 的闭集成员）。
  ///
  /// 返回 null 表示写下，否则是稳定拒绝码（**不抛**）。
  Future<String?> markEngineFailure({
    required String planId,
    required FrozenStep step,
    required EngineStatus status,
    String? failureCode,
    DateTime? sideEffectStartedAt,
  }) async {
    final EngineActionLedger? ledger = engineLedger;
    if (ledger == null) return WriteChainCodes.engineLedgerNotWired;
    if (status != EngineStatus.failed && status != EngineStatus.unknown) {
      return 'engine_failure_status_invalid:${status.wire}';
    }
    final EngineLedgerWrite write = await ledger.record(
      EngineStepFrame(
        planId: planId,
        stepIndex: step.stepIndex,
        kind: EngineFrameKind.terminal,
        status: status,
        sideEffectStartedAt: sideEffectStartedAt,
        reasonCode: failureCode,
      ),
    );
    return write.written ? null : write.code;
  }

  /// 从 `specJson` 还原该步的 **payload**。
  ///
  /// **`specJson` 不是完整 `FrozenStep`**：`proposal_store.dart` 传的是
  /// `plan_steps_v2.payloadJson` 列（契约 `06` §6.1.1 的「冻结后的规范化
  /// payload，含解析后引用与 baseVersion」）。domain / operation / stepIndex
  /// 是 `plan_steps_v2` 的**独立列**，不在这个 JSON 里。
  ///
  /// 所以这里只还原 payload；domain / operation / baseVersion 由调用方
  /// 从步骤行取（本类的 [execute] 用的是 `FrozenStep` 的字段，
  /// 而 `DomainExecutor.commitStep` 只需要 payload + operationId）。
  static Map<String, Object?>? _payloadFromSpec(String? specJson) {
    if (specJson == null || specJson.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(specJson);
      if (decoded is! Map<String, Object?>) return null;
      return decoded;
    } on FormatException {
      return null;
    }
  }
}

/// 已认领、待提交的一步（写链内部的攒批单位）。
///
/// 带 `claimedBy` 是为了写回 `committed` 时能用四元组 CAS——
/// 认领代次在**认领那一刻**就固定了，不能在提交时才重新取。
class _PendingStep {
  const _PendingStep({required this.step, required this.claimedBy});

  final FrozenStep step;
  final String claimedBy;
}
