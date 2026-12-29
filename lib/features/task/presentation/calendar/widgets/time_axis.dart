import 'package:flutter/material.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../compat/symnex_names.dart';

class TimeAxis extends StatelessWidget {
  final int startHour;
  final int endHour;
  final double hourHeight;
  final ScrollController? scrollController;

  const TimeAxis({
    super.key,
    this.startHour = 0,
    this.endHour = 24,
    this.hourHeight = 48.0,
    this.scrollController,
  });

  @override
  Widget build(BuildContext context) {
    final t = CalendarTokens.of(context);
    final totalWidth = t.timeAxisWidth + t.timeAxisGap;
    final hourCount = endHour - startHour;

    return Semantics(
      label: 'time_axis',
      child: SizedBox(
      width: totalWidth,
      child: CustomScrollView(
        controller: scrollController,
        physics: const NeverScrollableScrollPhysics(),
        slivers: [
          SliverList(
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                final hour = startHour + index;
                final label = '$hour';

                return Semantics(
                  label: '$hour:00',
                  child: SizedBox(
                  height: hourHeight,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: t.timeAxisWidth,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 2.0),
                          child: Text(
                            label,
                            style: TextStyle(
                              fontFamily: SymNexTypography.fontFamilySans,
                              fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                              fontSize: t.timeLabel,
                              color: SymNexColors.textSecondaryOf(context),
                              height: 1.0,
                            ),
                            textAlign: TextAlign.right,
                          ),
                        ),
                      ),
                      SizedBox(width: t.timeAxisGap),
                      Expanded(
                        child: Divider(
                          height: AppSpacing.dividerWidth,
                          thickness: AppSpacing.dividerWidth,
                          color: t.gridLineColor,
                        ),
                      ),
                    ],
                  ),
                  ),
                );
              },
              childCount: hourCount,
            ),
          ),
        ],
      ),
      ),
    );
  }
}
