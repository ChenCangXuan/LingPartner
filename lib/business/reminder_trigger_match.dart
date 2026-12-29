part of 'reminder_coordinator.dart';

extension ReminderTriggerMatch on ReminderCoordinator {
  Future<bool> matchesTrigger(
    TaskRow task,
    String key, {
    String? expectedScheduleVersion,
  }) async {
    if (task.deletedAt != null || task.status != 'pending') return false;
    final String baseKey = ReminderSlot.ledgerKeyOf(key);
    if (ReminderSlot.taskIdOfKey(baseKey) != task.id) return false;
    final ReminderOverride? override = await _overrideOf(task.id);
    final ReminderDefaults defaults = await defaultsReader.read(personaKey);
    final ReminderEvalInput input = ReminderEvalInput(
      time: ReminderCoordinator.timeOf(task),
      override: override,
      defaults: defaults,
    );
    final DateTime? at = ReminderEvaluator.triggerAt(input);
    final ReminderOccurrence? saved = ledger.rows[baseKey];
    final String? supplied = expectedScheduleVersion?.trim().isNotEmpty == true
        ? expectedScheduleVersion!.trim()
        : null;
    final String? stored = saved?.scheduleVersion;
    // 只有调用方明确拿回调里的版本作证时才比较版本。旧消息、旧卡片和
    // 没带 occurrenceId 的系统回调不能因为账本行有版本就被判过期。
    if (supplied != null) {
      if (saved == null || stored != supplied || at == null) return false;
      final String? fingerprint = ReminderSlot.fingerprintOf(stored);
      if (fingerprint == null) return false;
      if (saved.channel == SlotChannel.allDayBatch) {
        final String batch = ReminderPlanFingerprint.batch(
          tasks: [
            for (final TaskRow row in await _liveTasks())
              if (saved.taskIds.contains(row.id)) row,
          ],
          defaults: defaults,
          logical: await logicalDayReader.read(personaKey),
          at: saved.triggerAt,
        );
        if (batch != fingerprint) return false;
      } else if (ReminderPlanFingerprint.timed(
            task: task,
            override: override,
            defaults: defaults,
            logical: await logicalDayReader.read(personaKey),
            at: at,
          ) !=
          fingerprint) {
        return false;
      }
    } else if (saved == null && at == null) {
      return false;
    }
    final String origin = saved?.snoozeSourceKey ?? baseKey;
    if (at == null) return false;
    final String actual = ReminderSlot.keyForAt(taskId: task.id, at: at);
    if (origin.isEmpty || origin == actual || baseKey == actual) return true;
    return input.override == null &&
        saved?.isNotNeeded == false &&
        saved?.defaultStartMs != null &&
        saved!.defaultStartMs == task.plannedStart?.millisecondsSinceEpoch;
  }
}
