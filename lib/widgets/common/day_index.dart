import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';

enum DayIndexLayout { week, checklist, note }

/// 日号与说明。日期取自各页的逻辑日或记录时间，不在组件里重新判定今天。
class DayIndex extends StatelessWidget {
  const DayIndex({
    super.key,
    required this.date,
    required this.layout,
    required this.foreground,
    required this.caption,
    required this.captionStyle,
    this.isToday = false,
    this.decoration,
  });

  final DateTime date;
  final DayIndexLayout layout;
  final Color foreground;
  final String caption;
  final TextStyle captionStyle;
  final bool isToday;
  final TextDecoration? decoration;

  static String weekday(DateTime date) => '周${'一二三四五六日'[date.weekday - 1]}';

  @override
  Widget build(BuildContext context) {
    final compact = layout == DayIndexLayout.checklist;
    final day = Text(
      layout == DayIndexLayout.note
          ? date.day.toString().padLeft(2, '0')
          : date.day.toString(),
      style: PartnerTypography.dayNumber.copyWith(
        color: foreground,
        fontSize: compact ? PartnerTypography.titleLarge : null,
        decoration: decoration,
      ),
    );
    final label = Text(caption, style: captionStyle, softWrap: false);
    if (layout == DayIndexLayout.week) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          day,
          const SizedBox(width: AppSpacing.s1_5),
          label,
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: compact && isToday
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    day,
                    const SizedBox(width: AppSpacing.xs),
                    SizedBox.square(
                      key: const ValueKey('day-index.today-dot'),
                      dimension: AppSpacing.xs,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: foreground,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ],
                )
              : day,
        ),
        FittedBox(fit: BoxFit.scaleDown, child: label),
      ],
    );
  }
}
