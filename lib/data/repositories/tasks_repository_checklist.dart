part of 'tasks_repository_adapter.dart';

extension ChecklistTaskPlacement on TasksRepository {
  Future<ChecklistRemovalReceipt?> removeChecklistTasks({
    required Map<int, TaskRow> confirmed,
    required Set<int> ids,
    required bool promote,
    required bool Function() active,
  }) => _inner.removeChecklistTasks(
    confirmed: confirmed,
    ids: ids,
    promote: promote,
    active: active,
  );
  Future<ChecklistRemovalReceipt?> reverseChecklistRemoval(
    ChecklistRemovalReceipt receipt, {
    required bool Function() active,
  }) => _inner.reverseChecklistRemoval(receipt, active: active);

  int get checklistStructureRevision => _inner.checklistStructureRevision;

  Future<bool> restoreLegacyChecklistSnapshot(
    TaskUndoRestoreSnapshot snapshot, {
    required int expectedRevision,
    required bool Function() active,
  }) => db.transaction(() async {
    if (expectedRevision != checklistStructureRevision || !active()) {
      return false;
    }
    await restoreTaskSnapshot(snapshot);
    return true;
  });

  Future<ChecklistTransferPreview?> previewChecklistTransfer({
    required int taskId,
    required int version,
    required int? list,
    required int? group,
    int? parent,
  }) => _inner.previewChecklistTransfer(
    taskId: taskId,
    version: version,
    list: list,
    group: group,
    parent: parent,
  );

  Future<ChecklistPlacementResult> confirmChecklistTransfer(
    ChecklistTransferPreview preview, {
    bool Function()? canApply,
  }) => _inner.confirmChecklistTransfer(preview, canApply: canApply);

  Future<ChecklistMoveReceipt?> reverseChecklistPlacement(
    ChecklistMoveReceipt receipt, {
    bool Function()? canApply,
  }) => _inner.reverseChecklistPlacement(receipt, canApply: canApply);

  Future<ChecklistPlacementResult> placeChecklistTasks({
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
  }) => _inner.placeWithinChecklist(
    ids: ids,
    parentId: parentId,
    expectedListId: expectedListId,
    groupId: groupId,
    clearGroup: clearGroup,
    beforeSiblingId: beforeSiblingId,
    afterSiblingId: afterSiblingId,
    appendToEnd: appendToEnd,
    expectedVersions: expectedVersions,
    layoutWitness: layoutWitness,
    groupWitness: groupWitness,
    canApply: canApply,
  );

  Future<bool> placeFromChecklist({
    required TaskRow task,
    required int? parentId,
    required int? groupId,
    required double order,
    required Map<TaskRow, double> extraRanks,
  }) async {
    final id = task.id;
    final current = await _inner.readTask(id);
    if (current == null ||
        current.deletedAt != null ||
        current.version != task.version) {
      return false;
    }
    if (parentId == null && groupId != null) {
      final list = current.listId;
      if (list == null ||
          !(await _inner.queryGroups(
            list,
          )).any((group) => group.id == groupId)) {
        return false;
      }
    }
    final updates = <int, ChecklistOrderPatch>{
      for (final entry in extraRanks.entries)
        if (entry.key.siblingOrder != entry.value)
          entry.key.id: (
            version: entry.key.version,
            parentId: const Value.absent(),
            groupId: const Value.absent(),
            order: entry.value,
          ),
      id: (
        version: task.version,
        parentId: Value(parentId),
        groupId: Value(groupId),
        order: order,
      ),
    };
    for (final other in updates.keys) {
      if (other != id) await _inner.readTask(other);
    }
    return (await _inner.writeChecklistOrder(updates)).ok;
  }
}
