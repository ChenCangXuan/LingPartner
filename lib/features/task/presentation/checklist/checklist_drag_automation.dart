/// 清单视图自动化委托执行器（供 `ClassicChecklistViewState` 薄转发调用）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/providers/repository_providers.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../../widgets/common/swipe_action_card.dart';
import '../drag/task_drag_controller.dart';
import '../drag/task_drag_solver.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart';
import './checklist_drag_coordinator.dart';

/// 承接 `ChecklistAutomationPort` 与 `ChecklistDragHoldPort` 在清单视图内的真实执行逻辑。
class ChecklistDragAutomationRunner {
  const ChecklistDragAutomationRunner({
    required this.coordinator,
    required this.ref,
    required this.readContext,
    required this.isMounted,
    required this.requestRebuild,
  });

  final ChecklistDragCoordinator coordinator;
  final WidgetRef ref;
  final BuildContext Function() readContext;
  final bool Function() isMounted;
  final VoidCallback requestRebuild;

  Map<String, dynamic> snapshot({required bool drawerOpen}) {
    final String activeKey = ref.read(activeChecklistProvider);
    final int? groupId = ref.read(activeGroupProvider);
    final List<TaskListGroup> groups =
        ref.read(activeListGroupsProvider).value ?? const <TaskListGroup>[];

    final ({List<TaskRowGeometry> geometries, List<int> groupIds})? visible =
        coordinator.organizedVisibleSnapshot(ref);
    final List<int> visibleIds = visible == null
        ? const <int>[]
        : <int>[for (final TaskRowGeometry g in visible.geometries) g.taskId];

    final TaskDragController drag = coordinator.drag;
    return <String, dynamic>{
      'activeListId': ChecklistSelection.listIdOf(activeKey),
      'activeSmartListId': ChecklistSelection.isSmart(activeKey)
          ? ChecklistSelection.smartIdOf(activeKey)
          : null,
      'activeGroupKey': groupId,
      'drawerOpen': drawerOpen,
      'taskCount': visibleIds.length,
      'groupNames': <String>[for (final TaskListGroup g in groups) g.name],
      'visibleTaskIds': visibleIds,
      'dragPhase': drag.state.phase.name,
      'draggingIds': <int>[...drag.state.draggedIds],
      'depthDelta': drag.depthDelta,
      'depthLabel': drag.state.target?.depthLabel,
      'swipeExpandedCount': SwipeActionCard.expandedCount,
    };
  }

  Map<String, dynamic> switchGroup(String groupId) {
    if (groupId == 'all') {
      ref.read(activeGroupProvider.notifier).select(null);
      return <String, dynamic>{'ok': true, 'activeGroupKey': null};
    }
    final int? gid = int.tryParse(groupId);
    if (gid == null) {
      return <String, dynamic>{'ok': false, 'code': 'bad_group_id'};
    }
    ref.read(activeGroupProvider.notifier).select(gid);
    return <String, dynamic>{'ok': true, 'activeGroupKey': gid};
  }

  Future<Map<String, dynamic>> dragTask({
    required int taskId,
    required Offset from,
    required Offset to,
  }) async {
    final ({List<TaskRowGeometry> geometries, List<int> groupIds})? visible =
        coordinator.organizedVisibleSnapshot(ref);
    if (visible == null) {
      return <String, dynamic>{'ok': false, 'code': 'not_organized_view'};
    }
    TaskRowGeometry? geo;
    for (final TaskRowGeometry g in visible.geometries) {
      if (g.taskId == taskId) {
        geo = g;
        break;
      }
    }
    if (geo == null) {
      return <String, dynamic>{'ok': false, 'code': 'task_not_visible'};
    }

    final double contentLeft = coordinator.dragContentLeft;
    final double contentRight = coordinator.dragContentRight(readContext());

    final TasksRepository repo = ref.read(tasksRepositoryProvider);
    final TaskRow? before = await repo.getById(taskId);
    if (!isMounted() || !identical(repo, ref.read(tasksRepositoryProvider))) {
      return <String, dynamic>{'ok': false, 'code': 'scope_changed'};
    }
    if (before == null) {
      return <String, dynamic>{'ok': false, 'code': 'task_not_found'};
    }
    final int? beforeGroup = before.listGroupId;
    final int? beforeParent = before.parentTaskId;
    final int beforeSort = before.sortOrder;
    final double beforeSibling = before.siblingOrder;

    const int pointer = 525252;
    final SelectionModeState sel = ref.read(
      selectionModeProvider('task_board'),
    );
    final TaskDragController drag = coordinator.drag;
    drag.onPointerDown(
      from,
      pointer: pointer,
      taskId: taskId,
      title: before.title.isEmpty ? '未命名任务' : before.title,
      existingSelection: sel.selectedIds,
      isSelectionMode: sel.isSelectionMode,
    );
    coordinator.capturePressWitnesses(ref, pointer);
    drag.forceLongPressedForAutomation();

    const int steps = 4;
    for (int i = 1; i <= steps; i++) {
      final Offset at = Offset.lerp(from, to, i / steps)!;
      drag.onPointerMove(
        at,
        pointer: pointer,
        rows: visible.geometries,
        contentLeft: contentLeft,
        contentRight: contentRight,
      );
    }
    coordinator.trackGroupHover(to);
    final Map<String, Object?> diag = <String, Object?>{
      'phaseBeforeRelease': drag.state.phase.name,
      'targetBeforeRelease': drag.state.target == null
          ? null
          : <String, Object?>{
              'parentTaskId': drag.state.target!.parentTaskId,
              'insertIndex': drag.state.target!.insertIndex,
            },
      'originalInsertIndex': drag.state.originalInsertIndex,
      'originalParentTaskId': drag.state.originalParentTaskId,
      'visibleRowCount': visible.geometries.length,
      'contentLeft': contentLeft,
      'contentRight': contentRight,
      'pointerTo': <double>[to.dx, to.dy],
    };
    final (release, group) = coordinator.resolveDropAt(
      pointer,
      to,
      readContext(),
      ref,
    );
    if (release.shouldCommit && isMounted()) {
      await coordinator.commitDrag(
        release,
        readContext(),
        ref,
        explicitGroup: group,
      );
    }

    final TaskRow? after = await repo.getById(taskId);
    final int? afterGroup = after?.listGroupId;
    final int? afterParent = after?.parentTaskId;
    final int afterSort = after?.sortOrder ?? beforeSort;
    final double afterSibling = after?.siblingOrder ?? beforeSibling;

    final bool groupChanged = afterGroup != beforeGroup;
    final bool parentChanged = afterParent != beforeParent;
    final bool orderChanged =
        afterSort != beforeSort || afterSibling != beforeSibling;

    return <String, dynamic>{
      'ok': true,
      'diag': diag,
      'shouldCommit': release.shouldCommit,
      'committed': groupChanged || parentChanged || orderChanged,
      'before': <String, dynamic>{
        'groupId': beforeGroup,
        'parentTaskId': beforeParent,
        'sortOrder': beforeSort,
        'siblingOrder': beforeSibling,
      },
      'after': <String, dynamic>{
        'groupId': afterGroup,
        'parentTaskId': afterParent,
        'sortOrder': afterSort,
        'siblingOrder': afterSibling,
      },
    };
  }

  Future<Map<String, dynamic>> dragHold({
    required int taskId,
    required Offset from,
    required Offset to,
  }) async {
    final ({List<TaskRowGeometry> geometries, List<int> groupIds})? visible =
        coordinator.organizedVisibleSnapshot(ref);
    if (visible == null) {
      return <String, dynamic>{'ok': false, 'code': 'not_organized_view'};
    }
    TaskRowGeometry? geo;
    for (final TaskRowGeometry g in visible.geometries) {
      if (g.taskId == taskId) {
        geo = g;
        break;
      }
    }
    if (geo == null) {
      return <String, dynamic>{'ok': false, 'code': 'task_not_visible'};
    }

    final double contentLeft = coordinator.dragContentLeft;
    final double contentRight = coordinator.dragContentRight(readContext());

    final TasksRepository repo = ref.read(tasksRepositoryProvider);
    final TaskRow? row = await repo.getById(taskId);
    if (!isMounted() || !identical(repo, ref.read(tasksRepositoryProvider))) {
      return <String, dynamic>{'ok': false, 'code': 'scope_changed'};
    }
    if (row == null) {
      return <String, dynamic>{'ok': false, 'code': 'task_not_found'};
    }

    const int pointer = 636363;
    final SelectionModeState sel = ref.read(
      selectionModeProvider('task_board'),
    );
    final TaskDragController drag = coordinator.drag;
    drag.onPointerDown(
      from,
      pointer: pointer,
      taskId: taskId,
      title: row.title.isEmpty ? '未命名任务' : row.title,
      existingSelection: sel.selectedIds,
      isSelectionMode: sel.isSelectionMode,
    );
    coordinator.capturePressWitnesses(ref, pointer);
    drag.forceLongPressedForAutomation();
    const int steps = 4;
    for (int i = 1; i <= steps; i++) {
      final Offset at = Offset.lerp(from, to, i / steps)!;
      drag.onPointerMove(
        at,
        pointer: pointer,
        rows: visible.geometries,
        contentLeft: contentLeft,
        contentRight: contentRight,
      );
    }
    coordinator.trackGroupHover(to);
    requestRebuild();
    final TaskDragState st = drag.state;
    return <String, dynamic>{
      'ok': true,
      'phase': st.phase.name,
      'target': st.target == null
          ? null
          : <String, Object?>{
              'parentTaskId': st.target!.parentTaskId,
              'insertIndex': st.target!.insertIndex,
            },
      'ghostAnchor': <double>[st.ghostAnchor.dx, st.ghostAnchor.dy],
      'ghostLabel': st.ghostLabel,
      'draggingIds': <int>[...st.draggedIds],
      'groupHover': coordinator.dragHoverGroupId,
      'depthDelta': drag.depthDelta,
      'targetDepth': st.target?.depth,
      'targetDepthLabel': st.target?.depthLabel,
    };
  }

  Future<Map<String, dynamic>> dragRelease() async {
    final TaskDragController drag = coordinator.drag;
    final TaskDragState st = drag.state;
    if (st.phase == TaskDragPhase.idle) {
      return <String, dynamic>{'ok': false, 'code': 'not_holding'};
    }
    final int? taskId = st.primaryTaskId;
    if (taskId == null) {
      return <String, dynamic>{'ok': false, 'code': 'no_primary'};
    }
    final TasksRepository repo = ref.read(tasksRepositoryProvider);
    final TaskRow? before = await repo.getById(taskId);
    if (!isMounted() || !identical(repo, ref.read(tasksRepositoryProvider))) {
      return <String, dynamic>{'ok': false, 'code': 'scope_changed'};
    }
    final int? beforeGroup = before?.listGroupId;
    final int? beforeParent = before?.parentTaskId;
    final int beforeSort = before?.sortOrder ?? 0;
    final double beforeSibling = before?.siblingOrder ?? 0;

    final (release, group) = coordinator.resolveDropAt(
      636363,
      st.ghostAnchor +
          const Offset(
            TaskDragController.ghostHalfWidth,
            TaskDragController.ghostLift,
          ),
      readContext(),
      ref,
    );
    if (release.shouldCommit && isMounted()) {
      await coordinator.commitDrag(
        release,
        readContext(),
        ref,
        explicitGroup: group,
      );
    }

    final TaskRow? after = await repo.getById(taskId);
    return <String, dynamic>{
      'ok': true,
      'shouldCommit': release.shouldCommit,
      'committed':
          after?.listGroupId != beforeGroup ||
          after?.parentTaskId != beforeParent ||
          (after?.sortOrder ?? 0) != beforeSort ||
          (after?.siblingOrder ?? 0) != beforeSibling,
      'before': <String, dynamic>{
        'groupId': beforeGroup,
        'parentTaskId': beforeParent,
        'sortOrder': beforeSort,
        'siblingOrder': beforeSibling,
      },
      'after': <String, dynamic>{
        'groupId': after?.listGroupId,
        'parentTaskId': after?.parentTaskId,
        'sortOrder': after?.sortOrder,
        'siblingOrder': after?.siblingOrder,
      },
    };
  }
}
