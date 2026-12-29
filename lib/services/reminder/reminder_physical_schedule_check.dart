part of 'reminder_service.dart';

extension ReminderPhysicalScheduleCheck on ReminderService {
  Future<void> verifyPhysicalSchedules(DateTime now) async {
    final ReminderAlarmSink sink = coordinator.sink;
    if (sink is! ReminderVersionedAlarmSink) return;
    final ReminderVersionedAlarmSink versionedSink =
        sink as ReminderVersionedAlarmSink;
    final List<String> missing = <String>[];
    for (final ReminderOccurrence row in ledger.rows.values) {
      if (!row.isActive ||
          row.disposition != null ||
          !row.triggerAt.isAfter(now) ||
          row.scheduleVersion == null) {
        continue;
      }
      final bool? scheduled = await versionedSink.isScheduledVersioned(
        occurrenceId: row.occurrenceKey,
        scheduleVersion: row.scheduleVersion!,
        triggerAt: row.triggerAt,
        alarmKey: row.taskId ?? 0,
      );
      if (scheduled == false) missing.add(row.occurrenceKey);
    }
    if (missing.isNotEmpty) {
      ledger.requireReschedule(missing);
    }
  }
}
