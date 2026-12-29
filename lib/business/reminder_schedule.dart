/// 提醒排程的唯一性与幂等（契约 `12` §12.4.1、§12.4.2；验收 T4）。
///
/// ## 契约原文（§12.4.2 首句）
///
/// > **每个任务在每个触发点只允许一条排程**（`旧契约:186` 原文）。
///
/// ## 幂等纪律（§12.4.1，`ReminderOrchestrator` 注释原文）
///
/// > 冷启动、改设置、改任务三路都调 `evaluateAll`
/// > （幂等：**调用方先取消旧排程**）。
///
/// 这条守卫保证「每触发点一条排程」：每次重算前**先清自己域内的旧槽**，
/// 再落新槽。**不是**「先落新槽再清旧的」——那中间会短暂出现两条。
///
/// ## 排程槽模型（§12.4.1）
///
/// | 字段 | 语义 |
/// |---|---|
/// | `at` | 触发时刻 |
/// | `taskId` | 任务 id；**全天批量槽为 null**（一条通知聚合多个任务） |
/// | `channel` | 槽的通道标记：单任务槽 / 全天批量槽 |
/// | `taskIds` | 该槽覆盖的任务 id 集合 |
///
/// ## 为什么唯一性是「代码级判据」而不是「测试里检查一下」
///
/// 排程是**闹钟**：同一任务同一时刻被叫两次，用户会立刻感知到，
/// 而且无法解释。所以唯一性必须是**数据结构层面的约束**——
/// 用 Map 的键做去重，而不是「落槽之后再看有没有重复」。
library;

import 'reminder_plan_identity.dart';

/// 槽的通道标记（§12.4.1 表的 `channel` 列）。
enum SlotChannel {
  /// 单任务槽（一个任务一条排程）。
  singleTask('single-task'),

  /// 全天批量槽（一条通知聚合当天全部未到点的全天任务）。
  allDayBatch('all-day-batch');

  const SlotChannel(this.wire);

  final String wire;

  /// 是否聚合多个任务。
  bool get aggregatesTasks => this == allDayBatch;

  static const List<String> allWires = <String>['single-task', 'all-day-batch'];
}

/// 一个排程槽（§12.4.1 表）。
class ReminderSlot {
  final int? defaultStartMs;
  final String? scheduleVersion;

  const ReminderSlot({
    this.defaultStartMs,
    required this.at,
    required this.channel,
    this.taskId,
    this.taskIds = const <int>{},
    this.scheduleVersion,
  });

  /// 触发时刻（**秒级归一到分钟**：同一分钟内的多次请求是同一个触发点）。
  final DateTime at;

  final SlotChannel channel;

  /// 单任务槽的任务 id；**全天批量槽为 null**。
  final int? taskId;

  /// 该槽覆盖的任务 id 集合。
  final Set<int> taskIds;

  /// **唯一键**：同一任务在同一触发点只能有一个槽。
  ///
  /// 单任务槽用 `(taskId, at)`；全天批量槽用 `(channel, at)`——
  /// 因为批量槽本身覆盖多个任务，它的唯一性由「同一时刻只有一个批量槽」保证。
  String get uniqueKey => keyForAt(
    taskId: channel == SlotChannel.allDayBatch ? null : taskId,
    at: at,
  );

  ReminderSlot copyWith({String? scheduleVersion}) => ReminderSlot(
    defaultStartMs: defaultStartMs,
    at: at,
    channel: channel,
    taskId: taskId,
    taskIds: taskIds,
    scheduleVersion: scheduleVersion ?? this.scheduleVersion,
  );

  /// 按「任务 + 触发分钟」拼账本键（**唯一一处拼法**）。
  ///
  /// 排程侧与到点侧必须用同一个拼法：到点事件里若拿不到 `occurrenceId`
  /// （旧闹钟、重启重排、延后重排），按时间戳现拼一个键的话，它与账本键
  /// 不同源，收件箱的 id 幂等当场失效——同一触发点会被投两次。
  ///
  /// `taskId == null` 表示全天批量槽（它在系统里用 0 号闹钟，聚合多个任务）。
  static String keyForAt({required int? taskId, required DateTime at}) {
    final String atKey = _minuteKey(at);
    if (taskId == null) return 'batch@$atKey';
    return 'task-$taskId@$atKey';
  }

  /// 这个字符串**是不是账本键**（形如 `task-<id>@<分钟>` 或 `batch@<分钟>`）。
  ///
  /// ## 为什么要判形态，而不是「非空即用」
  ///
  /// 到点事件里的 `occurrenceId` 有三个来源：排程侧给的账本键、用户点「稍后」
  /// 时传回来的 `lock_snooze` / `snooze_<毫秒>`、以及旧闹钟留下的空串。
  /// 后两类**非空但不是账本键**——直接拿去当收件箱 id，等于换了一把新钥匙，
  /// 幂等当场失效（同一触发点两条）。所以判据是形态，不是非空。
  static bool isLedgerKey(String value) {
    return ReminderScheduleVersion.isLedgerKey(value);
  }

  /// 系统边界携带的 occurrence 身份：稳定账本键加本次排程版本。
  static String withScheduleVersion(String key, String? version) =>
      ReminderScheduleVersion.withScheduleVersion(key, version);

  /// 去掉版本后缀，只留下库里的稳定账本键；非法后缀不猜测。
  static String ledgerKeyOf(String value) =>
      ReminderScheduleVersion.ledgerKeyOf(value);

  static String? scheduleVersionOf(String value) =>
      ReminderScheduleVersion.scheduleVersionOf(value);

  static String draftScheduleVersion(String fingerprint) =>
      ReminderScheduleVersion.draft(fingerprint);

  static String assignScheduleVersion(int generation, String fingerprint) =>
      ReminderScheduleVersion.assign(generation, fingerprint);

  static int? generationOf(String? version) =>
      ReminderScheduleVersion.generationOf(version);

  static String? fingerprintOf(String? version) =>
      ReminderScheduleVersion.fingerprintOf(version);

  static String? nextScheduleVersion(String? version) =>
      ReminderScheduleVersion.next(version);

  /// 时刻归一到分钟（**同一分钟是同一触发点**）。
  ///
  /// 秒/毫秒差异不该产生两个槽：用户看到的只有「几分」这一层。
  static String _minuteKey(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}T'
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';

  /// 从槽键反解出「该给它排哪个物理闹钟」的 id。
  ///
  /// 单任务槽 → 任务 id；批量槽 → `null`（它在系统里用 0 号槽，聚合多个任务）。
  ///
  /// **为什么反解键而不是另外记一份**：取消路径拿到的是键（账本的行可能
  /// 已经被 `not_needed` 改写或移除），而键本身带足了信息。另记一份
  /// (键 → taskId) 的映射就是「同一事实两处存储」，重启后必然漂移。
  static int? taskIdOfKey(String key) {
    return ReminderScheduleVersion.taskIdOfKey(key);
  }

  /// 形态是否合法（§12.4.1 表的约束）。
  bool get isValid {
    switch (channel) {
      case SlotChannel.singleTask:
        // 单任务槽必须有 taskId，且 taskIds 恰为它。
        final int? id = taskId;
        if (id == null) return false;
        return taskIds.length == 1 && taskIds.contains(id);
      case SlotChannel.allDayBatch:
        // 批量槽 taskId 必须为 null，且至少覆盖一个任务。
        return taskId == null && taskIds.isNotEmpty;
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'at': at.toIso8601String(),
    'channel': channel.wire,
    if (taskId != null) 'taskId': taskId,
    'taskIds': taskIds.toList(),
    if (scheduleVersion != null) 'scheduleVersion': scheduleVersion,
  };
}

/// 一次重算的结果。
class SchedulePlan {
  const SchedulePlan({
    required this.cancelled,
    required this.created,
    required this.rejectedDuplicates,
  });

  /// 本次要**取消**的旧槽键（先取消）。
  final Set<String> cancelled;

  /// 本次要**落**的新槽（后落）。
  final Map<String, ReminderSlot> created;

  /// 被拒绝的重复槽（同一键出现多次时，后到的被拒）。
  final List<ReminderSlot> rejectedDuplicates;

  bool get isClean => rejectedDuplicates.isEmpty;

  int get createdCount => created.length;
  int get cancelledCount => cancelled.length;

  Map<String, Object?> toJson() => <String, Object?>{
    'cancelled': cancelled.toList(),
    'created': created.keys.toList(),
    'rejectedDuplicates': rejectedDuplicates.length,
  };
}

/// 排程器（§12.4.2 的唯一性 + §12.4.1 的先清后落）。
///
/// **它是纯内存的**：不碰系统闹钟、不碰数据库。
/// 调用方拿 [SchedulePlan] 去执行「先取消、再落」。
/// 这个分工让「唯一性」可以穷举测试，而不必依赖真实闹钟。
class ReminderScheduler {
  ReminderScheduler();

  /// 当前已落的槽（键 → 槽）。
  final Map<String, ReminderSlot> _slots = <String, ReminderSlot>{};

  /// 当前全部槽（只读快照）。
  Map<String, ReminderSlot> get slots =>
      Map<String, ReminderSlot>.unmodifiable(_slots);

  /// 当前槽数。
  int get slotCount => _slots.length;

  /// 某个任务的槽数（供唯一性对账）。
  int slotsForTask(int taskId) => _slots.values
      .where((ReminderSlot s) => s.taskIds.contains(taskId))
      .length;

  /// **重算**（§12.4.1 幂等纪律：先取消旧排程，再落新槽）。
  ///
  /// [candidates] 是求值器产出的新槽（可能含重复）。
  ///
  /// 三条判据：
  /// 1. **先清后落**：`cancelled` 是「本次重算前已存在、但不在新集合里」的键；
  /// 2. **同一键只留一条**：后到的重复被记入 `rejectedDuplicates` 并丢弃；
  /// 3. **形态非法的槽直接丢弃**（不落，也不报错——它属于上游 bug）。
  SchedulePlan recompute(List<ReminderSlot> candidates) {
    final Map<String, ReminderSlot> next = <String, ReminderSlot>{};
    final List<ReminderSlot> rejected = <ReminderSlot>[];

    for (final ReminderSlot slot in candidates) {
      if (!slot.isValid) continue;
      final String key = slot.uniqueKey;
      if (next.containsKey(key)) {
        // **同一键的第二条被拒**：这是唯一性的执行点。
        rejected.add(slot);
        continue;
      }
      next[key] = slot;
    }

    final Set<String> cancelled = <String>{
      for (final String key in _slots.keys)
        if (!next.containsKey(key)) key,
    };

    // 先取消、后落（顺序在 [apply] 里执行）。
    _pendingCancelled = cancelled;
    _pendingNext = next;

    return SchedulePlan(
      cancelled: cancelled,
      created: next,
      rejectedDuplicates: rejected,
    );
  }

  Set<String> _pendingCancelled = <String>{};
  Map<String, ReminderSlot> _pendingNext = <String, ReminderSlot>{};

  /// 执行 [recompute] 的计划（**先取消，再落**）。
  ///
  /// **顺序不可换**：反过来的话，中间会短暂出现「新旧两条同时在」，
  /// 而那一刻如果闹钟触发，用户会被叫两次。
  void apply() {
    for (final String key in _pendingCancelled) {
      _slots.remove(key);
    }
    for (final MapEntry<String, ReminderSlot> e in _pendingNext.entries) {
      _slots[e.key] = e.value;
    }
    _pendingCancelled = <String>{};
    _pendingNext = <String, ReminderSlot>{};
  }

  /// 便捷入口：重算并立即应用。
  SchedulePlan recomputeAndApply(List<ReminderSlot> candidates) {
    final SchedulePlan plan = recompute(candidates);
    apply();
    return plan;
  }

  /// 清空全部槽（用于会话结束或能力不可用时的降级）。
  void clear() => _slots.clear();
}

/// 处置语义闭集（§12.4.2 末段）。
///
/// > 同一触发点旧消息未处理时后续到期只更新事实并记 `coalesced`，
/// > 因规则关闭/改期/取消不再需要的触发记 `not_needed`，
/// > **两者不得混用**。
enum DeliveryDisposition {
  /// 已送达（正常）。
  delivered('delivered'),

  /// 合并（同一触发点已有未处理消息，只更新事实）。
  coalesced('coalesced'),

  /// 不再需要（规则关闭/改期/取消）。
  notNeeded('not_needed'),

  /// 用户划掉（只记 dismissed，**不完成任务、不改排程**）。
  dismissed('dismissed'),

  /// 用户延后（持久化 snoozeUntil，到期重评）。
  snoozed('snoozed');

  const DeliveryDisposition(this.wire);

  final String wire;

  /// 是否会**改变任务状态**（只有 none 会——实际上都不改变任务本身）。
  ///
  /// 这条属性的用途：让「划掉不等于完成」在代码里可见。
  bool get changesTaskStatus => false;

  /// `coalesced` 与 `not_needed` 是否被混用（它们语义不同）。
  static bool isMergeNotCancel(DeliveryDisposition d) => d == coalesced;

  static const List<String> allWires = <String>[
    'delivered',
    'coalesced',
    'not_needed',
    'dismissed',
    'snoozed',
  ];
}
