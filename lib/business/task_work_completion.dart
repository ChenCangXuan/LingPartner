part of 'task_repository.dart';

/// A stable action is bound to one task version and recurrence occurrence.
/// Never derive a series from a title, a date, or a workspace name.
final class TaskWorkAction {
  const TaskWorkAction({
    required this.actionId,
    required this.seriesId,
    required this.instanceId,
    required this.taskId,
    required this.expectedVersion,
  });
  final String actionId, seriesId, instanceId;
  final int taskId, expectedVersion;

  bool get valid =>
      taskId > 0 &&
      expectedVersion >= 0 &&
      [actionId, seriesId, instanceId].every((s) => s.trim().isNotEmpty);
  String get planId => 'work-completion-${_identity([actionId])}';
  String get _series => 'work-occurrence:${_identity([seriesId])}:';
  String get _occurrence => '$_series${_identity([instanceId])}';
  String get _binding =>
      _identity([taskId, expectedVersion, seriesId, instanceId]);
  static String _identity(List<Object> values) =>
      sha256.convert(utf8.encode(jsonEncode(values))).toString();
}

final class _TaskWriteFailed implements Exception {
  const _TaskWriteFailed(this.result);
  final CompletionResult result;
}

extension TaskWorkCompletion on TaskRepository {
  /// This read never retries a write. A partial or inconsistent ledger
  /// cannot serve as evidence that the original effect did not happen.
  Future<CompletionResult?> completionReceipt(TaskWorkAction action) =>
      database.transaction(() => _readCompletion(action));

  Future<CompletionResult?> _readCompletion(TaskWorkAction action) async {
    if (!action.valid) {
      return const CompletionResult(ok: false, code: 'invalid-action');
    }
    final receipts = database.idempotencyEntriesTask;
    final ledger = database.writeLedgerTask;
    final saved = await (database.select(
      receipts,
    )..where((r) => r.key.equals(action.planId))).getSingleOrNull();
    final steps =
        await (database.select(ledger)..where(
              (r) => r.operationId.isIn([
                'plan:${action.planId}:0',
                'plan:${action.planId}:1',
              ]),
            ))
            .get();
    const unknown = CompletionResult(ok: false, code: 'receipt-unknown');
    if (saved == null) return steps.isEmpty ? null : unknown;
    final fields = saved.resultId.split(':');
    if (fields.length != 2) return unknown;
    if (fields.first != action._binding) {
      return const CompletionResult(ok: false, code: 'action-conflict');
    }
    final next = int.tryParse(fields.last);
    if (next == null || next < 0 || next == action.taskId) return unknown;
    final marker = await (database.select(
      receipts,
    )..where((r) => r.key.equals(action._occurrence))).getSingleOrNull();
    if (marker?.resultId != action.planId ||
        steps.length != (next == 0 ? 1 : 2)) {
      return unknown;
    }
    for (final step in steps) {
      final expected = step.operationId.endsWith(':0') ? action.taskId : next;
      if (step.status != 'committed' ||
          expected == 0 ||
          step.recordIdsJson != '[$expected]') {
        return unknown;
      }
    }
    return CompletionResult(
      ok: true,
      code: 'ok',
      newTaskId: next == 0 ? null : next,
    );
  }

  Future<CompletionResult> completeFromWork(
    TaskWorkAction action, {
    Future<bool> Function()? stillCurrent,
  }) async {
    try {
      return await database.transaction(() async {
        final prior = await _readCompletion(action);
        if (prior != null) return prior;
        if (!readGuard.checkSingle('${action.taskId}').allowed) {
          return const CompletionResult(ok: false, code: 'must-read-first');
        }
        final current = await (database.select(
          database.tasks,
        )..where((r) => r.id.equals(action.taskId))).getSingleOrNull();
        if (current == null || current.deletedAt != null) {
          return const CompletionResult(ok: false, code: 'not-found');
        }
        if (current.status == 'completed') {
          return const CompletionResult(ok: false, code: 'already-completed');
        }
        if (current.version != action.expectedVersion) {
          return const CompletionResult(ok: false, code: 'version-conflict');
        }
        final entries = database.idempotencyEntriesTask;
        final previous = await (database.select(
          entries,
        )..where((r) => r.key.like('${action._series}%'))).get();
        if (previous.any((row) => row.key == action._occurrence)) {
          return const CompletionResult(ok: false, code: 'occurrence-conflict');
        }
        final taskMarker = 'work-instance-row:${action.taskId}';
        final bound = await (database.select(
          entries,
        )..where((r) => r.key.equals(taskMarker))).getSingleOrNull();
        if (bound != null) {
          return const CompletionResult(ok: false, code: 'occurrence-conflict');
        }
        if (current.recurrence != null && current.recurrence!.isNotEmpty) {
          // A legacy completion may have created a successor prior to a
          // manual reopen. A second insertion is unsafe if that pair exists.
          final ledger = database.writeLedgerTask;
          final first =
              await (database.select(ledger)..where(
                    (r) =>
                        r.recordIdsJson.equals('[${action.taskId}]') &
                        r.status.equals('committed') &
                        r.operationId.like('plan:%:0'),
                  ))
                  .get();
          final possible = [
            for (final step in first)
              '${step.operationId.substring(0, step.operationId.length - 1)}1',
          ];
          if (possible.isNotEmpty &&
              (await (database.select(ledger)
                        ..where(
                          (r) =>
                              r.operationId.isIn(possible) &
                              r.status.equals('committed'),
                        )
                        ..limit(1))
                      .get())
                  .isNotEmpty) {
            return const CompletionResult(ok: false, code: 'receipt-unknown');
          }
        }
        if (stillCurrent != null && !await stillCurrent()) {
          return const CompletionResult(ok: false, code: 'version-conflict');
        }
        final result = await _completeTask(
          action.taskId,
          expectedVersion: action.expectedVersion,
          fixedPlanId: action.planId,
          seriesCount: previous.length,
        );
        if (!result.ok) throw _TaskWriteFailed(result);
        final at = _clock().toUtc().toIso8601String();
        for (final record in {
          action.planId: '${action._binding}:${result.newTaskId ?? 0}',
          action._occurrence: action.planId,
          taskMarker: action.planId,
        }.entries) {
          await database
              .into(entries)
              .insert(
                IdempotencyEntriesTaskCompanion.insert(
                  key: record.key,
                  resultId: record.value,
                  at: at,
                ),
              );
        }
        // Recheck inside the same transaction after the last asynchronous
        // write. Returning normally here would commit the task and ledger.
        if (stillCurrent != null && !await stillCurrent()) {
          throw const _TaskWriteFailed(
            CompletionResult(ok: false, code: 'version-conflict'),
          );
        }
        return result;
      });
    } on _TaskWriteFailed catch (failure) {
      return failure.result;
    } catch (_) {
      return const CompletionResult(ok: false, code: 'transaction-failed');
    }
  }
}
