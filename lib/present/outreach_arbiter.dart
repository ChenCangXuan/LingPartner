/// 触达仲裁（契约 `07` §7.13；S16）。
///
/// **仲裁器只做三件机械事：归并 → 抑制 → 选面。顺序固定，全部确定性，不调模型。**
///
/// 一句话理由：打扰时刻的决策必须能在毫秒级给答案且可复现，
/// 把模型放进这条路径会让「为什么现在弹它」不可审计。
///
/// 它**不**做三件事（§7.13.1）：判断「值不值得打扰」（那是 `08` 章与 Router）、
/// 决定文案内容（Router 是唯一用户出口）、修改提醒排程（业务包）。
library;

import '../data/outreach/outreach_values.dart';

// 值类型下沉到 data 层（数据层不得反向依赖展示层），这里原样再导出，
// 既有调用点看到的名字不变。
export '../data/outreach/outreach_values.dart';

/// 归并后的展示单元。
class MergedOutreach {
  const MergedOutreach({
    required this.kind,
    required this.sourceId,
    required this.mergedCount,
    required this.occurrenceAt,
    required this.firstPendingAt,
    this.expiresAt,
    required this.text,
    required this.memberIds,
    this.actions = const <Map<String, Object?>>[],
    this.category,
    this.taskId,
    this.occurrenceId,
    this.durationMs,
    this.important = false,
  });

  final OutreachKind kind;
  final String sourceId;

  /// `mergedCount = n`，文案带「等 N 项」（由调用方渲染）。
  final int mergedCount;

  /// 取**最新** `occurrenceAt`。
  final DateTime occurrenceAt;

  /// 保留**最早** `firstPendingAt`。
  final DateTime firstPendingAt;

  /// 取**最早** `expiresAt`——**归并不延长寿命**。
  final DateTime? expiresAt;

  final String text;

  /// 组内全部 item id（展示回执共享：任一条被 dismissed 即整组 dismissed）。
  final List<String> memberIds;

  /// 增强气泡交互按钮载荷（可选）。
  final List<Map<String, Object?>> actions;

  /// 气泡分类标签（可选）。
  final String? category;

  /// 关联任务 ID / 唤醒实例 ID / 停留时长 / 重要标志（可选）。
  final String? taskId;
  final String? occurrenceId;
  final int? durationMs;
  final bool important;

  /// 归并键（与 [OutreachItem.mergeKey] 同一形态，供排序用）。
  String get mergeKey => '${kind.wire}:$sourceId';
}

/// 当前环境快照（抑制与选面都要它）。
class ArbitrationContext {
  const ArbitrationContext({
    required this.now,
    this.isTyping = false,
    this.hasActiveTurn = false,
    this.lastInterruptionAt,
    this.silenceWindow = const Duration(minutes: 10),
    this.presentationState = 'idle',
    this.unavailableReason,
    this.isLockScreen = false,
    this.isFocusSession = false,
    this.overlayShown = false,
    this.isFullPageVisible = false,
    this.exactAlarmAvailable = true,
    this.overlayInteractive = true,
    this.engineApprovalSla,
    // ---- §8.10.2 三道闸的输入（2026-11-08 补，审核 R4 指出的缺口）----
    //
    // 契约 §8.10.2 的五道闸里，本类此前只覆盖「专注抑制」与「TTL」
    // （后者在 store 层）。**预算、免打扰、用户回来作废三道没有输入，
    // 也就没有实现**——于是「单位时间内最多打扰几次」「免打扰时段别响」
    // 「用户已经处理了就别再提醒」这三条在生产上不存在。
    this.sentInCurrentWindow = 0,
    this.maxPerWindow = 3,
    this.isDoNotDisturb = false,
    this.userReturnedAt,
    // ---- 面的「载体是否已实现」（2026-11-09 补）----
    this.fullPageStripWired = false,
  });

    /// 完整页内条的载体是否已实现（§7.6）。
    ///
    /// ## 为什么需要这个开关
    ///
    /// §7.13.3 步骤 3 的第 2 步是「完整页可见 → 走 fullPageStrip」。但该面的
    /// 载体（会话页内的那条横条）在修前**未实现**，端口对它的投递恒返
    /// `surface-not-wired`。于是出现一条静默丢触达的路径：
    ///
    /// - 用户停在完整对话页（五个常驻导航项之一，很常见）；
    /// - 第 1 步气泡面不成立（完整页可见时浮层收起）；
    /// - 第 2 步命中 `fullPageStrip` → 投递失败 → `recordShown` 不写；
    /// - **既不降级到通知，也不计入预算与静默窗**。
    ///
    /// 结果：这一整类场景下触达**无声消失**，且闸门数据源留一个洞。
    ///
    /// ## 语义
    ///
    /// - `false`（默认）= 载体未实现 → 选面**跳过**第 2 步，继续往下取通知/未读；
    /// - `true` = 载体已实现 → 按契约原样走第 2 步。
    ///
    /// **默认 false 是「诚实」方向**：声称实现了却没实现会让触达静默丢失，
    /// 而多走一步通知至少用户能看见。载体接好后把生产装配改成 `true`。
    final bool fullPageStripWired;

    /// 本预算窗口内已发出的主动触达次数（§8.10.2 闸门 1）。
    ///
    /// **由调用方从 `outreach_effects` 统计后传入**，不在本类里查库——
    /// 本类保持纯函数，判据可穷举测试。
    final int sentInCurrentWindow;

    /// 本预算窗口的上限（§8.10.2 闸门 1，数值待标定，默认 3）。
    ///
    /// 为什么给默认值而不是必填：默认值是「保守」方向（3 次/窗口比
    /// 无限次更少打扰）。但**生产装配必须显式传**，否则用户改了设置
    /// 也不会生效——见 `arbitration_context_builder.dart` 的注释。
    final int maxPerWindow;

    /// 当前是否处于免打扰（§8.10.2 闸门 2）。
    ///
    /// 两个来源：用户设置的时段 + 系统勿扰模式（`NotificationManager
    /// .getCurrentInterruptionFilter`）。任一命中即为真。
    final bool isDoNotDisturb;

    /// 用户在候选生成后主动回来过的时间（§8.10.2 闸门 3）。
    ///
    /// **作废，不是延后**：用户已经回来了，再发「你该学习了」就是打脸。
    final DateTime? userReturnedAt;

  final DateTime now;

  /// 用户正在打字：输入框有焦点且非空草稿。
  final bool isTyping;

  /// 会话有 active turn 未结束（`thinking`/`working` 且 `streaming`）。
  final bool hasActiveTurn;

  final DateTime? lastInterruptionAt;

  /// 静默窗 N（设置项，默认值由真机基准稿定）。
  final Duration silenceWindow;

  /// 呈现状态 wire 值（`waking` / `unavailable` 等）。
  final String presentationState;

  /// `unavailable` 时的 reason wire 值。
  final String? unavailableReason;

  final bool isLockScreen;

  /// `focus_sessions` 存活（真源归业务包）。
  final bool isFocusSession;

  /// overlay `actual = shown`。
  final bool overlayShown;

  /// App 前台且完整对话页可见。
  final bool isFullPageVisible;

  final bool exactAlarmAvailable;

  /// 悬浮层窗口可交互。
  final bool overlayInteractive;

  /// 引擎审批的 SLA 截止（可空；有值时抑制规则会区别对待）。
  final DateTime? engineApprovalSla;

  bool get isWaking => presentationState == 'waking';

  bool get isEngineUnavailable =>
      presentationState == 'unavailable' &&
      (unavailableReason == 'engine_rebuild_failed' ||
          unavailableReason == 'engine_store_corrupt');

  bool get isNetworkUnreachable =>
      presentationState == 'unavailable' &&
      unavailableReason == 'network_unreachable';
}

/// 抑制判定结果。
class SuppressionResult {
  const SuppressionResult({required this.suppressed, this.reason});

  const SuppressionResult.not() : suppressed = false, reason = null;

  final bool suppressed;

  /// 抑制原因（`typing` / `active-turn` / `silence-window` / `waking` /
  /// `engine-unavailable` / `lock-screen-low-priority` / `focus-session` /
  /// `network-unreachable-intervention`）。
  final String? reason;
}

/// 仲裁结果。
class ArbitrationResult {
  const ArbitrationResult({
    required this.surface,
    required this.item,
    this.suppression,
  });

  /// 选中的面（被抑制时仍给出「如果没被抑制会用哪个面」，便于诊断）。
  final OutreachSurface surface;

  final MergedOutreach item;

  /// 非空表示被抑制（item 保持 pending，不丢弃、不重置过期时间）。
  final SuppressionResult? suppression;

  bool get suppressed => suppression?.suppressed ?? false;
}

/// 触达仲裁器。**纯函数**：所有状态由入参给。
abstract final class OutreachArbiter {
  /// 步骤 1：归并（§7.13.3）。
  ///
  /// 规则：`kind` 相同 **且** `sourceId` 相同 → 合成一条。
  /// **不做跨 kind 归并；不做文本相似度归并**（那是语义判断）。
  ///
  /// 输出按 (优先级降序, occurrenceAt 降序, mergeKey) 排序——
  /// 保证同一输入集合在任何顺序下输出相同（可复现）。
  static List<MergedOutreach> merge(List<OutreachItem> items) {
    final Map<String, List<OutreachItem>> groups =
        <String, List<OutreachItem>>{};
    for (final OutreachItem item in items) {
      groups.putIfAbsent(item.mergeKey, () => <OutreachItem>[]).add(item);
    }

    final List<MergedOutreach> out = <MergedOutreach>[];
    for (final MapEntry<String, List<OutreachItem>> e in groups.entries) {
      final List<OutreachItem> group = List<OutreachItem>.of(e.value)
        ..sort(
          (OutreachItem a, OutreachItem b) =>
              a.occurrenceAt.compareTo(b.occurrenceAt),
        );
      DateTime latest = group.first.occurrenceAt;
      DateTime earliestPending = group.first.firstPendingAt;
      DateTime? earliestExpiry;
      for (final OutreachItem item in group) {
        if (item.occurrenceAt.isAfter(latest)) latest = item.occurrenceAt;
        if (item.firstPendingAt.isBefore(earliestPending)) {
          earliestPending = item.firstPendingAt;
        }
        if (item.expiresAt != null) {
          if (earliestExpiry == null || item.expiresAt!.isBefore(earliestExpiry)) {
            earliestExpiry = item.expiresAt;
          }
        }
      }
      out.add(
        MergedOutreach(
          kind: group.first.kind,
          sourceId: group.first.sourceId,
          mergedCount: group.length,
          occurrenceAt: latest,
          firstPendingAt: earliestPending,
          expiresAt: earliestExpiry,
          // 取最后一条的文案（最新那条通常信息最全）。
          text: group.last.text,
          memberIds: <String>[for (final OutreachItem i in group) i.id],
        ),
      );
    }

    out.sort((MergedOutreach a, MergedOutreach b) {
      final int byPriority = b.kind.priority.compareTo(a.kind.priority);
      if (byPriority != 0) return byPriority;
      final int byTime = b.occurrenceAt.compareTo(a.occurrenceAt);
      if (byTime != 0) return byTime;
      return a.mergeKey.compareTo(b.mergeKey);
    });
    return out;
  }

  /// 步骤 2：抑制判定（§7.13.3 表）。
  ///
  /// 命中任一条件 → item 保持 `pending` 并挂起，**不丢弃、不重置过期时间**。
  static SuppressionResult suppressFor(
    MergedOutreach item,
    ArbitrationContext ctx,
  ) {
    // 用户正在打字。
    if (ctx.isTyping) {
      return const SuppressionResult(suppressed: true, reason: 'typing');
    }
    // 用户正在对话（active turn 未结束）。
    //
    // 例外：引擎审批有 SLA，它压在 active turn 之上——审批不打断，
    // Worker 会一直等。这是 §7.13.2「engine_approval 优先」的落地。
    if (ctx.hasActiveTurn && item.kind != OutreachKind.engineApproval) {
      return const SuppressionResult(suppressed: true, reason: 'active-turn');
    }
    // 静默窗：距上一次打扰 < N 分钟。
    //
    // 同样对 engine_approval 网开一面（SLA 不等人）。
    if (ctx.lastInterruptionAt != null &&
        item.kind != OutreachKind.engineApproval) {
      final Duration since = ctx.now.difference(ctx.lastInterruptionAt!);
      if (since < ctx.silenceWindow) {
        return const SuppressionResult(
          suppressed: true,
          reason: 'silence-window',
        );
      }
    }
    // 呈现状态为 waking / unavailable（引擎类）。
    if (ctx.isWaking) {
      return const SuppressionResult(suppressed: true, reason: 'waking');
    }
    if (ctx.isEngineUnavailable) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'engine-unavailable',
      );
    }
    // 网络不可达：**不**抑制 system_health（连不上恰恰需要引导），
    // 但抑制 intervention（无通道时不该假装主动关心）。
    if (ctx.isNetworkUnreachable &&
        item.kind == OutreachKind.intervention) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'network-unreachable-intervention',
      );
    }
    // 锁屏且 item 优先级 < task_reminder。
    if (ctx.isLockScreen && item.kind.priority < OutreachKind.taskReminder.priority) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'lock-screen-low-priority',
      );
    }
    // 专注运行中。
    if (ctx.isFocusSession) {
      return const SuppressionResult(suppressed: true, reason: 'focus-session');
    }

    // ---- §8.10.2 闸门 1：预算（2026-11-08 补，审核 R4 的缺口）----
    //
    // 修前本类没有这个判据：`sentInCurrentWindow` / `maxPerWindow` 两个
    // 字段在 `observe/outreach_gates.dart` 有，但那个类**零生产调用**。
    // 于是「单位时间内最多打扰几次」这条纪律在生产上不存在。
    //
    // **延后，不是作废**：预算用完只是「这个窗口满了」，下个窗口该发还发。
    if (ctx.sentInCurrentWindow >= ctx.maxPerWindow) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'budget',
      );
    }

    // ---- §8.10.2 闸门 2：免打扰 ----
    //
    // **延后，且结束不自动补发**（契约原文）。不自动补发由调用方保证：
    // 本类只说「现在别发」，不说「待会儿补」。
    if (ctx.isDoNotDisturb) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'do-not-disturb',
      );
    }

    // ---- §8.10.2 闸门 3：用户回来作废 ----
    //
    // **作废，不是延后**（契约原文强调）。这个区别不是措辞：
    // 用户已经打开对话或处理了任务，再发一条「你该学习了」就是打脸。
    //
    // 判据：用户回来的时刻**晚于**这条候选的生成时刻 -> 候选已过时。
    // 用 `occurrenceAt` 而不是 `firstPendingAt`：前者是「这条提醒对应的事件
    // 发生时刻」，后者是「它进队列的时刻」——用户回来要作废的是前者。
    final DateTime? returned = ctx.userReturnedAt;
    if (returned != null && returned.isAfter(item.occurrenceAt)) {
      return const SuppressionResult(
        suppressed: true,
        reason: 'user-returned',
      );
    }
    return const SuppressionResult.not();
  }

  /// 步骤 3：选面（§7.13.3 表）。
  ///
  /// 按当前实际可用性从上往下取第一个。
  static OutreachSurface routeFor(
    MergedOutreach item,
    ArbitrationContext ctx,
  ) {
    // 1. 悬浮气泡
    if (ctx.overlayShown && !ctx.isFullPageVisible && ctx.overlayInteractive) {
      return OutreachSurface.overlayBubble;
    }
    // 2. 完整页内条（**载体未实现时跳过**，见 `fullPageStripWired` 的说明）
    if (ctx.isFullPageVisible && ctx.fullPageStripWired) {
      return OutreachSurface.fullPageStrip;
    }
    // 3. 唤醒卡（锁屏 + 提醒/审批 + 精确闹钟可用）
    if (ctx.isLockScreen &&
        ctx.exactAlarmAvailable &&
        (item.kind == OutreachKind.taskReminder ||
            item.kind == OutreachKind.engineApproval)) {
      return OutreachSurface.wakeCard;
    }
    // 4. 触达通知
    if (!ctx.overlayShown || !ctx.overlayInteractive) {
      return OutreachSurface.outreachNotification;
    }
    // 5. 未读标记
    return OutreachSurface.unreadBadge;
  }

  /// 完整仲裁：归并 → 抑制 → 选面。
  ///
  /// 返回**按优先级排序**的全部结果；调用方只用第一个实际展示，
  /// 其余排队（**同一时刻至多一个主动触达面**）。
  static List<ArbitrationResult> arbitrate(
    List<OutreachItem> items,
    ArbitrationContext ctx,
  ) {
    final List<MergedOutreach> merged = merge(items);
    return <ArbitrationResult>[
      for (final MergedOutreach item in merged)
        ArbitrationResult(
          surface: routeFor(item, ctx),
          item: item,
          suppression: suppressFor(item, ctx),
        ),
    ];
  }

  /// 「同一时刻至多一个主动触达面」的可执行判据（§7.13.3 末段）。
  ///
  /// 给定已 `shown` 且未 `dismissed` 的面数量，返回是否允许再开一个。
  static bool mayShowAnother({required int currentlyShownSurfaces}) =>
      currentlyShownSurfaces == 0;

  /// `dismissed` 不删待决项（S16 末句）。
  ///
  /// 展示回执的状态变化**不影响** item 的 pending 生命——
  /// 归并组的任一条被 dismissed 即整组 dismissed，但那条 item 本身还在。
  static bool removesPendingOnDismiss() => false;
}
