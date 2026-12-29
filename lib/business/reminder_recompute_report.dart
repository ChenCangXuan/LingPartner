part of 'reminder_coordinator.dart';

/// 一个已求值的提醒槽连同它的用户可见文案。
///
/// 文案在**求值侧**生成而不是在排程侧：锁屏快照必须已脱敏（`07` §7.8.5 PR2），
/// 而脱敏需要原文；把它推迟到 Kotlin 侧意味着原文过了一次进程边界。
class PlannedReminder {
  const PlannedReminder({
    required this.slot,
    required this.title,
    required this.body,
  });

  final ReminderSlot slot;

  /// 通知/唤醒卡标题（已可直接展示）。
  final String title;

  /// 通知/唤醒卡正文。
  final String body;

  /// 覆盖的任务 id 集合（单任务槽 1 个、批量槽是当天全部）。
  Set<int> get taskIds => slot.taskIds;
}

/// 一次重算的完整结果（供界面与日志如实呈现）。
class ReminderRecomputeReport {
  const ReminderRecomputeReport({
    required this.entry,
    required this.scheduled,
    required this.cancelledKeys,
    required this.notNeededKeys,
    required this.skipped,
    required this.rejectedDuplicates,
    required this.persistError,
    this.scheduleErrors = const <String, String>{},
    this.cancelErrors = const <String, String>{},
    this.alreadyAbsentKeys = const <String>{},
  });

  final RecomputeEntry entry;

  /// 本次要落到系统闹钟的槽（键 → 槽 + 文案）。
  final Map<String, PlannedReminder> scheduled;

  /// 本次要取消的旧槽键。
  final Set<String> cancelledKeys;

  /// 本次记 `not_needed` 的键（规则关闭/改期/取消不再需要）。
  final Set<String> notNeededKeys;

  /// 未排程的任务数与被跳过的原因分布（**只记码与计数，不记正文**）。
  final Map<String, int> skipped;

  final int rejectedDuplicates;

  /// 账本落库失败时的异常类型名（`null` = 成功）。
  final String? persistError;

  /// 账本落上了、但系统闹钟没排上的那些槽（键 → sink 稳定码）。
  ///
  /// 与 [persistError] 分开：前者是「账本没写成」，后者是「账本写了但闹钟
  /// 没进系统」。两者对用户是同一件事——**这次改动没生效**——但修法完全不同，
  /// 混成一个布尔会让日志分不清该查数据库还是查系统权限。
  final Map<String, String> scheduleErrors;

  /// 账本已经不再需要、但原生撤销被拒或结果未知的旧槽。
  ///
  /// 键保留到计划身份，值保留原生稳定码。行仍以 `not_needed` 留作历史与重试
  /// 依据，但不能出现在 [cancelledKeys] 里冒充已经撤销。
  final Map<String, String> cancelErrors;

  /// 原生明确确认槽上没有这条登记。它们无需再撤，但不是“刚刚撤掉”。
  final Set<String> alreadyAbsentKeys;

  /// 账本与系统两层都成功。
  bool get ok =>
      persistError == null && scheduleErrors.isEmpty && cancelErrors.isEmpty;

  int get scheduledCount => scheduled.length;
  int get cancelledCount => cancelledKeys.length;

  /// 没排上的数量（`scheduled` 里 sink 拒绝的那部分）。
  int get scheduleErrorCount => scheduleErrors.length;

  int get cancelErrorCount => cancelErrors.length;

  /// 应用物理动作的真实结果；只更新需要重写的撤销与排程字段。
  ReminderRecomputeReport withApplyResults({
    required Set<String> cancelledKeys,
    required Map<String, String> scheduleErrors,
    required Map<String, String> cancelErrors,
    required Set<String> alreadyAbsentKeys,
  }) => ReminderRecomputeReport(
    entry: entry,
    scheduled: scheduled,
    cancelledKeys: cancelledKeys,
    notNeededKeys: notNeededKeys,
    skipped: skipped,
    rejectedDuplicates: rejectedDuplicates,
    persistError: persistError,
    scheduleErrors: scheduleErrors,
    cancelErrors: cancelErrors,
    alreadyAbsentKeys: alreadyAbsentKeys,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'entry': entry.wire,
    'scheduled': scheduled.keys.toList()..sort(),
    'cancelled': cancelledKeys.length,
    'notNeeded': notNeededKeys.length,
    'skipped': skipped,
    'rejectedDuplicates': rejectedDuplicates,
    if (persistError != null) 'persistError': persistError,
    if (scheduleErrors.isNotEmpty) 'scheduleErrors': scheduleErrors,
    if (cancelErrors.isNotEmpty) 'cancelErrors': cancelErrors,
    if (alreadyAbsentKeys.isNotEmpty)
      'alreadyAbsent': alreadyAbsentKeys.toList()..sort(),
  };
}
