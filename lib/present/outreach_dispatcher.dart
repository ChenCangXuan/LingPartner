/// 触达投递管道：候选 → 仲裁 → 投递 → 效果记录（契约 `07` §7.13 五步；
/// `08` §8.10.6 V42；`12` §12.5 专注挂起/恢复）。
///
/// ## 这个文件补的是什么
///
/// `OutreachArbiter`（同目录 `outreach_arbiter.dart`）是**纯函数**：
/// 归并、抑制、选面三步判据齐全、单测齐全，但 `grep -rn "OutreachArbiter\." lib/`
/// 此前只命中定义文件自己——**判据没有输入，也没有消费者**。
/// `outreach` / `outreach_effects` 两张表同样零读写口。
/// 于是「专注运行中抑制触达」「同一时刻只出现一个主动面」这些条款
/// 在代码里成立、在运行时不存在。
///
/// 本文件是那**一个消费者**：把库里的待决意图喂给仲裁器，
/// 把仲裁结果投到 `OutreachPort`，把投递结果写回效果表。
///
/// ## 五步怎么落（顺序固定，与 §7.13 一致）
///
/// | 步 | 谁做 | 本文件的动作 |
/// |---|---|---|
/// | 1 归并 | `OutreachArbiter.merge` | 一轮内把同 `(kind, sourceId)` 的多条并成一条（V42：**不逐条弹**） |
/// | 2 抑制 | `OutreachArbiter.suppressFor` | 逐条判；命中的**一条都不写库** |
/// | 3 选面 | `OutreachArbiter.routeFor`（可被 [OutreachSurfaceSelector] 覆盖） | 按当前可用性从上往下取第一个 |
/// | 4 投递 | `OutreachPort` 三信道 | **一轮至多投一个面** |
/// | 5 效果 | `OutreachStore.recordShown` | 记 `shown_receipt='shown'` + `shown_surface` + `shown_at` |
///
/// ## 两条不能省的语义（写错就跑不出契约要的行为）
///
/// 1. **被抑制的 item 保持 `pending`，状态不变、过期时间不重置**
///    （§7.13.3、`12` §12.5）。所以抑制分支里**没有任何 store 写调用**。
///    「顺手记一笔 suppressed 状态」会把「晚几分钟」写成「已处理」，
///    专注结束后那条意图就永远不再出现——用户看到的是「提醒丢了」。
/// 2. **投递成功不翻待决状态**。`shown` 是展示回执，不是「用户看过了」，
///    更不是「任务完成」（§7.7.1：划掉只记 dismissed，不等于已读、同意或
///    任务完成，不删除待决项）。状态只由 `snooze` / `resolved` /
///    `expired` / `cancelled` 四类**用户或 TTL 动作**翻，本文件一次都不翻。
///
/// ## 专注联动为什么不在这里判
///
/// `ArbitrationContextBuilder` 自己读 `focus_sessions` 表（真源），
/// 读失败时按「可能在跑」处理。本文件**只调 `build()`**，不自己查专注——
/// 两处判「有没有专注」会在同一时刻给出不同答案。
///
/// ## 第四类短事件的触发源（W6-2）
///
/// `ShortEvent` 四值里 `success` / `failure` / `greeting` 此前都有触发源，
/// **`reminder` 一个都没有**（`lib/` 下零命中，只有枚举定义）。本文件补上它：
/// **投递真的成功之后** 发一次，经可选回调 [OutreachDispatcher.onDeliveredReminder]。
///
/// 为什么锚在「投递成功」而不是「候选生成」：短事件是「伙伴做了一件事之后的
/// 反应」。候选只说明「打算提醒」，投递才说明「真的提醒了」。挂在生成点上，
/// 会在被抑制 / 被延后 / 被去重的轮次里凭空庆祝一次——那是假反馈，
/// 与 `07` §7.5.7 禁止「未 committed 就演成功」同一类错误。
///
/// **依赖注入而不是 `new ShortEventPublisher(...)`**：后者会硬编 sink，
/// 测试就无法断言「发了几次」。回调为 `null` = 不发布（测试与无画面的场景）。
library;

import 'dart:async';

import '../business/reminder_coordinator.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/outreach_store.dart';
import '../data/outreach_quiet_hours_store.dart';
import '../router/session_registry.dart';
import '../router/tools/domain_ports.dart';
import '../services/reminder/reminder_alarm_channel.dart';
import 'arbitration_context_builder.dart';
import 'bridge_protocol.dart';
import 'bridge_writer.dart';
import 'outreach_arbiter.dart';
import 'outreach_port_impl.dart';
import 'outreach_producer.dart';
import 'overlay_presence_control.dart';
import 'short_event_bus.dart';
import 'short_event_publisher.dart';
import 'wake_scheduler.dart';

/// 选面覆盖口（单测注入用；生产传 null 走仲裁器默认选面）。
typedef OutreachSurfaceSelector =
    OutreachSurface Function(MergedOutreach item, ArbitrationContext ctx);

/// 一条被抑制的 item（诊断与日志用，**不含正文**）。
class SuppressedOutreach {
  const SuppressedOutreach({
    required this.mergeKey,
    required this.kind,
    required this.reason,
    required this.memberIds,
    required this.surfaceIfNotSuppressed,
  });

  final String mergeKey;
  final String kind;
  final String reason;
  final List<String> memberIds;

  /// 「如果没被抑制会走哪个面」——仲裁器给的就是这个诊断值。
  final String surfaceIfNotSuppressed;

  Map<String, Object?> toJson() => <String, Object?>{
    'mergeKey': mergeKey,
    'kind': kind,
    'suppressedReason': reason,
    'wouldBeSurface': surfaceIfNotSuppressed,
    'memberCount': memberIds.length,
  };
}

/// 一轮投递的结果。
class DispatchReport {
  const DispatchReport({
    required this.scannedItems,
    required this.mergedGroups,
    required this.delivered,
    required this.suppressed,
    required this.deferred,
    required this.now,
  });

  /// 本轮从库里读到的待决 item 条数。
  final int scannedItems;

  /// 归并后的组数（V42：多条候选 → 一组一条，不逐条弹）。
  final int mergedGroups;

  /// 实际投递的那一条（至多一个）。null 表示本轮没投。
  final DomainRecord? delivered;

  /// 被抑制的组。
  final List<SuppressedOutreach> suppressed;

  /// 因为「已经投出一个面」而留待下一轮的组（**不是抑制**，没有抑制原因）。
  final List<String> deferred;

  final DateTime now;

  /// 本轮是否真的投出去了一条（`delivered` / `scheduled`）。
  ///
  /// **修前是 `delivered != null`**：那只看「有没有投递结果对象」，
  /// 而 `undelivered` / `suppressed` 也是结果对象。于是设备日志里
  /// 恒显示 `delivered=true`——实测抓到时，`outreach_effects` 表是空的
  /// （真投递出去才会记 shown），两个信号互相矛盾。
  ///
  /// 判据要能区分「投出去了」与「试过但没投出去」，所以这里按 outcome
  /// 的实际取值判，不看对象是否为 null。
  bool get deliveredAnything {
    final DomainRecord? outcome = delivered;
    if (outcome == null) return false;
    final Object? code = outcome['outcome'];
    return code == 'delivered' || code == 'scheduled';
  }

  /// 本轮投递结果的稳定码（诊断用；`null` = 本轮没走到投递）。
  ///
  /// **只放稳定码，不放 reason 正文**：reason 可能带业务语义，
  /// 而日志纪律只允许码（`AGENTS` §9）。
  String? get deliveredCode {
    final DomainRecord? outcome = delivered;
    if (outcome == null) return null;
    final Object? code = outcome['outcome'];
    return code is String ? code : 'unknown';
  }

  /// 未投递的**稳定原因码**（诊断用）。
  ///
  /// 只有 `undelivered` 时才有值。`reason` 是 `BubbleWriteCodes` /
  /// `no-notification-channel` 一类的稳定码，不含正文（日志纪律）。
  ///
  /// **为什么要它**：`code=undelivered` 只说明「没投出去」，
  /// 不说明「为什么」——排查时要在 `appendBubble` 的异常类型、
  /// 通知信道缺口、排程 sink 缺失之间猜。设备实测里这条信息缺了
  /// 整整两轮才被定位。
  String? get deliveredReason {
    final DomainRecord? outcome = delivered;
    if (outcome == null) return null;
    final Object? reason = outcome['reason'];
    return reason is String && reason.isNotEmpty ? reason : null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'scannedItems': scannedItems,
    'mergedGroups': mergedGroups,
    'delivered': delivered,
    'suppressedCount': suppressed.length,
    'suppressedReasons': <String>[
      for (final SuppressedOutreach s in suppressed) s.reason,
    ],
    'deferredKeys': deferred,
  };
}

/// 触达投递器。
class OutreachDispatcher {
  OutreachDispatcher({
    required this.store,
    required this.contextBuilder,
    required this.port,
    DateTime Function()? clock,
    this.selector,
    this.onDeliveredReminder,
  }) : _clock = clock ?? DateTime.now;

  /// 待决意图与效果记录的唯一读写口。
  final OutreachStore store;

  /// 仲裁上下文的生产构建器（**专注事实由它自己读库**）。
  final ArbitrationContextBuilder contextBuilder;

  /// 三面信道。
  final OutreachPort port;

  final DateTime Function() _clock;

  /// 选面覆盖（默认 `OutreachArbiter.routeFor`）。
  final OutreachSurfaceSelector? selector;

  /// 投递成功后的短事件通知（可选）。
  ///
  /// `null` = 不发布（测试与无画面的场景）。**可注入是判据要求**：
  /// 直接 `new ShortEventPublisher` 会硬编 sink，测试就没法断言「发了几次」。
  ///
  /// ## 为什么是同步 `void Function()` 而不是 `Future<void> Function()`
  ///
  /// `ShortEventPublisher.publish()` 返回 `Future<bool>`（是否交给了通道）。
  /// 若把回调签名做成 `Future`，本类就得 `await` 它——而那是**一条平台通道
  /// 往返**（`playExtra` 内含 `WebpRound.resolve` 的 ANMF 解析）。投递是
  /// 定时管道里的同步动作，让表现层的往返挂在它前面，等于让「短事件发不出去」
  /// 反过来拖慢或阻塞「触达投出去了」这个业务事实的返回——违反硬要求 2。
  ///
  /// 所以：本类只负责「**通知一声**这件事该发生了」，生产接线传
  /// `() => unawaited(ShortEventPublisher(...).publish(...))`，
  /// 由接线方自己 `unawaited`（见报告 §6）。副作用是**回调抛异常也不得
  /// 影响返回值**，所以下面的调用点套了 try/catch（Dart 的同步回调抛错会
  /// 直接穿过 `runOnce`，而 `runOnce` 的注释承诺「永不抛」）。
  final void Function()? onDeliveredReminder;

  /// 跑一轮：取 pending → 归并 → 逐条抑制判定 → 选面 → 投递 → 记 shown。
  ///
  /// [currentlyShownSurfaces] 由调用方给「屏上有几个主动面」。
  /// 非零时本轮一条都不投——§7.13.3 末段的「同一时刻至多一个主动触达面」
  /// 是**投递前的门**，不是投递后的补救。
  ///
  /// 永不抛：单条投递失败折进报告，因为「一条触达投不出去」不该让
  /// 整个定时器停摆（停摆的表现是所有触达从此消失）。
  Future<DispatchReport> runOnce({
    bool isTyping = false,
    bool hasActiveTurn = false,
    bool isLockScreen = false,
    bool overlayShown = false,
    bool isFullPageVisible = false,
    bool overlayInteractive = true,
    bool exactAlarmAvailable = true,
    String presentationState = 'idle',
    String? unavailableReason,
    int currentlyShownSurfaces = 0,
    // ---- §8.10.2 三道闸的现场事实（2026-11-08 补，审核 R4 的缺口）----
    /// 本预算窗口的上限（闸门 1）。默认 3 是**保守**方向。
    int maxPerWindow = 3,
    /// 预算窗口长度（闸门 1）。默认 1 小时。
    ///
    /// **数值待标定**（契约 §8.10.2 原文：「数值待标定」）。选 1 小时的理由：
    /// 比它短会让「一天提醒 24 次」变得合法；比它长会让「早上和下午各提醒一次」
    /// 被判超预算。
    Duration budgetWindow = const Duration(hours: 1),
    /// 当前是否免打扰（闸门 2）。
    ///
    /// **必须由调用方给**：系统勿扰状态在原生侧
    /// （`NotificationManager.getCurrentInterruptionFilter`），本类读不到。
    /// 不给就恒 false —— 那意味着「免打扰时段照样响」。
    bool isDoNotDisturb = false,
    /// 用户最近一次主动回来（说话）的时刻（闸门 3）。
    ///
    /// 不给时本类自己查 `partner_sessions`（见 `_lastUserSpokeAt`）。
    DateTime? userReturnedAt,
  }) async {
    final DateTime now = _clock();
    final items = await store.listPending(now: now, onlyUnshown: true);
    if (items.isEmpty) {
      return DispatchReport(
        scannedItems: 0,
        mergedGroups: 0,
        delivered: null,
        suppressed: const <SuppressedOutreach>[],
        deferred: const <String>[],
        now: now,
      );
    }

    final ArbitrationContext ctx = await contextBuilder.build(
      isTyping: isTyping,
      hasActiveTurn: hasActiveTurn,
      lastInterruptionAt: await store.lastShownAt(),
      presentationState: presentationState,
      unavailableReason: unavailableReason,
      isLockScreen: isLockScreen,
      overlayShown: overlayShown,
      isFullPageVisible: isFullPageVisible,
      exactAlarmAvailable: exactAlarmAvailable,
      overlayInteractive: overlayInteractive,
      // ---- §8.10.2 闸门 1：预算（2026-11-08 接，审核 R4 的缺口）----
      //
      // **真实来源**：`outreach_effects.shown_at` 在本预算窗口内的条数。
      // 那是「已经真的显示过几次」的唯一凭据——不是「生成了几条候选」，
      // 也不是「投递了几次」（投递失败不该占预算）。
      sentInCurrentWindow: await store.shownCountSince(
        now.subtract(budgetWindow),
      ),
      maxPerWindow: maxPerWindow,
      // ---- §8.10.2 闸门 2：免打扰 ----
      //
      // **真实来源由调用方给**：本类拿不到系统勿扰状态（那要
      // `NotificationManager.getCurrentInterruptionFilter`，属原生侧）。
      // 不给就恒 false —— 那意味着「免打扰时段照样响」。
      isDoNotDisturb: isDoNotDisturb,
      // ---- §8.10.2 闸门 3：用户回来作废 ----
      //
      // **真实来源必须由调用方给**：`partner_sessions` 表**没有
      // 「用户最后发言」这一列**（只有 createdAt/updatedAt），
      // 而 `updatedAt` 的语义是「会话被改动」——伙伴自己回话也会更新它，
      // 用它会让「伙伴刚说完」被误判成「用户回来了」。
      //
      // 所以本类**不猜**：不给就恒 null（闸门 3 不生效，正常发）。
      // 真正的修法是给 `partner_sessions` 加一列 `lastUserSpokeAt`
      // （需改表 + 迁移，另开一轮）；在那之前，调用方若能从
      // `Router` 的会话轮次里拿到「用户最后一次发言时刻」，应当传进来。
      userReturnedAt: userReturnedAt,
    );

    // ---- 步骤 1：归并（V42 的落点）----
    //
    // ## 关于 TTL（2026-11-08 核实：**已经在 store 层实现了**）
    //
    // 审核 R4 报「`expiresAt` 无一处按过期过滤待决项 -> pending 永不过期」。
    // 本轮核实后**该结论不成立**：`OutreachStore.listPending`
    // （`OutreachStore`）在事务里先执行
    //
    //     UPDATE outreach SET state='expired'
    //      WHERE state='pending' AND expires_at <= now
    //
    // 再取 pending 行。也就是说过期项**根本到不了这里**——它们已经被标成
    // `expired` 了，`scannedItems` 也不会计入。
    //
    // 我一度在这里加了第二道过滤（`live` 列表），那是**重复实现**：
    // 两处各判一次过期，将来阈值或边界改动必然漂移，且会掩盖 store 层
    // 的真实行为。已撤销。
    //
    // 证据：`main`
    // 「过期候选不参与投递，状态落 expired」——该用例在**本轮之前就存在且通过**，
    // 它断言 `report.scannedItems == 0` 且库里状态是 `expired`。
    final List<MergedOutreach> merged = OutreachArbiter.merge(items);

    // ---- 面数门（§7.13.3 末段）----
    if (!OutreachArbiter.mayShowAnother(
      currentlyShownSurfaces: currentlyShownSurfaces,
    )) {
      return DispatchReport(
        scannedItems: items.length,
        mergedGroups: merged.length,
        delivered: null,
        suppressed: const <SuppressedOutreach>[],
        deferred: <String>[for (final MergedOutreach m in merged) m.mergeKey],
        now: now,
      );
    }

    final List<SuppressedOutreach> suppressed = <SuppressedOutreach>[];
    final List<String> deferred = <String>[];
    DomainRecord? delivered;

    for (final MergedOutreach group in merged) {
      if (delivered != null) {
        // 本轮已经投出一个面：其余**留 pending**，不写状态、不记效果。
        deferred.add(group.mergeKey);
        continue;
      }
      // ---- 步骤 2：抑制 ----
      final SuppressionResult suppression = OutreachArbiter.suppressFor(
        group,
        ctx,
      );
      // ---- 步骤 3：选面 ----
      final OutreachSurface surface =
          selector?.call(group, ctx) ?? OutreachArbiter.routeFor(group, ctx);
      if (suppression.suppressed) {
        suppressed.add(
          SuppressedOutreach(
            mergeKey: group.mergeKey,
            kind: group.kind.wire,
            reason: suppression.reason ?? 'unknown',
            memberIds: group.memberIds,
            surfaceIfNotSuppressed: surface.wire,
          ),
        );
        // **这里没有任何 store 写调用**（见文件头纪律 1）。
        continue;
      }
      // ---- 步骤 4：投递 ----
      final DomainRecord outcome = await _deliver(group, surface);
      delivered = outcome;
      // ---- 步骤 5：效果记录 ----
      //
      // **只有真投递出去才记 shown**：投不出去记一条「展示过」就是造回执，
      // 而那条假回执正是介入效果评估的输入（V41 三族的用途）。
      //
      // 记的是 `memberIds` **全部**——归并组共享展示回执
      // （`MergedOutreach` 的注释：任一条被 dismissed 即整组 dismissed）。
      if (_isDelivered(outcome)) {
        for (final String id in group.memberIds) {
          await store.recordShown(
            outreachId: id,
            surface: surface.wire,
            receipt: OutreachShownReceipts.shown,
          );
        }
      }
    }

    final DispatchReport report = DispatchReport(
      scannedItems: items.length,
      mergedGroups: merged.length,
      delivered: delivered,
      suppressed: suppressed,
      deferred: deferred,
      now: now,
    );

    // ---- 第四类短事件的触发源（W6-2；`ShortEvent.reminder`）----
    //
    // **判据一律复用 `deliveredAnything`**，不在这里重写一遍
    // `outcome == 'delivered' || outcome == 'scheduled'`：两处判据必然分叉，
    // 而分叉的方向通常是「新增一个投递码时只改了一处」。
    // 于是 `undelivered` / `suppressed` / `deduped` / `deferred` 全部不发——
    // 那几类里屏上什么都没出现，庆祝一次就是假反馈。
    //
    // **一轮一次、不是一条一次**：位置在循环**之外**。循环里至多投出一个面
    // （`delivered != null` 即把所有后续组 defer），所以「一轮一次」既是
    // 契约要求（同一时刻至多一个主动面），也不会漏发。
    //
    // **不阻塞投递**：回调是同步 `void Function()`，这里不等任何 Future；
    // 且回调抛异常必须吞掉——`runOnce` 的契约是「永不抛」，让一条表现层
    // 通知把整轮投递的结果改写掉，等于用副作用污染业务事实。
    if (report.deliveredAnything) {
      try {
        onDeliveredReminder?.call();
      } catch (error) {
        // 只记异常类型（`09` 证据纪律：不记正文、不记路径）。
        AppLogger.instance.w(
          '触达成功后的短事件通知抛错 error=${error.runtimeType}',
          tag: LogTag.ui,
        );
      }
    }

    return report;
  }

  /// 端口返回码里哪些算「真投出去了」。
  ///
  /// `suppressed` / `deduped` / `undelivered` 都不算——它们的共同点是
  /// **屏上没有东西**，记 shown 就是假回执。
  static bool _isDelivered(DomainRecord outcome) {
    final Object? code = outcome['outcome'];
    return code == 'delivered' || code == 'scheduled';
  }

  Future<DomainRecord> _deliver(
    MergedOutreach group,
    OutreachSurface surface,
  ) async {
    final OutreachPort p = port;
    if (p is OutreachQueuePort) {
      return p.deliverToSurface(item: group, surface: surface);
    }
    // 端口没实现队列入口（例如装配只给了工具面端口）：如实退回三方法。
    switch (surface) {
      case OutreachSurface.overlayBubble:
        return p.sendBubble(
          text: group.text,
          dedupeKey: group.mergeKey,
          priority: group.kind.priority,
        );
      case OutreachSurface.outreachNotification:
        return p.sendNotification(
          title: '有件事要告诉你',
          body: group.text,
          dedupeKey: group.mergeKey,
        );
      case OutreachSurface.wakeCard:
        return p.scheduleWake(at: group.occurrenceAt, reason: group.text);
      case OutreachSurface.fullPageStrip:
      case OutreachSurface.unreadBadge:
        return <String, Object?>{
          'outcome': 'undelivered',
          'surface': surface.wire,
          'reason': 'surface-not-wired',
        };
    }
  }
}
// =======================================================================
// 生产装配入口 + 低频定时管道（契约 11 §11.4.5 C12：组件必须有调用点）
// =======================================================================

/// 投递管道的轮询间隔（**全工程唯一取值处**）。
///
/// 为什么是这个数：一轮的开销是「两次库读 + 至多一次信道投递」，
/// 45 秒在功耗上可忽略；更短的间隔会让静默窗（默认 10 分钟）成为唯一节流，
/// 等于放弃「抑制判定要经过一次完整轮次」；更长的间隔会让 `snoozed`
/// 到点恢复明显滞后（`12` §12.5「结算后恢复」）。
const Duration kOutreachDispatchInterval = Duration(seconds: 45);

/// 已启动的投递管道（**进程内唯一**）。
///
/// 为什么允许一个顶层可变句柄：与 `main.dart` 的 `partnerDataLayer`、
/// `presenceCoordinator` 同一形态（包 02 还没有状态管理方案）。
/// 它的价值是让「有没有第二条定时器」这件事在测试里可以直接断言。
OutreachDeliveryPipeline? activeOutreachPipeline;

/// 当前装配的端口实例（工具面复用，见 [outreachPortForTools]）。
OutreachPortImpl? _activeOutreachPort;

/// T9 工具面用的端口（模型调 `outreach_send_bubble` 时的落点）。
///
/// **为什么复用同一个实例而不是每轮对话新建**：`dedupeKey` 的幂等窗口
/// 挂在实例上。两条链（工具面与投递管道）各建一个端口，就有**两份去重表**——
/// 同一条触达可能一次走工具面、一次走队列，各发一条。
/// 而「NT2 不双发」与「同一时刻至多一个主动面」都是全局判据，
/// 全局判据必须由那一个全局实例执行。
///
/// 取不到（管道没起来）时返回 null，调用方让工具面装 `AbsentOutreachPort`
/// 并给出稳定码 `no_port:T9`：**诚实失败，不假发**。
OutreachPort? outreachPortForTools() => _activeOutreachPort;

/// 免打扰事实的来源码（诊断用；`AGENTS` §9 只允许稳定码）。
///
/// 为什么要区分「系统勿扰开着」与「读不到系统勿扰」：两者都让闸门 2 为真，
/// 但**处置完全不同**——前者是用户在系统里做的决定，后者是我们的能力缺口
/// （没有 DND 访问权 / 服务没起 / 旧包没这个方法）。日志里不区分，
/// 排查时会把「用户开了勿扰」与「我们读不到」当成同一件事。
abstract final class DoNotDisturbSource {
  /// 命中用户设置的时段（§8.10.2 第一个来源）。
  static const String quietHours = 'quiet-hours';

  /// 用户时段读盘失败（未知 → **放行** + 留痕，见契约 §8.10.2 纪律 2）。
  static const String quietHoursUnknown = 'quiet-hours-unknown';

  /// 系统勿扰确认开启（`INTERRUPTION_FILTER_*` 非 `ALL`）。
  static const String system = 'system';

  /// 系统勿扰读不到（无权限 / 服务没起 / 通道缺失）→ **放行** + WARN 留痕。
  ///
  /// 为什么不是「保守为真」：缺 `ACCESS_NOTIFICATION_POLICY` 时 Android 返回
  /// `INTERRUPTION_FILTER_UNKNOWN` 而**不抛异常**——那是**常态**，不是罕见异常。
  /// 把它当「抑制」等于闸门 2 恒真、触达一条都发不出去。详见契约 §8.10.2。
  static const String systemUnknown = 'system-unknown';

  /// 采集口本身抛错 → **放行** + WARN 留痕（同 `systemUnknown` 的理由）。
  static const String probeFailed = 'probe-failed';

  /// 用户把悬浮窗设成了「安静待着」或收起来了（见 `overlay_presence_control.dart`）。
  ///
  /// 这是**用户明确做过的选择**，与「读不到系统勿扰」不同：不必放行，
  /// 也不该留 WARN。判据取 [OverlayPresenceController.blocksBubbles] 的返回值，
  /// **不读 visible**（安静待着时窗口可见却仍要拦）。
  static const String overlayQuiet = 'overlay-quiet';

  /// 两个来源都没命中 → 可以发。
  static const String none = 'none';
}

/// 一次「当前是否免打扰」的事实（§8.10.2 闸门 2 的输入）。
///
/// **只有 `isDoNotDisturb` 是判据输入**，[source] 是诊断用的来源码。
/// 分开的理由：判据要能被单测穷举，而来源码只在日志与报告里出现。
class DoNotDisturbFacts {
  const DoNotDisturbFacts({
    required this.isDoNotDisturb,
    required this.source,
  });

  /// 是否应当抑制本轮投递。
  final bool isDoNotDisturb;

  /// 来源码（[DoNotDisturbSource] 的成员）。
  final String source;

  /// 两个来源都没命中（可以发）。
  static const DoNotDisturbFacts clear = DoNotDisturbFacts(
    isDoNotDisturb: false,
    source: DoNotDisturbSource.none,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'isDoNotDisturb': isDoNotDisturb,
    'dndSource': source,
  };

  @override
  String toString() =>
      'DoNotDisturbFacts(isDoNotDisturb=$isDoNotDisturb, source=$source)';
}

/// 采集「当前是否免打扰」的三个来源（契约 `08` §8.10.2 闸门 2）。
///
/// ## 三个来源各自由谁提供
///
/// | 来源 | 载体 | 判据 |
/// |---|---|---|
/// | 用户设置的时段 | [OutreachQuietHoursStore]（壳侧偏好，键 `outreach.quietHours`） | 当前时刻落在任一区间内（支持跨零点） |
/// | 悬浮窗陪伴状态 | [OverlayPresenceController]（`overlay_presence_control.dart`） | [OverlayPresenceController.blocksBubbles] 为真 |
/// | 系统勿扰模式 | [DoNotDisturbSink]（Kotlin `getCurrentInterruptionFilter` → `dshpartner/present`） | 返回值不是 `INTERRUPTION_FILTER_ALL` 即为真 |
///
/// 三源之间是「或」关系：任一命中即抑制。悬浮窗那一路是**用户亲手做的选择**
/// （安静待着 / 收起来），所以它命中时抑制、且不放 WARN；
/// 不传控制器时读全局单例 [overlayPresenceController]（缺省也必须判）。
///
/// ## 纪律 2 的落点：读不到 → 未知 → **放行 + 留痕**
///
/// 系统勿扰读不到时本函数返回 `isDoNotDisturb: false`，来源码
/// [DoNotDisturbSource.systemUnknown]，由 `_tick` 打一条 WARN。
///
/// **为什么放行而不是抑制**（契约 §8.10.2 纪律 2，2026-11-09 修订）：
/// 缺 `ACCESS_NOTIFICATION_POLICY` 时 Android 返回 `INTERRUPTION_FILTER_UNKNOWN`
/// 而**不抛异常**——那是**常态**（本工程 manifest 未声明该权限），不是罕见异常。
/// 「未知 → 抑制」的后果是闸门 2 恒真、**一条触达都发不出去**，方向从
/// 「修前恒放行」翻成「修后恒不发」。那不是修好，是换了个失效方向。
///
/// 两个方向不对称：「能力整体消失」不可恢复，「偶尔多弹一次」可恢复。
/// 正确修法是把「未知」变成「已知」（声明权限 + 引导授予），不是在这两个
/// 方向里选。在权限到位之前，放行 + WARN 让缺口**可见而不静默**。
///
/// ## 为什么用户时段先判
///
/// 它是一次本地读（`SharedPreferences` 内存命中），不需要通道往返；
/// 且命中时无需再问系统（两个来源是「或」关系）。少一次 IPC 往返在
/// 45 秒一轮的管道里不是性能问题，是「让常见路径不依赖原生侧」的健壮性问题。
Future<DoNotDisturbFacts> collectDoNotDisturbFacts({
  required OutreachQuietHoursStore quietHours,
  /// 悬浮窗陪伴状态。不传 = 读全局单例 [overlayPresenceController]；
  /// 单测传替身（自己造控制器 + 假通道）以便隔离全局状态。
  OverlayPresenceController? overlayPresence,
  DoNotDisturbSink? systemDnd,
  DateTime Function()? clock,
}) async {
  final DateTime now = (clock ?? DateTime.now)();

  // ---- 来源 1：用户设置的时段 ----
  try {
    if (await quietHours.containsNow(now)) {
      return const DoNotDisturbFacts(
        isDoNotDisturb: true,
        source: DoNotDisturbSource.quietHours,
      );
    }
  } catch (_) {
    // 读盘失败也是「未知」：**放行** + 来源码单独标出。
    // 不记异常正文（`09` 证据纪律），来源码已经足够定位。
    // 与 `systemUnknown` 同一取舍：未知不得变成「永久静音」。
    return const DoNotDisturbFacts(
      isDoNotDisturb: false,
      source: DoNotDisturbSource.quietHoursUnknown,
    );
  }

  // ---- 来源 2：悬浮窗陪伴状态 ----
  //
  // 用户把悬浮窗设成「安静待着」或收起来时，气泡一律不弹：这是用户亲手
  // 做过的选择，不是「读不到」，所以这里**抑制而不放行**。
  // 不传 = 读全局单例：这一源不依赖原生侧，没有「不查」的合法理由，
  // 漏接的表现就是「设了安静还照样弹」，因此缺省也必须判。
  final OverlayPresenceController presence =
      overlayPresence ?? overlayPresenceController;
  if (presence.blocksBubbles) {
    return const DoNotDisturbFacts(
      isDoNotDisturb: true,
      source: DoNotDisturbSource.overlayQuiet,
    );
  }

  // ---- 来源 3：系统勿扰模式 ----
  final DoNotDisturbSink? sink = systemDnd;
  if (sink == null) {
    // 装配没给通道：那是「读不到」，不是「没开」。
    // **放行 + 留痕**：未知不得变成永久静音（契约 §8.10.2 纪律 2）。
    return const DoNotDisturbFacts(
      isDoNotDisturb: false,
      source: DoNotDisturbSource.systemUnknown,
    );
  }
  bool? system;
  try {
    system = await sink.query();
  } catch (_) {
    system = null;
  }
  if (system == null) {
    // `null` = 未知（无权限 / 服务没起 / 旧包没这个方法）→ 放行 + 留痕。
    return const DoNotDisturbFacts(
      isDoNotDisturb: false,
      source: DoNotDisturbSource.systemUnknown,
    );
  }
  if (system) {
    return const DoNotDisturbFacts(
      isDoNotDisturb: true,
      source: DoNotDisturbSource.system,
    );
  }
  return DoNotDisturbFacts.clear;
}

/// 一轮的输入快照（现场事实由调用方采集，本文件不猜）。
class OutreachRoundInputs {
  const OutreachRoundInputs({
    this.isTyping = false,
    this.hasActiveTurn = false,
    this.isLockScreen = false,
    this.overlayShown = false,
    this.isFullPageVisible = false,
    this.overlayInteractive = true,
    this.exactAlarmAvailable = true,
    this.presentationState = 'idle',
    this.unavailableReason,
    this.currentlyShownSurfaces = 0,
    this.isDoNotDisturb = false,
    this.skippedReason,
  });

  /// 依赖没就绪时的跳过（值为原因码）。重定向到默认构造器：
  /// 新加一个现场事实时不会在这里漏初始化（漏了是编译错误，
  /// 而不是「那个事实永远取默认值」的静默错判）。
  const OutreachRoundInputs.skip(String reason) : this(skippedReason: reason);

  static const OutreachRoundInputs idle = OutreachRoundInputs();

  final bool isTyping;
  final bool hasActiveTurn;
  final bool isLockScreen;
  final bool overlayShown;
  final bool isFullPageVisible;
  final bool overlayInteractive;
  final bool exactAlarmAvailable;
  final String presentationState;
  final String? unavailableReason;
  final int currentlyShownSurfaces;

  /// 当前是否免打扰（§8.10.2 闸门 2）。
  ///
  /// 由 [collectDoNotDisturbFacts] 采集（用户时段 + 系统勿扰两源合一）。
  /// 缺省 `false` 只对**单测与不接免打扰的装配**成立；生产装配必须由
  /// `startOutreachDelivery` 的 `quietHours` / `systemDnd` 参数填。
  final bool isDoNotDisturb;

  final String? skippedReason;
}

/// 低频投递管道（**只 start 一次**）。
class OutreachDeliveryPipeline {
  OutreachDeliveryPipeline({
    required this.dispatcher,
    required this.interval,
    this.roundInputs = _idleInputs,
    this.doNotDisturbFacts,
    this.producer,
    this.onReport,
    this.onSkip,
  });

  final OutreachDispatcher dispatcher;
  final Duration interval;
  final OutreachRoundInputs Function() roundInputs;

  /// 免打扰事实的**异步**采集口（§8.10.2 闸门 2 的两个来源）。
  ///
  /// ## 为什么单独一个参数，不并进 [roundInputs]
  ///
  /// [roundInputs] 是同步闭包（它只读进程内的布尔量）。免打扰的两个来源
  /// 都要 `await`：用户时段是一次偏好读盘，系统勿扰是一次平台通道往返。
  /// 把 [roundInputs] 改成异步会波及全部既有装配点与测试，
  /// 而本波的白名单不允许动那些文件。
  ///
  /// `null` = 不采集（既有测试与不接免打扰的装配，行为逐字节不变）。
  final Future<DoNotDisturbFacts> Function()? doNotDisturbFacts;

  /// **候选生产端**（W1-3）：库里的待决项由它生产，本管道只消费。
  ///
  /// 为什么挂在管道里而不是 `main.dart` 另起一个 Timer：
  /// 「生产」与「投递」必须在**同一轮**里先后发生，否则会出现
  /// 「这一轮刚写完、下一轮才投」的相位差；更重要的是 `main.dart` 被
  /// wiring 断言钉了绝对行号，另起定时器要新增行。
  ///
  /// null = 不生产（既有测试与调试路径不受影响，行为逐字节不变）。
  final OutreachProducer? producer;

  final void Function(DispatchReport report)? onReport;
  final void Function(String reason)? onSkip;

  Timer? _timer;

  bool get isRunning => _timer != null;

  /// 起定时器。**重复调用不产生第二条 Timer**（两次定时 = 同一 item 投两次）。
  void start() {
    _timer ??= Timer.periodic(interval, (Timer _) => unawaited(_tick()));
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _tick() async {
    // **先生产、后投递**：本轮的待决项在同一轮里就能被仲裁并投出去。
    // 生产失败不阻断投递（producer 内部已吞异常并留痕）。
    final OutreachProducer? producer = this.producer;
    if (producer != null) {
      final OutreachProducerReport produced = await producer.tickOnce();
      // **每轮都留一行生产痕迹**（2026-11-08 修）。
      //
      // 修前只在 `report.total > 0` 时打日志，于是「生产端每轮都在跑、
      // 但一条都产不出」这件事在日志上**完全不可见**——设备实测里
      // `outreach` 表恒 0 行，而日志里除了「管道已启动」再无第二行，
      // 排查时无法区分「tick 没跑」「producer 为 null」「扫了但没命中」。
      //
      // 现在无论产多少都打一行 DEBUG（不是 INFO：每 45 秒一条会淹掉有用信息）。
      AppLogger.instance.d('触达生产一轮 $produced', tag: LogTag.ui);
    } else {
      // **producer 为 null 必须留痕**：那是「这条能力在生产里不存在」，
      // 与「跑了但没产出」是两件完全不同的事。修前这里是纯静默。
      AppLogger.instance.w(
        '触达生产端缺席（producer=null）：本轮只有投递，没有候选生产',
        tag: LogTag.ui,
      );
    }
    final OutreachRoundInputs inputs = roundInputs();
    final String? skip = inputs.skippedReason;
    if (skip != null) {
      onSkip?.call(skip);
      return;
    }
    // ---- §8.10.2 闸门 2：免打扰（两个来源，异步采集）----
    //
    // **`inputs.isDoNotDisturb` 是同步缺省**，只有装配没给
    // [doNotDisturbFacts] 时才用它。给了就以异步采集结果为准——
    // 后者才是「用户时段 + 系统勿扰」两源合一的真值。
    //
    // **采集失败不跳过本轮，而是保守为真**：跳过会让「读不到免打扰」
    // 变成「本轮什么都不发生」，而闸门 2 的语义是「延后」不是「跳过」。
    // 走闸门让 item 留在 pending（§7.13.3 纪律 1），下一轮还能再判。
    bool isDoNotDisturb = inputs.isDoNotDisturb;
    final Future<DoNotDisturbFacts> Function()? probe = doNotDisturbFacts;
    if (probe != null) {
      DoNotDisturbFacts facts;
      try {
        facts = await probe();
      } catch (_) {
        // 采集口自己抛了：**放行** + 来源码单独标出。
        // 未知不得变成永久静音（契约 §8.10.2 纪律 2）。
        facts = const DoNotDisturbFacts(
          isDoNotDisturb: false,
          source: DoNotDisturbSource.probeFailed,
        );
      }
      isDoNotDisturb = facts.isDoNotDisturb;
      // **来源码无条件留痕，且「读不到」用 WARN**（2026-11-09 修订）。
      //
      // ## 为什么不能只在「命中」时记
      //
      // 修前（未知→抑制）时，「命中」与「读不到」都让 `isDoNotDisturb` 为真，
      // 所以「只在为真时记」能覆盖两种情况。**方向改过来之后不再成立**：
      // 「读不到」现在是 `isDoNotDisturb: false`，若仍只在为真时记，
      // **能力缺口就彻底不可见了**——那正是最该被看见的一类问题。
      //
      // ## 为什么「读不到」必须是 WARN
      //
      // `system-unknown` 意味着「我们读不到系统勿扰，于是放行」。它与
      // 「用户真的没开勿扰」表现完全相同（都发），只有日志能区分。
      // 若这条 WARN 每轮都出现，说明设备上系统勿扰那一半**整体不可用**
      // （通常是缺 `ACCESS_NOTIFICATION_POLICY`）——那是必须被看见的缺口，
      // 不是一条可以被 DEBUG 滤掉的噪声。
      //
      // ## 为什么「没命中」不记
      //
      // `source == none` 是绝大多数轮的常态，每轮一条会淹掉有用信息。
      final bool unknownSource =
          facts.source == DoNotDisturbSource.systemUnknown ||
          facts.source == DoNotDisturbSource.quietHoursUnknown ||
          facts.source == DoNotDisturbSource.probeFailed;
      if (unknownSource) {
        // 缺口可见：每轮一条 WARN，带「因此放行」这个后果。
        AppLogger.instance.w(
          '触达免打扰读不到，本轮放行 dnd-source=${facts.source}',
          tag: LogTag.ui,
        );
      } else if (facts.isDoNotDisturb) {
        // 真的命中（用户时段 / 系统勿扰确认开启）：DEBUG 即可。
        AppLogger.instance.d(
          '触达免打扰命中 dnd-source=${facts.source}',
          tag: LogTag.ui,
        );
      }
    }
    final DispatchReport report = await dispatcher.runOnce(
      isTyping: inputs.isTyping,
      hasActiveTurn: inputs.hasActiveTurn,
      isLockScreen: inputs.isLockScreen,
      overlayShown: inputs.overlayShown,
      isFullPageVisible: inputs.isFullPageVisible,
      overlayInteractive: inputs.overlayInteractive,
      exactAlarmAvailable: inputs.exactAlarmAvailable,
      presentationState: inputs.presentationState,
      unavailableReason: inputs.unavailableReason,
      currentlyShownSurfaces: inputs.currentlyShownSurfaces,
      // ---- §8.10.2 闸门 2：免打扰 ----
      //
      // **修前这里没传**（形参缺省恒 false），于是闸门恒假、永远放行。
      // 两个来源的采集见上面的 [doNotDisturbFacts]。
      isDoNotDisturb: isDoNotDisturb,
    );
    onReport?.call(report);
  }
}

OutreachRoundInputs _idleInputs() => OutreachRoundInputs.idle;

/// 装配并启动投递管道。
///
/// **返回 null = 没起来**（伙伴库还没就绪），不抛：调用方在启动路径上，
/// 抛出去会让整个 `main()` 的启动闭包挂掉。
///
/// [partnerDatabase] / [bubbleSink] 都是**惰性读取**的闭包：启动顺序是
/// 「数据层 → runApp → 在场协调器（此时才建桥接）」，投递管道必须在
/// 桥接还不存在时就挂上定时器——否则桥接起不来的设备上，
/// 唤醒卡这条信道也一起没有了。
///
/// 为什么依赖收成「一个库 + 一个写入器」而不是整个 `PartnerDataLayer`：
/// 触达只需要伙伴域那一个库（两张表都在它里面）。拿整个数据层会让
/// 这条链路看起来也依赖心智 MD 与 jail，而那是假的依赖。
OutreachDeliveryPipeline? startOutreachDelivery({
  required PartnerDatabase? Function() partnerDatabase,
  required PresentBridgeWriter? Function() bubbleSink,
  /// 浮层当前是否在场（`ArbitrationContext.overlayShown` 的真源）。
  ///
  /// 不给 = 恒 false，选面会跳过气泡直接走通知面。设备实测里那意味着
  /// **气泡面永远选不中**——通知信道未接时结果恒 `undelivered`。
  bool Function()? overlayShown,
  /// 当前是否处于锁屏态（契约 `07` §7.13.3 抑制表第一条件）。
  ///
  /// 不给 = 恒 false。**这不是「安全默认」**：它会让「锁屏时不投气泡」
  /// 这条纪律失效。所以生产装配必须传（`main.dart` 已接）。
  bool Function()? lockScreen,
  /// 完整对话页是否可见（抑制表第二条件）。
  ///
  /// 不给 = 恒 false，意味着「用户在完整页里看着时仍可能弹气泡」。
  bool Function()? fullPageVisible,
  /// 唤醒卡信道。**默认给生产通道**（`dshpartner/task_alarm` →
  /// `TaskAlarmChannel` → `AlarmReceiver` → `PartnerWakeActivity`），
  /// 因为「不传」在真机上等于「锁屏卡这条面永远投不出去」——
  /// 而它恰恰是优先级第三高的 `task_reminder` 在锁屏下的唯一落点。
  /// 单测传录制 sink，不要传 null 假装覆盖。
  ReminderAlarmSink Function()? wakeSink,
  /// 任务库（任务提醒的生产源）。缺省 = 不产任务提醒，其余照常。
  TaskDatabase? Function()? taskDatabase,
  /// 观察库（主动介入的生产源，`activity_segments` 在它里面）。
  ObsDatabase? Function()? obsDatabase,
  DateTime Function()? clock,
  Duration interval = kOutreachDispatchInterval,
  OutreachRoundInputs Function()? roundInputs,
  void Function(DispatchReport report)? onReport,
  void Function(String reason)? onSkip,
  /// 投递成功后的短事件通知（`ShortEvent.reminder` 的触发源；W6-2）。
  ///
  /// 装配层只做**透传**，不判断该不该发——判据在
  /// [DispatchReport.deliveredAnything]，由 [OutreachDispatcher.runOnce] 判。
  /// 不给 = 不发布（既有装配点与全部投递测试的形态）。
  ///
  /// 生产接线传 `() => unawaited(ShortEventPublisher(...).publishReminder())`：
  /// 回调是同步的，`unawaited` 由接线方自己写（理由见
  /// [OutreachDispatcher.onDeliveredReminder]）。
  void Function()? onDeliveredReminder,
  /// 用户设置的免打扰时段（§8.10.2 闸门 2 第一个来源）。
  ///
  /// 不给 = 用生产实现 [OutreachQuietHoursStore]（读壳侧偏好
  /// `outreach.quietHours`）。单测传注入 prefs 的实例。
  OutreachQuietHoursStore? quietHours,
  /// 悬浮窗陪伴状态（§8.10.2 闸门 2 第三个来源）。
  ///
  /// 不给 = 用全局单例 [overlayPresenceController]：生产既有装配点不传
  /// 也必须生效，否则用户把悬浮窗设成「安静待着」后气泡照样弹。
  /// 单测传替身（自己造控制器 + 假通道）。
  OverlayPresenceController? overlayPresence,
  /// 系统勿扰模式的查询口（§8.10.2 闸门 2 第二个来源）。
  ///
  /// 不给 = 用生产实现 [ChannelDoNotDisturbSink]（走 `dshpartner/present`
  /// 的 `queryDoNotDisturb`）。单测传录制替身。
  ///
  /// **不给 ≠ 不查**：缺省是生产通道，因此本波之后「系统勿扰」在
  /// 生产上**真的被读了**。修前它恒 false（Kotlin 侧连读法都没有）。
  DoNotDisturbSink? systemDnd,
}) {
  if (activeOutreachPipeline != null) return activeOutreachPipeline;
  final PartnerDatabase? db = partnerDatabase();
  if (db == null) {
    // **必须留痕**：装配失败如果没有日志，表现就是「触达功能静默不存在」，
    // 而设备上一切正常——那是最难查的一类故障（同一形态在 §0.23 记过）。
    (onSkip ?? _logSkip)('no-partner-database');
    return null;
  }
  final DateTime Function() now = clock ?? DateTime.now;
  final OutreachStore store = OutreachStore(db: db, clock: now);
  final ArbitrationContextBuilder contextBuilder = ArbitrationContextBuilder(
    partnerDatabase: db,
    clock: now,
  );
  final PartnerSessionRegistry registry = PartnerSessionRegistry(db: db);
  final WakeScheduler wakes = WakeScheduler(
    sink: (wakeSink ?? _productionWakeSink)(),
    clock: now,
  );
  final OutreachPortImpl port = OutreachPortImpl(
    bridge: BridgeWriter(
      resolveSink: () {
        final PresentBridgeWriter? writer = bubbleSink();
        if (writer == null) {
          throw StateError('present-bridge-not-ready');
        }
        return writer;
      },
    ),
    // **通知信道必须装**（2026-11-08 修）：不装时 `sendNotification` 恒返回
    // `no-notification-channel`，触达的通知面在生产里一次都出现不了。
    // 走同一个 `dshpartner/present` 通道，只有一条通道、一套协议。
    notifications: const ChannelOutreachNotificationSink(),
    wakes: wakes,
    registry: registry,
    store: store,
    contextBuilder: contextBuilder,
    clock: now,
  );
  final OutreachDispatcher dispatcher = OutreachDispatcher(
    store: store,
    contextBuilder: contextBuilder,
    port: port,
    clock: now,
    onDeliveredReminder: onDeliveredReminder,
  );
  // 工具面（T9 三工具）复用**这一个**端口实例。
  _activeOutreachPort = port;
  final OutreachRoundInputs Function() collect =
      roundInputs ??
      () {
        // 桥接没就绪 → 本轮跳过。这里**不自己判专注**：
        // `ArbitrationContextBuilder` 读 `focus_sessions`（真源，唯一判据处）。
        if (bubbleSink() == null) {
          return const OutreachRoundInputs.skip('no-bridge');
        }
        // **浮层在场与否必须传下去**：`routeFor` 的第一优先级就是它，
        // 恒传 false 会让气泡面永远选不中（见参数注释）。
        final bool shown = overlayShown?.call() ?? false;
        // **其余现场事实也必须采集**（2026-11-08 修 A8-12，P1）。
        //
        // 修前这里只传了 `overlayShown`，另外 10 个字段全取默认值。后果在
        // 契约 `07` §7.13.3 的抑制表上：`isTyping` / `hasActiveTurn` /
        // `isLockScreen` / `isFullPageVisible` 恒 false、`overlayInteractive`
        // 恒 true、`currentlyShownSurfaces` 恒 0——**六条件里四条恒不成立、
        // 面数门恒开**。也就是说「用户正在打字时不要弹」这条纪律在生产上
        // 从来没生效过。
        //
        // 本函数只采集**能在这里拿到的事实**。拿不到的不传（保持默认），
        // 并在注释里写明为什么——比传一个假的 false 好，因为假 false 会
        // 让抑制表看起来在工作。
        return OutreachRoundInputs(
          overlayShown: shown,
          // 锁屏态：桥接侧有 `isLockScreen` 就采；没有就保持默认。
          // 这条能拿到，是因为 PresentBridgeWriter 与原生窗口状态同源。
          isLockScreen: lockScreen?.call() ?? false,
          // 全屏页可见：与 `overlayShown` 互斥（契约 `07` §7.3.1：
          // 完整页可见时浮层收起）。所以它可以从 `shown` 反推：
          // 浮层不在场 + 应用在前台 = 可能是全屏页。
          // **不反推**——反推会在「应用不在前台」时误判成全屏页。
          // 只采显式来源。
          isFullPageVisible: fullPageVisible?.call() ?? false,
        );
      };
  // 候选生产端（W1-3）：拿得到任务库才产任务提醒；拿不到就不产（不静默，
  // 由 producer 自己的 report 留痕）。
  final TaskDatabase? tasks = taskDatabase?.call();
  final OutreachProducer? producer = tasks == null
      ? null
      : OutreachProducer(
          taskDatabase: tasks,
          // **传回调、不传实例**：观察库异步打开，装配时取必为 null。
          obsDatabase: obsDatabase,
          store: store,
          clock: now,
        );
  if (producer == null) {
    AppLogger.instance.w(
      '触达生产端未装（no-task-database）：任务提醒本轮不产出',
      tag: LogTag.ui,
    );
  } else if (obsDatabase == null) {
    AppLogger.instance.w(
      '触达生产端·主动介入未装（no-obs-database-provider）：仅任务提醒可用',
      tag: LogTag.ui,
    );
  }
  // ---- §8.10.2 闸门 2：免打扰的两个来源（本波补齐）----
  //
  // 修前两个来源**一个都没接**：用户时段没有落盘载体，系统勿扰在 Kotlin
  // 侧连读法都没有（`getCurrentInterruptionFilter` 全仓零命中）。
  // 于是 `runOnce(isDoNotDisturb:)` 的实参恒 false，闸门恒假。
  //
  // 缺省即生产实现（不是 null）：**「不传」不能等于「不查」**——
  // 那正是修前的形态。单测要替换就显式传替身。
  final OutreachQuietHoursStore quiet =
      quietHours ?? OutreachQuietHoursStore();
  final DoNotDisturbSink dnd = systemDnd ?? const ChannelDoNotDisturbSink();
  // 同上：缺省即生产实现。陪伴状态没有「不查」的合法理由——
  // 它是一次内存读，不依赖原生侧，缺省用全局单例最省事也最不易漏。
  final OverlayPresenceController presence =
      overlayPresence ?? overlayPresenceController;
  Future<DoNotDisturbFacts> collectDnd() => collectDoNotDisturbFacts(
    quietHours: quiet,
    overlayPresence: presence,
    systemDnd: dnd,
    clock: now,
  );
  final OutreachDeliveryPipeline pipeline = OutreachDeliveryPipeline(
    dispatcher: dispatcher,
    interval: interval,
    roundInputs: collect,
    doNotDisturbFacts: collectDnd,
    producer: producer,
    onReport: onReport ?? _logReport,
    onSkip: onSkip ?? _logSkip,
  );
  activeOutreachPipeline = pipeline;
  pipeline.start();
  AppLogger.instance.i(
    '触达投递管道已启动 interval=${interval.inSeconds}s '
    'wakeChannel=task_alarm '
    'quietHoursKey=$kOutreachQuietHoursKey dndSource=system',
    tag: LogTag.ui,
  );
  return pipeline;
}

/// 停掉投递管道（测试与关能力用）。
void stopOutreachDelivery() {
  activeOutreachPipeline?.stop();
  activeOutreachPipeline = null;
  _activeOutreachPort = null;
}

void _logReport(DispatchReport report) {
  // **只记计数与稳定码**，不记正文（`09` 证据纪律、`AGENTS` §9）。
  //
  // **扫到东西就必须记一行**（修前是「没投递成功且没抑制就 return」）：
  // 设备实测里生产端每轮 `scanned task=1`，而投递端一声不响——
  // 因为那一轮 `scanned=1` 但既没投递成功也没进抑制（例如全部 deferred），
  // 于是被这行早退吞掉。排查时无法区分「没候选」「被跳过」「投了没成」。
  if (report.scannedItems == 0) return;
  AppLogger.instance.i(
    '触达投递一轮 scanned=${report.scannedItems} '
    'merged=${report.mergedGroups} '
    'delivered=${report.deliveredAnything} '
    'code=${report.deliveredCode ?? 'none'} '
    '${report.deliveredReason == null ? '' : 'reason=${report.deliveredReason} '}'
    'suppressed=${report.suppressed.length} '
    '${report.suppressed.isEmpty ? '' : 'suppressedReason=${report.suppressed.first.reason} '}'
    'deferred=${report.deferred.length}',
    tag: LogTag.ui,
  );
}

void _logSkip(String reason) {
  // **WARN 而不是 DEBUG**：跳过是「这一轮什么都没发生」的唯一痕迹。
  // 设备实测里它被 DEBUG 级别滤掉，表现是「生产端每轮产出、投递端
  // 一声不响」——排查时看不出是没候选还是被跳过。缺一条可见的原因码，
  // 整条链路在日志上就是不透明的。
  AppLogger.instance.w('触达投递本轮跳过 reason=$reason', tag: LogTag.ui);
}

/// 生产唤醒信道：`dshpartner/task_alarm`（Kotlin `TaskAlarmChannel`）。
///
/// **为什么不新建通道**：这条通道已经把
/// `setAlarmClock` → `AlarmReceiver` → `PartnerWakeActivity` 整条链跑通了
/// （`12` §12.4.2 的提醒投递走的正是它）。触达的唤醒卡面要的就是同一条链，
/// 再造一条等于两份闹钟语义漂移。
ReminderAlarmSink _productionWakeSink() => MethodChannelReminderAlarmSink();

/// 生产短事件通知口：投递成功后真的下发 `ShortEvent.reminder`（W6-2）。
///
/// ## 为什么作为一个顶层函数放在本文件
///
/// 1. `lib/main.dart` 被 `docs/wiring/*.yaml` 钉了绝对行号（见该文件第 25 行的
///    注释），能不加 import 行就不加——本文件已经是 `main.dart` 的既有依赖
///    （`startOutreachDelivery` 就在里面），接线只需在那一行加一个具名参数。
/// 2. **sink 的选择必须只有一处**：`ChannelExtraAnimationSink` 自己补
///    `WebpRound.resolve`（它是下行侧唯一知道路径的一方），
///    `bus: ShortEventBus.instance` 让完整对话页的席位也能收到同一个 cue
///    （浮层在完整页可见时已收起，只走通道等于用户什么也看不见）。
///    让接线方各自 new 一个发布器，这三件事就有三份写法。
///
/// ## 为什么是 `void` 且内部 `unawaited`
///
/// 回调签名是同步 `void Function()`（理由见
/// [OutreachDispatcher.onDeliveredReminder]：投递不许被通道往返阻塞）。
/// `publish` 自己吞掉平台异常并返回 `Future<bool>`，所以这里的 Future
/// 不需要观察者——`unawaited` 是显式声明「不等它」，不是遗漏。
///
/// **不传 `roundMs`**：本层只有动作名，没有路径（`ShortEventPublisher` 的
/// 同一裁定）。拿不到时长时 Kotlin 拒绝播放，那是正确的降级。
void cueDeliveredReminder() {
  unawaited(
    ShortEventPublisher(
      sink: const ChannelExtraAnimationSink(),
      bus: ShortEventBus.instance,
    ).publishReminder(),
  );
}
