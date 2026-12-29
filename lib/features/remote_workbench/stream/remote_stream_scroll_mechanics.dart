/// 远控消息流双向中心锚定五件套：
/// 1. [RemoteFollowScrollPhysics]：流式贴底同帧布局跟随，零抖动零回弹；
/// 2. 触屏手指计数器锁（由 [RemoteMessageStream] 的 Pointer 监听驱动）；
/// 3. [RemoteTopBoundedScrollController] / [RemoteTopBoundedScrollPosition]：短会话贴顶消除顶部死白；
/// 4. [RemoteOverscrollForwarder]：内嵌工具/代码块滚到头无缝穿透外层滚动；
/// 5. 上翻历史加载时的 `_prependAnchor / _prependCorrection` 同帧偏移补偿。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show precisionErrorTolerance;
import 'package:flutter/widgets.dart';

/// 贴底跟随物理特性：处于跟随态且当前本就贴在底部时，内容高度变化在同一轮布局里
/// 直接落到新的 `maxScrollExtent`，避免先露缝再弹回的视觉抖动。
/// 拖动、惯性滑行或手指按住期间绝不插手。
class RemoteFollowScrollPhysics extends ScrollPhysics {
  const RemoteFollowScrollPhysics({
    required this.follows,
    super.parent,
  });

  final bool Function() follows;

  @override
  RemoteFollowScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      RemoteFollowScrollPhysics(
        follows: follows,
        parent: buildParent(ancestor),
      );

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final double adjusted = super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
    if (isScrolling || velocity != 0 || !follows()) return adjusted;
    final double at = math.max(newPosition.pixels, oldPosition.pixels);
    if (oldPosition.maxScrollExtent - at > 1.0) return adjusted;
    return newPosition.maxScrollExtent;
  }
}

/// 中心锚定视口的顶部边界与上翻补偿滚动控制器。
class RemoteTopBoundedScrollController extends ScrollController {
  RemoteTopBoundedScrollController({
    required this.leadingBoundary,
    required this.prependCorrection,
    super.initialScrollOffset,
    super.keepScrollOffset,
    super.debugLabel,
  });

  final double? Function() leadingBoundary;
  final double Function() prependCorrection;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => RemoteTopBoundedScrollPosition(
    leadingBoundary: leadingBoundary,
    prependCorrection: prependCorrection,
    physics: physics,
    context: context,
    initialPixels: initialScrollOffset,
    keepScrollOffset: keepScrollOffset,
    oldPosition: oldPosition,
    debugLabel: debugLabel,
  );
}

/// 保持中心锚定坐标系的同时：
/// - 在维度收敛阶段先应用上翻加载偏移补偿 [prependCorrection]，保证可见内容不跳位；
/// - 当反向历史段不满半屏时，将人工归零的 `minScrollExtent` 推至真实内容顶边
///   [leadingBoundary]，消除短会话顶部死白并防止短内容被拖离顶部。
class RemoteTopBoundedScrollPosition extends ScrollPositionWithSingleContext {
  RemoteTopBoundedScrollPosition({
    required this.leadingBoundary,
    required this.prependCorrection,
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final double? Function() leadingBoundary;
  final double Function() prependCorrection;

  @override
  bool applyContentDimensions(
    double minScrollExtent,
    double maxScrollExtent,
  ) {
    final double correction = prependCorrection();
    if (correction.abs() > precisionErrorTolerance) {
      correctBy(correction);
      return false;
    }
    if (minScrollExtent == 0) {
      final double? leading = leadingBoundary();
      if (leading != null && leading.isFinite && leading > 0) {
        minScrollExtent = leading;
        maxScrollExtent = math.max(leading, maxScrollExtent);
      }
    }
    if (!hasContentDimensions || minScrollExtent == maxScrollExtent) {
      final double initial = hasContentDimensions
          ? pixels.clamp(minScrollExtent, maxScrollExtent).toDouble()
          : maxScrollExtent;
      if ((initial - pixels).abs() > precisionErrorTolerance) {
        correctPixels(initial);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// 嵌套纵向滚动区（工具输出、参数 JSON、差异块）的「到头穿透外层」转发器。
///
/// 内层滚到顶/底后继续拖动时，将未消费的纵向 [OverscrollNotification] 增量直接交给
/// 最近的外层纵向 [Scrollable]（消息流），避免手指卡死在代码块里拖不动外层列表。
class RemoteOverscrollForwarder extends StatelessWidget {
  const RemoteOverscrollForwarder({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ScrollableState? outer = Scrollable.maybeOf(
      context,
      axis: Axis.vertical,
    );
    if (outer == null) return child;
    return NotificationListener<OverscrollNotification>(
      onNotification: (OverscrollNotification notification) {
        if (notification.metrics.axis != Axis.vertical) return false;
        final ScrollPosition position = outer.position;
        final double target = (position.pixels + notification.overscroll)
            .clamp(position.minScrollExtent, position.maxScrollExtent)
            .toDouble();
        if (target != position.pixels) {
          position.jumpTo(target);
        }
        return true;
      },
      // 强制内层采用 ClampingScrollPhysics，确保各平台到边时稳定发出 OverscrollNotification。
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          overscroll: false,
          physics: const ClampingScrollPhysics(
            parent: RangeMaintainingScrollPhysics(),
          ),
        ),
        child: child,
      ),
    );
  }
}
