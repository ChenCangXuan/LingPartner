import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/providers/repository_providers.dart';
import '../../../../../core/theme/app_icons.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../app/schedule_art_session.dart';
import '../../../../../widgets/common/day_index.dart';
import '../../../../../widgets/common/schedule_art.dart';
import '../../../../../widgets/common/story_art_scope.dart';
import '../../task_sheet/task_sheet.dart';
import '../providers/calendar_providers.dart';
import '../providers/calendar_settings_provider.dart';
import '../utils/calendar_actions.dart';
import '../utils/calendar_utils.dart';
import '../widgets/calendar_period.dart';
import '../widgets/calendar_pager.dart';
import '../widgets/calendar_task_chip.dart';
import '../widgets/mini_month_calendar.dart';
import '../widgets/schedule_week_art.dart';

/// 小月历和格子保持原位，七天的日期与任务各自在格内横向翻页。
class GridWeekView extends ConsumerWidget {
  const GridWeekView({super.key, this.artSession});

  final ScheduleArtSession? artSession;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return CalendarPager(
      view: CalendarViewType.weekGrid,
      builder: (focus) =>
          Consumer(builder: (context, ref, _) => _week(context, ref, focus)),
    );
  }

  Widget _week(BuildContext context, WidgetRef ref, DateTime focus) {
    final today = ref.watch(logicalTodayProvider);
    final first = ref.watch(calendarSettingsProvider).firstDayOfWeek;
    final taskDatabase = ref.watch(taskDatabaseProvider);
    final start = weekStartDate(focus, firstDayOfWeek: first);
    DateTime at(int offset) =>
        DateTime(start.year, start.month, start.day + offset);
    final month = at(3);
    final anchor = weekStartDate(
      DateTime(month.year, month.month),
      firstDayOfWeek: first,
    );
    final controller = ref.read(calendarFocusDateProvider.notifier);
    final c = context.tokenColors;
    return CalendarPeriod(
      keepGrid: true,
      start: DateTime(anchor.year, anchor.month, anchor.day - 7),
      end: DateTime(anchor.year, anchor.month, anchor.day + 48),
      builder: (tasks) {
        final days = calendarDays(tasks);
        final cells = <Widget>[
          KeyedSubtree(
            key: const ValueKey('week-mini'),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.s1_5),
              child: Column(
                children: [
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text.rich(
                        TextSpan(
                          text: '${month.year}年',
                          children: [
                            TextSpan(
                              text: '${month.month}月',
                              style: PartnerTypography.monoNum(
                                c.textPrimary,
                                size: PartnerTypography.bodyMedium,
                                weight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        style: PartnerTypography.monoNum(
                          c.textSecondary,
                          size: PartnerTypography.caption,
                        ),
                        maxLines: 1,
                        softWrap: false,
                      ),
                    ),
                  ),
                  Expanded(
                    flex: 6,
                    child: MiniMonthCalendar(
                      month: month,
                      start: start,
                      today: today,
                      firstDayOfWeek: first,
                      onDateTap: controller.jumpTo,
                      taskDates: days.keys.toSet(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          for (int i = 0; i < 7; i++)
            CalendarPageMotion.of(context)!.weekCell((week) {
              final date = DateTime(week.year, week.month, week.day + i);
              return _DayTile(
                key: ValueKey('grid-day-$i'),
                date: date,
                today: today,
                tasks: days[date] ?? const <Task>[],
                database: taskDatabase,
                artSession: artSession,
              );
            }),
        ];
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.sm,
          ),
          child: LayoutBuilder(
            builder: (context, box) {
              final columns = box.maxWidth > box.maxHeight * 1.25 ? 4 : 2;
              final rows = cells.length ~/ columns;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Column(
                    children: [
                      for (int r = 0; r < rows; r++)
                        Expanded(
                          child: Column(
                            children: [
                              if (r > 0)
                                Divider(
                                  height: AppSpacing.dividerWidth,
                                  thickness: AppSpacing.dividerWidth,
                                  color: c.dividerSubtle,
                                ),
                              Expanded(
                                child: Row(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    for (int i = 0; i < columns; i++) ...[
                                      if (i > 0)
                                        const SizedBox(width: AppSpacing.lg),
                                      Expanded(child: cells[r * columns + i]),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  // One passive hairline crosses all rows, including the mini month.
                  Positioned(
                    key: const ValueKey('week-center-seam'),
                    top: 0,
                    bottom: 0,
                    left: box.maxWidth / 2,
                    width: AppSpacing.dividerWidth,
                    child: IgnorePointer(
                      child: ColoredBox(color: c.dividerSubtle),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

class _DayTile extends ConsumerWidget {
  const _DayTile({
    super.key,
    required this.date,
    required this.today,
    required this.tasks,
    required this.database,
    required this.artSession,
  });
  final DateTime date;
  final DateTime today;
  final List<Task> tasks;
  final TaskDatabase database;
  final ScheduleArtSession? artSession;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.tokenColors;
    final isToday = DateUtils.isSameDay(date, today);
    final pending = tasks.where((task) => task.status != 'completed').length;
    final count = [
      if (pending > 0) '$pending 待办',
      if (tasks.length > pending) '${tasks.length - pending} 完成',
    ].join(' · ');
    void onTap() {
      ref.read(calendarFocusDateProvider.notifier).jumpTo(date);
      ref
          .read(calendarViewTypeProvider.notifier)
          .switchView(CalendarViewType.day);
    }

    return DragTarget<Task>(
      onWillAcceptWithDetails: (details) =>
          !DateUtils.isSameDay(details.data.plannedStart, date),
      onAcceptWithDetails: (details) => CalendarActions.onTaskDrop(
        ref,
        details.data,
        date,
        expectedVersion: details.data.version,
      ),
      builder: (context, canDrop, _) => CalendarDropHighlight(
        active: canDrop.isNotEmpty,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: LayoutBuilder(
            builder: (context, box) => Column(
              children: [
                SizedBox(
                  height: (box.maxHeight * 2 / 7).clamp(0.0, AppSpacing.xxl),
                  width: double.infinity,
                  child: Semantics(
                    button: true,
                    label: [
                      '${date.month}月${date.day}日',
                      DayIndex.weekday(date),
                      if (isToday) '今天',
                      if (count.isNotEmpty) count,
                    ].join('，'),
                    excludeSemantics: true,
                    onTap: onTap,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onTap,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          // 统计与日号各自适配，长计数不会压小当天的日期。
                          Flexible(
                            flex: 2,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: DayIndex(
                                date: date,
                                layout: DayIndexLayout.week,
                                isToday: isToday,
                                foreground: isToday
                                    ? c.primaryText
                                    : c.textPrimary,
                                caption: isToday
                                    ? '今天'
                                    : DayIndex.weekday(date),
                                captionStyle: PartnerTypography.cardTitle(
                                  c,
                                  size: PartnerTypography.caption,
                                  weight: isToday
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: isToday
                                      ? c.primaryText
                                      : c.textSecondary,
                                ),
                              ),
                            ),
                          ),
                          if (count.isNotEmpty)
                            Flexible(
                              flex: 3,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Padding(
                                  padding: const EdgeInsets.only(
                                    left: AppSpacing.xs,
                                    top: AppSpacing.xs,
                                  ),
                                  child: Text(
                                    count,
                                    maxLines: 1,
                                    softWrap: false,
                                    style: PartnerTypography.monoNum(
                                      pending == 0
                                          ? c.statusSuccess
                                          : c.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: tasks.isEmpty
                      ? GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () =>
                              showNewTaskSheet(context, ref, initialDate: date),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: Padding(
                              padding: const EdgeInsets.only(
                                top: AppSpacing.xs,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      AppIcons.add,
                                      size: AppIconSize.xs,
                                      color: c.textTertiary,
                                      semanticLabel:
                                          '${date.month}月${date.day}日添加任务',
                                    ),
                                    const SizedBox(width: AppSpacing.half),
                                    Text(
                                      '无安排',
                                      style: PartnerTypography.cardTitle(
                                        c,
                                        size: PartnerTypography.caption,
                                        weight: FontWeight.w400,
                                        color: c.textTertiary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        )
                      : _TaskStrip(
                          key: ValueKey(date),
                          tasks: tasks,
                          database: database,
                          artSession: artSession,
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 有更多任务时，在格内直接告诉用户当前位置；点一下可翻到下一组。
class _TaskStrip extends StatefulWidget {
  const _TaskStrip({
    super.key,
    required this.tasks,
    required this.database,
    required this.artSession,
  });
  final List<Task> tasks;
  final TaskDatabase database;
  final ScheduleArtSession? artSession;
  @override
  State<_TaskStrip> createState() => _TaskStripState();
}

class _TaskStripState extends State<_TaskStrip> {
  final _scroll = ScrollController(keepScrollOffset: false);
  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale =
        (MediaQuery.textScalerOf(context).scale(PartnerTypography.caption) /
                PartnerTypography.caption)
            .clamp(1.0, 2.0);
    final count = widget.tasks.length;
    return LayoutBuilder(
      builder: (context, box) {
        final height = box.maxHeight;
        final more =
            count > (height / (AppSpacing.xxl * scale)).round().clamp(1, 16);
        final hint = more ? (height * .29).clamp(0.0, AppSpacing.space5) : 0.0;
        final slots = ((height - hint) / (AppSpacing.xxl * scale))
            .round()
            .clamp(1, 16);
        final extent = (height - hint) / slots;
        final list = Column(
          children: [
            Expanded(
              child: ListView.builder(
                controller: _scroll,
                itemExtent: extent,
                primary: false,
                padding: EdgeInsets.zero,
                itemCount: count,
                itemBuilder: (context, i) {
                  final task = widget.tasks[i];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.s0_75),
                    child: CalendarTaskChip(
                      key: ValueKey('week-task-${task.id}'),
                      task: task,
                      compact: true,
                    ),
                  );
                },
              ),
            ),
            if (more && extent > 0)
              SizedBox(
                height: hint,
                width: double.infinity,
                child: ListenableBuilder(
                  listenable: _scroll,
                  builder: (context, child) {
                    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
                    final first = (offset / extent).round().clamp(
                      0,
                      count - slots,
                    );
                    final last = first + slots == count;
                    void next() {
                      if (!_scroll.hasClients) return;
                      final target = last
                          ? 0.0
                          : ((first + slots) * extent).clamp(
                              0.0,
                              _scroll.position.maxScrollExtent,
                            );
                      if (MediaQuery.disableAnimationsOf(context)) {
                        _scroll.jumpTo(target);
                      } else {
                        _scroll.animateTo(
                          target,
                          duration: const Duration(milliseconds: 200),
                          curve: Curves.easeOut,
                        );
                      }
                    }

                    return Semantics(
                      button: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: next,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            last ? '↑ 回到首项' : '↓ 还有 ${count - first - slots} 项',
                            style: PartnerTypography.monoNum(
                              context.tokenColors.textSecondary,
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
        if (count != 1 ||
            height - extent < AppSpacing.xxl ||
            box.maxWidth < scheduleArtWeekSize.width) {
          return list;
        }
        final task = widget.tasks.single;
        if (!StoryArtScope.fits(
          context,
          task.title,
          PartnerTypography.cardTitle(
            context.tokenColors,
            size: PartnerTypography.bodySmall,
            weight: FontWeight.w500,
          ),
          box.maxWidth - AppSpacing.xxl - 2 * AppSpacing.xs,
        )) {
          return list;
        }
        // 插图只用第一行以下的余量，不改变滚动范围、点击区或拖动手势。
        return Stack(
          fit: StackFit.expand,
          children: [
            list,
            Positioned.fill(
              top: extent,
              child: Center(
                child: ScheduleWeekArt(
                  database: widget.database,
                  task: task,
                  session: widget.artSession,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
