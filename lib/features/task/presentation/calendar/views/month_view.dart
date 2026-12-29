import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../../core/accessibility/motion_helper.dart';
import '../../../../../core/theme/palette/palette_slots.dart';

import '../../../../../core/time/calendar_month_layout.dart';
import '../../../../../widgets/common/app_button.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/partner_theme.dart';
import '../../../../../widgets/common/app_overflow_menu.dart';
import '../../../../../widgets/common/app_segmented_control.dart';
import '../../../../../widgets/common/app_tap_target.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../../core/theme/app_icons.dart';
import '../../../../../data/database/task_database.dart';
import '../../organization/checklist_providers.dart'
    show
        taskColorMapForCalendarProvider,
        taskListsProvider,
        allTaskListGroupsProvider;
import '../../task_sheet/task_sheet.dart';
import '../providers/calendar_providers.dart';
import '../providers/calendar_settings_provider.dart';
import '../utils/calendar_actions.dart';
import '../utils/holiday_utils.dart';
import '../widgets/calendar_period.dart';
import '../widgets/calendar_pager.dart';
import '../widgets/calendar_task_chip.dart';
import '../widgets/month_grid.dart';

part 'month_agenda_presentation.dart';

class MonthView extends StatefulWidget {
  const MonthView({super.key});
  @override
  State<MonthView> createState() => _MonthViewState();
}

// Keep scope and filters with the view, including during a horizontal transition.
class _MonthViewState extends State<MonthView> {
  bool allDates = false;
  String? status, group;
  bool highOnly = false;

  void change(String? value) {
    setState(() {
      if (value == 'reset') {
        status = null;
        group = null;
        highOnly = false;
      } else if (value == 'high') {
        highOnly = !highOnly;
      } else if (value == 'clearFilters') {
        group = null;
        highOnly = false;
      } else if (value == 'ungroup') {
        group = null;
      } else if (value == null || value == 'completed' || value == 'pending') {
        status = value;
      } else {
        group = value;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return CalendarPager(
      view: CalendarViewType.month,
      builder: (focus) {
        final month = DateTime(focus.year, focus.month);
        return CalendarPeriod(
          keepGrid: true,
          start: month,
          end: DateTime(month.year, month.month + 1, 0),
          builder: (tasks) => _MonthAgenda(
            key: ValueKey(month),
            focus: focus,
            tasks: tasks,
            status: status,
            group: group,
            highOnly: highOnly,
            allDates: allDates,
            onChange: change,
            onScope: (value) => setState(() => allDates = value),
          ),
        );
      },
    );
  }
}

class _MonthAgenda extends ConsumerStatefulWidget {
  const _MonthAgenda({
    super.key,
    required this.focus,
    required this.tasks,
    required this.status,
    required this.group,
    required this.highOnly,
    required this.allDates,
    required this.onChange,
    required this.onScope,
  });
  final String? status, group;
  final bool allDates, highOnly;
  final ValueChanged<String?> onChange;
  final ValueChanged<bool> onScope;
  final DateTime focus;
  final List<Task> tasks;

  @override
  ConsumerState<_MonthAgenda> createState() => _MonthAgendaState();
}

/// 分类只作用于所选月份，不会改变清单或其他视图的筛选。
class _MonthAgendaState extends ConsumerState<_MonthAgenda> {
  bool get _allDates => widget.allDates;
  late final _outer = ScrollController(keepScrollOffset: false);

  @override
  void dispose() {
    _outer.dispose();
    super.dispose();
  }

  bool _settleCalendar(ScrollEndNotification end) {
    if (end.metrics.axis != Axis.vertical || end.depth != 0) return false;
    // 等滚动物理结束，不能打断仍在惯性滚动的日程列表。
    scheduleMicrotask(() {
      if (!mounted || !_outer.hasClients) return;
      final position = _outer.position;
      if (position.isScrollingNotifier.value) return;
      final extent = position.maxScrollExtent;
      final offset = position.pixels;
      if (offset <= .5 || offset >= extent - .5) return;
      final target = offset >= extent * .4 ? extent : 0.0;
      final duration = MotionHelper.effectiveDuration(
        context,
        PaletteShape.of(context).pageTransition,
      );
      if (duration == Duration.zero) {
        _outer.jumpTo(target);
      } else {
        unawaited(
          _outer.animateTo(
            target,
            duration: duration,
            curve: Curves.easeOutCubic,
          ),
        );
      }
    });
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final focus = widget.focus;
    final today = ref.watch(logicalTodayProvider);
    final first = ref.watch(calendarSettingsProvider).firstDayOfWeek;
    final colors = ref.watch(taskColorMapForCalendarProvider);
    final lists = ref.watch(taskListsProvider).value ?? const <TaskList>[];
    final groups =
        ref.watch(allTaskListGroupsProvider).value ?? const <TaskListGroup>[];
    final names = <String, String>{
      'pending': '待办',
      'completed': '已完成',
      'inbox': '收集箱',
      for (final item in lists) 'list:${item.id}': item.name,
      for (final g in groups)
        'group:${g.id}': [
          for (final l in lists)
            if (l.id == g.listId) l.name,
          g.name,
        ].join(' · '),
    };
    final days = calendarDays(widget.tasks);
    final dates = _allDates ? (days.keys.toList()..sort()) : [focus];
    final filter = widget.status;
    final group = widget.group;
    final filtered = filter != null || group != null || widget.highOnly;
    final counts = <String, int>{'pending': 0, 'completed': 0, ?group: 0};
    final rows = <_MonthRow>[];
    final byId = {for (final task in widget.tasks) task.id: task};
    for (final date in dates) {
      for (final task in days[date] ?? const <Task>[]) {
        // Subtasks follow the parent list. A group must never hide its tasks from the list filter.
        var root = task;
        final visited = <int>{};
        while (root.parentTaskId != null && visited.add(root.id)) {
          final parent = byId[root.parentTaskId];
          if (parent == null) break;
          root = parent;
        }
        final listId = task.listId ?? root.listId;
        final groupId = task.listGroupId ?? root.listGroupId;
        final keys = [
          listId == null ? 'inbox' : 'list:$listId',
          if (groupId != null) 'group:$groupId',
        ];
        final progress = task.status == 'completed' ? 'completed' : 'pending';
        final matchesStatus = filter == null || progress == filter;
        final matchesHigh = !widget.highOnly || task.priority == 'high';
        for (final key in keys) {
          counts[key] =
              (counts[key] ?? 0) + (matchesStatus && matchesHigh ? 1 : 0);
        }
        if (!matchesHigh || group != null && !keys.contains(group)) continue;
        counts[progress] = counts[progress]! + 1;
        if (matchesStatus) rows.add((day: date, task: task));
      }
    }
    final categories = counts.keys.skip(2).toList()
      ..sort((a, b) => (names[a] ?? a).compareTo(names[b] ?? b));
    final activeFilters = [
      if (widget.highOnly) '高优先级',
      if (group != null) names[group] ?? '其他',
    ];

    void selectDate(DateTime date) {
      widget.onScope(false);
      ref.read(calendarFocusDateProvider.notifier).jumpTo(date);
    }

    void create(DateTime date) =>
        showNewTaskSheet(context, ref, initialDate: date);

    const inset = EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin);
    MonthGrid grid([double? fullHeight]) => MonthGrid(
      fullHeight: fullHeight,
      focus: focus,
      today: today,
      firstDayOfWeek: first,
      tasksByDate: days,
      onDateTap: selectDate,
      onDateCreateTask: create,
      onTaskDrop: (task, date) => CalendarActions.onTaskDrop(
        ref,
        task,
        date,
        expectedVersion: task.version,
      ),
    );

    final agenda = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: inset,
          child: _MonthAgendaHeading(
            focus: focus,
            today: today,
            allDates: _allDates,
            filterName: activeFilters.isEmpty
                ? null
                : activeFilters.join(' · '),
            group: group != null,
            groupColor: colors[group],
            count: rows.length,
            onChangeScope: () => widget.onScope(!_allDates),
          ),
        ),
        if (widget.tasks.isNotEmpty || filtered)
          _MonthFilterBand(
            allCount: counts['pending']! + counts['completed']!,
            counts: counts,
            names: names,
            colors: colors,
            categories: categories,
            selected: filter,
            group: group,
            highOnly: widget.highOnly,
            onChanged: widget.onChange,
          ),
        Expanded(
          child: Padding(
            padding: inset,
            child: rows.isEmpty
                ? Center(
                    child: AppButton(
                      variant: AppButtonVariant.neutralText,
                      size: AppButtonSize.small,
                      onPressed: filtered
                          ? () => widget.onChange('reset')
                          : () => create(focus),
                      label: filtered
                          ? '没有匹配任务 · 清除筛选'
                          : widget.tasks.isEmpty
                          ? '${focus.month}月没有任务 · 添加任务'
                          : '当天没有任务 · 添加任务',
                    ),
                  )
                : _MonthAgendaList(
                    key: ValueKey((
                      focus,
                      filter,
                      group,
                      widget.highOnly,
                      _allDates,
                    )),
                    rows: rows,
                    showDates: _allDates,
                    today: today,
                    selectDate: selectDate,
                  ),
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(
        top: AppSpacing.xs,
        bottom: AppSpacing.s1_5,
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          if (box.maxWidth - 2 * AppSpacing.pageMargin > 560 &&
              box.maxHeight < 410) {
            return Row(
              children: [
                Expanded(
                  child: Padding(padding: inset, child: grid()),
                ),
                Expanded(child: agenda),
              ],
            );
          }
          final reserve = (box.maxHeight * .42).clamp(
            AppSpacing.space12 * 3 + AppSpacing.section,
            AppSpacing.space12 * 5 + AppSpacing.sm,
          );
          int weeks(DateTime date) => CalendarMonthLayout(date, first).rows;
          double natural(DateTime date) => (box.maxHeight - reserve).clamp(
            MonthGrid.weekdayHeight + AppSpacing.xxl,
            MonthGrid.weekdayHeight +
                weeks(date) * CalendarTokens.monthWeekRowHeight,
          );
          final motion = CalendarPageMotion.of(context);
          final start = natural(motion?.start ?? focus);
          final end = natural(motion?.end ?? focus);
          final row = (natural(focus) - MonthGrid.weekdayHeight) / weeks(focus);
          final minimum = MonthGrid.weekdayHeight + row;
          return AnimatedBuilder(
            animation: motion?.progress ?? const AlwaysStoppedAnimation(0.0),
            child: agenda,
            builder: (context, body) {
              final height =
                  start + (end - start) * (motion?.progress.value ?? 0);
              return NotificationListener<ScrollEndNotification>(
                onNotification: _settleCalendar,
                child: NestedScrollView(
                  controller: _outer,
                  key: const ValueKey('month-scroll'),
                  physics: const ClampingScrollPhysics(),
                  headerSliverBuilder: (context, _) => [
                    SliverOverlapAbsorber(
                      handle: NestedScrollView.sliverOverlapAbsorberHandleFor(
                        context,
                      ),
                      sliver: SliverPersistentHeader(
                        pinned: true,
                        delegate: _MonthHeader(
                          full: height,
                          compact: minimum,
                          child: Padding(padding: inset, child: grid(height)),
                        ),
                      ),
                    ),
                  ],
                  body: Padding(
                    padding: EdgeInsets.only(top: minimum),
                    child: Column(
                      children: [
                        Divider(
                          indent: AppSpacing.pageMargin,
                          endIndent: AppSpacing.pageMargin,
                          height: AppSpacing.s1_5,
                          thickness: AppSpacing.dividerWidth,
                          color: c.dividerLine,
                        ),
                        Expanded(child: body!),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _MonthHeader extends SliverPersistentHeaderDelegate {
  _MonthHeader({
    required this.full,
    required this.compact,
    required this.child,
  });
  final double full;
  final double compact;
  final Widget child;
  @override
  double get maxExtent => full;
  @override
  double get minExtent => compact;
  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => child;
  @override
  bool shouldRebuild(_MonthHeader oldDelegate) =>
      full != oldDelegate.full ||
      compact != oldDelegate.compact ||
      child != oldDelegate.child;
}
