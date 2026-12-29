part of 'task_repository.dart';

/// An opaque capability for undo/redo. It belongs to the database that
/// issued it; it never replays the rest of the task/list/group tables.
final class ChecklistRemovalReceipt {
  ChecklistRemovalReceipt._(
    this.scope,
    this.id,
    this._expected,
    this._restore,
    this._guards,
    this._attachments,
    this._edges,
  );
  final Object scope;
  final String id;
  final Map<int, TaskRow> _expected, _restore, _guards;
  final Map<int, List<String>> _attachments;
  final Map<int, Set<int>> _edges;
  bool attachmentsPending = false;
  Iterable<TaskRow> get changedReminders => _expected.values.where(
    (r) => (r.deletedAt == null) != (_restore[r.id]!.deletedAt == null),
  );
}

extension ChecklistRemoval on TaskRepository {
  /// The caller provides the exact set confirmed by the user. Cascading is
  /// never inferred from a selected parent. Unseen late additions abort.
  Future<ChecklistRemovalReceipt?> removeChecklistTasks({
    required Map<int, TaskRow> confirmed,
    required Set<int> ids,
    required bool promote,
    required bool Function() active,
  }) async {
    if (ids.isEmpty ||
        !confirmed.keys.toSet().containsAll(ids) ||
        (promote && ids.length != 1)) {
      return null;
    }
    return _changeRemoval(active, (rows) async {
      final guarded = <int, TaskRow>{};
      final deletes = <int>[];
      final desired = <int, TaskRow>{};
      final live = {
        for (final r in rows.values)
          if (r.deletedAt == null) r.id: r,
      };
      final children = <int, List<TaskRow>>{};
      for (final r in live.values) {
        if (r.parentTaskId case final p?) (children[p] ??= []).add(r);
      }
      bool unchanged(TaskRow now) {
        final old = confirmed[now.id];
        return old != null &&
            old.version == now.version &&
            old.deletedAt == null &&
            _checklistMark(old).matches(_checklistMark(now));
      }

      for (final id in ids) {
        final row = live[id];
        if (row == null || !unchanged(row)) return null;
        final path = _checklistParentPath(live, row.parentTaskId, row.listId);
        if (path == null) return null;
        for (final parent in path) {
          if (!unchanged(parent)) return null;
          guarded[parent.id] = parent;
        }
        if (!promote &&
            (children[id] ?? const <TaskRow>[]).any(
              (child) => !ids.contains(child.id),
            )) {
          return null;
        }
        deletes.add(id);
      }
      if (promote) {
        final row = live[ids.single]!;
        final branch = _checklistSubtree(live, row);
        if (branch == null || !branch.every(unchanged)) return null;
        final branchIds = branch.map((r) => r.id).toSet();
        if (confirmed.values.any(
          (r) =>
              branchIds.contains(r.parentTaskId) && !branchIds.contains(r.id),
        )) {
          return null;
        }
        for (final item in branch) {
          guarded[item.id] = item;
        }
        int byOrder(TaskRow a, TaskRow b) {
          final d = a.siblingOrder.compareTo(b.siblingOrder);
          return d == 0 ? a.id.compareTo(b.id) : d;
        }

        final next = (children[row.id] ?? <TaskRow>[])..sort(byOrder);
        final peers =
            live.values
                .where(
                  (r) =>
                      r.parentTaskId == row.parentTaskId &&
                      r.listId == row.listId &&
                      (row.parentTaskId != null ||
                          r.listGroupId == row.listGroupId),
                )
                .toList()
              ..sort(byOrder);
        final index = peers.indexWhere((r) => r.id == row.id);
        final left = index == 0 ? null : peers[index - 1],
            right = index == peers.length - 1 ? null : peers[index + 1];
        for (final anchor in [left, right].whereType<TaskRow>()) {
          if (!unchanged(anchor)) return null;
          guarded[anchor.id] = anchor;
        }
        final ranks = _checklistInsertionRanks(
          roots: next,
          siblings: [...peers.take(index), ...peers.skip(index + 1)],
          at: index,
          canReorder: unchanged,
        );
        if (ranks == null) return null;
        // Preserve order even for old data where every sibling has rank 0.
        // Only the minimum witnessed boundary may be renumbered. The same
        // receipt protects and restores those rows; notification state stays.
        for (final entry in ranks.entries) {
          final current = live[entry.key]!;
          if (current.parentTaskId == row.id) {
            desired[current.id] = current.copyWith(
              parentTaskId: Value(row.parentTaskId),
              listGroupId: Value(
                row.parentTaskId == null ? row.listGroupId : null,
              ),
              siblingOrder: entry.value,
            );
          } else if (current.siblingOrder != entry.value) {
            desired[current.id] = current.copyWith(siblingOrder: entry.value);
          }
        }
      }
      final refs = recordsDatabase;
      final links = <int, List<String>>{};
      for (final id in deletes) {
        if (refs != null) {
          links[id] = await AttachmentRefsRepository(refs).listFor('task:$id');
        }
        desired[id] = live[id]!.copyWith(deletedAt: Value(_clock()));
      }
      guarded.removeWhere((k, _) => desired.containsKey(k));
      return _applyRemoval(rows, desired, guarded, links, active);
    });
  }

  Future<ChecklistRemovalReceipt?> reverseChecklistRemoval(
    ChecklistRemovalReceipt receipt, {
    required bool Function() active,
  }) async {
    if (!identical(receipt.scope, database)) return null;
    return _changeRemoval(active, (rows) async {
      for (final r in [
        ...receipt._expected.values,
        ...receipt._guards.values,
      ]) {
        final actual = rows[r.id];
        if (actual == null ||
            (receipt._expected.containsKey(r.id) &&
                actual.version != r.version) ||
            actual.deletedAt != r.deletedAt ||
            !_checklistMark(actual).matches(_checklistMark(r))) {
          return null;
        }
      }
      if (!_sameChecklistEdges(rows.values, receipt._edges)) return null;
      final proposed = {...rows, ...receipt._restore}
        ..removeWhere((k, row) => row.deletedAt != null);
      final affected = _checklistEdges(proposed.values, receipt._restore.keys);
      for (final id in affected.keys) {
        final replacing = proposed[id];
        if (replacing == null) continue;
        final path = _checklistParentPath(
          proposed,
          replacing.parentTaskId,
          replacing.listId,
        );
        if (path == null || path.length > _executor.maxTaskHierarchyDepth) {
          return null;
        }
      }
      for (final r in receipt._restore.values) {
        if (r.deletedAt != null) continue;
        if (await _checklistDestinationName(r.listId, r.listGroupId) == null) {
          return null;
        }
      }
      return _applyRemoval(
        rows,
        receipt._restore,
        receipt._guards,
        receipt._attachments,
        active,
      );
    });
  }

  Future<ChecklistRemovalReceipt?> _changeRemoval(
    bool Function() active,
    Future<ChecklistRemovalReceipt?> Function(Map<int, TaskRow>) edit,
  ) async {
    try {
      final receipt = await database.transaction(() async {
        final rows = {
          for (final r in await database.select(database.tasks).get()) r.id: r,
        };
        if (!active()) return null;
        return edit(rows);
      });
      if (receipt == null) return null;
      _checklistStructureRevision++;
      final store = recordsDatabase;
      if (store != null) {
        final refs = AttachmentRefsRepository(store);
        try {
          await store.transaction(() async {
            for (final row in receipt.changedReminders) {
              for (final key
                  in receipt._attachments[row.id] ?? const <String>[]) {
                if (row.deletedAt != null) {
                  await refs.detach(
                    recordId: 'task:${row.id}',
                    attachmentId: key,
                  );
                } else if (!await refs.attach(
                  recordId: 'task:${row.id}',
                  attachmentId: key,
                )) {
                  receipt.attachmentsPending = true;
                }
              }
            }
          });
        } on Object {
          receipt.attachmentsPending = true;
        }
      }
      return receipt;
    } on Object catch (error) {
      AppLogger.instance.w(
        'checklist removal rejected: ${error.runtimeType}',
        tag: LogTag.db,
      );
      return null;
    }
  }

  Future<ChecklistRemovalReceipt?> _applyRemoval(
    Map<int, TaskRow> rows,
    Map<int, TaskRow> desired,
    Map<int, TaskRow> guards,
    Map<int, List<String>> links,
    bool Function() active,
  ) async {
    final id = _localPlanId();
    final steps = <TaskCommitStep>[];
    final restore = <int, int>{};
    // Restore ancestors before children are reattached; promote before
    // hiding a parent. A partial sequence never leaves this transaction.
    final targets = desired.values.toList();
    int depth(TaskRow row) {
      final seen = <int>{};
      while (row.parentTaskId != null && seen.add(row.id)) {
        final parent = desired[row.parentTaskId] ?? rows[row.parentTaskId];
        if (parent == null) break;
        row = parent;
      }
      return seen.length;
    }

    int rank(TaskRow row) =>
        row.deletedAt == null ? depth(row) : 100 - depth(row);
    targets.sort((a, b) => rank(a).compareTo(rank(b)));
    for (final next in targets) {
      final old = rows[next.id]!;
      await readTask(old.id);
      if (old.deletedAt != null) restore[old.id] = old.version;
      steps.add(
        TaskCommitStep(
          stepIndex: steps.length,
          operation: next.deletedAt == null ? 'update' : 'delete',
          baseVersion: old.version,
          payload: {
            'id': old.id,
            if (next.deletedAt == null) ...{
              'parentTaskId': next.parentTaskId,
              'siblingOrder': next.siblingOrder,
              'listGroupId': next.listGroupId,
            },
          },
        ),
      );
    }
    if (!readGuard.checkBatch([for (final k in desired.keys) '$k']).allowed ||
        !active()) {
      return null;
    }
    final result = await _executor.duringChecklistUndo(
      id,
      restore,
      () => _commitSteps(planId: id, steps: steps),
    );
    if (!result.ok || result.rowIds.toSet().length != steps.length) {
      throw StateError('incomplete-removal');
    }
    final changed = await (database.select(
      database.tasks,
    )..where((t) => t.id.isIn(desired.keys))).get();
    if (changed.length != desired.length) throw StateError('missing-removal');
    return ChecklistRemovalReceipt._(
      database,
      id,
      {for (final row in changed) row.id: row},
      {for (final k in desired.keys) k: rows[k]!},
      guards,
      links,
      _checklistEdges(
        {...rows, for (final item in changed) item.id: item}.values,
        desired.keys,
      ),
    );
  }
}
