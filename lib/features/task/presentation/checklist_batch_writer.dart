part of 'task_board_view_model.dart';

class _ChecklistBatchWriter {
  const _ChecklistBatchWriter(this.ref);
  final Ref ref;

  Future<ChecklistBatchResult> batchComplete(Map<int, Task> expected) async {
    final repo = ref.read(tasksRepositoryProvider);
    final scheduler = ref.read(reminderSchedulerProvider);
    final activeService = ref.read(activeTaskNotificationServiceProvider);
    final db = ref.read(taskDatabaseProvider);
    return _applyChecklistBatch(expected, (task, result) async {
      if (task.status == 'completed' || task.status == 'dropped') {
        result.unchanged++;
        return;
      }
      final receipt = await repo.completeWithReceipt(
        task.id,
        expectedVersion: task.version,
      );
      if (!receipt.ok) {
        result.failed.add(task.id);
        return;
      }
      if (receipt.code == 'already-completed') {
        result.unchanged++;
        return;
      }
      result.changed++;
      try {
        await scheduler.cancelTaskReminder(task.id);
        await activeService.onTaskCompleted(task.id, db);
        if (receipt.newTaskId != null) {
          final next = await repo.getById(receipt.newTaskId!);
          if (next != null) await scheduler.scheduleSingleTaskReminder(next);
        }
      } catch (_) {
        result.reminderErrors++;
      }
    });
  }

  Future<ChecklistBatchResult> reopen(Task seen) async {
    final repo = ref.read(tasksRepositoryProvider);
    final scheduler = ref.read(reminderSchedulerProvider);
    return _applyChecklistBatch({seen.id: seen}, (task, result) async {
      if (task.status != 'completed' ||
          !await repo.updateWithVersion(
            task,
            const TasksCompanion(status: Value('pending')),
            seen.version,
          )) {
        result.failed.add(task.id);
        return;
      }
      result.changed++;
      try {
        final live = await repo.getById(task.id);
        if (live != null &&
            live.deletedAt == null &&
            live.status == 'pending' &&
            live.plannedStart != null) {
          await scheduler.scheduleSingleTaskReminder(live);
        }
      } catch (_) {
        result.reminderErrors++;
      }
    });
  }

  Future<ChecklistBatchResult> batchDelete(Map<int, Task> expected) async {
    final repo = ref.read(tasksRepositoryProvider);
    final scheduler = ref.read(reminderSchedulerProvider);
    return _applyChecklistBatch(expected, (task, result) async {
      if (!(await repo.softDeleteWithReceipt(
        task.id,
        expectedVersion: task.version,
      )).ok) {
        result.failed.add(task.id);
        return;
      }
      result.changed++;
      try {
        await scheduler.cancelTaskReminder(task.id);
      } catch (_) {
        result.reminderErrors++;
      }
    });
  }

  Future<ChecklistBatchResult> batchMoveTasks(
    Map<int, Task> expected,
    DateTime newDate,
  ) async {
    final repo = ref.read(tasksRepositoryProvider);
    final scheduler = ref.read(reminderSchedulerProvider);
    return _applyChecklistBatch(expected, (task, result) async {
      final date = task.plannedStart;
      if (date != null &&
          date.year == newDate.year &&
          date.month == newDate.month &&
          date.day == newDate.day) {
        result.unchanged++;
        return;
      }
      if (!await repo.movePlannedStartWithReceipt(
        task.id,
        newDate,
        expectedVersion: task.version,
        keepSpan: true,
      )) {
        result.failed.add(task.id);
        return;
      }
      result.changed++;
      try {
        final row = await repo.getById(task.id);
        if (row != null &&
            row.status != 'completed' &&
            row.plannedStart != null) {
          await scheduler.scheduleSingleTaskReminder(row);
        }
      } catch (_) {
        result.reminderErrors++;
      }
    });
  }

  Future<ChecklistBatchResult> _applyChecklistBatch(
    Map<int, Task> expected,
    Future<void> Function(Task, ChecklistBatchResult) perform,
  ) async {
    final repo = ref.read(tasksRepositoryProvider);
    final db = ref.read(taskDatabaseProvider);
    final owner = CompanionProfileStore.activePersonaKey;
    bool active() =>
        ref.mounted &&
        owner == CompanionProfileStore.activePersonaKey &&
        identical(repo, ref.read(tasksRepositoryProvider));
    final result = ChecklistBatchResult();
    for (final previous in expected.values) {
      try {
        final fresh = await repo.getById(previous.id);
        if (!active() ||
            fresh == null ||
            fresh.deletedAt != null ||
            fresh.version != previous.version ||
            fresh.status != previous.status ||
            fresh.listId != previous.listId ||
            fresh.listGroupId != previous.listGroupId ||
            fresh.parentTaskId != previous.parentTaskId) {
          result.stale++;
          continue;
        }
        await perform(fresh, result);
      } catch (_) {
        result.failed.add(previous.id);
      }
    }
    if (active() && result.changed > 0) {
      try {
        await ForegroundTaskService.refreshNotification(db);
      } catch (_) {
        result.reminderErrors++;
      }
    }
    return result;
  }
}
