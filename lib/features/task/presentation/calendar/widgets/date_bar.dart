import 'package:flutter/material.dart';

import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';

class DateBar extends StatelessWidget {
  final List<DateTime> dates;
  final DateTime? selectedDate;
  final DateTime? today;
  final ValueChanged<DateTime>? onDateTap;
  final bool invertTodayHighlight;
  final bool showSelectedState;
  final double? leftPadding;
  final bool singleDateMode;
  final Set<DateTime>? taskDates;

  /// 每个日期的任务数。
  ///
  /// 给了它就优先用它：≥2 显示数字，1 显示圆点，0 留空。
  /// 周视图高并发日的时间块会退化成无字色条，数量只能在头条读。
  final Map<DateTime, int>? taskCounts;
  final int firstDayOfWeek;

  const DateBar({
    super.key,
    required this.dates,
    this.selectedDate,
    this.today,
    this.onDateTap,
    this.invertTodayHighlight = false,
    this.showSelectedState = true,
    this.leftPadding,
    this.singleDateMode = false,
    this.taskDates,
    this.taskCounts,
    this.firstDayOfWeek = 1,
  });

  static List<String> _getWeekdayLabels(int firstDayOfWeek) {
    const allLabels = ['一', '二', '三', '四', '五', '六', '日'];
    if (firstDayOfWeek == 7) {
      return ['日', '一', '二', '三', '四', '五', '六'];
    }
    return allLabels;
  }

  /// 该日任务数：优先用 [taskCounts]（数量），回落到 [taskDates]（只知有无）。
  int _countFor(DateTime date) {
    final key = DateTime(date.year, date.month, date.day);
    if (taskCounts != null) return taskCounts![key] ?? 0;
    return (taskDates != null && taskDates!.contains(key)) ? 1 : 0;
  }

  int _weekdayIndex(DateTime date, int firstDayOfWeek) {
    final w = date.weekday;
    return (w - firstDayOfWeek + 7) % 7;
  }

  @override
  Widget build(BuildContext context) {
    final t = CalendarTokens.of(context);
    final today = this.today ?? DateTime.now();

    if (singleDateMode && dates.length == 1) {
      final date = dates.first;
      final isToday = DateUtils.isSameDay(date, today);
      final weekday = _getWeekdayLabels(
        firstDayOfWeek,
      )[_weekdayIndex(date, firstDayOfWeek)];
      final hasTask = _countFor(date) > 0;
      return SizedBox(
        height: t.dateBarHeight,
        child: Padding(
          padding: EdgeInsets.only(
            left: leftPadding ?? 0,
            right: t.bodyRightMargin,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                '${date.month}月${date.day}日',
                style: TextStyle(
                  fontFamily: SymNexTypography.fontFamilySans,
                  fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                  fontSize: t.cellDate,
                  fontWeight: FontWeight.w600,
                  color: SymNexColors.textPrimaryOf(context),
                ),
              ),
              const SizedBox(width: AppSpacing.s1_5),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.s1_5,
                  vertical: AppSpacing.half,
                ),
                decoration: smoothDecoration(
                  color: isToday
                      ? Theme.of(context).colorScheme.primary
                            .withValues(alpha: 0.15)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(context.shape.radiusXs),
                ),
                child: Text(
                  '周$weekday',
                  style: TextStyle(
                    fontFamily: SymNexTypography.fontFamilySans,
                    fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                    fontSize: t.weekdayLabel,
                    color: isToday
                        ? context.tokenColors.primaryText
                        : SymNexColors.textTertiaryOf(context),
                  ),
                ),
              ),
              if (hasTask) ...[
                const SizedBox(width: AppSpacing.xs),
                Container(
                  width: t.taskDotSize,
                  height: t.taskDotSize,
                  decoration: BoxDecoration(
                    color: t.cellTodayBgColor,
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Semantics(
      label: 'date_bar',
      child: SizedBox(
        height: t.dateBarHeight,
        child: Padding(
          padding: EdgeInsets.only(right: t.bodyRightMargin),
          child: Row(
            children: [
              if (leftPadding != null) SizedBox(width: leftPadding),
              for (int i = 0; i < dates.length; i++)
                Expanded(child: _column(context, dates[i], i, today)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _column(
    BuildContext context,
    DateTime date,
    int index,
    DateTime today,
  ) {
    final color = context.tokenColors;
    final current = DateUtils.isSameDay(date, today);
    final count = _countFor(date);
    final weekday = '一二三四五六日'[date.weekday - 1];
    return Semantics(
      label: 'date_bar_col_$index',
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onDateTap?.call(date),
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xs,
            vertical: AppSpacing.half,
          ),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${date.day}日  周$weekday',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    height: PartnerTypography.metricLabel.height,
                    fontWeight: FontWeight.w700,
                    color: current ? color.primaryText : color.textPrimary,
                  ),
                ),
                Text(
                  '$count 件',
                  style: TextStyle(
                    fontSize: PartnerTypography.label,
                    height: PartnerTypography.metricLabel.height,
                    color: color.textSecondary,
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
