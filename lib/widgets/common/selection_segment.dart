import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/semantic_colors.dart';
import '../../data/db/databases.dart';

/// 一行在「连续选中段」中的位置。
///
/// 按**可见行序**（前序展平 + 折叠过滤后的渲染顺序）把连续选中的行切成段：
/// 段长 1 → [only]；否则首行 [first]、末行 [last]、中间行 [middle]。
/// 未选中行一律 [none]。段位置决定选中框画哪几条边、圆哪些角：
/// 相邻两行的交界处（first 的下边 / last 的上边 / middle 的上下边）零线，
/// 整段读起来是一个连续的选区，而不是一摞独立的小盒子。
enum SelectionSegmentSlot { none, only, first, middle, last }

/// 按可见行序计算每行的选中段位置。
class SelectionSegmentResolver {
  SelectionSegmentResolver._();

  /// 按「可见行序」计算每行的选中段位置。
  ///
  /// [orderedVisibleTasks] 必须是渲染顺序（前序展平 + 折叠过滤后），
  /// 顺序错了一段就会断开或粘连。[isSelected] 为真的**连续**子序列构成一段：
  /// 长度 1 → [SelectionSegmentSlot.only]；否则首 [SelectionSegmentSlot.first]、
  /// 末 [SelectionSegmentSlot.last]、中间 [SelectionSegmentSlot.middle]。
  /// 返回值长度恒等于输入长度，未选中行对应 [SelectionSegmentSlot.none]。
  static List<SelectionSegmentSlot> resolve({
    required List<TaskRow> orderedVisibleTasks,
    required bool Function(TaskRow task) isSelected,
  }) {
    final result = List<SelectionSegmentSlot>.filled(
      orderedVisibleTasks.length,
      SelectionSegmentSlot.none,
    );
    var i = 0;
    while (i < orderedVisibleTasks.length) {
      if (!isSelected(orderedVisibleTasks[i])) {
        i++;
        continue;
      }
      final start = i;
      while (i < orderedVisibleTasks.length &&
          isSelected(orderedVisibleTasks[i])) {
        i++;
      }
      final end = i; // 开区间
      final length = end - start;
      if (length == 1) {
        result[start] = SelectionSegmentSlot.only;
      } else {
        result[start] = SelectionSegmentSlot.first;
        for (var k = start + 1; k < end - 1; k++) {
          result[k] = SelectionSegmentSlot.middle;
        }
        result[end - 1] = SelectionSegmentSlot.last;
      }
    }
    return result;
  }
}

/// 选中段的框与底色。
///
/// 分层顺序（从下到上）：**段底色 → 子树内容 → 段描边**。
/// - 底色：`SemanticColors.selectionSurface`（选中行内部填充），
///   用 `DecoratedBox` 画在 [child] **之下**——嵌入行因此能盖住缩进区
///   与祖先竖线区（选中行的框必须覆盖整行宽度，不只是内容区）。
/// - 描边：[SelectionSegmentBorderPainter] 走 `CustomPaint.foregroundPainter`
///   画在 [child] **之上**，且不参与命中测试（foreground painter 默认
///   hitTest 为 null，手势原样穿透），选中行的点按/长按不受影响。
/// - 边与角按 [slot] 分配：only 四边四角；first 上+左右、上两角；
///   middle 只画左右通高侧边；last 下+左右、下两角。
///   交界处必须零线：first 不画下边、middle 上下都不画、last 不画上边。
///
/// [slot] 为 [SelectionSegmentSlot.none] 时原样返回 [child]，零额外层级。
///
/// **外壳自绘不透明底色的场景**（如 TaskCard 根卡的 `AppCard`）：底色画在
/// child 之下会被外壳盖住，置 [fillAboveChild] 为真后底色与描边一起画在
/// 外壳之上——底色是 10% 主色淡染，罩在不透明面上与画在其下视觉等价。
class SelectionSegmentDecoration extends StatefulWidget {
  final SelectionSegmentSlot slot;

  final Widget child;

  /// 底色（选中行内部填充）。
  final bool fillBackground;

  /// 底色画在 child 之上（外壳自绘不透明底色时用），默认画在其下。
  final bool fillAboveChild;

  const SelectionSegmentDecoration({
    super.key,
    required this.slot,
    required this.child,
    this.fillBackground = true,
    this.fillAboveChild = false,
  });

  @override
  State<SelectionSegmentDecoration> createState() =>
      _SelectionSegmentDecorationState();
}

class _SelectionSegmentDecorationState
    extends State<SelectionSegmentDecoration> {
  @override
  Widget build(BuildContext context) {
    if (widget.slot == SelectionSegmentSlot.none) return widget.child;
    Widget child = widget.child;
    if (widget.fillBackground && !widget.fillAboveChild) {
      // 底色画在 child 之下（DecoratedBox 先画自身再画 child）。
      child = DecoratedBox(
        decoration: BoxDecoration(
          color: SemanticColors.selectionSurface(context),
        ),
        child: child,
      );
    }
    // 描边画在 child 之上（foregroundPainter），不拦截手势。
    return CustomPaint(
      foregroundPainter: SelectionSegmentBorderPainter(
        slot: widget.slot,
        color: SemanticColors.selectionBorder(context),
        radius: context.shape.selectionRadius,
        fillColor: widget.fillBackground && widget.fillAboveChild
            ? SemanticColors.selectionSurface(context)
            : null,
      ),
      child: child,
    );
  }
}

/// 选中段描边画笔：按 [slot] 画边与圆角，交界处零线。
///
/// 线宽 1.5，路径整体内缩 [strokeWidth]/2 保证描边完整落在自身边界内。
/// 圆角路径方向随 slot 不同：first 沿「左下→上→右下」顺时针走，
/// last 沿「左上→下→右上」逆时针走，圆弧的 sweep 方向因此相反。
class SelectionSegmentBorderPainter extends CustomPainter {
  final SelectionSegmentSlot slot;

  final Color color;

  /// 圆角值（`context.shape.selectionRadius`）。
  final double radius;

  /// 画在内容之上的底色（null = 不画底色，只画描边）。
  final Color? fillColor;

  final double strokeWidth;

  SelectionSegmentBorderPainter({
    required this.slot,
    required this.color,
    required this.radius,
    this.fillColor,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (slot == SelectionSegmentSlot.none) return;
    final w = size.width;
    final h = size.height;
    if (fillColor != null) {
      final fillPath = Path();
      switch (slot) {
        case SelectionSegmentSlot.none:
          break;
        case SelectionSegmentSlot.only:
          fillPath.addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              Radius.circular(radius),
            ),
          );
        case SelectionSegmentSlot.first:
          // 上两角圆，下两角直角。
          fillPath.addRRect(
            RRect.fromRectAndCorners(
              Offset.zero & size,
              topLeft: Radius.circular(radius),
              topRight: Radius.circular(radius),
            ),
          );
        case SelectionSegmentSlot.middle:
          fillPath.addRect(Offset.zero & size);
        case SelectionSegmentSlot.last:
          // 下两角圆，上两角直角。
          fillPath.addRRect(
            RRect.fromRectAndCorners(
              Offset.zero & size,
              bottomLeft: Radius.circular(radius),
              bottomRight: Radius.circular(radius),
            ),
          );
      }
      canvas.drawPath(fillPath, Paint()..color = fillColor!);
    }
    final inset = strokeWidth / 2;
    // 小行高/窄行宽下圆角不得大于半边，避免路径自交。
    final r = math.max(
      0.0,
      math.min(radius, math.min(w - strokeWidth, h - strokeWidth) / 2),
    );
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    final path = Path();
    switch (slot) {
      case SelectionSegmentSlot.none:
        return;
      case SelectionSegmentSlot.only:
        // 四边四角：整段独立闭合。
        path.addRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(inset, inset, w - strokeWidth, h - strokeWidth),
            Radius.circular(r),
          ),
        );
      case SelectionSegmentSlot.first:
        // 上+左+右，无下边（与 middle/last 交界零线）。顺时针走。
        path.moveTo(inset, h);
        path.lineTo(inset, inset + r);
        if (r > 0) {
          path.arcToPoint(
            Offset(inset + r, inset),
            radius: Radius.circular(r),
            clockwise: true,
          );
        } else {
          path.lineTo(inset, inset);
        }
        path.lineTo(w - inset - r, inset);
        if (r > 0) {
          path.arcToPoint(
            Offset(w - inset, inset + r),
            radius: Radius.circular(r),
            clockwise: true,
          );
        } else {
          path.lineTo(w - inset, inset);
        }
        path.lineTo(w - inset, h);
      case SelectionSegmentSlot.middle:
        // 只画左右两条通高侧边，上下都不画（两处交界零线）。
        path.moveTo(inset, 0);
        path.lineTo(inset, h);
        path.moveTo(w - inset, 0);
        path.lineTo(w - inset, h);
      case SelectionSegmentSlot.last:
        // 下+左+右，无上边（与 middle/first 交界零线）。逆时针走。
        path.moveTo(inset, 0);
        path.lineTo(inset, h - inset - r);
        if (r > 0) {
          path.arcToPoint(
            Offset(inset + r, h - inset),
            radius: Radius.circular(r),
            clockwise: false,
          );
        } else {
          path.lineTo(inset, h - inset);
        }
        path.lineTo(w - inset - r, h - inset);
        if (r > 0) {
          path.arcToPoint(
            Offset(w - inset, h - inset - r),
            radius: Radius.circular(r),
            clockwise: false,
          );
        } else {
          path.lineTo(w - inset, h - inset);
        }
        path.lineTo(w - inset, 0);
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant SelectionSegmentBorderPainter old) =>
      old.slot != slot ||
      old.color != color ||
      old.radius != radius ||
      old.fillColor != fillColor ||
      old.strokeWidth != strokeWidth;
}
