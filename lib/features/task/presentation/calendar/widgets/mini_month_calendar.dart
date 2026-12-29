import 'package:flutter/material.dart';

import '../../../../../core/theme/calendar_tokens.dart';

import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/accessibility/motion_helper.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../utils/calendar_utils.dart';

/// 月份按本周中间日确定。高亮和数字共用实际行距，不依赖屏幕宽度。
class MiniMonthCalendar extends StatelessWidget {
  const MiniMonthCalendar({
    super.key,
    required this.month,
    required this.start,
    required this.today,
    required this.firstDayOfWeek,
    required this.onDateTap,
    required this.taskDates,
    this.dateSize = PartnerTypography.label,
  });

  final DateTime month;
  final DateTime start;
  final DateTime today;
  final int firstDayOfWeek;
  final ValueChanged<DateTime> onDateTap;
  final Set<DateTime> taskDates;
  final double dateSize;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final anchor = weekStartDate(
      DateTime(month.year, month.month),
      firstDayOfWeek: firstDayOfWeek,
    );
    DateTime at(int offset) =>
        DateTime(anchor.year, anchor.month, anchor.day + offset);
    final row = List.generate(6, (i) => at(i * 7)).indexOf(start);
    return LayoutBuilder(
      builder: (context, box) {
        final height = box.maxHeight / 6;
        final underline = AppSpacing.hairline.clamp(0.0, height);
        return Stack(
          fit: StackFit.expand,
          children: [
            if (row >= 0)
              AnimatedPositioned(
                key: const ValueKey('week-highlight'),
                duration: MotionHelper.effectiveDuration(
                  context,
                  const Duration(milliseconds: 220),
                ),
                curve: Curves.easeOutCubic,
                top: (row + 1) * height - underline,
                left: AppSpacing.half,
                right: AppSpacing.half,
                height: underline,
                child: IgnorePointer(child: ColoredBox(color: c.primaryText)),
              ),
            Column(
              children: [
                for (int r = 0; r < 6; r++)
                  Expanded(
                    child: Row(
                      children: [
                        for (int i = 0; i < 7; i++)
                          Expanded(
                            child: _buildDay(context, at(r * 7 + i), row == r),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _buildDay(BuildContext context, DateTime date, bool selected) {
    final c = context.tokenColors;
    final current = DateUtils.isSameDay(date, today);
    final hasTasks = taskDates.contains(date);
    final outside = date.month != month.month;
    final strong = !outside && (selected || hasTasks);
    return Semantics(
      selected: selected,
      button: true,
      label: '${date.month}月${date.day}日${hasTasks ? '，有任务' : ''}',
      onTap: () => onDateTap(date),
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onDateTap(date),
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              '${date.day}',
              style: PartnerTypography.monoNum(
                outside
                    ? CalendarTokens.of(context).cellNonMonthTextColor
                    : current
                    ? c.statusInfo
                    : c.textPrimary,
                size: dateSize,
                weight: outside
                    ? FontWeight.w500
                    : strong || current
                    ? FontWeight.w700
                    : FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
