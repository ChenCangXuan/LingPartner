/// 清单「日程列表」与「看板分桶」主体视图。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../compat/symnex_names.dart' show SymnexErrorReporter;
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/providers/card_density_provider.dart';
import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_error_state.dart';
import '../../../../widgets/common/module_copy.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../task_board_chrome.dart';
import '../task_board_filter_bar.dart';
import '../task_board_view_model.dart';
import './checklist_task_row.dart';
import './checklist_projection.dart';
import './checklist_toolbar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 清单「日程列表」主体视图。
class ChecklistScheduleBody extends ConsumerWidget {
  const ChecklistScheduleBody({
    super.key,
    required this.selState,
    required this.staggerController,
    required this.staggerComplete,
    required this.viewportAnimatedIndices,
    required this.onEnsureAnimated,
  });

  final SelectionModeState selState;
  final AnimationController staggerController;
  final bool staggerComplete;
  final Set<int> viewportAnimatedIndices;
  final void Function(BuildContext context) onEnsureAnimated;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final asyncData = ref.watch(checklistProjectionProvider);
    return asyncData.when(
      loading: () => const TaskBoardSkeleton(showHeading: false),
      error: (Object e, _) => AppErrorState(
        title: ModuleCopy.errorFor('task').title,
        description: SymnexErrorReporter.toUserMessage(e).description,
        onRetry: () => ref.invalidate(taskBoardBucketedProvider),
      ),
      data: (projection) {
        final grouped = projection.flatBuckets;
        if (grouped.isEmpty) {
          return ListView(
            padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
            children: <Widget>[
              AppEmptyState(
                icon: AppIcons.listChecks,
                title: ModuleCopy.emptyFor('task').title,
                description: '这个时间范围里还没有任务',
              ),
            ],
          );
        }
        return _buildGroupedTaskList(context, ref, grouped);
      },
    );
  }

  Widget _buildGroupedTaskList(
    BuildContext context,
    WidgetRef ref,
    Map<String, List<Task>> grouped,
  ) {
    onEnsureAnimated(context);

    final DateTime logicalToday = ref.watch(logicalTodayProvider);
    final Map<String, int> groupStartIndices = <String, int>{};
    int globalIndex = 0;
    for (final MapEntry<String, List<Task>> entry in grouped.entries) {
      groupStartIndices[entry.key] = globalIndex;
      globalIndex += entry.value.length;
    }

    return CustomScrollView(
      key: const PageStorageKey('checklist.schedule'),
      slivers: <Widget>[
        for (final MapEntry<String, List<Task>> entry
            in grouped.entries) ...<Widget>[
          SliverToBoxAdapter(
            child: ChecklistSectionHeading(
              title: entry.key == '未安排日期'
                  ? '未排期'
                  : TaskBoardViewModel.formatDateLabel(
                      entry.key,
                      logicalToday: logicalToday,
                    ),
              count: entry.value.length,
            ),
          ),
          SliverList(
            delegate: SliverChildBuilderDelegate((
              BuildContext context,
              int index,
            ) {
              return ChecklistScheduleTaskRow(
                task: entry.value[index],
                itemIndex: groupStartIndices[entry.key]! + index,
                selState: selState,
                staggerController: staggerController,
                staggerComplete: staggerComplete,
                viewportAnimatedIndices: viewportAnimatedIndices,
              );
            }, childCount: entry.value.length),
          ),
        ],
        const SliverToBoxAdapter(
          child: SizedBox(height: kChecklistBottomClearance),
        ),
      ],
    );
  }
}

/// 清单「看板分桶」主体视图。
class ChecklistKanbanBody extends ConsumerWidget {
  const ChecklistKanbanBody({
    super.key,
    required this.selState,
    required this.viewState,
    required this.scrollController,
    required this.showAllCompleted,
  });

  final SelectionModeState selState;
  final TaskBoardState viewState;
  final ScrollController scrollController;
  final bool showAllCompleted;


  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final projected = ref.watch(checklistProjectionProvider);
    return Column(
      children: <Widget>[
        TaskBoardKanbanBucketBar(
          bucketedAsync: projected.whenData((value) => value.bucketChoices),
          completedLabel: showAllCompleted ? "已完成" : "本周完成",
          viewState: viewState,
          scrollController: scrollController,
        ),
        Expanded(child: _buildBucketedBody(context, ref, projected)),
      ],
    );
  }

  Widget _buildBucketedBody(
    BuildContext context,
    WidgetRef ref,
    AsyncValue<ChecklistProjection> asyncData,
  ) {
    return asyncData.when(
      loading: () => const TaskBoardSkeleton(showHeading: false),
      error: (Object e, _) => AppErrorState(
        title: ModuleCopy.errorFor('task').title,
        description: SymnexErrorReporter.toUserMessage(e).description,
        onRetry: () => ref.invalidate(taskBoardBucketedProvider),
      ),
      data: (projection) {
        final isCompact =
            ref.watch(cardDensityProvider)['task'] == CardDensity.compact;
        final logicalToday = ref.watch(logicalTodayProvider);
        final filteredBucketed = projection.flatBuckets;
        final bool allEmpty = filteredBucketed.values.every(
          (List<Task> list) => list.isEmpty,
        );
        if (allEmpty) {
          return ListView(
            padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
            children: <Widget>[
              AppEmptyState(
                icon: AppIcons.listChecks,
                title: ModuleCopy.emptyFor('task').title,
                description: '可以清除筛选，或点「新建任务」。',
              ),
            ],
          );
        }
        return LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final bool isWide =
                viewState.selectedBucket == null &&
                constraints.maxWidth >= PartnerTheme.breakpointCompact;
            if (isWide) {
              return Column(
                children: <Widget>[
                  Expanded(
                    child: _buildBucketedTwoColumn(
                      context,
                      ref,
                      filteredBucketed,
                      logicalToday: logicalToday,
                      compact: isCompact,
                    ),
                  ),
                ],
              );
            }
            return CustomScrollView(
              key: const PageStorageKey('checklist.kanban'),
              controller: scrollController,
              slivers: <Widget>[
                for (final _BucketSpec spec in _bucketSpecs(
                  context,
                  logicalToday,
                ))
                  SliverToBoxAdapter(
                    child: _buildBucket(
                      context,
                      ref,
                      title: spec.title,
                      tasks: filteredBucketed[spec.key] ?? const <Task>[],
                      color: spec.color,
                      bucketKey: spec.key,
                      compact: isCompact,
                    ),
                  ),
                const SliverToBoxAdapter(
                  child: SizedBox(height: kChecklistBottomClearance),
                ),
              ],
            );
          },
        );
      },
    );
  }

  List<_BucketSpec> _bucketSpecs(BuildContext context, DateTime logicalToday) {
    return <_BucketSpec>[
      _BucketSpec('overdue', '逾期', context.colorScheme.error),
      _BucketSpec(
        'today',
        '${logicalToday.month}月${logicalToday.day}日 '
        '${LogicalDay.weekdayLabel(logicalToday.weekday)}',
        context.tokenColors.textPrimary,
      ),
      _BucketSpec(
        'thisWeek',
        kanbanRemainingWeekLabel,
        context.tokenColors.textPrimary,
      ),
      _BucketSpec('thisMonth', '本月内', context.tokenColors.textPrimary),
      _BucketSpec('further', '更远', context.tokenColors.textPrimary),
      _BucketSpec('unscheduled', '未排期', context.tokenColors.textTertiary),
      _BucketSpec(
        'completedThisWeek',
        showAllCompleted ? '已完成' : '本周完成',
        context.tokenColors.textPrimary,
      ),
    ];
  }

  Widget _buildBucketedTwoColumn(
    BuildContext context,
    WidgetRef ref,
    Map<String, List<Task>> filteredBucketed, {
    required DateTime logicalToday,
    bool compact = false,
  }) {
    final List<_BucketSpec> specs = _bucketSpecs(context, logicalToday);
    final List<_BucketSpec> leftSpecs = specs.sublist(0, 5);
    final List<_BucketSpec> rightSpecs = specs.sublist(5);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
            child: Column(
              children: <Widget>[
                for (final _BucketSpec spec in leftSpecs)
                  _buildBucket(
                    context,
                    ref,
                    title: spec.title,
                    tasks: filteredBucketed[spec.key] ?? const <Task>[],
                    color: spec.color,
                    bucketKey: spec.key,
                    compact: compact,
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(width: PartnerTheme.sectionGap),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
            child: Column(
              children: <Widget>[
                for (final _BucketSpec spec in rightSpecs)
                  _buildBucket(
                    context,
                    ref,
                    title: spec.title,
                    tasks: filteredBucketed[spec.key] ?? const <Task>[],
                    color: spec.color,
                    bucketKey: spec.key,
                    compact: compact,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBucket(
    BuildContext context,
    WidgetRef ref, {
    required String title,
    required List<Task> tasks,
    required Color color,
    required String bucketKey,
    required bool compact,
  }) {
    if (tasks.isEmpty) return const SizedBox.shrink();
    final bool isCollapsed = viewState.collapsedBuckets.contains(bucketKey);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        TaskBoardBucketHeader(
          key: ValueKey('checklist.kanban.fold.$bucketKey'),
          title: title,
          count: tasks.length,
          color: color,
          isCollapsed: isCollapsed,
          isCurrentScope: viewState.selectedBucket == bucketKey,
          onToggle: () {
            ref
                .read(taskBoardViewModelProvider.notifier)
                .toggleBucket(bucketKey);
          },
        ),
        ClipRect(
          child: AnimatedSize(
            duration: PartnerTheme.medium,
            reverseDuration: PartnerTheme.normal,
            curve: PartnerTheme.curveEaseOut,
            alignment: Alignment.topCenter,
            child: isCollapsed
                ? const SizedBox(
                    width: double.infinity,
                    height: AppSpacing.none,
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: tasks
                        .map(
                          (Task task) => ChecklistKanbanTaskRow(
                            task: task,
                            keyStr: '${bucketKey}_${task.id}',
                            selState: selState,
                            compact: compact,
                          ),
                        )
                        .toList(),
                  ),
          ),
        ),
      ],
    );
  }
}

class _BucketSpec {
  const _BucketSpec(this.key, this.title, this.color);

  final String key;
  final String title;
  final Color color;
}
