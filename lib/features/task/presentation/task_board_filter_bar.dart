/// 清单与日历顶栏标题、分组筛选条、看板分桶条与日程时间范围抬头。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_top_bar_geometry.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/folio_tokens.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../data/database/task_database.dart';
import '../../../devtest/legacy_task_keys.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/day_index.dart';
import './calendar/providers/calendar_providers.dart';
import './calendar/providers/calendar_settings_provider.dart';
import './calendar/utils/calendar_utils.dart' show weekStartDate;
import './checklist/checklist_projection.dart';
import './organization/checklist_providers.dart';
import './organization/task_organization_sheets.dart';
import './task_board_dialogs.dart';
import './task_board_mode.dart';
import './task_board_view_model.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 五种时间尺度共用一行日期。翻页时保持两侧箭头的位置稳定。
class TaskBoardCalendarTitle extends ConsumerWidget {
  const TaskBoardCalendarTitle({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokenColors;
    final focus = ref.watch(calendarFocusDateProvider);
    final viewType = ref.watch(calendarViewTypeProvider);
    final first = ref.watch(calendarSettingsProvider).firstDayOfWeek;
    final start = weekStartDate(focus, firstDayOfWeek: first);
    final end = DateTime(start.year, start.month, start.day + 6);
    final controller = ref.read(calendarFocusDateProvider.notifier);
    final day = '${focus.month}月${focus.day}日';
    final (period, unit) = switch (viewType) {
      CalendarViewType.year => ('${focus.year}年', '年'),
      CalendarViewType.month => ('${focus.year}年${focus.month}月', '月'),
      CalendarViewType.weekGrid => (
        '${start.month}/${start.day} – ${end.month}/${end.day}',
        '周',
      ),
      CalendarViewType.threeDay => (
        '${focus.month}/${focus.day} – ${DateUtils.addDaysToDate(focus, 2).month}/${DateUtils.addDaysToDate(focus, 2).day}',
        '三日',
      ),
      CalendarViewType.day => (day, '一天'),
    };
    final showWeekday = viewType == CalendarViewType.day;
    final weekday = showWeekday ? ' ${DayIndex.weekday(focus)}' : '';
    final title = PartnerTypography.monoNum(
      tokens.textPrimary,
      size: PartnerTypography.uiTitle,
      weight: FontWeight.w600,
    );
    const arrowWidth = AppTopBarGeometry.buttonDiameter;
    const labelWidth = AppSpacing.space16 * 2;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '上$unit',
          icon: const Icon(AppIcons.chevronLeft),
          iconSize: AppIconSize.lg,
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          constraints: const BoxConstraints.tightFor(
            width: arrowWidth,
            height: arrowWidth,
          ),
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          color: tokens.textSecondary,
          onPressed: () => controller.step(viewType, -1),
        ),
        Flexible(
          child: Semantics(
            button: true,
            label: '$period$weekday，回到今天',
            excludeSemantics: true,
            onTap: controller.goToToday,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: controller.goToToday,
              child: SizedBox(
                width: labelWidth,
                height: arrowWidth,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text.rich(
                      TextSpan(
                        text: period,
                        children: [
                          if (showWeekday)
                            TextSpan(
                              text: weekday,
                              style: PartnerTypography.cardTitle(
                                tokens,
                                color: tokens.textSecondary,
                                weight: FontWeight.w500,
                                size: PartnerTypography.bodySmall,
                              ),
                            ),
                        ],
                      ),
                      maxLines: 1,
                      softWrap: false,
                      style: title,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: '下$unit',
          icon: const Icon(AppIcons.chevronRight),
          iconSize: AppIconSize.lg,
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          constraints: const BoxConstraints.tightFor(
            width: arrowWidth,
            height: arrowWidth,
          ),
          style: const ButtonStyle(
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          color: tokens.textSecondary,
          onPressed: () => controller.step(viewType, 1),
        ),
      ],
    );
  }
}

/// 我的待办与交办的事共用同位切换，待拍板是独立动作而非第三个选项。
class TaskBoardModeSwitcher extends StatelessWidget {
  const TaskBoardModeSwitcher({
    super.key,
    required this.mode,
    required this.onChanged,
    this.onOpenUrgent,
  });

  final TaskBoardViewMode mode;
  final ValueChanged<TaskBoardViewMode> onChanged;
  final VoidCallback? onOpenUrgent;

  @override
  Widget build(BuildContext context) {
    final switcher = AppSegmentedControl.singleValue<TaskBoardViewMode>(
      key: const ValueKey<String>('taskboard.topbar.mode'),
      placement: SegmentedPlacement.topBarCenter,
      segments: [
        for (final mode in const [
          TaskBoardViewMode.checklist,
          TaskBoardViewMode.cockpit,
        ])
          SegmentItem(value: mode, label: mode.label),
      ],
      selectedValue: mode,
      onValueChanged: onChanged,
    );
    final urgent = onOpenUrgent;
    if (urgent == null) return switcher;
    const touch = PartnerTheme.sizeTouchTarget;
    final scaler = MediaQuery.textScalerOf(context);
    final showLabel =
        scaler.scale(PartnerTypography.caption) * 3 <= touch - AppSpacing.sm;
    final action = Tooltip(
      message: '待拍板',
      child: AppTapTarget(
        key: const ValueKey<String>('taskboard.topbar.urgent'),
        borderRadius: BorderRadius.circular(context.shape.topBarPebble),
        onTap: urgent,
        child: SizedBox.square(
          dimension: touch,
          child: Center(
            child: ExcludeSemantics(
              child: showLabel
                  ? Text(
                      '待拍板',
                      style: context.textTheme.labelSmall?.copyWith(
                        fontSize: PartnerTypography.caption,
                        color: context.tokenColors.primaryText,
                      ),
                    )
                  : Icon(
                      AppIcons.flagBold,
                      color: context.tokenColors.primaryText,
                      size: AppIconSize.lg,
                    ),
            ),
          ),
        ),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final labelMin =
            scaler.scale(PartnerTypography.bodyMedium) * 4 + AppSpacing.xs * 2;
        final modesWidth = 2 * (labelMin < touch ? touch : labelMin);
        if (mode == TaskBoardViewMode.cockpit) {
          // 右边是双按钮，待拍板放在左边。先保留两段文字，再用余量对齐屏幕中线。
          const extraRight =
              AppTopBarGeometry.rightSlotDual - AppTopBarGeometry.leftSlotWidth;
          final letterSpacing =
              context.textTheme.bodyMedium?.letterSpacing ?? 0;
          final minWidth = 2 * (labelMin + letterSpacing * 4).ceilToDouble();
          final spare = constraints.maxWidth - touch - minWidth;
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              action,
              Flexible(
                child: spare < 0
                    ? FittedBox(
                        fit: BoxFit.scaleDown,
                        child: SizedBox(width: minWidth, child: switcher),
                      )
                    : switcher,
              ),
              if (spare > 0)
                SizedBox(
                  width: (touch - extraRight).clamp(0.0, spare).toDouble(),
                ),
            ],
          );
        }
        return Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (constraints.maxWidth >= 2 * touch + modesWidth)
              const SizedBox(width: touch),
            Flexible(child: switcher),
            action,
          ],
        );
      },
    );
  }
}

/// 真实清单下的分组筛选分段条（含新建分组尾段与拖拽段矩形回填）。
class TaskBoardGroupFilterBar extends ConsumerWidget {
  const TaskBoardGroupFilterBar({
    super.key,
    required this.activeListId,
    required this.groups,
    required this.activeGroupId,
    required this.onGroupRectsChanged,
  });

  final int activeListId;
  final List<TaskListGroup> groups;
  final int? activeGroupId;
  final ValueChanged<Map<int, Rect>> onGroupRectsChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final List<SegmentItem<String>> groupSegments = <SegmentItem<String>>[
      const SegmentItem<String>(value: '', label: '全部'),
      for (final TaskListGroup group in groups)
        SegmentItem<String>(
          value: '${group.id}',
          label: group.name,
          onLongPress: (Rect segmentRect) {
            TaskOrganizationSheets.showGroupActions(
              context,
              ref: ref,
              group: group,
              listId: activeListId,
              siblings: groups,
              anchor: segmentRect,
            );
          },
        ),
    ];

    return AppSegmentedControl.single(
      placement: SegmentedPlacement.groupToolbar,
      segments: groupSegments,
      selectedValue: activeGroupId == null ? '' : '$activeGroupId',
      insetTrailing: InkWell(
        key: const ValueKey<String>(LegacyTaskKeys.taskGroupCreate),
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.radiusSm),
        ),
        onTap: () =>
            showCreateTaskGroupSheet(context, ref, activeListId: activeListId),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          child: Icon(
            AppIcons.add,
            size: AppIconSize.xs,
            color: context.tokenColors.primaryText,
          ),
        ),
      ),
      onSegmentRects: (Map<String, Rect> rects) {
        final Map<int, Rect> idRects = <int, Rect>{};
        for (final MapEntry<String, Rect> entry in rects.entries) {
          final int? id = int.tryParse(entry.key);
          if (id != null) idRects[id] = entry.value;
        }
        onGroupRectsChanged(idRects);
      },
      onValueChanged: (String value) {
        if (value == '') {
          ref.read(activeGroupProvider.notifier).select(null);
        } else {
          final int? gid = int.tryParse(value);
          if (gid != null) {
            ref.read(activeGroupProvider.notifier).select(gid);
          }
        }
      },
    );
  }
}

/// 看板：显示范围改变整页结果，与下方每段的收展是两个动作。
class TaskBoardKanbanBucketBar extends ConsumerWidget {
  const TaskBoardKanbanBucketBar({
    super.key,
    required this.bucketedAsync,
    required this.viewState,
    required this.scrollController,
    this.completedLabel = '本周完成',
  });

  final AsyncValue<Map<String, List<Task>>> bucketedAsync;
  final TaskBoardState viewState;
  final ScrollController scrollController;
  final String completedLabel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return bucketedAsync.when(
      loading: () => const SizedBox.shrink(),
      error: (_, _) => const SizedBox.shrink(),
      data: (_) {
        final ink = context.tokenColors;
        final selected = viewState.selectedBucket ?? 'all';
        final isOther = selected != 'all' && selected != 'today';
        void select(String value) {
          ref.read(taskBoardViewModelProvider.notifier).selectBucket(value);
          if (scrollController.hasClients) {
            scrollController.animateTo(
              0,
              duration: PartnerTheme.normal,
              curve: Curves.easeOut,
            );
          }
        }

        Future<void> openOther() async {
          final chosen = await AppCenterDialog.showWithTitle<String>(
            context,
            title: '显示范围',
            child: const _KanbanRangeChoices(),
          );
          if (!context.mounted ||
              chosen == null ||
              ref.read(taskListViewTypeProvider) != TaskListViewType.kanban) {
            return;
          }
          select(chosen);
        }

        return Container(
          key: const ValueKey('checklist.kanban.scope'),
          margin: const EdgeInsets.symmetric(horizontal: FolioTokens.gutter),
          padding: const EdgeInsets.only(bottom: AppSpacing.xs),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: ink.dividerLine,
                width: FolioTokens.rule,
              ),
            ),
          ),
          child: Wrap(
            spacing: AppSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: AppSpacing.xs),
                child: Text('日期范围', style: FolioTokens.caption(ink)),
              ),
              _KanbanScopeChoice(
                key: const ValueKey('checklist.kanban.scope.all'),
                label: '全部任务',
                selected: selected == 'all',
                onTap: () => select('all'),
              ),
              _KanbanScopeChoice(
                key: const ValueKey('checklist.kanban.scope.today'),
                label: '仅看今天',
                selected: selected == 'today',
                onTap: () => select('today'),
              ),
              _KanbanScopeChoice(
                key: const ValueKey('checklist.kanban.scope.other'),
                label: isOther
                    ? '仅看${_kanbanRangeName(selected, completedLabel)}'
                    : '其他范围',
                selected: isOther,
                opensChoices: true,
                onTap: openOther,
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The label for the remaining date bucket, not a change to its boundaries.
const kanbanRemainingWeekLabel = '本周余下';

const _kanbanRangeKeys = [
  'all',
  'today',
  'overdue',
  'thisWeek',
  'thisMonth',
  'further',
  'unscheduled',
  'completedThisWeek',
];

String _kanbanRangeName(String key, String completedLabel) => switch (key) {
  'all' => '全部任务',
  'today' => '仅看今天',
  'overdue' => '逾期',
  'thisWeek' => kanbanRemainingWeekLabel,
  'thisMonth' => '本月内',
  'further' => '更远',
  'unscheduled' => '未排期',
  'completedThisWeek' => completedLabel,
  _ => '其他范围',
};

class _KanbanScopeChoice extends StatelessWidget {
  const _KanbanScopeChoice({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.opensChoices = false,
  });

  final String label;
  final bool selected;
  final bool opensChoices;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final radius = BorderRadius.circular(context.shape.radiusSm);
    final foreground = selected ? ink.textPrimary : ink.textSecondary;
    return Semantics(
      button: true,
      selected: selected,
      label: opensChoices && selected ? '当前显示范围：$label，更改范围' : label,
      onTap: onTap,
      excludeSemantics: true,
      child: AppTapTarget(
        borderRadius: radius,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: PartnerTheme.sizeTouchTarget,
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: selected
                            ? Border(
                                bottom: BorderSide(
                                  color: ink.primaryText,
                                  width: FolioTokens.mark,
                                ),
                              )
                            : null,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.half,
                        ),
                        child: Text(
                          label,
                          style: context.textTheme.labelLarge?.copyWith(
                            color: foreground,
                            fontWeight: selected
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (opensChoices) ...[
                    const SizedBox(width: AppSpacing.half),
                    Icon(
                      AppIcons.chevronDown,
                      size: AppIconSize.xs,
                      color: foreground,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _KanbanRangeChoices extends ConsumerWidget {
  const _KanbanRangeChoices();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ink = context.tokenColors;
    final model = ref.watch(taskBoardViewModelProvider);
    final selected = model.selectedBucket ?? 'all';
    final completedLabel =
        ref.watch(checklistOptionsProvider).status == ChecklistStatus.completed
        ? '已完成'
        : '本周完成';
    return ref
        .watch(checklistProjectionProvider)
        .when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (_, _) => const Text('暂时无法读取显示范围'),
          data: (projection) {
            final choices = projection.bucketChoices;
            final total = choices.values
                .expand((tasks) => tasks)
                .map((t) => t.id)
                .toSet()
                .length;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final key in _kanbanRangeKeys)
                  _KanbanRangeRow(
                    key: ValueKey('checklist.kanban.range.$key'),
                    label: _kanbanRangeName(key, completedLabel),
                    count: key == 'all' ? total : choices[key]?.length ?? 0,
                    selected: key == selected,
                    ink: ink,
                    onTap: () => Navigator.of(context).pop(key),
                  ),
              ],
            );
          },
        );
  }
}

class _KanbanRangeRow extends StatelessWidget {
  const _KanbanRangeRow({
    super.key,
    required this.label,
    required this.count,
    required this.selected,
    required this.ink,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool selected;
  final PartnerTokenColors ink;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: '$label，$count 项',
      onTap: onTap,
      excludeSemantics: true,
      child: AppTapTarget(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: ink.dividerSubtle,
                  width: FolioTokens.rule,
                ),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: context.textTheme.bodyMedium?.copyWith(
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Text('$count 项', style: FolioTokens.caption(ink)),
                  const SizedBox(width: AppSpacing.sm),
                  SizedBox(
                    width: AppIconSize.sm,
                    child: selected
                        ? Icon(
                            AppIcons.check,
                            size: AppIconSize.sm,
                            color: ink.textPrimary,
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
