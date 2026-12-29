import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/theme/partner_theme.dart';

/// 最小触摸目标组件。
///
/// 与 [ConstrainedBox] 不同，本组件**不改变布局大小**，
/// 仅扩展 hit test 区域至 [minWidth] x [minHeight]。
///
/// 这意味着：视觉上子组件保持原始尺寸，但手指点击到
/// 子组件周围（扩展区域内）也能触发交互。
class MinTouchTarget extends StatelessWidget {
  final Widget child;
  final double? minWidth;
  final double? minHeight;
  final String? tooltip;

  /// 悬停/长按提示的触发方式；缺省按 Flutter 默认（长按弹提示）。
  ///
  /// 行本身要接长按拖拽时传 [TooltipTriggerMode.manual]——[Tooltip] 包在 child 外，
  /// 它的长按识别器先注册、480ms 到期会先 accept，拖拽永远起不来；可访问性文案
  /// 由外层 Semantics 承担。
  final TooltipTriggerMode? tooltipTriggerMode;

  final bool centerAlign;

  const MinTouchTarget({
    super.key,
    required this.child,
    this.minWidth,
    this.minHeight,
    this.tooltip,
    this.tooltipTriggerMode,
    this.centerAlign = true,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveMinWidth = minWidth ?? PartnerTheme.sizeTouchTarget;
    final effectiveMinHeight = minHeight ?? PartnerTheme.sizeTouchTarget;

    Widget result = _HitTestExpander(
      minWidth: effectiveMinWidth,
      minHeight: effectiveMinHeight,
      child: child,
    );

    if (tooltip != null) {
      result = Tooltip(
        message: tooltip!,
        triggerMode: tooltipTriggerMode,
        child: result,
      );
    }

    return Semantics(
      container: true,
      button: true,
      child: result,
    );
  }
}

/// 通过自定义 RenderBox 扩展 hit test 区域，但不改变布局大小。
class _HitTestExpander extends SingleChildRenderObjectWidget {
  final double minWidth;
  final double minHeight;

  const _HitTestExpander({
    required this.minWidth,
    required this.minHeight,
    required Widget child,
  }) : super(child: child);

  @override
  RenderObject createRenderObject(BuildContext context) {
    return RenderHitTestExpander(
      minWidth: minWidth,
      minHeight: minHeight,
    );
  }

  @override
  void updateRenderObject(BuildContext context, RenderHitTestExpander renderObject) {
    renderObject
      ..minWidth = minWidth
      ..minHeight = minHeight;
  }
}

/// 自定义 RenderBox：布局大小 = 子组件大小，hit test 区域扩展至 minWidth x minHeight。
class RenderHitTestExpander extends RenderProxyBox {
  double _minWidth;
  double _minHeight;

  RenderHitTestExpander({
    required double minWidth,
    required double minHeight,
  })  : _minWidth = minWidth,
        _minHeight = minHeight;

  double get minWidth => _minWidth;
  set minWidth(double value) {
    if (_minWidth != value) {
      _minWidth = value;
      markNeedsLayout();
    }
  }

  double get minHeight => _minHeight;
  set minHeight(double value) {
    if (_minHeight != value) {
      _minHeight = value;
      markNeedsLayout();
    }
  }

  @override
  void performLayout() {
    // 子组件按自身约束布局，本组件大小 = 子组件大小（不撑大）
    child!.layout(constraints, parentUsesSize: true);
    size = child!.size;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    // 仅在子组件小于最小尺寸的维度上向外扩展，绝不截断子组件本身。
    // 原实现用 (minWidth - childSize.width) / 2 可能为负，导致 expandedRect
    // 宽度反小于子组件宽度，使子组件左右两端（如标签上的小叉号）落在
    // 扩展矩形之外而无法响应点击。
    final childSize = child!.size;
    final expandDx = math.max(0.0, (minWidth - childSize.width) / 2);
    final expandDy = math.max(0.0, (minHeight - childSize.height) / 2);

    // 子组件两个维度都已 >= 最小尺寸，直接走默认逻辑
    if (expandDx <= 0 && expandDy <= 0) {
      return super.hitTest(result, position: position);
    }

    final expandedRect = Rect.fromCenter(
      center: childSize.center(Offset.zero),
      width: childSize.width + expandDx * 2,
      height: childSize.height + expandDy * 2,
    );

    if (expandedRect.contains(position)) {
      // 将点击位置映射到子组件坐标系
      final childPosition = Offset(
        (position.dx - expandDx).clamp(0.0, childSize.width),
        (position.dy - expandDy).clamp(0.0, childSize.height),
      );
      return result.addWithPaintOffset(
        offset: Offset.zero,
        position: childPosition,
        hitTest: (BoxHitTestResult result, Offset position) {
          return child!.hitTest(result, position: childPosition);
        },
      );
    }
    return false;
  }
}
