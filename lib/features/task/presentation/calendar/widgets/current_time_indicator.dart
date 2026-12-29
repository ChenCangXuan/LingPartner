import 'dart:async';
import 'package:flutter/material.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';

class CurrentTimeIndicator extends StatefulWidget {
  const CurrentTimeIndicator({
    super.key,
    required this.startHour,
    required this.endHour,
    required this.hourHeight,
  });

  final int startHour;
  final int endHour;
  final double hourHeight;

  @override
  State<CurrentTimeIndicator> createState() => _CurrentTimeIndicatorState();
}

class _CurrentTimeIndicatorState extends State<CurrentTimeIndicator> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final currentHour = now.hour + now.minute / 60.0;
    if (currentHour < widget.startHour || currentHour > widget.endHour) {
      return const SizedBox.shrink();
    }

    final topOffset = (currentHour - widget.startHour) * widget.hourHeight;

    final tokens = CalendarTokens.of(context);
    // 当前时刻线是「你在哪儿」的指示，不是错误：原取 errorOf（红）违反
    // 「红色只表不可恢复」，且 'NOW' 是全应用唯一裸露的英文标签（§8.12c.5）。
    final indicatorColor = context.tokenColors.primary;

    return Positioned(
      top: topOffset,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: AppSpacing.xs),
                child: Text(
                  '此刻',
                  style: TextStyle(
                    fontFamily: SymNexTypography.fontFamilySans,
                    fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                    fontSize: tokens.weekdayLabel,
                    fontWeight: FontWeight.w600,
                    color: indicatorColor,
                    height: 1.0,
                  ),
                ),
              ),
            ),
            Container(
              height: tokens.insertIndicatorHeight,
              color: indicatorColor.withValues(alpha: 0.8),
            ),
          ],
        ),
      ),
    );
  }
}
