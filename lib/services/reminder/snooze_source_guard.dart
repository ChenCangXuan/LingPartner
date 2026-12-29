/// 「稍后」的来源核对（契约 `12` §12.4.1 幂等纪律）。
///
/// ## 为什么单独一份
///
/// 锁屏卡上那一下「稍后」到达时，卡片可能已经过时：任务在展示期间被完成、
/// 删除或改期，或者这张卡本身就是上一轮延后留下的。核对要跨三张表
/// （账本行、任务、逻辑日），混在排程流程里既读不清也测不动。
///
/// ## 三种来源能核对的东西不一样
///
/// | 来源 | 能确认的 | 确认不了的 |
/// |---|---|---|
/// | `task-<id>@<分钟>` | 原触发点、任务事实 | — |
/// | `batch@<分钟>` | 原触发点、这一批覆盖哪些任务 | 单条任务的事实（要看任务本身） |
/// | 旧格式 `task:<id>` | 任务事实 | 原触发点（格式里没有时刻） |
///
/// 旧格式缺时刻，所以只能反过来找证据：这条任务最近**真的响过**哪一条，再用
/// 那条的键做事实核对。找不到证据就拒绝——「无法确认」不等于「照排」。
library;

import '../../business/reminder_coordinator.dart';
import '../../business/reminder_occurrence.dart';
import '../../business/reminder_schedule.dart'
    show DeliveryDisposition, ReminderSlot, SlotChannel;
import '../../business/task_time.dart' show TaskTime, TaskTimeKind;
import '../../data/db/reminder_occurrence_store.dart';
import '../../data/db/databases.dart' show TaskRow;

/// 一次「稍后」核对的结果：要么放行（带该保留的任务集合），要么给稳定码。
class SnoozeSourceVerdict {
  const SnoozeSourceVerdict.allowed({this.liveTaskIds, this.firedKey})
    : rejected = null;

  const SnoozeSourceVerdict.rejected(String code)
    : rejected = code,
      liveTaskIds = null,
      firedKey = null;

  final String? firedKey;

  /// 非空表示不该排这个闹钟；值是稳定码，调用方直接回给上层。
  final String? rejected;

  /// 批量槽要写进延期行的任务集合；单任务来源为 null（按任务号推）。
  final Set<int>? liveTaskIds;

  bool get isAllowed => rejected == null;
}

/// 同一日历日（批量槽的跨日判据；批量槽按逻辑日聚合，不用逻辑日偏移）。
bool _sameCalendarDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// 一条任务的当前时间形态（与重算侧同一份判据，避免两处各猜一遍）。
TaskTime _timeOf(TaskRow t) => TaskTime(
  plannedStart: t.plannedStart?.toIso8601String(),
  plannedEnd: t.plannedEnd?.toIso8601String(),
  isRecurring: t.recurrence != null,
);

/// 核对这条「稍后」的来源还作不作数。
///
/// [owner] 是任务号（批量槽为 null），[at] 是用户按下那一刻。
/// 放行时会把来源行灌进 [ledger]，让随后的重算看得见这条延期。
Future<SnoozeSourceVerdict> verifySnoozeSource({
  required String sourceKey,
  required int? owner,
  required DateTime at,
  required Duration delay,
  required TaskRow? task,
  required Future<TaskRow?> Function(int id) loadTask,
  required ReminderOccurrenceStore store,
  required OccurrenceLedger ledger,
  required ReminderCoordinator coordinator,
  required Duration lookahead,
}) async {
  if (!ReminderSlot.isLedgerKey(sourceKey)) {
    return _legacyVerdict(
      sourceKey: sourceKey,
      owner: owner,
      task: task,
      at: at,
      store: store,
      coordinator: coordinator,
      lookahead: lookahead,
    );
  }
  if (ReminderSlot.taskIdOfKey(sourceKey) != owner) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  final ReminderOccurrence? source = await store.readOccurrence(sourceKey);
  if (sourceKey.startsWith('batch@')) {
    // **批量槽的任务集合只活在记录里**：记录没了就无从知道这一批是谁，
    // 照排一个「有 N 个全天任务」的闹钟等于凭空造一批任务。
    if (source == null ||
        source.isNotNeeded ||
        source.channel != SlotChannel.allDayBatch) {
      return const SnoozeSourceVerdict.rejected('stale-occurrence');
    }
    // 同一张卡重复点不再往后推：只有下一次真正响起才允许再次稍后。
    if (source.disposition == DeliveryDisposition.snoozed) {
      return const SnoozeSourceVerdict.rejected('already-snoozed');
    }
    // **跨日的批量卡一律拒绝**：批量槽按逻辑日聚合，今天的卡延到明天，重算时
    // 这条延期会顶掉明天自己那条批次，用户看到「明天的安排」按今天的旧时间响。
    if (!_sameCalendarDay(source.triggerAt, at)) {
      return const SnoozeSourceVerdict.rejected('stale-occurrence');
    }
    // **只看点击日不够，还要看延后落到哪一天**：23:55 点「稍后 10 分钟」
    // 目标是次日 00:05，同样会顶掉明天那条批次——而点击日本身是「今天」，
    // 上面那条同一天判据放它过去。
    if (!_sameCalendarDay(source.triggerAt, at.add(delay))) {
      return const SnoozeSourceVerdict.rejected('stale-occurrence');
    }
    // **0 号槽已被别的批次占着时不能再排**：所有批量槽共用同一个 0 号物理
    // 闹钟，后写的那条会直接覆盖先排的——明天的批次就这样被今天的旧卡顶掉，
    // 而且账本里两条都「在」，没有任何一方会发现自己被挤掉。
    // 判据不能只看同一分钟：覆盖与时刻是否相同无关，只与是不是同一个物理槽有关。
    final ReminderOccurrence? occupying = await _pendingBatchOtherThan(
      store: store,
      source: source,
      at: at,
      lookahead: lookahead,
    );
    if (occupying != null) {
      return const SnoozeSourceVerdict.rejected('target-taken');
    }
    final Set<int> live = <int>{};
    for (final int id in source.taskIds) {
      final TaskRow? row = await loadTask(id);
      // **改期或改成定时的任务不再属于这一批**：它已经有了自己的单任务槽，
      // 继续留在批量里会让用户被同一件事叫两次（一次批量、一次自己的时刻）。
      if (row == null || _timeOf(row).kind != TaskTimeKind.allDay) continue;
      // **改到另一日仍是全天的，也不属于这一批**：批量槽按逻辑日聚合，
      // 把「明天的生日」留在今天这批里，用户会在今天早上被叫一次。
      final DateTime? day = row.plannedStart;
      if (day == null || !_sameCalendarDay(day, source.triggerAt)) continue;
      live.add(id);
    }
    // 这一批已经一条不剩（全完成/全删除）时，卡片上的「稍后」无处可落。
    if (live.isEmpty) {
      return const SnoozeSourceVerdict.rejected('stale-occurrence');
    }
    ledger.hydrate(<ReminderOccurrence>[source]);
    return SnoozeSourceVerdict.allowed(liveTaskIds: live);
  }
  if (source != null) {
    if (source.isNotNeeded || source.taskId != owner) {
      return const SnoozeSourceVerdict.rejected('stale-occurrence');
    }
    // 已延后过的那张卡（同一条记录）不能再延第二次。
    if (source.disposition == DeliveryDisposition.snoozed) {
      return const SnoozeSourceVerdict.rejected('already-snoozed');
    }
    ledger.hydrate(<ReminderOccurrence>[source]);
  }
  // **记录缺失不等于可以照排**：账本行可能已随取消/重算消失，而卡片还停在
  // 屏幕上。此时唯一的真相是任务本身——它若已完成、已删除或已改期，这一下
  // 「稍后」就不该再排一个闹钟。
  if (owner != null &&
      (task == null || !await coordinator.matchesTrigger(task, sourceKey))) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  if (source == null &&
      owner != null &&
      await _hasPendingSnooze(store, owner, at, lookahead)) {
    return const SnoozeSourceVerdict.rejected('already-snoozed');
  }
  return const SnoozeSourceVerdict.allowed();
}

Future<SnoozeSourceVerdict> _legacyVerdict({
  required String sourceKey,
  required int? owner,
  required TaskRow? task,
  required DateTime at,
  required ReminderOccurrenceStore store,
  required ReminderCoordinator coordinator,
  required Duration lookahead,
}) async {
  // 旧格式 `task:<id>`：格式里没有触发时刻，只能按「任务仍有效」+「这条任务
  // 真的响过」两件事核对，任一件确认不了就拒绝。
  if (owner == null || task == null) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  // **来源里的任务号必须与调用方给的任务号一致**：不一致说明这条广播被拼错
  // 或串了号，照排就会给另一条任务加一个它没设过的闹钟。
  final Match? parsed = RegExp(r'^task:(\d+)(?:$|[:@])').firstMatch(sourceKey);
  if (parsed == null || int.tryParse(parsed.group(1)!) != owner) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  final String? fired = await _firedKeyFor(store, owner, at);
  if (fired == null) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  final row = await store.readOccurrence(fired);
  if (row == null) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  coordinator.ledger.hydrate([row]);
  if (!await coordinator.matchesTrigger(task, fired)) {
    return const SnoozeSourceVerdict.rejected('stale-occurrence');
  }
  // 已经有一条待响的延期时不再往后推（旧格式没有来源键可比，只能看任务）。
  if (await _hasPendingSnooze(store, owner, at, lookahead)) {
    return const SnoozeSourceVerdict.rejected('already-snoozed');
  }
  if (row.disposition == DeliveryDisposition.snoozed) {
    return const SnoozeSourceVerdict.rejected('already-snoozed');
  }
  return SnoozeSourceVerdict.allowed(firedKey: fired);
}

/// 0 号物理槽上**除来源之外**仍在等着的批次（没有就是 null）。
///
/// 批量槽全部共用 0 号闹钟，所以「这个槽还空着吗」不能按同一分钟去查：
/// 明天那条批次和今天这张卡的目标时刻本来就不同，但它们抢的是同一个槽。
Future<ReminderOccurrence?> _pendingBatchOtherThan({
  required ReminderOccurrenceStore store,
  required ReminderOccurrence source,
  required DateTime at,
  required Duration lookahead,
}) async {
  final List<ReminderOccurrence> rows = await store.readWindow(
    from: at.subtract(const Duration(days: 1)),
    to: at.add(lookahead),
  );
  for (final ReminderOccurrence row in rows) {
    if (row.occurrenceKey == source.occurrenceKey) continue;
    if (row.channel != SlotChannel.allDayBatch) continue;
    if (row.taskId != null) continue;
    if (row.disposition != null) continue;
    if (row.isNotNeeded) continue;
    if (!row.triggerAt.isAfter(at)) continue;
    return row;
  }
  return null;
}

/// 这条任务最近**真的响过**的那条账本键（旧格式 `task:<id>` 的证据）。
///
/// 旧广播的 id 里没有时刻，唯一的确认方式是回头找它对应的排程记录。取窗口内
/// 该任务已投递、且不晚于现在的最近一条；找不到就是确认不了。
Future<String?> _firedKeyFor(
  ReminderOccurrenceStore store,
  int taskId,
  DateTime at,
) async {
  final List<ReminderOccurrence> rows = await store.readWindow(
    from: at.subtract(const Duration(days: 1)),
    to: at,
  );
  ReminderOccurrence? latest;
  for (final ReminderOccurrence row in rows) {
    if (row.taskId != taskId) continue;
    if (!row.isShown || row.isNotNeeded) continue;
    if (row.triggerAt.isAfter(at)) continue;
    if (latest == null || row.triggerAt.isAfter(latest.triggerAt)) latest = row;
  }
  return latest?.occurrenceKey;
}

/// 这条任务是否已有一条还在等着的延期（旧格式的来源核对用它代替来源键）。
Future<bool> _hasPendingSnooze(
  ReminderOccurrenceStore store,
  int taskId,
  DateTime at,
  Duration lookahead,
) async {
  final List<ReminderOccurrence> rows = await store.readWindow(
    from: at.subtract(const Duration(days: 1)),
    to: at.add(lookahead),
  );
  for (final ReminderOccurrence row in rows) {
    if (row.taskId != taskId) continue;
    if (row.snoozeSourceKey == null) continue;
    if (row.disposition != null) continue;
    if (!row.triggerAt.isAfter(at)) continue;
    return true;
  }
  return false;
}
