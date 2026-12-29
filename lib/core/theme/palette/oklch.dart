import 'dart:math' as math;

import 'package:flutter/material.dart';

/// sRGB ↔ OKLab/OKLCH 与 WCAG 对比度（Phase 3 纯函数）。
///
/// 为什么用 OKLCH：项目已有实践（`scripts/oklch_palette_gen.py`）且
/// 感知均匀——同样的 L 偏移在任意色相下观感一致，适合做「按固定 L/C 偏移
/// 派生 tint/hover/pressed/表面阶梯」。sRGB 的 HSL 做不到这点。
///
/// 全部为纯函数，无 Flutter 依赖（只借 Color 承载 ARGB）。
class OklchColor {
  /// 感知亮度 0..1。
  final double l;

  /// 彩度（0 起，约 0..0.4 为 sRGB 可表示区）。
  final double c;

  /// 色相角 0..360。
  final double h;

  /// alpha 0..1。
  final double alpha;

  const OklchColor(this.l, this.c, this.h, {this.alpha = 1.0});

  @override
  String toString() => 'oklch(${l.toStringAsFixed(4)} '
      '${c.toStringAsFixed(4)} ${h.toStringAsFixed(1)})';

  @override
  bool operator ==(Object other) =>
      other is OklchColor &&
      (l - other.l).abs() < 1e-9 &&
      (c - other.c).abs() < 1e-9 &&
      (h - other.h).abs() < 1e-9 &&
      (alpha - other.alpha).abs() < 1e-9;

  @override
  int get hashCode => Object.hash(l, c, h, alpha);
}

class Oklch {
  Oklch._();

  // --- sRGB 传递函数 ---

  static double _srgbToLinear(double v) {
    return v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  }

  static double _linearToSrgb(double v) {
    final clamped = v.clamp(0.0, 1.0);
    return clamped <= 0.0031308
        ? clamped * 12.92
        : 1.055 * math.pow(clamped, 1 / 2.4).toDouble() - 0.055;
  }

  /// Color → OKLCH。
  static OklchColor fromColor(Color color) {
    final r = _srgbToLinear((color.r));
    final g = _srgbToLinear((color.g));
    final b = _srgbToLinear((color.b));

    // linear sRGB → LMS
    final l_ = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b;
    final m_ = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b;
    final s_ = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b;

    final l1 = _cbrt(l_);
    final m1 = _cbrt(m_);
    final s1 = _cbrt(s_);

    final L = 0.2104542553 * l1 + 0.7936177850 * m1 - 0.0040720468 * s1;
    final a = 1.9779984951 * l1 - 2.4285922050 * m1 + 0.4505937099 * s1;
    final bb = 0.0259040371 * l1 + 0.7827717662 * m1 - 0.8086757660 * s1;

    final chroma = math.sqrt(a * a + bb * bb);
    var hue = math.atan2(bb, a) * 180 / math.pi;
    if (hue < 0) hue += 360;

    return OklchColor(L, chroma, hue, alpha: color.a);
  }

  /// OKLCH → Color（越界按 sRGB 色域裁剪）。
  static Color toColor(OklchColor oklch) {
    final hRad = oklch.h * math.pi / 180;
    final a = oklch.c * math.cos(hRad);
    final b = oklch.c * math.sin(hRad);

    final l1 = oklch.l + 0.3963377774 * a + 0.2158037573 * b;
    final m1 = oklch.l - 0.1055613458 * a - 0.0638541728 * b;
    final s1 = oklch.l - 0.0894841775 * a - 1.2914855480 * b;

    final l3 = l1 * l1 * l1;
    final m3 = m1 * m1 * m1;
    final s3 = s1 * s1 * s1;

    final rLin = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3;
    final gLin = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3;
    final bLin = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3;

    return Color.from(
      alpha: oklch.alpha.clamp(0.0, 1.0),
      red: _linearToSrgb(rLin).clamp(0.0, 1.0),
      green: _linearToSrgb(gLin).clamp(0.0, 1.0),
      blue: _linearToSrgb(bLin).clamp(0.0, 1.0),
    );
  }

  static double _cbrt(double x) =>
      x < 0 ? -math.pow(-x, 1 / 3).toDouble() : math.pow(x, 1 / 3).toDouble();

  /// 相对亮度（WCAG 2.1）。
  static double relativeLuminance(Color color) {
    final r = _srgbToLinear(color.r);
    final g = _srgbToLinear(color.g);
    final b = _srgbToLinear(color.b);
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }

  /// WCAG 对比度（1..21）。半透明色先按 [background] 合成。
  ///
  /// 两色都不透明时等于标准公式；alpha < 1 的一侧会先做 alpha 合成，
  /// 因为淡染槽位（tint/glow）单独算会得到虚高的对比度。
  static double contrastRatio(Color fg, Color bg) {
    final solidFg = _flatten(fg, bg);
    final solidBg = bg.a >= 1.0 ? bg : _flatten(bg, const Color(0xFFFFFFFF));
    final l1 = relativeLuminance(solidFg);
    final l2 = relativeLuminance(solidBg);
    final lighter = math.max(l1, l2);
    final darker = math.min(l1, l2);
    return (lighter + 0.05) / (darker + 0.05);
  }

  /// 把 [fg] 按 alpha 合成到 [bg] 上（bg 假定不透明）。
  static Color _flatten(Color fg, Color bg) {
    if (fg.a >= 1.0) return fg;
    final a = fg.a;
    final solidBg = bg.a >= 1.0 ? bg : const Color(0xFFFFFFFF);
    return Color.from(
      alpha: 1.0,
      red: fg.r * a + solidBg.r * (1 - a),
      green: fg.g * a + solidBg.g * (1 - a),
      blue: fg.b * a + solidBg.b * (1 - a),
    );
  }

  /// 距 [target] 最近的达标变体（沿 L 轴上下试探）。
  ///
  /// 返回 null 表示色相/彩度下无法在 sRGB 色域内达标（校验器据此报失败）。
  static OklchColor? clampToContrast({
    required OklchColor base,
    required Color background,
    required double minRatio,
    int steps = 40,
  }) {
    if (contrastRatio(toColor(base), background) >= minRatio) return base;
    // 背景亮则往下压 L，背景暗则往上抬 L。
    final bgL = fromColor(background).l;
    final direction = bgL > 0.5 ? -1.0 : 1.0;
    for (var i = 1; i <= steps; i++) {
      final delta = direction * (i / steps) * 0.6;
      final candidateL = (base.l + delta).clamp(0.0, 1.0);
      // 高 L 时彩度要收敛，否则色域裁剪会把色相拉偏。
      final chromaScale = 1.0 - (candidateL - base.l).abs() * 0.8;
      final candidate = OklchColor(
        candidateL,
        (base.c * chromaScale).clamp(0.0, 0.4),
        base.h,
        alpha: base.alpha,
      );
      if (contrastRatio(toColor(candidate), background) >= minRatio) {
        return candidate;
      }
      if (candidateL <= 0.02 || candidateL >= 0.99) break;
    }
    return null;
  }
}
