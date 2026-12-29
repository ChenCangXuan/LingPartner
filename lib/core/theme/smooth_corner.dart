import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 全站平滑超椭圆曲率默认系数（Figma 85% 连续平滑曲线）。
///
/// 取值区间 `[0.0, 1.0]`：`0.0` 退化为传统四分之一圆弧，`0.6` 接近 iOS 默认连续圆角，
/// `0.85` 在温和饱满的圆角弯度与长直边连续过渡之间取得平衡，兼顾「纸与原石」温润质感。
const double kSmoothCornerSmoothing = 0.85;

/// 构建 Figma 连续曲率超椭圆路径（逐角支持非对称半径与比例缩放防自交）。
///
/// 算法依据 Figma 公开的平滑圆角三段式（入角三次贝塞尔 → 中段圆弧 → 出角三次贝塞尔），
/// 当 `cornerSmoothing == 1.0` 且半径不超边长一半的一半时，中段圆弧收敛为 0，
/// 两条三次贝塞尔在 45 度顶点平滑相接；当半径逼近短边一半（如全圆胶囊）时，
/// 平滑系数自动线性收敛为 0，平滑退化为标准半圆端头，绝不产生自交或尖刺。
Path buildSmoothRectPath(
  Rect rect,
  BorderRadius borderRadius, {
  double cornerSmoothing = kSmoothCornerSmoothing,
}) {
  if (rect.isEmpty) {
    return Path()..addRect(rect);
  }
  final double s = cornerSmoothing.clamp(0.0, 1.0);
  if (s <= 0.001) {
    return Path()..addRRect(borderRadius.toRRect(rect));
  }

  final RRect scaled = borderRadius.toRRect(rect).scaleRadii();
  final double tl = math.min(scaled.tlRadiusX, scaled.tlRadiusY);
  final double tr = math.min(scaled.trRadiusX, scaled.trRadiusY);
  final double br = math.min(scaled.brRadiusX, scaled.brRadiusY);
  final double bl = math.min(scaled.blRadiusX, scaled.blRadiusY);

  if (tl <= 0.001 && tr <= 0.001 && br <= 0.001 && bl <= 0.001) {
    return Path()..addRect(rect);
  }

  final double left = rect.left;
  final double top = rect.top;
  final double right = rect.right;
  final double bottom = rect.bottom;
  final double w = rect.width;
  final double h = rect.height;

  final _SmoothCornerParams pTL = _computeCornerParams(
    radius: tl,
    smoothing: s,
    maxEdgeH: _availableRunIn(w, tl, tr),
    maxEdgeV: _availableRunIn(h, tl, bl),
  );
  final _SmoothCornerParams pTR = _computeCornerParams(
    radius: tr,
    smoothing: s,
    maxEdgeH: _availableRunIn(w, tr, tl),
    maxEdgeV: _availableRunIn(h, tr, br),
  );
  final _SmoothCornerParams pBR = _computeCornerParams(
    radius: br,
    smoothing: s,
    maxEdgeH: _availableRunIn(w, br, bl),
    maxEdgeV: _availableRunIn(h, br, tr),
  );
  final _SmoothCornerParams pBL = _computeCornerParams(
    radius: bl,
    smoothing: s,
    maxEdgeH: _availableRunIn(w, bl, br),
    maxEdgeV: _availableRunIn(h, bl, tl),
  );

  final Path path = Path();

  // 从左上角结束点（顶边起点）顺时针出发
  path.moveTo(left + pTL.p, top);

  // 顶边 → 右上角
  path.lineTo(right - pTR.p, top);
  if (pTR.r > 0.001) {
    if (pTR.isCircular) {
      path.arcToPoint(
        Offset(right, top + pTR.r),
        radius: Radius.circular(pTR.r),
        clockwise: true,
      );
    } else {
      path.cubicTo(
        right - (pTR.p - pTR.a),
        top,
        right - (pTR.p - pTR.a - pTR.b),
        top,
        right - (pTR.p - pTR.a - pTR.b - pTR.c),
        top + pTR.d,
      );
      if (pTR.hasArc) {
        path.arcToPoint(
          Offset(right - pTR.d, top + (pTR.p - pTR.a - pTR.b - pTR.c)),
          radius: Radius.circular(pTR.r),
          clockwise: true,
        );
      }
      path.cubicTo(
        right,
        top + (pTR.p - pTR.a - pTR.b),
        right,
        top + (pTR.p - pTR.a),
        right,
        top + pTR.p,
      );
    }
  }

  // 右边 → 右下角
  path.lineTo(right, bottom - pBR.p);
  if (pBR.r > 0.001) {
    if (pBR.isCircular) {
      path.arcToPoint(
        Offset(right - pBR.r, bottom),
        radius: Radius.circular(pBR.r),
        clockwise: true,
      );
    } else {
      path.cubicTo(
        right,
        bottom - (pBR.p - pBR.a),
        right,
        bottom - (pBR.p - pBR.a - pBR.b),
        right - pBR.d,
        bottom - (pBR.p - pBR.a - pBR.b - pBR.c),
      );
      if (pBR.hasArc) {
        path.arcToPoint(
          Offset(right - (pBR.p - pBR.a - pBR.b - pBR.c), bottom - pBR.d),
          radius: Radius.circular(pBR.r),
          clockwise: true,
        );
      }
      path.cubicTo(
        right - (pBR.p - pBR.a - pBR.b),
        bottom,
        right - (pBR.p - pBR.a),
        bottom,
        right - pBR.p,
        bottom,
      );
    }
  }

  // 底边 → 左下角
  path.lineTo(left + pBL.p, bottom);
  if (pBL.r > 0.001) {
    if (pBL.isCircular) {
      path.arcToPoint(
        Offset(left, bottom - pBL.r),
        radius: Radius.circular(pBL.r),
        clockwise: true,
      );
    } else {
      path.cubicTo(
        left + (pBL.p - pBL.a),
        bottom,
        left + (pBL.p - pBL.a - pBL.b),
        bottom,
        left + (pBL.p - pBL.a - pBL.b - pBL.c),
        bottom - pBL.d,
      );
      if (pBL.hasArc) {
        path.arcToPoint(
          Offset(left + pBL.d, bottom - (pBL.p - pBL.a - pBL.b - pBL.c)),
          radius: Radius.circular(pBL.r),
          clockwise: true,
        );
      }
      path.cubicTo(
        left,
        bottom - (pBL.p - pBL.a - pBL.b),
        left,
        bottom - (pBL.p - pBL.a),
        left,
        bottom - pBL.p,
      );
    }
  }

  // 左边 → 左上角
  path.lineTo(left, top + pTL.p);
  if (pTL.r > 0.001) {
    if (pTL.isCircular) {
      path.arcToPoint(
        Offset(left + pTL.r, top),
        radius: Radius.circular(pTL.r),
        clockwise: true,
      );
    } else {
      path.cubicTo(
        left,
        top + (pTL.p - pTL.a),
        left,
        top + (pTL.p - pTL.a - pTL.b),
        left + pTL.d,
        top + (pTL.p - pTL.a - pTL.b - pTL.c),
      );
      if (pTL.hasArc) {
        path.arcToPoint(
          Offset(left + (pTL.p - pTL.a - pTL.b - pTL.c), top + pTL.d),
          radius: Radius.circular(pTL.r),
          clockwise: true,
        );
      }
      path.cubicTo(
        left + (pTL.p - pTL.a - pTL.b),
        top,
        left + (pTL.p - pTL.a),
        top,
        left + pTL.p,
        top,
      );
    }
  }

  path.close();
  return path;
}

double _availableRunIn(double edgeLength, double r, double siblingR) {
  if (r <= 0.001) return 0.0;
  if (siblingR <= 0.001) return edgeLength;
  return edgeLength * (r / (r + siblingR));
}

class _SmoothCornerParams {
  final double r;
  final double p;
  final double a;
  final double b;
  final double c;
  final double d;
  final bool isCircular;
  final bool hasArc;

  const _SmoothCornerParams({
    required this.r,
    required this.p,
    required this.a,
    required this.b,
    required this.c,
    required this.d,
    required this.isCircular,
    required this.hasArc,
  });

  static const _SmoothCornerParams sharp = _SmoothCornerParams(
    r: 0,
    p: 0,
    a: 0,
    b: 0,
    c: 0,
    d: 0,
    isCircular: true,
    hasArc: false,
  );
}

_SmoothCornerParams _computeCornerParams({
  required double radius,
  required double smoothing,
  required double maxEdgeH,
  required double maxEdgeV,
}) {
  if (radius <= 0.001) return _SmoothCornerParams.sharp;
  final double maxP = math.min(maxEdgeH, maxEdgeV);
  if (maxP <= 0.001) return _SmoothCornerParams.sharp;

  final double r = math.min(radius, maxP);
  if (smoothing <= 0.001 || r >= maxP - 0.001) {
    return _SmoothCornerParams(
      r: r,
      p: r,
      a: 0,
      b: 0,
      c: 0,
      d: 0,
      isCircular: true,
      hasArc: true,
    );
  }

  final double p = math.min((1.0 + smoothing) * r, maxP);
  final double halfMaxP = maxP / 2.0;
  final double angleBeta;
  final double angleAlpha;
  if (r <= halfMaxP) {
    angleBeta = 90.0 * (1.0 - smoothing);
    angleAlpha = 45.0 * smoothing;
  } else {
    final double changePct = ((r - halfMaxP) / halfMaxP).clamp(0.0, 1.0);
    final double effectiveS = smoothing * (1.0 - changePct);
    angleBeta = 90.0 * (1.0 - effectiveS);
    angleAlpha = 45.0 * effectiveS;
  }

  final double angleTheta = (90.0 - angleBeta) / 2.0;
  final double p3ToP4 = r * math.tan(_degToRad(angleTheta / 2.0));
  final double circularSectionLength =
      math.sin(_degToRad(angleBeta / 2.0)) * r * math.sqrt2;
  final double c = p3ToP4 * math.cos(_degToRad(angleAlpha));
  final double d = c * math.tan(_degToRad(angleAlpha));
  final double b = math.max(0.0, (p - circularSectionLength - c - d) / 3.0);
  final double a = 2.0 * b;

  return _SmoothCornerParams(
    r: r,
    p: p,
    a: a,
    b: b,
    c: c,
    d: d,
    isCircular: false,
    hasArc: angleBeta > 0.05,
  );
}

double _degToRad(double deg) => deg * math.pi / 180.0;

BorderRadius _adjustRadiiForOffset(BorderRadius radius, double offset) {
  if (offset == 0.0) return radius;
  Radius adjust(Radius r) {
    if (r.x <= 0.0 && r.y <= 0.0) return Radius.zero;
    return Radius.elliptical(
      math.max(0.0, r.x + offset),
      math.max(0.0, r.y + offset),
    );
  }

  return BorderRadius.only(
    topLeft: adjust(radius.topLeft),
    topRight: adjust(radius.topRight),
    bottomLeft: adjust(radius.bottomLeft),
    bottomRight: adjust(radius.bottomRight),
  );
}

/// 具备 Figma 100% 连续曲率平滑圆角的 [OutlinedBorder]。
///
/// 可直接替代 `RoundedRectangleBorder`，用于 `ShapeDecoration`、`Material.shape`、
/// `InkWell.customBorder`、`ButtonStyle.shape`、`CardThemeData.shape`、`DialogThemeData.shape`、
/// `BottomSheetThemeData.shape`、`PopupMenuThemeData.shape` 与 `ShapeBorderClipper`。
class SmoothRectangleBorder extends OutlinedBorder {
  const SmoothRectangleBorder({
    super.side,
    this.borderRadius = BorderRadius.zero,
    this.cornerSmoothing = kSmoothCornerSmoothing,
  });

  /// 便捷构造：四角等半径的平滑超椭圆。
  SmoothRectangleBorder.circular(
    double radius, {
    super.side,
    this.cornerSmoothing = kSmoothCornerSmoothing,
  }) : borderRadius = BorderRadius.all(Radius.circular(radius));

  final BorderRadiusGeometry borderRadius;

  /// 平滑系数（0.0 = 标准圆弧，0.6 ≈ iOS，0.85 = 全站默认 Figma 平滑曲线）。
  final double cornerSmoothing;

  @override
  ShapeBorder scale(double t) {
    return SmoothRectangleBorder(
      side: side.scale(t),
      borderRadius: borderRadius * t,
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is SmoothRectangleBorder) {
      return SmoothRectangleBorder(
        side: BorderSide.lerp(a.side, side, t),
        borderRadius: BorderRadiusGeometry.lerp(a.borderRadius, borderRadius, t)!,
        cornerSmoothing: ui.lerpDouble(a.cornerSmoothing, cornerSmoothing, t) ??
            cornerSmoothing,
      );
    }
    if (a is RoundedRectangleBorder) {
      return SmoothRectangleBorder(
        side: BorderSide.lerp(a.side, side, t),
        borderRadius: BorderRadiusGeometry.lerp(a.borderRadius, borderRadius, t)!,
        cornerSmoothing: ui.lerpDouble(0.0, cornerSmoothing, t) ?? cornerSmoothing,
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is SmoothRectangleBorder) {
      return SmoothRectangleBorder(
        side: BorderSide.lerp(side, b.side, t),
        borderRadius: BorderRadiusGeometry.lerp(borderRadius, b.borderRadius, t)!,
        cornerSmoothing: ui.lerpDouble(cornerSmoothing, b.cornerSmoothing, t) ??
            b.cornerSmoothing,
      );
    }
    if (b is RoundedRectangleBorder) {
      return SmoothRectangleBorder(
        side: BorderSide.lerp(side, b.side, t),
        borderRadius: BorderRadiusGeometry.lerp(borderRadius, b.borderRadius, t)!,
        cornerSmoothing: ui.lerpDouble(cornerSmoothing, 0.0, t) ?? 0.0,
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  SmoothRectangleBorder copyWith({
    BorderSide? side,
    BorderRadiusGeometry? borderRadius,
    double? cornerSmoothing,
  }) {
    return SmoothRectangleBorder(
      side: side ?? this.side,
      borderRadius: borderRadius ?? this.borderRadius,
      cornerSmoothing: cornerSmoothing ?? this.cornerSmoothing,
    );
  }

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) {
    final BorderRadius resolved = borderRadius.resolve(textDirection);
    final double inset = side.strokeInset;
    final Rect innerRect = inset == 0.0 ? rect : rect.deflate(inset);
    final BorderRadius innerRadius = _adjustRadiiForOffset(resolved, -inset);
    return buildSmoothRectPath(
      innerRect,
      innerRadius,
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    final BorderRadius resolved = borderRadius.resolve(textDirection);
    return buildSmoothRectPath(
      rect,
      resolved,
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    switch (side.style) {
      case BorderStyle.none:
        break;
      case BorderStyle.solid:
        if (side.width <= 0.0) break;
        final BorderRadius resolved = borderRadius.resolve(textDirection);
        final double strokeOffset = side.strokeOffset / 2.0;
        final Rect strokeRect =
            strokeOffset == 0.0 ? rect : rect.inflate(strokeOffset);
        final BorderRadius strokeRadius =
            _adjustRadiiForOffset(resolved, strokeOffset);
        final Path path = buildSmoothRectPath(
          strokeRect,
          strokeRadius,
          cornerSmoothing: cornerSmoothing,
        );
        canvas.drawPath(path, side.toPaint());
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SmoothRectangleBorder &&
        other.side == side &&
        other.borderRadius == borderRadius &&
        other.cornerSmoothing == cornerSmoothing;
  }

  @override
  int get hashCode => Object.hash(side, borderRadius, cornerSmoothing);

  @override
  String toString() =>
      'SmoothRectangleBorder($side, $borderRadius, smoothing: $cornerSmoothing)';
}

/// 具备平滑超椭圆轮廓的输入框边框（继承自 [OutlineInputBorder]，完全兼容既有断言与浮动标签缺口）。
class SmoothOutlineInputBorder extends OutlineInputBorder {
  const SmoothOutlineInputBorder({
    super.borderSide = const BorderSide(),
    super.borderRadius = const BorderRadius.all(Radius.circular(4.0)),
    super.gapPadding = 4.0,
    this.cornerSmoothing = kSmoothCornerSmoothing,
  });

  final double cornerSmoothing;

  @override
  SmoothOutlineInputBorder copyWith({
    BorderSide? borderSide,
    BorderRadius? borderRadius,
    double? gapPadding,
    double? cornerSmoothing,
  }) {
    return SmoothOutlineInputBorder(
      borderSide: borderSide ?? this.borderSide,
      borderRadius: borderRadius ?? this.borderRadius,
      gapPadding: gapPadding ?? this.gapPadding,
      cornerSmoothing: cornerSmoothing ?? this.cornerSmoothing,
    );
  }

  @override
  SmoothOutlineInputBorder scale(double t) {
    return SmoothOutlineInputBorder(
      borderSide: borderSide.scale(t),
      borderRadius: borderRadius * t,
      gapPadding: gapPadding * t,
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  ShapeBorder? lerpFrom(ShapeBorder? a, double t) {
    if (a is SmoothOutlineInputBorder) {
      return SmoothOutlineInputBorder(
        borderRadius: BorderRadius.lerp(a.borderRadius, borderRadius, t)!,
        borderSide: BorderSide.lerp(a.borderSide, borderSide, t),
        gapPadding: ui.lerpDouble(a.gapPadding, gapPadding, t) ?? gapPadding,
        cornerSmoothing: ui.lerpDouble(a.cornerSmoothing, cornerSmoothing, t) ??
            cornerSmoothing,
      );
    }
    return super.lerpFrom(a, t);
  }

  @override
  ShapeBorder? lerpTo(ShapeBorder? b, double t) {
    if (b is SmoothOutlineInputBorder) {
      return SmoothOutlineInputBorder(
        borderRadius: BorderRadius.lerp(borderRadius, b.borderRadius, t)!,
        borderSide: BorderSide.lerp(borderSide, b.borderSide, t),
        gapPadding: ui.lerpDouble(gapPadding, b.gapPadding, t) ?? b.gapPadding,
        cornerSmoothing: ui.lerpDouble(cornerSmoothing, b.cornerSmoothing, t) ??
            b.cornerSmoothing,
      );
    }
    return super.lerpTo(b, t);
  }

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) {
    final double inset = borderSide.width;
    return buildSmoothRectPath(
      rect.deflate(inset),
      _adjustRadiiForOffset(borderRadius, -inset),
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    return buildSmoothRectPath(
      rect,
      borderRadius,
      cornerSmoothing: cornerSmoothing,
    );
  }

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0.0,
    double gapPercentage = 0.0,
    TextDirection? textDirection,
  }) {
    if (borderSide.style == BorderStyle.none || borderSide.width <= 0.0) return;

    final Paint paint = borderSide.toPaint();
    final double inset = borderSide.width / 2.0;
    final Rect strokeRect = rect.deflate(inset);
    final BorderRadius strokeRadius = _adjustRadiiForOffset(borderRadius, -inset);
    final Path path = buildSmoothRectPath(
      strokeRect,
      strokeRadius,
      cornerSmoothing: cornerSmoothing,
    );

    if (gapStart == null || gapExtent <= 0.0 || gapPercentage == 0.0) {
      canvas.drawPath(path, paint);
      return;
    }

    final double extent =
        ui.lerpDouble(0.0, gapExtent + gapPadding * 2.0, gapPercentage)!;
    final double start;
    switch (textDirection ?? TextDirection.ltr) {
      case TextDirection.rtl:
        start = gapStart + gapPadding - extent;
      case TextDirection.ltr:
        start = gapStart - gapPadding;
    }
    final Rect gapRect = Rect.fromLTWH(
      start,
      rect.top - borderSide.width * 2.0,
      extent,
      borderSide.width * 4.0 + 4.0,
    );
    canvas.save();
    canvas.clipRect(gapRect, clipOp: ui.ClipOp.difference);
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is SmoothOutlineInputBorder &&
        other.borderSide == borderSide &&
        other.borderRadius == borderRadius &&
        other.gapPadding == gapPadding &&
        other.cornerSmoothing == cornerSmoothing;
  }

  @override
  int get hashCode =>
      Object.hash(borderSide, borderRadius, gapPadding, cornerSmoothing);
}

/// 平滑超椭圆裁剪容器（仅用于图片、滚动内容、进度条等确需裁边的场合，替代 `ClipRRect`）。
class ClipSmoothRect extends StatelessWidget {
  const ClipSmoothRect({
    super.key,
    required this.borderRadius,
    this.cornerSmoothing = kSmoothCornerSmoothing,
    this.clipBehavior = Clip.antiAlias,
    this.child,
  });

  ClipSmoothRect.circular(
    double radius, {
    super.key,
    this.cornerSmoothing = kSmoothCornerSmoothing,
    this.clipBehavior = Clip.antiAlias,
    this.child,
  }) : borderRadius = BorderRadius.all(Radius.circular(radius));

  final BorderRadiusGeometry borderRadius;
  final double cornerSmoothing;
  final Clip clipBehavior;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return ClipPath(
      clipBehavior: clipBehavior,
      clipper: ShapeBorderClipper(
        shape: SmoothRectangleBorder(
          borderRadius: borderRadius,
          cornerSmoothing: cornerSmoothing,
        ),
        textDirection: Directionality.maybeOf(context),
      ),
      child: child,
    );
  }
}

/// 构造带平滑超椭圆外轮廓的 [ShapeDecoration]（可直接替换带圆角的 `BoxDecoration`，
/// 兼容 `Container`、`DecoratedBox` 与 `AnimatedContainer`）。
ShapeDecoration smoothDecoration({
  Color? color,
  Gradient? gradient,
  DecorationImage? image,
  BorderRadiusGeometry? borderRadius,
  double? radius,
  BorderSide side = BorderSide.none,
  Color? borderColor,
  double borderWidth = 1.0,
  List<BoxShadow>? shadows,
  double cornerSmoothing = kSmoothCornerSmoothing,
}) {
  final BorderRadiusGeometry resolvedRadius = borderRadius ??
      (radius != null ? BorderRadius.circular(radius) : BorderRadius.zero);
  final BorderSide resolvedSide = side != BorderSide.none
      ? side
      : (borderColor != null && borderWidth > 0.0
            ? BorderSide(color: borderColor, width: borderWidth)
            : BorderSide.none);
  return ShapeDecoration(
    color: color,
    gradient: gradient,
    image: image,
    shadows: shadows,
    shape: SmoothRectangleBorder(
      borderRadius: resolvedRadius,
      side: resolvedSide,
      cornerSmoothing: cornerSmoothing,
    ),
  );
}
