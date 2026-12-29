part of 'reminder_service.dart';

extension ReminderSnoozeDelivery on ReminderService {
  Future<String> scheduleSnooze({
    required int taskId,
    required String occurrenceId,
    required String title,
    String? scheduleVersion,
    String? previewTier,
    Duration delay = const Duration(minutes: 10),
    DateTime? now,
  }) async {
    final DateTime at = now ?? DateTime.now();
    if (!_snoozing.add(taskId)) return 'already-snoozed';
    try {
      return await _snooze(
        taskId,
        occurrenceId,
        title,
        scheduleVersion,
        previewTier,
        delay,
        at,
      );
    } finally {
      _snoozing.remove(taskId);
    }
  }

  Future<String> _snooze(
    int taskId,
    String occurrenceId,
    String title,
    String? requestedVersion,
    String? previewTier,
    Duration delay,
    DateTime at,
  ) async {
    final DateTime fireAt = at.add(delay);
    final String rawSource = occurrenceId.trim();
    final String sourceBase = ReminderSlot.ledgerKeyOf(rawSource);
    final String? embedded = ReminderSlot.isLedgerKey(rawSource)
        ? ReminderSlot.scheduleVersionOf(rawSource)
        : null;
    final String? explicit = requestedVersion?.trim().isNotEmpty == true
        ? requestedVersion!.trim()
        : null;
    if (embedded != null &&
        explicit != null &&
        embedded != explicit &&
        ReminderSlot.isLedgerKey(explicit)) {
      return 'stale-occurrence';
    }
    final String? incomingVersion = embedded ?? explicit;
    final String sourceKey = ReminderSlot.isLedgerKey(rawSource)
        ? sourceBase
        : rawSource;
    final int? owner = taskId > 0 ? taskId : null;
    final TaskRow? current = owner == null ? null : await _pendingTask(owner);
    final SnoozeSourceVerdict verdict = await verifySnoozeSource(
      sourceKey: sourceKey,
      owner: owner,
      at: at,
      delay: delay,
      task: current,
      loadTask: _pendingTask,
      store: store,
      ledger: ledger,
      coordinator: coordinator,
      lookahead: lookahead,
    );
    if (!verdict.isAllowed) return verdict.rejected!;
    final String recordedSource = verdict.firedKey ?? sourceKey;
    final ReminderOccurrence? sourceRow =
        ReminderSlot.isLedgerKey(recordedSource)
        ? await store.readOccurrence(recordedSource)
        : null;
    final ReminderOccurrence? inMemorySource = ledger.rows[recordedSource];
    final String? effectiveSourceVersion =
        sourceRow?.scheduleVersion ??
        inMemorySource?.scheduleVersion ??
        incomingVersion;
    final bool versionedSink = coordinator.sink is ReminderVersionedAlarmSink;
    if (versionedSink &&
        ReminderSlot.isLedgerKey(rawSource) &&
        incomingVersion != null &&
        effectiveSourceVersion != incomingVersion) {
      return 'stale-occurrence';
    }
    final String? targetVersion = effectiveSourceVersion == null
        ? null
        : ReminderSlot.nextScheduleVersion(effectiveSourceVersion);
    if (effectiveSourceVersion != null && targetVersion == null) {
      return 'stale-occurrence';
    }
    final Set<int>? liveTaskIds = verdict.liveTaskIds;
    final String safeTitle = LockScreenRedactor.redact(
      title.trim().isEmpty ? '待办提醒' : title.trim(),
    ).text;
    final String fact = current != null
        ? ReminderCoordinator.factOf(current)
        : liveTaskIds != null
        ? '有 ${liveTaskIds.length} 个全天任务'
        : safeTitle;
    final String safeBody = LockScreenRedactor.redact(fact).text;
    final String key = ReminderSlot.keyForAt(taskId: owner, at: fireAt);
    final ReminderAlarmSink sink = coordinator.sink;
    final int alarmKey = owner ?? 0;
    final String result = await scheduleWithPreview(
      sink: sink,
      alarmKey: alarmKey,
      triggerAt: fireAt,
      occurrenceId: key,
      scheduleVersion: targetVersion,
      title: safeTitle,
      body: safeBody,
      previewTier: previewTier,
    );
    if (result != 'ok') return result;
    // 旧卡片的版本只用于撤掉原生旧登记，不能阻止账本写入新的稳定业务键。
    final String? recorded = await store.recordSnooze(
      taskId: taskId,
      triggerAt: fireAt,
      now: at,
      sourceKey: recordedSource,
      taskIds: liveTaskIds,
      scheduleVersion: targetVersion,
    );
    String? recovery;
    if (recorded != null) {
      recovery = await restoreSnoozeAlarm(
        sink: sink,
        store: store,
        alarmKey: alarmKey,
        owner: owner,
        at: at,
        lookahead: lookahead,
        title: safeTitle,
        body: safeBody,
        previewTier: previewTier,
        scheduleVersion: targetVersion,
        occurrenceId: key,
      );
      if (recovery != 'ok' && recovery != 'already-absent') {
        return 'snooze-write:$recorded;snooze-recovery:$recovery';
      }
      return recorded;
    }
    return result;
  }
}
