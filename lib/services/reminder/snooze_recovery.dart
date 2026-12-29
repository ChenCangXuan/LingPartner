/// 「稍后」写入失败之后，把物理槽恢复成账本里仍然该响的那一条。
///
/// ## 为什么需要这一步
///
/// 一个任务只有一个物理闹钟槽（全部批量槽共用 0 号）。用户点「稍后」时，
/// 流程是「先排新闹钟、再写账本」：排程那一下已经把**上一次那条延期**顶掉了。
/// 如果随后账本写入失败，槽上留下的是这条没人认领的闹钟，而用户原本那条
/// 有效延期已经不在。
///
/// 所以失败之后不能直接撤——直接撤会连用户原本就有的提醒一起抹掉。
/// 正确处置取决于账本里还有没有该响的那条：
///
/// | 账本里还有待响延期 | 处置 |
/// |---|---|
/// | 有 | 按它重新排一次，**不能撤** |
/// | 没有 | 撤掉，否则到点照响且没有任何一轮重算认领它 |
library;

import '../../business/reminder_occurrence.dart';
import '../../business/reminder_plan_identity.dart'
    show ReminderIdentityCancelSink, ReminderVersionedAlarmSink;
import '../../business/reminder_coordinator.dart'
    show AlarmKind, ReminderAlarmSink;
import '../../data/db/reminder_occurrence_store.dart';
import 'reminder_alarm_channel.dart';

/// 按账本把 [alarmKey] 这个槽恢复成「仍然该响的那条」。
///
/// 返回 `ok`、`already-absent`，或原生撤销/重排的稳定失败码。调用方不得把
/// 非成功码当成清理完成。
Future<String> restoreSnoozeAlarm({
  required ReminderAlarmSink sink,
  required ReminderOccurrenceStore store,
  required int alarmKey,
  required int? owner,
  required DateTime at,
  required Duration lookahead,
  required String title,
  required String body,
  required String? previewTier,
  String? scheduleVersion,
  required String occurrenceId,
}) async {
  final ReminderOccurrence? keeper = await _pendingSnoozeFor(
    store: store,
    owner: owner,
    at: at,
    lookahead: lookahead,
  );
  if (keeper == null) {
    // 账本里没有该响的延期：这条闹钟没人认领，撤掉。
    // **带上刚排入那条的身份**：只带槽号的话，同一任务另一条仍有效的计划
    // （或同槽的别的任务）会被一起撤掉。
    if (sink is ReminderIdentityCancelSink) {
      return (sink as ReminderIdentityCancelSink).cancelVersioned(
        alarmKey: alarmKey,
        occurrenceId: occurrenceId,
        scheduleVersion: scheduleVersion ?? '',
      );
    }
    await sink.cancel(alarmKey: alarmKey);
    return 'ok';
  }
  // 账本里还有一条：按它重排，用户原本那条提醒不能丢。
  // **隐私档必须一起带上**：恢复出来的闹钟丢了事件级限制，锁屏上就会比原来
  // 露得多——用户明明把这条设成「不显示内容」。
  final String result = await scheduleWithPreview(
    sink: sink,
    alarmKey: alarmKey,
    triggerAt: keeper.triggerAt,
    occurrenceId: keeper.occurrenceKey,
    title: title,
    body: body,
    previewTier: previewTier,
    scheduleVersion: keeper.scheduleVersion,
  );
  return result == 'ok' ? 'ok' : 'recovery-schedule:$result';
}

/// 新排与恢复走同一个入口，旧通道无法携带隐私限制时拒绝排入。
Future<String> scheduleWithPreview({
  required ReminderAlarmSink sink,
  required int alarmKey,
  required DateTime triggerAt,
  required String occurrenceId,
  required String title,
  required String body,
  required String? previewTier,
  String? scheduleVersion,
}) async {
  final ReminderAlarmSink target = sink;
  if (scheduleVersion != null && target is ReminderVersionedAlarmSink) {
    final ReminderVersionedAlarmSink versioned =
        target as ReminderVersionedAlarmSink;
    return versioned.scheduleVersioned(
      alarmKey: alarmKey,
      triggerAt: triggerAt,
      occurrenceId: occurrenceId,
      scheduleVersion: scheduleVersion,
      title: title,
      body: body,
      alarmKind: AlarmKind.taskReminder,
      previewTier: previewTier,
    );
  }
  if (previewTier != null) {
    if (target is! MethodChannelReminderAlarmSink) {
      return 'unsupported-preview-limit';
    }
    return target.schedule(
      alarmKey: alarmKey,
      triggerAt: triggerAt,
      occurrenceId: occurrenceId,
      title: title,
      body: body,
      alarmKind: AlarmKind.taskReminder,
      previewTier: previewTier,
    );
  }
  return target.schedule(
    alarmKey: alarmKey,
    triggerAt: triggerAt,
    occurrenceId: occurrenceId,
    title: title,
    body: body,
    alarmKind: AlarmKind.taskReminder,
  );
}

/// 这个槽上仍然待响的那条延期（没有就是 null）。
Future<ReminderOccurrence?> _pendingSnoozeFor({
  required ReminderOccurrenceStore store,
  required int? owner,
  required DateTime at,
  required Duration lookahead,
}) async {
  final List<ReminderOccurrence> rows = await store.readWindow(
    from: at.subtract(const Duration(days: 1)),
    to: at.add(lookahead),
  );
  ReminderOccurrence? keeper;
  for (final ReminderOccurrence row in rows) {
    if (row.taskId != owner) continue;
    if (row.snoozeSourceKey == null) continue;
    if (row.disposition != null) continue;
    if (!row.triggerAt.isAfter(at)) continue;
    if (keeper == null || row.triggerAt.isAfter(keeper.triggerAt)) keeper = row;
  }
  return keeper;
}
