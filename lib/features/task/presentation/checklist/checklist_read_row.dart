import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../core/theme/checklist_metrics.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../../widgets/common/selection_segment.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart'
    show activeChecklistProvider, activeGroupProvider;
import '../task_board_dialogs.dart';
import '../task_sheet/task_sheet.dart';
import 'checklist_drag_coordinator.dart';
import 'checklist_landing.dart';
import 'checklist_projection.dart';
import 'checklist_tree_row.dart';
export 'checklist_tree_row.dart';

class ChecklistReadRow extends ConsumerWidget {
  static const double dateWidth = ChecklistMetrics.dateLane;

  const ChecklistReadRow({
    super.key,
    required this.task,
    required this.selection,
    this.coordinator,
    this.dragEligible = false,
    this.expanded = false,
    this.expand,
    this.slot = SelectionSegmentSlot.none,
    this.depth = 0,
    this.compact = false,
    this.paper = false,
    this.quietCompletionMark = false,
    this.branchReading = false,
    this.hasVisibleParent = false,
    this.continuesStem = false,
    this.opensBranch = false,
    this.ancestorStems = const [],
  });
  final Task task;
  final SelectionModeState selection;
  final ChecklistDragCoordinator? coordinator;
  final bool dragEligible, expanded, compact, paper, branchReading;
  final bool quietCompletionMark;
  final bool hasVisibleParent, continuesStem, opensBranch;
  final List<ChecklistAncestorStem> ancestorStems;
  final VoidCallback? expand;
  final SelectionSegmentSlot slot;
  final int depth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final projection = ref.watch(checklistProjectionProvider).value;
    final lists = ref.watch(taskListNamesProvider).value;
    final groups = ref.watch(taskGroupNamesProvider).value;
    final active = selection.isSelectionMode;
    final selected = selection.isSelected(task.id);
    final parent = projection?.all[task.parentTaskId];
    final trueDepth = projection?.depths[task.id] ?? depth;
    final ambiguous = projection?.ambiguous.contains(task.id) ?? false;
    final String? source = ambiguous
        ? [
            lists?[task.listId] ??
                (task.listId == null ? '收集箱' : '清单 ${task.listId}'),
            ?groups?[projection?.originGroups[task.id]],
            if (parent != null) parent.title,
            '#${task.id}',
          ].join(' · ')
        : null;
    // Retain a real parent hint when projection removed it. Do not promote
    // the next visible row to a parent or label ordinary branches by level.
    final projectedWithoutParent =
        coordinator != null &&
        (trueDepth != depth ||
            branchReading && task.parentTaskId != null && !hasVisibleParent);
    final hierarchy =
        projectedWithoutParent || !branchReading && !paper && trueDepth > 3
        ? '第 ${trueDepth + 1} 层 · 上级 ${parent?.title ?? "未显示"}'
        : null;
    // 计数包含已完成的直属子项。只有当前能展开的行才显示数字和箭头。
    final today = ref.watch(logicalTodayProvider);
    final list = ChecklistSelection.listIdOf(
      ref.watch(activeChecklistProvider),
    );
    final group = ref.watch(activeGroupProvider);
    final groupId = projection?.originGroups[task.id] ?? task.listGroupId;
    final String? rootGroup =
        ambiguous || (hasVisibleParent && !projectedWithoutParent)
        ? null
        : list == null
        ? (lists?[task.listId])
        : group == null
        ? (groups?[groupId])
        : null;
    final drag = coordinator?.drag;
    final dragging = drag?.state.isDragging == true;
    final landing = coordinator?.landing;
    final onTarget = dragging && landing?.rowId == task.id;
    final entered =
        dragging &&
        landing?.aim == ChecklistAim.inside &&
        landing?.rowId == task.id;
    final focused = dragging && landing?.target?.parentTaskId == task.id;
    final held =
        drag?.state.isLongPressed == true &&
        drag?.state.primaryTaskId == task.id;
    final highlighted =
        held || focused || coordinator?.settled.contains(task.id) == true;
    final extra = [?hierarchy, ?source].join(' · ');
    void choose() {
      final notifier = ref.read(selectionModeProvider('task_board').notifier);
      if (active) {
        notifier.toggleSelection(task.id);
      } else {
        notifier.enterSelectionModeWith(task.id);
      }
    }

    void toggle() {
      if (active) {
        choose();
        return;
      }
      TaskBoardBatchActions.checklistToggle(context, ref, task);
    }

    void open() {
      if (active) {
        choose();
        return;
      }
      showTaskSheet(context, ref, task.id);
    }

    final row = ChecklistTreeRow(
      task: task,
      today: today,
      open: open,
      choose: choose,
      toggle: toggle,
      parent: parent,
      isOverdue: projection == null || !projection.dates.containsKey(task.id)
          ? null
          : projection.dates[task.id] == 'overdue',
      selected: selected,
      active: active,
      onTarget: onTarget,
      entered: entered,
      highlighted: highlighted,
      extra: extra,
      rootGroup: rootGroup,
      projectedWithoutParent: projectedWithoutParent,
      trueDepth: trueDepth,
      dragEligible: dragEligible,
      expanded: expanded,
      expand: expand,
      slot: slot,
      depth: depth,
      compact: compact,
      paper: paper,
      quietCompletionMark: quietCompletionMark,
      branchReading: branchReading,
      hasVisibleParent: hasVisibleParent,
      continuesStem: continuesStem,
      opensBranch: opensBranch,
      ancestorStems: ancestorStems,
    );
    if (!dragEligible || active || coordinator == null) return row;
    void move(ChecklistAim aim) =>
        coordinator!.keyboard(context, ref, task, aim);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () =>
            move(ChecklistAim.before),
        const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () =>
            move(ChecklistAim.after),
        const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): () =>
            move(ChecklistAim.up),
        const SingleActivator(LogicalKeyboardKey.arrowRight, alt: true): () =>
            move(ChecklistAim.inside),
      },
      child: row,
    );
  }
}
