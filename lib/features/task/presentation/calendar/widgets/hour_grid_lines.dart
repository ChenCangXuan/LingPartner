import 'package:flutter/material.dart';
import '../../../../../core/theme/app_spacing.dart';

class HourGridLines extends StatelessWidget {
  final int lineCount;
  final double hourHeight;
  final Color lineColor;

  const HourGridLines({
    super.key,
    required this.lineCount,
    required this.hourHeight,
    required this.lineColor,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: List.generate(lineCount, (index) {
        return Positioned(
          top: (index + 1) * hourHeight,
          left: 0,
          right: 0,
          child: Container(
            // 小时网格线厚度走全站分隔线令牌，勿写字面量。
            height: AppSpacing.dividerWidth,
            color: lineColor,
          ),
        );
      }),
    );
  }
}
