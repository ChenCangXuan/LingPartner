part of 'reminder_coordinator.dart';

/// 先写入计划，再更新系统闹钟。修改默认值时，同一任务使用同一个系统闹钟，
/// Android 接受替换即撤销旧时刻，不能再按任务号撤销一次。
extension ReminderApply on ReminderCoordinator {
  /// 重算并把物理排程真正执行（**生产路径**）。
  ///
  /// [persist] 由调用方给（`ReminderOccurrenceStore.persistPlan`），
  /// 因为账本落库要同一个事务，而本文件不该持有 store 的第二个入口。
  Future<ReminderRecomputeReport> recomputeAndApply({
    required RecomputeEntry entry,
    required DateTime now,
    required Future<String?> Function(OccurrencePlan plan) persist,
  }) async {
    final before = ledger.rows;
    // **撤销身份取重算前的快照**：`ledger.rows` 是活视图，重算之后同一键读到的是
    // 已被改写的行，拿它当身份等于拿新计划去撤新计划。快照只用于身份，不改回滚。
    final Map<String, ReminderOccurrence> beforeSnapshot =
        Map<String, ReminderOccurrence>.of(before);
    final ReminderRecomputeReport plan = await recompute(
      entry: entry,
      now: now,
    );

    final OccurrencePlan occurrencePlan = _planOf(plan);
    final String? persistError = await persist(occurrencePlan);
    if (persistError != null) {
      ledger.rollbackPlan([
        ...plan.scheduled.keys,
        ...plan.cancelledKeys,
      ], before);
      // 账本没落上：**不排物理闹钟**。否则重启后账本里查不到它，
      // 冷启动重算会把它再排一次——而物理闹钟已经响过了。
      _logReminder(
        reason: ReminderLogReason.persistFailed,
        entry: entry,
        at: now,
        detail: 'ledger_write_failed',
        count: plan.scheduled.length,
      );
      // **旧闹钟一个都不能取消**：账本没落上时它们仍是唯一有效的提醒，
      // 取消掉就等于「保存失败」变成「提醒全没了」。所以这里如实报零取消，
      // 调用方据此知道「这次什么都没动」，不是「动了但没成」。
      return ReminderRecomputeReport(
        entry: entry,
        scheduled: const <String, PlannedReminder>{},
        cancelledKeys: const <String>{},
        notNeededKeys: plan.notNeededKeys,
        skipped: plan.skipped,
        rejectedDuplicates: plan.rejectedDuplicates,
        persistError: persistError,
      );
    }

    // 任务改期或删除时，原时刻已不再有效，须先撤后排。仅设置替换可保留旧时刻。
    final replacements = <int>{
      if (entry == RecomputeEntry.settingsChanged ||
          entry == RecomputeEntry.coldStart)
        for (final item in plan.scheduled.values) item.slot.taskId ?? 0,
    };
    final Set<String> cancelled = <String>{};
    final Set<String> alreadyAbsent = <String>{};
    final Map<String, String> cancelErrors = <String, String>{};
    final Set<String> replacementKeys = <String>{};
    for (final key in plan.cancelledKeys) {
      final alarmKey = ReminderSlot.taskIdOfKey(key) ?? 0;
      if (replacements.contains(alarmKey)) {
        replacementKeys.add(key);
        continue;
      }
      // **撤销带上被撤那一行的身份**：只带槽号的话，迟到的旧撤销会把当前计划
      // 一起撤掉（9 点 → 10 点 → 9 点）。原生侧对不上身份就拒绝，不误撤。
      final ReminderOccurrence? previous = beforeSnapshot[key];
      // 没有身份就不知道该撤哪一版，不能退化成按槽整撤。
      if (previous == null) {
        cancelErrors[key] = 'identity-missing';
        continue;
      }
      final ReminderAlarmSink target = sink;
      if (target is ReminderIdentityCancelSink) {
        final ReminderIdentityCancelSink identitySink =
            target as ReminderIdentityCancelSink;
        final String result = await identitySink.cancelVersioned(
          alarmKey: alarmKey,
          occurrenceId: previous.occurrenceKey,
          scheduleVersion: previous.scheduleVersion ?? '',
        );
        if (result == 'ok') {
          cancelled.add(key);
        } else if (result == 'already-absent') {
          alreadyAbsent.add(key);
        } else {
          cancelErrors[key] = result;
        }
        continue;
      }
      await sink.cancel(alarmKey: alarmKey);
      cancelled.add(key);
    }
    final scheduleErrors = await _scheduleAll(
      plan: plan,
      entry: entry,
      now: now,
    );

    final failed = <int>{
      for (final key in scheduleErrors.keys) ReminderSlot.taskIdOfKey(key) ?? 0,
    };
    // 同槽替换只有在新计划真的排上后才算旧计划已退出。
    for (final String key in replacementKeys) {
      final int alarmKey = ReminderSlot.taskIdOfKey(key) ?? 0;
      if (!failed.contains(alarmKey)) cancelled.add(key);
    }
    if (scheduleErrors.isEmpty) {
      return plan.withApplyResults(
        cancelledKeys: cancelled,
        scheduleErrors: const <String, String>{},
        cancelErrors: cancelErrors,
        alreadyAbsentKeys: alreadyAbsent,
      );
    }

    final restore = <ReminderOccurrence>[
      for (final key in plan.cancelledKeys)
        if (before[key] case final row?)
          if ((replacements.contains(row.taskId ?? 0) ||
                  scheduleErrors.containsKey(key)) &&
              failed.contains(row.taskId ?? 0))
            row,
    ];
    ledger.rollbackPlan([
      ...scheduleErrors.keys,
      for (final row in restore) row.occurrenceKey,
    ], before);
    final String? rollbackError = await persist(
      OccurrencePlan(
        entry: entry,
        cancelledKeys: scheduleErrors.keys.toSet(),
        created: const <String, ReminderSlot>{},
        notNeededRows: const <String, ReminderOccurrence>{},
        rejectedDuplicates: const <ReminderSlot>[],
        restoreRows: restore,
      ),
    );
    if (rollbackError != null) {
      _logReminder(
        reason: ReminderLogReason.persistFailed,
        entry: entry,
        at: now,
        detail: 'schedule_rollback_failed',
        count: scheduleErrors.length,
      );
    }
    if (rollbackError == null) {
      for (final ReminderOccurrence row in restore) {
        cancelled.remove(row.occurrenceKey);
        alreadyAbsent.remove(row.occurrenceKey);
        cancelErrors.remove(row.occurrenceKey);
      }
    }
    return plan.withApplyResults(
      cancelledKeys: cancelled,
      scheduleErrors: scheduleErrors,
      cancelErrors: cancelErrors,
      alreadyAbsentKeys: alreadyAbsent,
    );
  }

  /// 把报告翻译成账本计划（新槽 + 该记 not_needed 的行）。
  OccurrencePlan _planOf(ReminderRecomputeReport plan) => OccurrencePlan(
    entry: plan.entry,
    cancelledKeys: plan.cancelledKeys,
    created: <String, ReminderSlot>{
      for (final MapEntry<String, PlannedReminder> e in plan.scheduled.entries)
        e.key: e.value.slot,
    },
    notNeededRows: <String, ReminderOccurrence>{
      for (final String key in plan.notNeededKeys)
        if (ledger.rows[key] != null) key: ledger.rows[key]!,
    },
    rejectedDuplicates: const <ReminderSlot>[],
  );

  /// 逐个排进系统，返回没排上的那些（键 → sink 稳定码）。
  Future<Map<String, String>> _scheduleAll({
    required ReminderRecomputeReport plan,
    required RecomputeEntry entry,
    required DateTime now,
  }) async {
    final Map<String, String> errors = <String, String>{};
    for (final MapEntry<String, PlannedReminder> e in plan.scheduled.entries) {
      final ReminderSlot slot = e.value.slot;
      final ReminderAlarmSink target = sink;
      final ReminderVersionedAlarmSink? versioned =
          target is ReminderVersionedAlarmSink
          ? target as ReminderVersionedAlarmSink
          : null;
      final String alarmResult =
          versioned != null && slot.scheduleVersion != null
          ? await versioned.scheduleVersioned(
              alarmKey: slot.taskId ?? 0,
              triggerAt: slot.at,
              occurrenceId: e.key,
              scheduleVersion: slot.scheduleVersion!,
              title: e.value.title,
              body: e.value.body,
              alarmKind: AlarmKind.taskReminder,
            )
          : await target.schedule(
              alarmKey: slot.taskId ?? 0,
              triggerAt: slot.at,
              occurrenceId: e.key,
              title: e.value.title,
              body: e.value.body,
              alarmKind: AlarmKind.taskReminder,
            );
      // **排不上要如实回报**：只记日志会让设置页看见 `persistError == null`
      // 就报「已保存」，而系统里根本没有这条闹钟——用户以为改好了。
      if (alarmResult != 'ok') errors[e.key] = alarmResult;
      // **每个真的进了物理排程的槽一行**（缺陷 8）：`result` 是 sink 的
      // 稳定码（`ok` / 排不上的原因），读者据此区分「排上了」与「试过失败」。
      _logReminder(
        reason: ReminderLogReason.scheduled,
        entry: entry,
        at: now,
        occurrenceKey: e.key,
        taskId: slot.taskId,
        triggerAt: slot.at,
        detail: 'result=$alarmResult',
        count: slot.taskIds.length,
      );
    }
    return errors;
  }
}
