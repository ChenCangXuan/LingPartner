part of 'checklist_drag_coordinator.dart';

/// Resolve keyboard equivalents and apply only the witnessed landing.
/// A success is one ledgered action and one matching undo receipt.
extension ChecklistDropActions on ChecklistDragCoordinator {
  Future<void> keyboard(
    BuildContext context,
    WidgetRef ref,
    Task task,
    ChecklistAim action,
  ) async {
    if (_saving || _activePointer != null || _disposed) return;
    final projection = ref.read(checklistProjectionProvider).value;
    if (projection == null ||
        !projection.dragEligible ||
        projection.visible[task.id]?.version != task.version) {
      return;
    }
    _capture(ref, {task.id});
    final witness = press;
    if (witness == null) return;
    int? target;
    if (action == ChecklistAim.before ||
        action == ChecklistAim.after ||
        action == ChecklistAim.inside) {
      final siblings = projection.visible.values
          .where(
            (t) =>
                t.listId == task.listId &&
                t.parentTaskId == task.parentTaskId &&
                (task.parentTaskId != null ||
                    t.listGroupId == task.listGroupId &&
                        projection.dates[t.id] == projection.dates[task.id]),
          )
          .toList();
      final at = siblings.indexWhere((t) => t.id == task.id);
      final next = at + (action == ChecklistAim.after ? 1 : -1);
      if (at < 0 || next < 0 || next >= siblings.length) {
        AppToast.show(context, message: '这边没有同级任务');
        return;
      }
      target = siblings[next].id;
    }
    final hit = witness.destination(action, rowId: target);
    if (!hit.valid) {
      AppToast.show(context, message: hit.note);
      return;
    }
    await commitDrag(
      TaskDragRelease.commit(target: hit.target!, draggedIds: {task.id}),
      context,
      ref,
    );
  }

  Future<void> commitDrag(
    TaskDragRelease release,
    BuildContext context,
    WidgetRef ref, {
    int? explicitGroup,
  }) async {
    final cross = _releasedCross;
    _releasedCross = null;
    if (_saving || !_stillDraggable(ref)) return;
    final groupOnly = explicitGroup != null && cross == null;
    final target = release.commitTarget;
    final witness = press;
    if (target == null || witness == null || witness.corrupt) return;
    final relevant = [
      ...release.draggedIds,
      if (!groupOnly)
        ...[
          target.parentTaskId,
          target.beforeSiblingId,
          target.afterSiblingId,
        ].whereType<int>(),
    ];
    if (relevant.any((id) => !_versions.containsKey(id))) {
      AppToast.show(
        context,
        type: ToastType.warning,
        message: '这个落点已不在当前清单中，请重新拖动。',
      );
      return;
    }
    final listKey = _sourceList;
    final targetListId = ChecklistSelection.listIdOf(listKey ?? '');
    final targetGroupId = cross?.group ?? explicitGroup ?? _expectedGroup;
    final groupName = explicitGroup == null
        ? null
        : ref
              .read(activeListGroupsProvider)
              .value
              ?.where((row) => row.id == explicitGroup)
              .firstOrNull
              ?.name;
    final owner = CompanionProfileStore.activePersonaKey;
    final repo = ref.read(tasksRepositoryProvider);
    final history = ref.read(taskUndoProvider.notifier);
    bool sameScope() =>
        context.mounted &&
        owner == CompanionProfileStore.activePersonaKey &&
        ref.read(activeChecklistProvider) == listKey &&
        identical(repo, ref.read(tasksRepositoryProvider));
    _saving = true;
    final ChecklistPlacementResult result;
    try {
      result = await ref
          .read(taskBoardViewModelProvider.notifier)
          .placeTasksInChecklist(
            ids: witness.roots.map((task) => task.id).toList(),
            parentTaskId: groupOnly ? null : target.parentTaskId,
            beforeSiblingId: groupOnly ? null : target.beforeSiblingId,
            afterSiblingId: groupOnly ? null : target.afterSiblingId,
            targetListId: targetListId,
            targetGroupId: targetGroupId,
            appendToEnd:
                groupOnly ||
                (target.parentTaskId == null &&
                    target.beforeSiblingId == null &&
                    target.afterSiblingId == null),
            layoutWitness: witness.all,
            groupWitness: witness.groups,
            expectedVersions: Map.unmodifiable(_versions),
            canApply: () => sameScope() && _stillDraggable(ref),
          );
    } finally {
      _saving = false;
      press = null;
      _versions = const {};
    }
    if (!context.mounted || !sameScope()) return;
    if (result.moved == 0) {
      final note = switch (result.code) {
        'unchanged' => null,
        'different-list' => '跨清单请打开任务详情，点顶部清单名或「未归入清单」。',
        'invalid-hierarchy' => '不能拖到自己的子任务下，或该父任务已经变化。',
        'hierarchy-too-deep' => '再往下一层会超过清单层级上限。',
        'rank-crowded' => '当前位置还有未显示的同级任务，请展开或换一个落点。',
        'missing-list' || 'missing-group' => '目标清单或分组已不存在，没有移动任务。',
        'different-group' => '选中的任务不在同一组，请明确指定目标组。',
        'anchor-changed' ||
        'anchor-missing' ||
        'source-changed' ||
        'version-conflict' => '任务或落点已变化，没有移动。请重新拖动。',
        _ => '移动没有保存，请再试一次。',
      };
      final id = release.draggedIds.length == 1
          ? release.draggedIds.single
          : null;
      final task = result.code == 'different-list' && id != null
          ? ref.read(checklistProjectionProvider).value?.visible[id]
          : null;
      if (note != null) {
        AppToast.show(
          context,
          type: ToastType.warning,
          message: note,
          actionLabel: task == null ? null : '移动任务',
          onAction: task == null
              ? null
              : () {
                  if (context.mounted &&
                      owner == CompanionProfileStore.activePersonaKey &&
                      identical(repo, ref.read(tasksRepositoryProvider))) {
                    runSavedTaskMoveTarget(context, ref, task);
                  }
                },
        );
      }
      AppLogger.instance.d('清单移动未提交：${result.code}', tag: LogTag.ui);
      return;
    }
    final receipt = result.receipt;
    if (receipt == null ||
        owner != CompanionProfileStore.activePersonaKey ||
        !identical(repo, ref.read(tasksRepositoryProvider))) {
      return;
    }
    history.record(
      TaskMoveUndo(
        receipt: receipt,
        repo: repo,
        owner: owner,
        actionId: receipt.id,
      ),
    );
    // 滚动和取消拖动都保留上一次跨组撤销，下一次移动保存后才替换。
    crossResult = null;
    settled = witness.movingTree;
    _settle?.cancel();
    _settle = Timer(const Duration(milliseconds: 950), () {
      settled = const {};
      if (!_disposed) onStateChanged();
    });
    if (!_disposed) onStateChanged();
    if (cross != null) {
      _showCrossDestination(
        context,
        ref,
        cross,
        witness,
        target,
        witness.roots.first.id,
        () => history.undo(placementId: receipt.id),
        sameScope,
      );
      return;
    }
    if (target.parentTaskId case final id?) {
      if (ref.read(taskBoardViewModelProvider).collapsedNodeIds.contains(id)) {
        ref.read(taskBoardViewModelProvider.notifier).toggleNodeCollapsed(id);
      }
    }
    final suffix = groupName == null ? '' : '到「$groupName」末尾';
    AppToast.show(
      context,
      message: result.moved == 1
          ? '已移动$suffix'
          : '已移动 ${result.moved} 项$suffix',
      replaceVisibleFor: history,
      actionLabel: '撤销本次',
      onAction: () async {
        final restored = await history.undo(placementId: receipt.id);
        if (!context.mounted) return;
        AppToast.show(
          context,
          type: restored ? ToastType.success : ToastType.warning,
          message: restored ? '已撤销本次移动' : '任务或操作顺序已变化，没有撤销。',
        );
      },
    );
  }
}
