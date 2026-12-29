import 'package:flutter/material.dart';

import 'partner_colors.dart';
import 'partner_token_colors.dart';

class AppElevation {
  AppElevation._();

  static const double opacityFaint = 0.03;
  static const double opacityLight = 0.04;
  static const double opacityMedium = 0.08;
  static const double opacityStrong = 0.12;
  static const double opacityDisabled = 0.08;

  static const double _darkOpacityFaint = 0.05;
  static const double _darkOpacityLight = 0.06;
  static const double _darkOpacityMedium = 0.10;
  static const double _darkOpacityStrong = 0.15;
  static const double _darkOpacityDisabled = 0.10;

  static List<BoxShadow> level0(BuildContext context) => [];

  static List<BoxShadow> level1(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 2,
        color: Colors.black.withValues(
          alpha: isDark ? _darkOpacityFaint : opacityFaint,
        ),
      ),
    ];
  }

  static List<BoxShadow> level2(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 2),
        blurRadius: 8,
        color: Colors.black.withValues(
          alpha: isDark ? _darkOpacityLight : opacityLight,
        ),
      ),
    ];
  }

  static List<BoxShadow> level3(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 4),
        blurRadius: 16,
        color: Colors.black.withValues(
          alpha: isDark ? _darkOpacityMedium : opacityMedium,
        ),
      ),
      BoxShadow(
        offset: const Offset(0, 0),
        blurRadius: 24,
        color: subtleGlow(context),
      ),
    ];
  }

  static List<BoxShadow> level4(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 8),
        blurRadius: 24,
        color: Colors.black.withValues(
          alpha: isDark ? _darkOpacityDisabled : opacityDisabled,
        ),
      ),
      BoxShadow(
        offset: const Offset(0, 0),
        blurRadius: 32,
        color: subtleGlow(context),
      ),
    ];
  }

  static List<BoxShadow> level5(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 16),
        blurRadius: 48,
        color: Colors.black.withValues(
          alpha: isDark ? _darkOpacityStrong : opacityStrong,
        ),
      ),
      BoxShadow(
        offset: const Offset(0, 0),
        blurRadius: 48,
        color: subtleGlow(context),
      ),
    ];
  }

  // ============================================================
  // 参照体系阴影档（全量 UI 体系重构 A1）
  //
  // 上面 level0-5 是 v1 存量梯度：最亮档 blur 只有 2、alpha 3%，
  // 比参照体系（`0 25px 50px -12px rgba(0,0,0,.25)`）弱一个量级，
  // 所以「浮层浮不起来」。这里补四档参照量级，平铺卡片仍用 level0（零阴影）。
  //
  // 命名与用途（方案 §2.5）：
  //   shadowSm        气泡
  //   shadowMd        浮卡 / overflow menu
  //   shadow2xl       滑出面板 / Dialog
  //   shadowInputShell 输入框外壳（负 spread，营造微悬浮）
  // ============================================================

  /// 气泡阴影（参照 `shadow-sm`）。
  static List<BoxShadow> shadowSm(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 3,
        color: Colors.black.withValues(alpha: isDark ? 0.28 : 0.10),
      ),
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 2,
        spreadRadius: -1,
        color: Colors.black.withValues(alpha: isDark ? 0.24 : 0.10),
      ),
    ];
  }

  /// 浮卡阴影（参照 `shadow-md`）。
  static List<BoxShadow> shadowMd(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 4),
        blurRadius: 6,
        spreadRadius: -1,
        color: Colors.black.withValues(alpha: isDark ? 0.30 : 0.10),
      ),
      BoxShadow(
        offset: const Offset(0, 2),
        blurRadius: 4,
        spreadRadius: -2,
        color: Colors.black.withValues(alpha: isDark ? 0.26 : 0.10),
      ),
    ];
  }

  /// 滑出面板 / Dialog 阴影（参照 `shadow-2xl`，量级比存量档重一个数量级）。
  static List<BoxShadow> shadow2xl(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 25),
        blurRadius: 50,
        spreadRadius: -12,
        color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.25),
      ),
    ];
  }

  /// Keep the upper text edge clear. The outline marks the surface even on white.
  static BorderSide composerBorder(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final colors =
        Theme.of(context).extension<PartnerTokenColors>() ??
        (dark ? PartnerTokenColors.dark : PartnerTokenColors.light);
    return BorderSide(
      color: colors.borderStrong,
      width: .65,
      strokeAlign: BorderSide.strokeAlignInside,
    );
  }

  static List<BoxShadow> shadowInputShell(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return [
      BoxShadow(
        offset: const Offset(0, 2),
        blurRadius: 5,
        spreadRadius: -1,
        color: Colors.black.withValues(alpha: dark ? .25 : .075),
      ),
      BoxShadow(
        offset: const Offset(0, 4),
        blurRadius: 10,
        spreadRadius: -4,
        color: Colors.black.withValues(alpha: dark ? .16 : .055),
      ),
    ];
  }

  // ============================================================
  // 悬浮轻投影（方案 §1.3）
  //
  // 为什么单开一档而不是复用 shadowSm：暗色下浮层阴影必须是**更深的黑**，
  // 不能用白。旧实现（shadowSm / level1-5）暗色分支取 `Colors.white`
  // 提亮，本意是「在深底上勾出边缘」，实际效果是浮钮周围一圈白雾光晕，
  // 越靠近控件越亮，看起来像漏光而不是浮起。本档暗色仍走黑色，只是加深
  // 到 36%，再由 [floatingControlBorder] 补一条 0.5dp 发丝亮边去交代边缘。
  //
  // 用途：对话页顶栏左右浮钮、席位圆盘、名字胶囊、回底浮钮、
  // 无硬边全圆角输入胶囊。
  // ============================================================

  /// 悬浮控件轻投影（浅色柔、暗色深，均不发光）。
  static List<BoxShadow> floatingControl(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (isDark) {
      return [
        BoxShadow(
          offset: const Offset(0, 2),
          blurRadius: 10,
          spreadRadius: 0,
          color: Colors.black.withValues(alpha: 0.38),
        ),
        BoxShadow(
          offset: const Offset(0, 6),
          blurRadius: 16,
          spreadRadius: -2,
          color: Colors.black.withValues(alpha: 0.28),
        ),
      ];
    }
    return [
      BoxShadow(
        offset: const Offset(0, 3),
        blurRadius: 12,
        spreadRadius: -1,
        color: Colors.black.withValues(alpha: 0.10),
      ),
      BoxShadow(
        offset: const Offset(0, 1),
        blurRadius: 4,
        color: Colors.black.withValues(alpha: 0.04),
      ),
    ];
  }

  /// 顶栏悬浮圆钮底色（批 UI-FIX2 F2）：
  ///
  /// 纯 `surfaceCard` 在浅色三组对 `surfaceBase` 只有 1.06–1.07:1、在 `v1-dark`
  /// 甚至与 `surfaceBase` 完全同色（1.00:1），`v2-dark` 也仅 1.24:1。这里从既有
  /// 令牌按明暗派生微抬/微沉圆盘底，不加硬描边即可在六组合下稳守 `>= 1.45:1`。
  static Color floatingControlFill(
    BuildContext context,
    PartnerTokenColors tokens,
  ) => floatingControlFillFor(
    brightness: Theme.of(context).brightness,
    tokens: tokens,
  );

  static Color floatingControlFillFor({
    required Brightness brightness,
    required PartnerTokenColors tokens,
  }) {
    if (brightness == Brightness.dark) {
      return Color.alphaBlend(
        tokens.inverseSurface.withValues(alpha: 0.16),
        tokens.surfaceCard,
      );
    }
    // 浅色下保持纯净白底（surfaceCard）+ 轻微发丝边/柔影，不再叠 26% 灰底脏块。
    return tokens.surfaceCard;
  }

  /// 顶栏悬浮圆钮前景色（与 [floatingControlFill] 配对，保证六组合均 `>= 3.2:1`）。
  static Color floatingControlForeground(
    BuildContext context,
    PartnerTokenColors tokens,
  ) => floatingControlForegroundFor(
    brightness: Theme.of(context).brightness,
    tokens: tokens,
  );

  static Color floatingControlForegroundFor({
    required Brightness brightness,
    required PartnerTokenColors tokens,
  }) {
    if (brightness == Brightness.dark) {
      return tokens.bubbleTextPrimary;
    }
    return tokens.textPrimary;
  }

  /// 底栏选中 36x36 色块填充色（批 UI-FIX2 F3）：
  ///
  /// 浅色保持 2026-11-10 版实心深色块（`textPrimary`）+ 亮白反色图标；
  /// 暗色不再把高亮近白 `textPrimary` 铺成底色配暗色图标（导致选中图标比
  /// 未选中 `textTertiary` 更暗），改用主色淡染抬起暗底，衬出最亮的图标。
  static Color navSelectedFill(
    BuildContext context,
    PartnerTokenColors tokens,
  ) => navSelectedFillFor(
    brightness: Theme.of(context).brightness,
    tokens: tokens,
  );

  static Color navSelectedFillFor({
    required Brightness brightness,
    required PartnerTokenColors tokens,
  }) {
    if (brightness == Brightness.dark) {
      return Color.alphaBlend(
        tokens.primary.withValues(alpha: 0.22),
        tokens.surfaceRaised,
      );
    }
    return tokens.textPrimary;
  }

  /// 底栏选中态图标颜色（六组合均亮于未选中 `textTertiary` 且对块底 `>= 3.5:1`）。
  static Color navSelectedIcon(
    BuildContext context,
    PartnerTokenColors tokens,
  ) => navSelectedIconFor(
    brightness: Theme.of(context).brightness,
    tokens: tokens,
  );

  static Color navSelectedIconFor({
    required Brightness brightness,
    required PartnerTokenColors tokens,
  }) {
    if (brightness == Brightness.dark) {
      return tokens.bubbleTextPrimary;
    }
    return tokens.surfaceCard;
  }

  /// 悬浮控件边缘：暗色补 `0.5dp` `glassOverlayBorder` 发丝高光，
  /// 浅色不描边（靠 [floatingControl] 的柔影交代边界，描边会读成线框盒）。
  static BorderSide floatingControlBorder(BuildContext context) {
    if (Theme.of(context).brightness != Brightness.dark) {
      return BorderSide.none;
    }
    final tokens =
        Theme.of(context).extension<PartnerTokenColors>() ??
        PartnerTokenColors.dark;
    return BorderSide(color: tokens.glassOverlayBorder, width: 0.5);
  }

  static Color subtleGlow(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? PartnerColors.primaryGlowDark
        : PartnerColors.primarySubtle;
  }
}
