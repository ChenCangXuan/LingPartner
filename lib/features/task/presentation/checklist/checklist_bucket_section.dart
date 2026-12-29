/// 清单分组树视图与分桶渲染（含分组筛选条、空态提示、落点指示线与拖拽浮层）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../compat/symnex_names.dart' show SymnexErrorReporter;
import '../../../../core/extensions/context_extension.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_error_state.dart';
import '../../../../widgets/common/module_copy.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../../widgets/common/selection_segment.dart';
import '../../domain/task_organization.dart';
import '../drag/task_drag_controller.dart';
import '../../../../core/theme/checklist_metrics.dart';
import '../../../../core/theme/smooth_corner.dart';
import './checklist_drag_shelf.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart';
import '../task_board_chrome.dart';
import '../task_board_filter_bar.dart';
import '../task_board_view_model.dart';
import './checklist_drag_coordinator.dart';
import './checklist_cross_group_view.dart';
import './checklist_task_row.dart';
import './checklist_projection.dart';
import './checklist_toolbar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 清单「分组树」主体视图。
class ChecklistOrganizedBody extends ConsumerWidget {
  const ChecklistOrganizedBody({
    super.key,
    required this.selState,
    required this.viewState,
    required this.coordinator,
    required this.isHostMounted,
  });

  final SelectionModeState selState;
  final TaskBoardState viewState;
  final ChecklistDragCoordinator coordinator;
  final bool Function() isHostMounted;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bucketedAsync = ref.watch(checklistProjectionProvider);
    return bucketedAsync.when(
      loading: () => const TaskBoardSkeleton(showHeading: false),
      error: (Object e, _) => AppErrorState(
        title: ModuleCopy.errorFor('task').title,
        description: SymnexErrorReporter.toUserMessage(e).description,
        onRetry: () => ref.invalidate(taskBoardBucketedProvider),
      ),
      data: (projection) {
        final String activeKey = ref.watch(activeChecklistProvider);
        final int? activeListId = ChecklistSelection.listIdOf(activeKey);
        final AsyncValue<List<TaskListGroup>> groupsAsync = ref.watch(
          activeListGroupsProvider,
        );
        final int? activeGroupId = ref.watch(activeGroupProvider);
        final List<TaskListGroup> groups = activeListId != null
            ? (groupsAsync.value ?? const <TaskListGroup>[])
            : const <TaskListGroup>[];

        final TaskDragController drag = coordinator.drag;
        final showGroup =
            drag.state.isDragging && coordinator.crossGroup == null
            ? coordinator.dragHoverGroupRect
            : null;
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerMove: (e) =>
              coordinator.handleRowPointerMove(e, context, ref, isHostMounted),
          onPointerUp: (e) =>
              coordinator.handleRowPointerUp(e, context, ref, isHostMounted),
          onPointerCancel: coordinator.handleRowPointerCancel,
          child: Stack(
            key: coordinator.dragLayerKey,
            children: <Widget>[
              // Preserve the existing pointer route, but don't let a second
              // finger tick, open or re-scope a row under the carried branch.
              ChecklistDragShelf(
                coordinator: coordinator,
                child: LayoutBuilder(
                  builder: (context, constraints) => Column(
                    children: <Widget>[
                      if (activeListId != null)
                        // A short keyboard viewport can be smaller than the
                        // group strip. Scroll it instead of shrinking its targets.
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: constraints.maxHeight,
                          ),
                          child: SingleChildScrollView(
                            primary: false,
                            child: TaskBoardGroupFilterBar(
                              key: coordinator.dragGroupsKey,
                              activeListId: activeListId,
                              groups: groups,
                              activeGroupId: activeGroupId,
                              onGroupRectsChanged:
                                  coordinator.updateGroupSegmentRects,
                            ),
                          ),
                        ),
                      Expanded(
                        child: SizedBox.expand(
                          key: coordinator.dragContentKey,
                          child: _buildOrganizedBuckets(
                            context,
                            ref,
                            projection: projection,
                            activeGroupId: activeGroupId,
                            isCustomList: activeListId != null,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (drag.state.isDragging && coordinator.crossGroup != null)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ChecklistCrossGroupView(
                      coordinator: coordinator,
                      groups: groups,
                    ),
                  ),
                ),
              if (showGroup != null)
                Positioned.fromRect(
                  rect: showGroup.shift(-coordinator.dragLayerOrigin()),
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: smoothDecoration(
                        color: context.tokenColors.primaryTint1.withValues(
                          alpha: 0.35,
                        ),
                        borderColor: context.tokenColors.primaryText,
                        borderRadius: BorderRadius.circular(
                          context.shape.radiusLg,
                        ),
                      ),
                    ),
                  ),
                ),
              if (drag.confirmed)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ChecklistDragFeedback(coordinator: coordinator),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildOrganizedBuckets(
    BuildContext context,
    WidgetRef ref, {
    required ChecklistProjection projection,
    required int? activeGroupId,
    required bool isCustomList,
  }) {
    final byBucket = projection.organized;
    if (ref.watch(checklistOptionsProvider).status ==
        ChecklistStatus.completed) {
      return ChecklistFlatResult(
        tasks: projection.flatBuckets['completed'] ?? const [],
        title: '已完成',
        selState: selState,
        emptyLabel: '没有符合条件的已完成任务',
      );
    }
    final Map<String, Map<int, SelectionSegmentSlot>> slotsByBucket =
        <String, Map<int, SelectionSegmentSlot>>{
          for (final MapEntry<String, List<TaskDisplayNode>> entry
              in byBucket.entries)
            entry.key: _selectionSlotsForBucket(
              entry.value,
              selState,
              viewState,
              rootOverview: projection.rootOverview,
            ),
        };

    final List<String> orderedKeys = checklistBucketOrder
        .where(byBucket.containsKey)
        .toList(growable: false);

    coordinator.updateVisibleBuckets(
      projection.dragEligible ? byBucket : const {},
      projection.dragEligible ? orderedKeys : const [],
      rootOverview: projection.rootOverview,
    );

    if (orderedKeys.isEmpty) {
      return ListView(
        padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
        children: <Widget>[
          AppEmptyState(
            icon: AppIcons.listTree,
            title: !projection.dragEligible
                ? '没有符合条件的任务'
                : isCustomList && activeGroupId != null
                ? '这个分组还没有任务'
                : '这个清单还没有任务',
            description: !projection.dragEligible
                ? '可以清除筛选后再看。'
                : isCustomList
                ? '点「新建任务」，或从任务详情的「清单与层级」更改归属。'
                : '点「新建任务」添加第一条。',
          ),
        ],
      );
    }

    int completeCount(TaskDisplayNode node) =>
        1 + node.children.fold(0, (sum, child) => sum + completeCount(child));
    final mainCount = byBucket.values.fold(0, (sum, rows) => sum + rows.length);
    final pendingCount = byBucket.values
        .expand((x) => x)
        .fold(0, (sum, node) => sum + completeCount(node));
    int visibleCount(TaskDisplayNode node) =>
        1 +
        (viewState.collapsedNodeIds.contains(node.task.id) &&
                !coordinator.expanded.contains(node.task.id)
            ? 0
            : node.children.fold(0, (sum, child) => sum + visibleCount(child)));
    return ListView(
      controller: coordinator.scroll,
      physics: coordinator.drag.confirmed
          ? const NeverScrollableScrollPhysics()
          : null,
      key: PageStorageKey((ref.watch(activeChecklistProvider), activeGroupId)),
      padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
      children: <Widget>[
        if (isCustomList &&
            projection.dragEligible &&
            !selState.isSelectionMode)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ChecklistMetrics.textMargin,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '$mainCount 件主事项 · $pendingCount 项待办',
                    style: context.textTheme.bodySmall?.copyWith(
                      color: context.tokenColors.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                AppButton(
                  key: const ValueKey('checklist.readingMode'),
                  variant: AppButtonVariant.text,
                  label: projection.rootOverview ? '全部层级' : '主事项一览',
                  onPressed: () {
                    ref
                        .read(checklistAllLevelsProvider.notifier)
                        .showAll(projection.rootOverview);
                    if (coordinator.scroll.hasClients) {
                      coordinator.scroll.jumpTo(0);
                    }
                  },
                ),
              ],
            ),
          ),
        for (final String bucketKey in orderedKeys) ...<Widget>[
          if (!isCustomList || projection.rootOverview)
            ChecklistSectionHeading(
              title: _organizedBucketLabel(bucketKey),
              count: byBucket[bucketKey]!.fold(
                0,
                (sum, item) =>
                    sum +
                    (projection.rootOverview
                        ? completeCount(item)
                        : visibleCount(item)),
              ),
            ),
          for (final (index, node) in byBucket[bucketKey]!.indexed)
            ChecklistOrganizedTreeNode(
              node: node,
              separate: index != 0,
              selState: selState,
              viewState: viewState,
              selectionSlots: slotsByBucket[bucketKey]!,
              coordinator: coordinator,
              isHostMounted: isHostMounted,
              dragEligible: projection.dragEligible,
              // Smart and custom scopes share the same organized reading surface.
              paper: true,
              rootOverview: projection.rootOverview,
            ),
        ],
      ],
    );
  }
}

Map<int, SelectionSegmentSlot> _selectionSlotsForBucket(
  List<TaskDisplayNode> nodes,
  SelectionModeState selState,
  TaskBoardState viewState, {
  bool rootOverview = false,
}) {
  if (!selState.isSelectionMode) return const <int, SelectionSegmentSlot>{};
  final List<Task> visible = <Task>[];
  void walk(TaskDisplayNode node) {
    visible.add(node.task);
    if (rootOverview || viewState.collapsedNodeIds.contains(node.task.id)) {
      return;
    }
    for (final TaskDisplayNode c in node.children) {
      walk(c);
    }
  }

  for (final TaskDisplayNode root in nodes) {
    walk(root);
  }
  final List<SelectionSegmentSlot> slots = SelectionSegmentResolver.resolve(
    orderedVisibleTasks: visible,
    isSelected: (Task t) => selState.isSelected(t.id),
  );
  return <int, SelectionSegmentSlot>{
    for (int i = 0; i < visible.length; i++) visible[i].id: slots[i],
  };
}

String _organizedBucketLabel(String bucketKey) {
  return switch (bucketKey) {
    'overdue' => '逾期',
    'today' => '今日',
    'thisWeek' => '本周内',
    'thisMonth' => '本月内',
    'further' => '更远',
    'unscheduled' => '未排期',
    _ => bucketKey,
  };
}
