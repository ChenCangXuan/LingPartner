import 'package:flutter/material.dart';
import '../../core/accessibility/motion_helper.dart';
import '../../core/theme/palette/palette_slots.dart';

class AnimatedItem extends StatelessWidget {
  final int index;
  final Animation<double> animation;
  final Widget child;

  static const int maxStaggerItems = 10;
  static const int staggerDelayMs = 30;

  const AnimatedItem({
    super.key,
    required this.index,
    required this.animation,
    required this.child,
  });

  /// 单次入场动画（含全部错峰延迟）的总时长。
  ///
  /// 由当前预设的 [PaletteShape.listItem] 决定，调用点必须用
  /// [syncStaggerDuration] 把控制器校准到同一总时长，否则这里的
  /// Interval 分数会与控制器实际时长错配（表现为入场被截断或拖慢）。
  static Duration staggerTotalFor(PaletteShape shape) =>
      shape.listItem + const Duration(milliseconds: staggerDelayMs * maxStaggerItems);

  /// 首次入场前校准控制器时长（运行中改时长会让动画跳变，故只在此处设置）。
  static void syncStaggerDuration(AnimationController controller, PaletteShape shape) {
    final total = staggerTotalFor(shape);
    if (controller.duration != total) controller.duration = total;
  }

  @override
  Widget build(BuildContext context) {
    if (MotionHelper.shouldReduceMotion(context)) {
      return RepaintBoundary(child: child);
    }

    final shape = PaletteShape.of(context);
    final itemMs = shape.listItem.inMilliseconds;

    final cappedIndex = index.clamp(0, maxStaggerItems - 1);
    final totalMs = staggerTotalFor(shape).inMilliseconds;
    final begin = (cappedIndex * staggerDelayMs) / totalMs;
    final end = (cappedIndex * staggerDelayMs + itemMs) / totalMs;
    final interval = Interval(begin.clamp(0.0, 1.0), end.clamp(0.0, 1.0));

    final curvedAnimation = CurvedAnimation(
      parent: animation,
      curve: interval,
    );

    return RepaintBoundary(
      child: FadeTransition(
        opacity: curvedAnimation,
        child: child,
      ),
    );
  }
}
