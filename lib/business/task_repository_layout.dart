part of 'task_repository.dart';

typedef ChecklistOrderPatch = ({
  int version,
  Value<int?> parentId,
  Value<int?> groupId,
  double order,
});

typedef ChecklistPlacementResult = ({
  int moved,
  String code,
  ChecklistMoveReceipt? receipt,
});

extension ChecklistTaskLayout on TaskRepository {
  /// The actual write domain comes from the source rows, not an aggregate
  /// display key. Validate read-only anchors and the ledgered batch in the
  /// same transaction as the rank, parent and group updates.
  Future<ChecklistPlacementResult> placeWithinChecklist({
    required List<int> ids,
    required int? parentId,
    int? expectedListId,
    int? groupId,
    bool clearGroup = false,
    int? beforeSiblingId,
    int? afterSiblingId,
    bool appendToEnd = false,
    Map<int, TaskRow>? layoutWitness,
    Map<int, TaskListGroupRow>? groupWitness,
    Map<int, int> expectedVersions = const {},
    bool Function()? canApply,
  }) async {
    ChecklistPlacementResult reject(String code) =>
        (moved: 0, code: code, receipt: null);
    if (ids.isEmpty) return reject('unchanged');
    try {
      return await database.transaction(() async {
        final rows = await (database.select(
          database.tasks,
        )..where((table) => table.deletedAt.isNull())).get();
        final byId = {for (final row in rows) row.id: row};
        final selection = ids.toSet();
        final first = byId[ids.first];
        if (first == null || selection.any((id) => !byId.containsKey(id))) {
          return reject('source-changed');
        }
        final listId = first.listId;
        if ((expectedListId != null && expectedListId != listId) ||
            selection.any((id) => byId[id]!.listId != listId)) {
          return reject('different-list');
        }
        if (listId != null &&
            await (database.select(
                      database.taskLists,
                    )..where((t) => t.id.equals(listId) & t.deletedAt.isNull()))
                    .getSingleOrNull() ==
                null) {
          return reject('missing-list');
        }
        // Only the touched part of the press snapshot participates.
        // An unrelated note edit must not lock a whole list.
        bool stale(int id) {
          if (layoutWitness == null) return false;
          final before = layoutWitness[id], now = byId[id];
          return before == null ||
              now == null ||
              before.version != now.version ||
              !_checklistMark(before).matches(_checklistMark(now));
        }

        bool changed(int id) =>
            stale(id) ||
            expectedVersions.containsKey(id) &&
                byId[id]?.version != expectedVersions[id];
        if (selection.any(changed)) return reject('source-changed');

        // Traversals use every non-deleted row, including completed and
        // dropped descendants that were not projected into the visible list.
        List<TaskRow>? lineage(int id) {
          int? next = id;
          final seen = <int>{};
          final out = <TaskRow>[];
          while (next != null) {
            final row = byId[next];
            if (row == null || row.listId != listId || !seen.add(next)) {
              return null;
            }
            out.add(row);
            next = row.parentTaskId;
          }
          return out;
        }

        final roots = <TaskRow>[];
        final sourceGroups = <int?>{};
        for (final id in selection) {
          final chain = lineage(id);
          if (chain == null) return reject('invalid-hierarchy');
          if (chain.any((r) => stale(r.id))) return reject('source-changed');
          if (chain.skip(1).any((row) => selection.contains(row.id))) continue;
          roots.add(chain.first);
          sourceGroups.add(chain.last.listGroupId);
        }
        if (roots.isEmpty) return reject('invalid-hierarchy');
        final parentPath = parentId == null
            ? const <TaskRow>[]
            : lineage(parentId);
        if (parentPath == null ||
            parentPath.any((row) => selection.contains(row.id))) {
          return reject('invalid-hierarchy');
        }
        if (parentPath.any((row) => changed(row.id))) {
          return reject('anchor-changed');
        }
        if (parentId == null &&
            groupId == null &&
            !clearGroup &&
            sourceGroups.length != 1) {
          return reject('different-group');
        }
        final targetGroup = parentId != null
            ? parentPath.last.listGroupId
            : clearGroup
            ? null
            : groupId ?? sourceGroups.single;
        if (parentId != null && groupId != null && targetGroup != groupId) {
          return reject('different-group');
        }
        if (targetGroup != null) {
          final row =
              await (database.select(database.taskListGroups)..where(
                    (t) => t.id.equals(targetGroup) & t.deletedAt.isNull(),
                  ))
                  .getSingleOrNull();
          if (row == null || row.listId != listId) {
            return reject('missing-group');
          }
        }

        if (groupWitness != null && expectedListId != null) {
          for (final gid in {...sourceGroups, targetGroup}.whereType<int>()) {
            final old = groupWitness[gid];
            if (old == null ||
                old.listId != listId ||
                await (database.select(database.taskListGroups)..where(
                          (g) => g.id.equals(gid) & g.deletedAt.isNull(),
                        ))
                        .getSingleOrNull() !=
                    old) {
              return reject('missing-group');
            }
          }
        }
        final kids = <int, List<TaskRow>>{};
        for (final row in rows) {
          final p = row.parentTaskId;
          if (p != null) (kids[p] ??= []).add(row);
        }
        final maxDepth = _executor.maxTaskHierarchyDepth;
        final movingTree = <int>{};
        final pending = [for (final root in roots) (root, parentPath.length)];
        while (pending.isNotEmpty) {
          final (current, depth) = pending.removeLast();
          if (!movingTree.add(current.id) || current.listId != listId) {
            return reject('invalid-hierarchy');
          }
          if (depth > maxDepth) return reject('hierarchy-too-deep');
          for (final child in kids[current.id] ?? const <TaskRow>[]) {
            pending.add((child, depth + 1));
          }
        }

        if (layoutWitness != null) {
          // Compare in both directions: hidden child insertion, removal,
          // reparenting and replacement during a press are all conflicts.
          if (movingTree.any(stale) ||
              layoutWitness.values.any(
                (old) =>
                    movingTree.contains(old.parentTaskId) &&
                    !movingTree.contains(old.id),
              )) {
            return reject('source-changed');
          }
        }
        int compareRows(TaskRow a, TaskRow b) {
          final order = a.siblingOrder.compareTo(b.siblingOrder);
          return order == 0 ? a.id.compareTo(b.id) : order;
        }

        final siblings =
            rows
                .where(
                  (row) =>
                      row.listId == listId &&
                      row.parentTaskId == parentId &&
                      (parentId != null || row.listGroupId == targetGroup) &&
                      !movingTree.contains(row.id),
                )
                .toList()
              ..sort(compareRows);
        final before = siblings.indexWhere((row) => row.id == beforeSiblingId);
        final after = siblings.indexWhere((row) => row.id == afterSiblingId);
        if ((beforeSiblingId != null &&
                (before < 0 || changed(beforeSiblingId))) ||
            (afterSiblingId != null &&
                (after < 0 || changed(afterSiblingId))) ||
            (before >= 0 && after >= 0 && after + 1 != before)) {
          return reject('anchor-changed');
        }
        if (before < 0 && after < 0 && siblings.isNotEmpty && !appendToEnd) {
          return reject('anchor-missing');
        }
        final at = before >= 0
            ? before
            : after >= 0
            ? after + 1
            : siblings.length;
        int? leftWitness, rightWitness;
        if (layoutWitness != null) {
          final oldSiblings =
              layoutWitness.values
                  .where(
                    (row) =>
                        row.listId == listId &&
                        row.parentTaskId == parentId &&
                        (parentId != null || row.listGroupId == targetGroup) &&
                        !movingTree.contains(row.id),
                  )
                  .toList()
                ..sort(compareRows);
          final oldAt = beforeSiblingId != null
              ? oldSiblings.indexWhere((r) => r.id == beforeSiblingId)
              : afterSiblingId != null
              ? oldSiblings.indexWhere((r) => r.id == afterSiblingId) + 1
              : oldSiblings.length;
          if (oldAt < 0) return reject('anchor-changed');
          leftWitness = oldAt == 0 ? null : oldSiblings[oldAt - 1].id;
          rightWitness = oldAt == oldSiblings.length
              ? null
              : oldSiblings[oldAt].id;
          if (leftWitness != (at == 0 ? null : siblings[at - 1].id) ||
              rightWitness !=
                  (at == siblings.length ? null : siblings[at].id) ||
              (leftWitness != null && stale(leftWitness)) ||
              (rightWitness != null && stale(rightWitness))) {
            return reject('anchor-changed');
          }
        }
        if (layoutWitness == null &&
            roots.every(
              (row) =>
                  row.parentTaskId == roots.first.parentTaskId &&
                  row.listGroupId == roots.first.listGroupId,
            )) {
          roots.sort(compareRows);
        }
        final realGroup = parentId == null ? targetGroup : null;
        final proposed = [...siblings.take(at), ...roots, ...siblings.skip(at)];
        if (roots.every(
          (row) => row.parentTaskId == parentId && row.listGroupId == realGroup,
        )) {
          final old = [...proposed]..sort(compareRows);
          if (List<int>.generate(
            old.length,
            (i) => i,
          ).every((i) => old[i].id == proposed[i].id)) {
            return reject('unchanged');
          }
        }
        final rank = _checklistInsertionRanks(
          roots: roots,
          siblings: siblings,
          at: at,
          canReorder: (row) =>
              expectedVersions[row.id] == row.version && !stale(row.id),
        );
        if (rank == null) return reject('rank-crowded');
        final movingRoots = roots.map((r) => r.id).toSet();
        final updates = <int, ChecklistOrderPatch>{
          for (final entry in rank.entries)
            if (movingRoots.contains(entry.key) ||
                byId[entry.key]!.siblingOrder != entry.value)
              entry.key: (
                version: byId[entry.key]!.version,
                parentId: movingRoots.contains(entry.key)
                    ? Value(parentId)
                    : const Value.absent(),
                groupId: movingRoots.contains(entry.key)
                    ? Value(realGroup)
                    : const Value.absent(),
                order: entry.value,
              ),
        };
        final marks = <int, ChecklistPlacementMark>{
          for (final entry in updates.entries)
            entry.key: _checklistMark(byId[entry.key]!).withChanges(
              parentId: entry.value.parentId,
              groupId: entry.value.groupId,
              order: entry.value.order,
            ),
        };
        final guards = <int>{
          ?beforeSiblingId,
          ?leftWitness,
          ?rightWitness,
          ...movingTree,
          ?afterSiblingId,
          ...parentPath.map((row) => row.id),
          for (final root in roots)
            ...?lineage(root.id)?.skip(1).map((row) => row.id),
        }..removeAll(marks.keys);
        return _writeChecklistMarks(
          rows: byId,
          changes: marks,
          guardIds: guards,
          count: roots.length,
          canApply: canApply,
        );
      });
    } on Object catch (error) {
      AppLogger.instance.w(
        'checklist placement rejected: ${error.runtimeType}',
        tag: LogTag.db,
      );
      return reject('write-failed');
    }
  }

  /// 清单落点一次提交。并列序值耗尽时可同时重编号；其他行业务字段不变。
  Future<TaskWriteResult> writeChecklistOrder(
    Map<int, ChecklistOrderPatch> updates,
  ) async {
    if (updates.isEmpty) return TaskWriteResult.notFound;
    final verdict = readGuard.checkBatch(
      updates.keys.map((id) => '$id').toList(),
    );
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    final entries = updates.entries.toList(growable: false);
    final result = await _commitSteps(
      planId: _localPlanId(),
      steps: [
        for (var i = 0; i < entries.length; i++)
          TaskCommitStep(
            stepIndex: i,
            operation: 'update',
            baseVersion: entries[i].value.version,
            payload: {
              'id': entries[i].key,
              'siblingOrder': entries[i].value.order,
              if (entries[i].value.parentId.present)
                'parentTaskId': entries[i].value.parentId.value,
              if (entries[i].value.groupId.present)
                'listGroupId': entries[i].value.groupId.value,
            },
          ),
      ],
    );
    return result.ok
        ? TaskWriteResult.success(entries.last.key)
        : TaskWriteResult(ok: false, code: result.wire);
  }

  /// 整段重排（一次给全有序 id，避免逐条改时的顺序竞态）。
  ///
  /// **顺序竞态为什么是真问题**：逐条改顺序时，中途某次写入失败会留下
  /// 一个「部分重排」的列表——用户看到的是两段顺序都不对的列表。
  /// 整段重排在一个事务里写完，失败即全部回滚。
  Future<TaskWriteResult> reorderTasksInLayout(
    int listId,
    List<int> orderedTaskIds,
  ) async {
    final List<String> ids = <String>[
      for (final int id in orderedTaskIds) '$id',
    ];
    final ReadGuardVerdict verdict = readGuard.checkBatch(ids);
    if (!verdict.allowed) {
      return TaskWriteResult(ok: false, code: verdict.code.code);
    }
    // ---- 走域账本（契约 `06:56`、`06:97`）----
    //
    // 整段重排 = N 个 update 步骤，**同一次提交**（保持原「整批原子」语义）。
    // 跳过不存在的 id（原实现是 `continue`）——那不是失败，是「这一条已经
    // 不在这个列表里了」，把它当失败会让整段重排因一条脏数据全废。
    final List<TaskCommitStep> steps = <TaskCommitStep>[];
    int stepIndex = 0;
    for (int i = 0; i < orderedTaskIds.length; i++) {
      final int id = orderedTaskIds[i];
      final TaskRow? existing = await (database.select(
        database.tasks,
      )..where((Tasks t) => t.id.equals(id))).getSingleOrNull();
      if (existing == null) continue;
      steps.add(
        TaskCommitStep(
          stepIndex: stepIndex++,
          operation: 'update',
          payload: <String, Object?>{
            'id': id,
            'listId': listId,
            'sortOrder': i,
            'siblingOrder': i.toDouble(),
          },
          baseVersion: existing.version,
        ),
      );
    }
    if (steps.isEmpty) return TaskWriteResult.success(listId);

    final TaskBatchOutcome result = await _commitSteps(
      planId: _localPlanId(),
      steps: steps,
    );
    if (!result.ok) {
      return TaskWriteResult(ok: false, code: result.wire);
    }
    return TaskWriteResult.success(listId);
  }
}

Map<int, double>? _checklistInsertionRanks({
  required List<TaskRow> roots,
  required List<TaskRow> siblings,
  required int at,
  required bool Function(TaskRow) canReorder,
}) {
  final left = at == 0 ? null : siblings[at - 1].siblingOrder;
  final right = at == siblings.length ? null : siblings[at].siblingOrder;
  // Preserve visible sibling order, rather than pointer selection order.
  Map<int, double>? ranksBetween(
    List<TaskRow> run,
    double? start,
    double? end,
  ) {
    var previous = start;
    final result = <int, double>{};
    for (var i = 0; i < run.length; i++) {
      final double order;
      if (start == null) {
        order = end == null ? i.toDouble() : end - run.length + i;
      } else if (end == null) {
        order = start + i + 1;
      } else {
        order = start + (end - start) * (i + 1) / (run.length + 1);
      }
      if (!order.isFinite ||
          (previous != null && order <= previous) ||
          (end != null && order >= end)) {
        return null;
      }
      result[run[i].id] = order;
      previous = order;
    }
    return result;
  }

  var rank = ranksBetween(roots, left, right);
  if (rank == null && left != null && right != null) {
    // Expand just the affected boundary and only across witnessed
    // rows; dates and filters can hide siblings with the same rank.
    final beforeRun = siblings.take(at).toList();
    final afterRun = siblings.skip(at).toList();
    List<TaskRow> witnessed(Iterable<TaskRow> from) =>
        from.takeWhile(canReorder).toList();
    final leftCandidates = witnessed(beforeRun.reversed);
    final rightCandidates = witnessed(afterRun);
    final limit = leftCandidates.length > rightCandidates.length
        ? leftCandidates.length
        : rightCandidates.length;
    for (var length = 1; length <= limit && rank == null; length++) {
      if (length <= rightCandidates.length) {
        rank = ranksBetween(
          [...roots, ...rightCandidates.take(length)],
          left,
          at + length < siblings.length
              ? siblings[at + length].siblingOrder
              : null,
        );
      }
      if (rank == null && length <= leftCandidates.length) {
        rank = ranksBetween(
          [...leftCandidates.take(length).toList().reversed, ...roots],
          at > length ? siblings[at - length - 1].siblingOrder : null,
          right,
        );
      }
    }
  }
  return rank;
}
