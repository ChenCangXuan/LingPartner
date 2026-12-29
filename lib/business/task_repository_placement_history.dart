part of 'task_repository.dart';

/// A move records only the placement columns it changed. Positions of
/// related rows are witnesses, not extra writes.
final class ChecklistPlacementMark {
  const ChecklistPlacementMark(this.list, this.group, this.parent, this.order);
  final int? list;
  final int? group;
  final int? parent;
  final double order;

  ChecklistPlacementMark withChanges({
    required Value<int?> parentId,
    required Value<int?> groupId,
    required double order,
  }) => ChecklistPlacementMark(
    list,
    groupId.present ? groupId.value : group,
    parentId.present ? parentId.value : parent,
    order,
  );

  bool matches(ChecklistPlacementMark other) =>
      list == other.list &&
      group == other.group &&
      parent == other.parent &&
      order == other.order;
}

ChecklistPlacementMark _checklistMark(TaskRow row) => ChecklistPlacementMark(
  row.listId,
  row.listGroupId,
  row.parentTaskId,
  row.siblingOrder,
);

final class ChecklistMoveReceipt {
  ChecklistMoveReceipt._(
    this._scope,
    this.id,
    this._restore,
    this._expected,
    this._guards,
    this._childSets,
  );

  final Object _scope;
  final String id;
  final Map<int, ChecklistPlacementMark> _restore;
  final Map<int, ({int version, ChecklistPlacementMark mark})> _expected;
  final Map<int, ChecklistPlacementMark> _guards;
  final Map<int, Set<int>> _childSets;
}

final class ChecklistTransferPreview {
  ChecklistTransferPreview._({
    required this._scope,
    required this.taskId,
    required this.destinationList,
    required this.destinationGroup,
    required this.destinationParent,
    required this.destinationName,
    required this.detaches,
    required this._versions,
    required this._parentVersions,
  });
  final Object _scope;
  final int taskId;
  final int? destinationList;
  final int? destinationGroup;
  final int? destinationParent;
  final String destinationName;
  final bool detaches;
  final Map<int, int> _versions;
  final Map<int, int> _parentVersions;

  int get descendantCount => _versions.length - 1;
}

extension ChecklistPlacementHistory on TaskRepository {
  int get checklistStructureRevision => _checklistStructureRevision;

  Future<Map<int, TaskRow>> _checklistRows() async => {
    for (final row in await (database.select(
      database.tasks,
    )..where((t) => t.deletedAt.isNull())).get())
      row.id: row,
  };

  Future<String?> _checklistDestinationName(int? list, int? group) async {
    if (list == null) return group == null ? '收集箱' : null;
    final target =
        await (database.select(database.taskLists)
              ..where((t) => t.id.equals(list) & t.deletedAt.isNull()))
            .getSingleOrNull();
    if (target == null) return null;
    if (group == null) return '${target.name} / 未分组';
    final selected =
        await (database.select(database.taskListGroups)..where(
              (t) =>
                  t.id.equals(group) &
                  t.listId.equals(list) &
                  t.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    return selected == null ? null : '${target.name} / ${selected.name}';
  }

  List<TaskRow>? _checklistSubtree(
    Map<int, TaskRow> rows,
    TaskRow root, {
    int baseDepth = 0,
  }) {
    final children = <int, List<TaskRow>>{};
    for (final row in rows.values) {
      if (row.parentTaskId case final parent?) {
        (children[parent] ??= []).add(row);
      }
    }
    final pending = [(root, baseDepth)];
    final ordered = <TaskRow>[];
    final seen = <int>{};
    while (pending.isNotEmpty) {
      final (current, depth) = pending.removeLast();
      if (!seen.add(current.id) ||
          current.listId != root.listId ||
          depth > _executor.maxTaskHierarchyDepth) {
        return null;
      }
      ordered.add(current);
      pending.addAll([
        for (final child in children[current.id] ?? const [])
          (child, depth + 1),
      ]);
    }
    return ordered;
  }

  List<TaskRow>? _checklistParentPath(
    Map<int, TaskRow> rows,
    int? id,
    int? list,
  ) {
    final path = <TaskRow>[];
    final seen = <int>{};
    var cursor = id;
    while (cursor != null) {
      final row = rows[cursor];
      if (row == null || row.listId != list || !seen.add(cursor)) return null;
      path.add(row);
      cursor = row.parentTaskId;
    }
    return path;
  }

  Future<ChecklistTransferPreview?> previewChecklistTransfer({
    required int taskId,
    required int version,
    required int? list,
    required int? group,
    int? parent,
  }) => database.transaction(() async {
    final rows = await _checklistRows();
    final source = rows[taskId];
    final path = _checklistParentPath(rows, parent, list);
    if (source == null ||
        source.version != version ||
        path == null ||
        path.any((row) => row.id == taskId)) {
      return null;
    }
    final destination = await _checklistDestinationName(
      list,
      parent == null ? group : path.last.listGroupId,
    );
    if (destination == null) return null;
    final subtree = _checklistSubtree(rows, source, baseDepth: path.length);
    if (subtree == null) return null;
    final name = parent == null
        ? destination
        : '$destination / ${path.first.title}';
    return ChecklistTransferPreview._(
      scope: database,
      taskId: taskId,
      destinationList: list,
      destinationGroup: group,
      destinationParent: parent,
      destinationName: name,
      detaches: source.parentTaskId != null && source.parentTaskId != parent,
      versions: {for (final member in subtree) member.id: member.version},
      parentVersions: {for (final member in path) member.id: member.version},
    );
  });

  Future<ChecklistPlacementResult> confirmChecklistTransfer(
    ChecklistTransferPreview preview, {
    bool Function()? canApply,
  }) async {
    ChecklistPlacementResult skip(String code) =>
        (moved: 0, code: code, receipt: null);
    if (!identical(preview._scope, database)) return skip('source-changed');
    try {
      return await database.transaction(() async {
        final rows = await _checklistRows();
        final source = rows[preview.taskId];
        final list = preview.destinationList;
        final parent = preview.destinationParent;
        final group = parent == null ? preview.destinationGroup : null;
        final path = _checklistParentPath(rows, parent, list);
        if (source == null ||
            path == null ||
            path.any((row) => row.id == source.id) ||
            path.length != preview._parentVersions.length ||
            path.any((row) => preview._parentVersions[row.id] != row.version)) {
          return skip('source-changed');
        }
        final destination = await _checklistDestinationName(
          list,
          parent == null ? group : path.last.listGroupId,
        );
        final name = parent == null || destination == null
            ? destination
            : '$destination / ${path.first.title}';
        if (name == null || name != preview.destinationName) {
          return skip('source-changed');
        }
        final subtree = _checklistSubtree(rows, source, baseDepth: path.length);
        if (subtree == null ||
            subtree.length != preview._versions.length ||
            subtree.any((row) => preview._versions[row.id] != row.version)) {
          return skip('source-changed');
        }
        if (source.listId == list &&
            source.listGroupId == group &&
            source.parentTaskId == parent) {
          return skip('unchanged');
        }
        final siblings =
            rows.values
                .where(
                  (row) =>
                      row.id != source.id &&
                      row.listId == list &&
                      row.listGroupId == group &&
                      row.parentTaskId == parent,
                )
                .toList()
              ..sort((a, b) => a.siblingOrder.compareTo(b.siblingOrder));
        final last = siblings.lastOrNull;
        final rank = last == null ? 0.0 : last.siblingOrder + 1;
        if (!rank.isFinite || (last != null && rank <= last.siblingOrder)) {
          return skip('rank-crowded');
        }
        return _writeChecklistMarks(
          rows: rows,
          changes: {
            source.id: ChecklistPlacementMark(list, group, parent, rank),
            if (source.listId != list)
              for (final child in subtree.skip(1))
                child.id: ChecklistPlacementMark(
                  list,
                  null,
                  child.parentTaskId,
                  child.siblingOrder,
                ),
          },
          guardIds: {
            if (source.parentTaskId != null) source.parentTaskId!,
            if (last != null) last.id,
            ...path.map((row) => row.id),
          },
          count: 1,
          canApply: canApply,
        );
      });
    } on Object catch (error) {
      AppLogger.instance.w(
        'checklist transfer failed: ${error.runtimeType}',
        tag: LogTag.db,
      );
      return skip('write-failed');
    }
  }

  // Every caller surrounds verification and this commit with one task-DB
  // transaction. Only organization columns participate in the write ledger.
  Future<ChecklistPlacementResult> _writeChecklistMarks({
    required Map<int, TaskRow> rows,
    required Map<int, ChecklistPlacementMark> changes,
    required Set<int> guardIds,
    required int count,
    bool Function()? canApply,
  }) async {
    final operation = _localPlanId();
    final entries = changes.entries.toList();
    final steps = <TaskCommitStep>[];
    for (final entry in entries) {
      final current = rows[entry.key]!;
      final prior = _checklistMark(current);
      final next = entry.value;
      if (prior.matches(next)) continue;
      await readTask(current.id);
      steps.add(
        TaskCommitStep(
          stepIndex: steps.length,
          operation: 'update',
          baseVersion: current.version,
          payload: {
            'id': current.id,
            if (prior.list != next.list) 'listId': next.list,
            if (prior.group != next.group) 'listGroupId': next.group,
            if (prior.parent != next.parent) 'parentTaskId': next.parent,
            if (prior.order != next.order) 'siblingOrder': next.order,
          },
        ),
      );
    }
    if (steps.isEmpty) return (moved: 0, code: 'unchanged', receipt: null);
    final ids = {for (final step in steps) step.payload['id']!};
    if (!readGuard.checkBatch(ids.map((id) => '$id').toList()).allowed) {
      return (moved: 0, code: 'must-read-first', receipt: null);
    }
    if (canApply?.call() == false) {
      return (moved: 0, code: 'source-changed', receipt: null);
    }
    final result = await _commitSteps(planId: operation, steps: steps);
    if (!result.ok) return (moved: 0, code: result.wire, receipt: null);
    final changed = result.rowIds.toSet();
    if (changed.length != steps.length) {
      throw StateError(
        'Checklist move ledger did not return every changed row',
      );
    }
    _checklistStructureRevision++;
    // Freeze every edge below an actual write, not merely immediate children.
    final childSets = _checklistEdges(rows.values, changed, changes);
    final receipt = ChecklistMoveReceipt._(
      database,
      operation,
      {for (final id in changed) id: _checklistMark(rows[id]!)},
      {
        for (final id in changed)
          id: (version: rows[id]!.version + 1, mark: changes[id]!),
      },
      {
        for (final id in guardIds.difference(changed))
          if (rows[id] case final row?) id: _checklistMark(row),
      },
      childSets,
    );
    return (moved: count, code: 'placed', receipt: receipt);
  }

  Future<ChecklistMoveReceipt?> reverseChecklistPlacement(
    ChecklistMoveReceipt receipt, {
    bool Function()? canApply,
  }) async {
    if (!identical(receipt._scope, database)) return null;
    try {
      return await database.transaction(() async {
        final rows = await _checklistRows();
        if (receipt._expected.entries.any((entry) {
              final row = rows[entry.key];
              return row == null ||
                  row.version != entry.value.version ||
                  !_checklistMark(row).matches(entry.value.mark);
            }) ||
            receipt._guards.entries.any((entry) {
              final row = rows[entry.key];
              return row == null || !_checklistMark(row).matches(entry.value);
            })) {
          return null;
        }
        if (!_sameChecklistEdges(rows.values, receipt._childSets)) return null;
        final checked = <(int?, int?)>{};
        final earlier = receipt._restore.values;
        for (final target in earlier) {
          if (checked.add((target.list, target.group)) &&
              await _checklistDestinationName(target.list, target.group) ==
                  null) {
            return null;
          }
        }
        // Simulate the complete reverse layout before changing any row.
        // A newly attached descendant must never be left in another list.
        ChecklistPlacementMark? at(int id) =>
            receipt._restore[id] ??
            (rows[id] == null ? null : _checklistMark(rows[id]!));
        final children = <int, List<int>>{};
        for (final row in rows.values) {
          final after = receipt._restore[row.id];
          final parentId = after == null ? row.parentTaskId : after.parent;
          if (parentId != null) (children[parentId] ??= []).add(row.id);
        }
        final pending = receipt._expected.keys.toList();
        final checkedIds = <int>{};
        while (pending.isNotEmpty) {
          final id = pending.removeLast();
          if (!checkedIds.add(id)) continue;
          pending.addAll(children[id] ?? const <int>[]);
          final target = at(id)!;
          var parentId = target.parent;
          final seen = {id};
          while (parentId != null) {
            final parent = at(parentId);
            if (parent == null ||
                parent.list != target.list ||
                !seen.add(parentId) ||
                seen.length - 1 > _executor.maxTaskHierarchyDepth) {
              return null;
            }
            parentId = parent.parent;
          }
        }
        return (await _writeChecklistMarks(
          rows: rows,
          changes: receipt._restore,
          guardIds: receipt._guards.keys.toSet(),
          count: receipt._restore.length,
          canApply: canApply,
        )).receipt;
      });
    } on Object catch (error) {
      AppLogger.instance.w(
        'checklist reverse refused: ${error.runtimeType}',
        tag: LogTag.db,
      );
      return null;
    }
  }
}

Map<int, Set<int>> _checklistEdges(
  Iterable<TaskRow> rows,
  Iterable<int> roots, [
  Map<int, ChecklistPlacementMark> changes = const {},
]) {
  final kids = <int, Set<int>>{};
  for (final r in rows) {
    if (r.deletedAt != null) continue;
    final parent = (changes[r.id] ?? _checklistMark(r)).parent;
    if (parent != null) (kids[parent] ??= <int>{}).add(r.id);
  }
  final edges = <int, Set<int>>{};
  final stack = roots.toList();
  while (stack.isNotEmpty) {
    final id = stack.removeLast();
    if (edges.containsKey(id)) continue;
    final found = kids[id] ?? const <int>{};
    edges[id] = found;
    stack.addAll(found);
  }
  return edges;
}

bool _sameChecklistEdges(Iterable<TaskRow> rows, Map<int, Set<int>> expected) {
  final actual = _checklistEdges(rows, expected.keys);
  return actual.length == expected.length &&
      expected.entries.every(
        (e) =>
            actual[e.key]?.length == e.value.length &&
            actual[e.key]!.containsAll(e.value),
      );
}
