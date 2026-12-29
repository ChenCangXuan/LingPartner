import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../business/task_repository.dart'
    show ChecklistMoveReceipt, ChecklistRemovalReceipt;
import '../../services/foreground_task_service.dart';
import '../../services/notification/reminder_scheduler.dart';
import '../../services/notification/active_task_notification_service.dart';
import '../../services/notification/task_active_query.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/providers/repository_providers.dart';
import '../../data/database/task_database.dart';
import '../../data/repositories/tasks_repository_adapter.dart';

/// 撤销/重做快照（UI 设计文档 v2 §6.5）：全量行副本，恢复即对账回放。
///
/// 任务取全字段行（软删行不入快照，恢复时对账补删）；
/// 清单/分组一并快照（删除清单是可撤销操作）。结构操作与属性改动统一走
/// 本栈；文本逐字输入不入栈。事件容器与阻塞边已拆除，快照不再含
/// matters/edges。
sealed class TaskUndoEntry {
  const TaskUndoEntry(this.label);
  final String label;
}

final class TaskUndoSnapshot extends TaskUndoEntry {
  const TaskUndoSnapshot({
    required String label,
    required this.data,
    required this.repo,
    required this.owner,
    required this.structureRevision,
  }) : super(label);

  final TaskUndoRestoreSnapshot data;
  final TasksRepository repo;
  final String owner;
  final int structureRevision;
}

final class TaskRemovalUndo extends TaskUndoEntry {
  const TaskRemovalUndo(this.repo, this.owner, this.receipt, this.actionId)
    : super('删除任务');
  final TasksRepository repo;
  final String owner, actionId;
  final ChecklistRemovalReceipt receipt;
}

final class TaskMoveUndo extends TaskUndoEntry {
  const TaskMoveUndo({
    required this.receipt,
    required this.repo,
    required this.owner,
    required this.actionId,
  }) : super('移动任务');

  final ChecklistMoveReceipt receipt;
  final TasksRepository repo;
  final String owner;
  final String actionId;

  TaskMoveUndo reversed(ChecklistMoveReceipt next) =>
      TaskMoveUndo(receipt: next, repo: repo, owner: owner, actionId: actionId);
}

/// A detail edit records only the fields it actually wrote. The old global
/// snapshot implementation remains for untouched feature paths.
final class TaskTextUndo extends TaskUndoEntry {
  const TaskTextUndo({
    required this.taskId,
    required this.repository,
    required this.owner,
    this.title,
    this.content,
  }) : super('编辑任务');

  final int taskId;
  final TasksRepository repository;
  final String owner;
  final ({String before, String after})? title;
  final ({String before, String after})? content;

  Future<bool> apply(TasksRepository repo, {required bool reverse}) async {
    if (!identical(repo, repository) ||
        CompanionProfileStore.activePersonaKey != owner) {
      return false;
    }
    final row = await repo.getById(taskId);
    if (row == null ||
        row.deletedAt != null ||
        CompanionProfileStore.activePersonaKey != owner) {
      return false;
    }
    final titleChange = title;
    final contentChange = content;
    if (titleChange != null &&
        row.title != (reverse ? titleChange.after : titleChange.before)) {
      return false;
    }
    if (contentChange != null &&
        row.content != (reverse ? contentChange.after : contentChange.before)) {
      return false;
    }
    return repo.updateWithVersion(
      row,
      TasksCompanion(
        title: titleChange == null
            ? const Value.absent()
            : Value(reverse ? titleChange.before : titleChange.after),
        content: contentChange == null
            ? const Value.absent()
            : Value(reverse ? contentChange.before : contentChange.after),
      ),
      row.version,
    );
  }
}

class TaskUndoState {
  final List<TaskUndoEntry> undo;
  final List<TaskUndoEntry> redo;

  const TaskUndoState({this.undo = const [], this.redo = const []});

  bool get canUndo => undo.isNotEmpty;
  bool get canRedo => redo.isNotEmpty;
}

/// 撤销/重做栈宿主（Riverpod 全局）：任务看板与任务弹窗共享。
class TaskUndoController extends Notifier<TaskUndoState> {
  static const _maxDepth = 40;

  @override
  TaskUndoState build() => const TaskUndoState();

  Future<TaskUndoRestoreSnapshot> _captureData() async {
    final repo = ref.read(tasksRepositoryProvider);
    final tasks = await (repo.db.select(
      repo.db.tasks,
    )..where((t) => t.deletedAt.isNull())).get();
    // 清单/分组一并快照：删除清单是可撤销操作，只回放任务行会让任务
    // 指回一个仍被软删的清单（表现为「撤销了但任务还在收集箱」）。
    final lists = await repo.db.select(repo.db.taskLists).get();
    final groups = await repo.db.select(repo.db.taskListGroups).get();
    return TaskUndoRestoreSnapshot(
      tasks: tasks,
      taskLists: lists,
      taskListGroups: groups,
    );
  }

  bool _restoring = false;

  Future<TaskUndoSnapshot> prepare(String label) async {
    final repo = ref.read(tasksRepositoryProvider);
    final owner = CompanionProfileStore.activePersonaKey;
    final revision = repo.checklistStructureRevision;
    final data = await _captureData();
    return TaskUndoSnapshot(
      label: label,
      data: data,
      repo: repo,
      owner: owner,
      structureRevision: revision,
    );
  }

  Future<void> capture(String label) async => record(await prepare(label));

  Future<bool> reconcileRemoval(
    ChecklistRemovalReceipt receipt,
    TasksRepository repo,
    String owner,
  ) async {
    var ok = !receipt.attachmentsPending;
    bool current() =>
        ref.mounted &&
        CompanionProfileStore.activePersonaKey == owner &&
        identical(repo, ref.read(tasksRepositoryProvider));
    for (final row in receipt.changedReminders) {
      if (!current()) return false;
      try {
        final scheduler = ref.read(reminderSchedulerProvider);
        final live = await repo.getById(row.id);
        if (live == null || row.version != live.version || !current()) {
          ok = false;
          continue;
        }
        await scheduler.cancelTaskReminder(row.id);
        if (!current()) return false;
        if (live.deletedAt == null &&
            live.status != 'completed' &&
            live.plannedStart != null) {
          await scheduler.scheduleSingleTaskReminder(live);
        }
      } on Object {
        ok = false;
      }
      try {
        if (!current()) return false;
        final service = ref.read(activeTaskNotificationServiceProvider);
        await service.cancelActiveNotification(row.id);
        if (current() &&
            row.deletedAt == null &&
            row.status != 'completed' &&
            TaskActiveQuery.shouldShowActiveNotification(row) &&
            TaskActiveQuery.isNotificationActiveNow(row, DateTime.now())) {
          await service.showActiveNotification(row);
        }
      } on Object {
        ok = false;
      }
    }
    try {
      if (current()) await ForegroundTaskService.refreshNotification(repo.db);
    } on Object {
      ok = false;
    }
    return ok;
  }

  bool removalSyncPending = false;

  void record(TaskUndoEntry entry) {
    final repo = ref.read(tasksRepositoryProvider);
    final owner = CompanionProfileStore.activePersonaKey;
    if (entry is TaskTextUndo &&
        (!identical(entry.repository, repo) || entry.owner != owner)) {
      return;
    }
    if (entry is TaskUndoSnapshot &&
        (!identical(entry.repo, repo) ||
            entry.owner != owner ||
            entry.structureRevision != repo.checklistStructureRevision)) {
      return;
    }

    final prior = state.undo.where(
      (row) =>
          row is! TaskUndoSnapshot ||
          (identical(row.repo, ref.read(tasksRepositoryProvider)) &&
              row.owner == CompanionProfileStore.activePersonaKey &&
              row.structureRevision == row.repo.checklistStructureRevision),
    );
    final undo = [...prior, entry];
    while (undo.length > _maxDepth) {
      undo.removeAt(0);
    }
    state = TaskUndoState(undo: undo);
  }

  Future<bool> undo({String? placementId}) =>
      _restore(reverse: true, placementId: placementId);

  Future<bool> redo() => _restore(reverse: false);

  Future<bool> _restore({required bool reverse, String? placementId}) async {
    final started = state;
    final candidates = reverse ? started.undo : started.redo;
    if (candidates.isEmpty || _restoring) return false;
    final entry = candidates.last;
    final id = switch (entry) {
      TaskMoveUndo() => entry.actionId,
      TaskRemovalUndo() => entry.actionId,
      _ => null,
    };
    if (placementId != null && id != placementId) {
      return false;
    }
    _restoring = true;
    try {
      final repo = ref.read(tasksRepositoryProvider);
      final currentOwner = CompanionProfileStore.activePersonaKey;
      final TaskUndoEntry opposite;
      switch (entry) {
        case TaskRemovalUndo():
          if (!identical(repo, entry.repo) || currentOwner != entry.owner) {
            return false;
          }
          final reversed = await repo.reverseChecklistRemoval(
            entry.receipt,
            active: () =>
                ref.mounted &&
                identical(state, started) &&
                currentOwner == CompanionProfileStore.activePersonaKey &&
                identical(repo, ref.read(tasksRepositoryProvider)),
          );
          if (reversed == null) return false;
          opposite = TaskRemovalUndo(
            repo,
            currentOwner,
            reversed,
            entry.actionId,
          );
          removalSyncPending = !await reconcileRemoval(
            reversed,
            repo,
            currentOwner,
          );
        case TaskMoveUndo():
          if (!identical(repo, entry.repo) || currentOwner != entry.owner) {
            return false;
          }
          final restored = await repo.reverseChecklistPlacement(
            entry.receipt,
            canApply: () =>
                ref.mounted &&
                identical(state, started) &&
                currentOwner == CompanionProfileStore.activePersonaKey &&
                identical(repo, ref.read(tasksRepositoryProvider)),
          );
          if (restored == null) return false;
          opposite = entry.reversed(restored);
        case TaskTextUndo():
          if (!await entry.apply(repo, reverse: reverse)) return false;
          opposite = entry;
        case TaskUndoSnapshot():
          if (!identical(repo, entry.repo) ||
              currentOwner != entry.owner ||
              entry.structureRevision != repo.checklistStructureRevision) {
            return false;
          }
          opposite = await prepare(reverse ? '撤销前' : '重做前');
          if (!identical(state, started) ||
              entry.structureRevision != repo.checklistStructureRevision ||
              currentOwner != CompanionProfileStore.activePersonaKey) {
            return false;
          }
          if (!await repo.restoreLegacyChecklistSnapshot(
            entry.data,
            expectedRevision: entry.structureRevision,
            active: () =>
                identical(state, started) &&
                currentOwner == CompanionProfileStore.activePersonaKey &&
                identical(repo, ref.read(tasksRepositoryProvider)),
          )) {
            return false;
          }
      }
      final revision = repo.checklistStructureRevision;
      List<TaskUndoEntry> remaining(List<TaskUndoEntry> source) => [
        for (final row in source)
          if (!identical(row, entry) &&
              (row is! TaskUndoSnapshot || row.structureRevision == revision))
            row,
      ];
      if (!identical(state, started)) {
        state = TaskUndoState(
          undo: remaining(state.undo),
          redo: remaining(state.redo),
        );
        return true;
      }
      state = reverse
          ? TaskUndoState(
              undo: remaining(started.undo),
              redo: [...remaining(started.redo), opposite],
            )
          : TaskUndoState(
              undo: [...remaining(started.undo), opposite],
              redo: remaining(started.redo),
            );
      return true;
    } finally {
      _restoring = false;
    }
  }
}

final taskUndoProvider = NotifierProvider<TaskUndoController, TaskUndoState>(
  TaskUndoController.new,
);
