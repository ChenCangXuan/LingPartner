/// 清单视图任务行组件：覆盖分组树节点行（含手势与原位预览）、日程列表行与看板分桶行。
library;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/extensions/context_extension.dart';
import 'checklist_read_row.dart';
import '../../../../core/providers/card_density_provider.dart';
import 'checklist_landing.dart';
import 'checklist_projection.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/checklist_metrics.dart';
import '../../../../core/theme/palette/palette_slots.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/animated_item.dart';
import '../../../../widgets/common/app_animations.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../../widgets/common/selection_segment.dart';
import '../../../../widgets/common/swipe_action_card.dart';
import '../../domain/task_organization.dart';
import '../drag/task_drag_controller.dart';
import '../task_board_dialogs.dart';
import '../task_board_view_model.dart';
import '../task_sheet/panels/task_parent_move_panels.dart'
    show runSavedTaskMoveTarget;
import './checklist_drag_coordinator.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 浮钮移到工具行，页末只留自然呼吸距离。
const double kChecklistBottomClearance = AppSpacing.xl;

/// 日程列表单行（带入场交错动画与左滑删除）。
class ChecklistScheduleTaskRow extends ConsumerWidget {
  const ChecklistScheduleTaskRow({
    super.key,
    required this.task,
    required this.itemIndex,
    required this.selState,
    required this.staggerController,
    required this.staggerComplete,
    required this.viewportAnimatedIndices,
  });

  final Task task;
  final int itemIndex;
  final SelectionModeState selState;
  final AnimationController staggerController;
  final bool staggerComplete;
  final Set<int> viewportAnimatedIndices;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final Widget tile = ChecklistReadRow(
      task: task,
      selection: selState,
      compact: false,
    );

    final Widget recordCard = Padding(
      key: ValueKey<String>('grouped_${task.id}'),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.half,
        AppSpacing.pageMargin,
        AppSpacing.half,
      ),
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: selState.isSelectionMode
            ? tile
            : SwipeActionCard(
                actions: <SwipeAction>[
                  SwipeAction(
                    icon: AppIcons.delete,
                    label: '删除',
                    color: context.colorScheme.error,
                    onTriggered: () =>
                        TaskBoardBatchActions.deleteTask(context, ref, task),
                  ),
                ],
                child: tile,
              ),
      ),
    );

    if (!staggerComplete) {
      return AnimatedItem(
        index: itemIndex,
        animation: staggerController,
        child: recordCard,
      );
    }
    if (viewportAnimatedIndices.contains(itemIndex)) {
      return recordCard;
    }
    viewportAnimatedIndices.add(itemIndex);
    return ViewportFadeItem(child: recordCard);
  }
}

/// 看板分桶单行（带左滑删除与卡片密度适配）。
class ChecklistKanbanTaskRow extends ConsumerWidget {
  const ChecklistKanbanTaskRow({
    super.key,
    required this.task,
    required this.keyStr,
    required this.selState,
    required this.compact,
  });

  final Task task;
  final String keyStr;
  final SelectionModeState selState;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final double itemGap = PaletteShape.of(
      context,
    ).listItemGap.inMilliseconds.toDouble();

    final Widget tile = ChecklistReadRow(
      task: task,
      selection: selState,
      compact: compact,
      quietCompletionMark: true,
    );

    return Padding(
      key: ValueKey<String>(keyStr),
      padding: EdgeInsets.only(
        left: AppSpacing.pageMargin,
        right: AppSpacing.pageMargin,
        bottom: itemGap,
      ),
      child: Semantics(
        container: true,
        explicitChildNodes: true,
        child: selState.isSelectionMode
            ? tile
            : SwipeActionCard(
                actions: <SwipeAction>[
                  SwipeAction(
                    icon: AppIcons.delete,
                    label: '删除',
                    color: context.colorScheme.error,
                    onTriggered: () =>
                        TaskBoardBatchActions.deleteTask(context, ref, task),
                  ),
                ],
                child: tile,
              ),
      ),
    );
  }
}

/// 分组树根节点及其展开子节点（含长按拖拽手势、左滑删除与原位预览）。
class ChecklistOrganizedTreeNode extends ConsumerWidget {
  const ChecklistOrganizedTreeNode({
    super.key,
    required this.node,
    required this.selState,
    required this.viewState,
    required this.selectionSlots,
    required this.coordinator,
    required this.isHostMounted,
    required this.dragEligible,
    this.paper = false,
    this.rootOverview = false,
    this.separate = false,
  });

  final TaskDisplayNode node;
  final SelectionModeState selState;
  final TaskBoardState viewState;
  final Map<int, SelectionSegmentSlot> selectionSlots;
  final ChecklistDragCoordinator coordinator;
  final bool Function() isHostMounted;
  final bool dragEligible;
  final bool paper;
  final bool rootOverview;
  final bool separate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ink = context.tokenColors;
    final branchReading = paper && !rootOverview;
    bool opens(TaskDisplayNode item) =>
        (!rootOverview && !viewState.collapsedNodeIds.contains(item.task.id)) ||
        coordinator.expanded.contains(item.task.id);
    bool isDirect(TaskDisplayNode parent, TaskDisplayNode child) =>
        child.task.parentTaskId == parent.task.id;

    int lastVisibleInBranch(TaskDisplayNode node) {
      while (opens(node)) {
        final next = node.children
            .where((child) => isDirect(node, child))
            .lastOrNull;
        if (next == null) break;
        node = next;
      }
      return node.task.id;
    }

    Widget subtree(
      TaskDisplayNode current, {
      bool hasVisibleParent = false,
      bool hasNextSibling = false,
      List<ChecklistAncestorStem> ancestorStems = const [],
    }) {
      final expanded = opens(current);
      final direct = expanded
          ? current.children
                .where((child) => isDirect(current, child))
                .toList(growable: false)
          : const <TaskDisplayNode>[];
      final opensBranch = direct.isNotEmpty;
      final row = _row(
        context,
        ref,
        current,
        expanded,
        branchReading: branchReading || (paper && hasVisibleParent),
        hasVisibleParent: hasVisibleParent,
        continuesStem: hasNextSibling || opensBranch,
        opensBranch: opensBranch,
        ancestorStems: ancestorStems,
      );
      if (!expanded || current.children.isEmpty) return row;

      // With a following sibling, keep the stroke through the whole subtree.
      // Otherwise its unmarked end belongs to the last displayed descendant.
      final childAncestorStems = <ChecklistAncestorStem>[
        ...ancestorStems,
        if (hasVisibleParent && opensBranch)
          (
            depth: current.depth,
            endAt: hasNextSibling ? null : lastVisibleInBranch(current),
          ),
      ];
      final lastDirectId = direct.lastOrNull?.task.id;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          row,
          for (final child in current.children)
            subtree(
              child,
              hasVisibleParent: isDirect(current, child),
              hasNextSibling:
                  isDirect(current, child) && child.task.id != lastDirectId,
              ancestorStems: isDirect(current, child)
                  ? childAncestorStems
                  : const [],
            ),
        ],
      );
    }

    return Padding(
      key: ValueKey('tree_${node.task.id}'),
      padding: EdgeInsets.symmetric(
        horizontal: paper ? ChecklistMetrics.gutter : AppSpacing.pageMargin,
      ),
      // 细线只分隔同一组内的两棵树。它不占行高，也不切断相邻选区。
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          subtree(node),
          if (paper && separate && !selState.isSelectionMode)
            PositionedDirectional(
              top: 0,
              start: ChecklistMetrics.inset + ChecklistReadRow.dateWidth,
              end: AppSpacing.lg,
              height: AppSpacing.dividerWidth,
              child: IgnorePointer(child: ColoredBox(color: ink.dividerLine)),
            ),
        ],
      ),
    );
  }

  Widget _row(
    BuildContext context,
    WidgetRef ref,
    TaskDisplayNode current,
    bool expanded, {
    required bool branchReading,
    required bool hasVisibleParent,
    required bool continuesStem,
    required bool opensBranch,
    required List<ChecklistAncestorStem> ancestorStems,
  }) {
    final task = current.task;
    final drag = coordinator.drag;
    final movable = Semantics(
      container: true,
      explicitChildNodes: true,
      customSemanticsActions: selState.isSelectionMode
          ? null
          : {
              const CustomSemanticsAction(label: '移动任务'): () {
                runSavedTaskMoveTarget(context, ref, task);
              },
              if (dragEligible)
                for (final entry in const {
                  '上移一位': ChecklistAim.before,
                  '下移一位': ChecklistAim.after,
                  '成为上一项的子任务': ChecklistAim.inside,
                  '提升一级': ChecklistAim.up,
                  '升为独立任务': ChecklistAim.root,
                }.entries)
                  CustomSemanticsAction(label: entry.key): () {
                    coordinator.keyboard(context, ref, task, entry.value);
                  },
            },
      child: ChecklistReadRow(
        key: ValueKey('organized_${task.id}'),
        task: task,
        selection: selState,
        compact: ref.watch(cardDensityProvider)["task"] == CardDensity.compact,
        coordinator: coordinator,
        slot: selectionSlots[task.id] ?? SelectionSegmentSlot.none,
        dragEligible: dragEligible,
        depth: current.depth,
        paper: paper,
        branchReading: branchReading,
        hasVisibleParent: hasVisibleParent,
        continuesStem: continuesStem,
        opensBranch: opensBranch,
        ancestorStems: ancestorStems,
        expanded: expanded,
        expand: current.childCount == 0
            ? null
            : () {
                if (rootOverview) {
                  ref.read(checklistAllLevelsProvider.notifier).showAll(true);
                  if (!ref
                      .read(taskBoardViewModelProvider)
                      .collapsedNodeIds
                      .contains(task.id)) {
                    return;
                  }
                }
                ref
                    .read(taskBoardViewModelProvider.notifier)
                    .toggleNodeCollapsed(task.id);
              },
      ),
    );
    final inner = selState.isSelectionMode
        ? movable
        : SwipeActionCard(
            dragActive: drag.state.phase != TaskDragPhase.idle,
            actions: [
              SwipeAction(
                icon: AppIcons.delete,
                label: '删除',
                color: context.colorScheme.error,
                onTriggered: () =>
                    TaskBoardBatchActions.deleteTask(context, ref, task),
              ),
            ],
            child: movable,
          );
    // 长按后整支留在原来的布局中，连同换行、支线与滚出再出现的下级。
    final moving =
        drag.confirmed &&
        coordinator.press?.movingTree.contains(task.id) == true;
    final child = SizedBox(
      key: coordinator.rowKeyFor(task.id),
      width: double.infinity,
      child: Opacity(opacity: moving ? .25 : 1, child: inner),
    );
    if (!dragEligible) return child;
    return GestureDetector(
      onLongPress: () {},
      excludeFromSemantics: true,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (event) =>
            coordinator.handleRowPointerDown(event, task, ref),
        child: child,
      ),
    );
  }
}
