import 'dart:convert';

import '../business/task_repository.dart';
import '../core/work/work_policy.dart' show checklistActionId;
import '../core/work/work_ports.dart';
import '../core/work/work_types.dart';

/// The association must be explicit. Old numeric task links are not grants.
/// A stable occurrence distinguishes independently created, same-name series.
final class WorkChecklistTarget {
  const WorkChecklistTarget({
    required this.taskId,
    required this.expectedVersion,
    required this.seriesId,
    required this.instanceId,
  });
  final int taskId, expectedVersion;
  final String seriesId, instanceId;

  static WorkChecklistTarget? tryParseRef(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final value = jsonDecode(raw);
      if (value is! List ||
          value.length != 5 ||
          value[0] != 'checklist' ||
          value[1] is! String ||
          value[2] is! String ||
          value[3] is! int ||
          value[4] is! int) {
        return null;
      }
      final seriesId = (value[1] as String).trim();
      final instanceId = (value[2] as String).trim();
      final taskId = value[3] as int;
      final expectedVersion = value[4] as int;
      if (seriesId.isEmpty ||
          instanceId.isEmpty ||
          taskId <= 0 ||
          expectedVersion < 0) {
        return null;
      }
      final target = WorkChecklistTarget(
        taskId: taskId,
        expectedVersion: expectedVersion,
        seriesId: seriesId,
        instanceId: instanceId,
      );
      return target.ref == raw ? target : null;
    } on FormatException {
      return null;
    }
  }

  String get ref =>
      jsonEncode(['checklist', seriesId, instanceId, taskId, expectedVersion]);

  TaskWorkAction action(WorkKey key, int rev) => TaskWorkAction(
    actionId: checklistActionId(key, rev, ref),
    taskId: taskId,
    expectedVersion: expectedVersion,
    seriesId: seriesId,
    instanceId: instanceId,
  );
}

/// Reconciles an already accepted result, never approves a result itself.
/// No task operation runs inside the partner database transaction.
final class WorkChecklist {
  const WorkChecklist(
    this._tasks,
    this._service,
    this._read,
    this._authorized, {
    this.commitReceipt,
  });
  final Future<Mutation> Function(Actor, WorkCommand)? commitReceipt;
  final TaskRepository _tasks;
  final WorkService _service;
  final Future<WorkState?> Function(WorkKey key) _read;
  final bool Function(WorkKey key, int revision, WorkChecklistTarget target)
  _authorized;

  Future<Mutation> reconcile(
    WorkKey key,
    int rev,
    WorkChecklistTarget target,
  ) async {
    bool allowed() => _authorized(key, rev, target);
    const denied = Mutation(MutationStatus.denied, 0, reason: 'scope');
    if (!allowed()) return denied;
    final row = await _read(key);
    if (!allowed() || row == null || row.key != key) return denied;
    if (row.progress.completedLinks[rev] == target.ref) {
      return Mutation(MutationStatus.duplicate, row.version);
    }
    if (row.progress.pendingLinks[rev] != target.ref) {
      return Mutation(MutationStatus.denied, row.version, reason: 'wrong_link');
    }
    final action = target.action(key, rev);
    var result = await _tasks.completionReceipt(action);
    if (!allowed()) return denied;
    if (result == null) {
      if (row.current.rev != rev || row.stage != WorkStage.done) {
        return Mutation(MutationStatus.pending, row.version, reason: 'frozen');
      }
      final task = await _tasks.readTask(target.taskId);
      if (!allowed()) return denied;
      if (task == null ||
          task.deletedAt != null ||
          task.version != target.expectedVersion ||
          task.status == 'completed') {
        return Mutation(
          MutationStatus.conflict,
          row.version,
          reason: 'instance-changed',
        );
      }
      final fresh = await _read(key);
      if (!allowed()) return denied;
      if (fresh?.version != row.version) {
        return Mutation(MutationStatus.stale, row.version, reason: 'version');
      }
      result = await _tasks.completeFromWork(
        action,
        stillCurrent: () async {
          final latest = await _read(key);
          return latest?.version == row.version &&
              latest?.current.rev == rev &&
              latest?.stage == WorkStage.done &&
              _authorized(key, rev, target);
        },
      );
      if (!allowed()) return denied;
    }
    if (!result.ok) {
      final status = switch (result.code) {
        'version-conflict' ||
        'already-completed' ||
        'not-found' ||
        'occurrence-conflict' ||
        'action-conflict' => MutationStatus.conflict,
        'receipt-unknown' => MutationStatus.unknown,
        'must-read-first' || 'invalid-action' => MutationStatus.denied,
        _ => MutationStatus.pending,
      };
      return Mutation(status, row.version, reason: result.code);
    }

    final latest = await _read(key);
    if (latest == null || latest.key != key || !_authorized(key, rev, target)) {
      return const Mutation(MutationStatus.denied, 0, reason: 'scope');
    }
    final saved = await (commitReceipt ?? _service.apply)(
      Actor(key.scope, 'task-ledger', WorkRole.taskLedger),
      WorkCommand(
        key,
        'checklist-receipt/${action.planId}/${latest.version}',
        latest.version,
        rev,
        action.actionId,
        WorkSignal(WorkSignalKind.linked, target.ref),
      ),
    );
    return allowed() ? saved : denied;
  }
}
