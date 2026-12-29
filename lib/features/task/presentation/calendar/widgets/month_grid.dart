import 'package:flutter/material.dart';

import '../../../../../core/time/calendar_month_layout.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../data/database/task_database.dart';
import '../utils/calendar_utils.dart';
import 'date_cell.dart';

class MonthGrid extends StatelessWidget {
  const MonthGrid({
    super.key,
    this.fullHeight,
    required this.focus,
    required this.today,
    required this.firstDayOfWeek,
    required this.tasksByDate,
    required this.onDateTap,
    required this.onDateCreateTask,
    required this.onTaskDrop,
  });
  final double? fullHeight;
  final DateTime focus;
  final DateTime today;
  final int firstDayOfWeek;
  final Map<DateTime, List<Task>> tasksByDate;
  final ValueChanged<DateTime> onDateTap;
  final ValueChanged<DateTime> onDateCreateTask;
  final void Function(Task task, DateTime date) onTaskDrop;

  static const weekdayHeight = AppSpacing.xxl;

  CalendarMonthLayout get layout => CalendarMonthLayout(focus, firstDayOfWeek);
  int get weekCount => layout.rows;

  @override
  Widget build(BuildContext context) {
    final first = DateTime(focus.year, focus.month);
    final anchor = weekStartDate(first, firstDayOfWeek: firstDayOfWeek);
    final rows = weekCount;
    final c = context.tokenColors;
    return Column(
      children: [
        Container(
          foregroundDecoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: c.dividerLine,
                width: AppSpacing.dividerWidth,
              ),
            ),
          ),
          key: const ValueKey('month-weekdays'),
          height: weekdayHeight,
          child: Row(
            children: [
              for (int i = 0; i < 7; i++)
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '周${'一二三四五六日'[(firstDayOfWeek + i - 1) % 7]}',
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: PartnerTypography.bodySmall,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Expanded(child: _weeks(anchor, rows, context)),
      ],
    );
  }

  Widget _weeks(DateTime anchor, int rows, BuildContext context) {
    final contents = Column(
      children: [
        for (int r = 0; r < rows; r++)
          Expanded(
            child: KeyedSubtree(
              key: ValueKey('month-week-$r'),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int col = 0; col < 7; col++)
                    Expanded(
                      child: _cell(
                        DateTime(
                          anchor.year,
                          anchor.month,
                          anchor.day + r * 7 + col,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
    final height = fullHeight;
    if (height == null) return contents;
    // 固定每行的字形与高度，裁去选中周前后的空间，首尾周也能准确停靠。
    final selected = layout.rowOf(focus.day);
    final bodyHeight = height - weekdayHeight;
    return ClipRect(
      child: OverflowBox(
        alignment: Alignment(0, 2 * selected / (rows - 1) - 1),
        minHeight: bodyHeight,
        maxHeight: bodyHeight,
        child: contents,
      ),
    );
  }

  Widget _cell(DateTime date) => DateCell(
    key: ValueKey('month-date-${date.toIso8601String()}'),
    date: date,
    inMonth: date.month == focus.month,
    today: DateUtils.isSameDay(date, today),
    selected: DateUtils.isSameDay(date, focus),
    tasks: tasksByDate[date] ?? const <Task>[],
    onSelect: () => onDateTap(date),
    onCreate: () => onDateCreateTask(date),
    onDrop: (task) => onTaskDrop(task, date),
  );
}
