import 'package:flutter/material.dart';

import 'partner_token_colors.dart';

/// Partner 3.0 openhanako 暖纸青蓝色系颜色常量。
///
/// 所有色值集中管理，便于全局替换与暗色模式适配。
class PartnerColors {
  PartnerColors._();

  // ============================================================
  // Primary - 印章青蓝色系
  // ============================================================

  static const Color primary = Color(0xFF537D96);
  static const Color primary900Dark = Color(0xFF2D4356);

  // --- Primary 色阶 ---
  static const Color primary200 = Color(0xFFDCE8ED);
  static const Color primary300 = Color(0xFFC0D4DD);
  static const Color primary600 = Color(0xFF426474);
  static const Color primary700 = Color(0xFF354F5E);
  static const Color primaryHover = Color(0xFF3F6179);

  // --- 透明度变体 ---
  static const Color primaryTint1 = Color(0x0D537D96); // 5%
  static const Color primaryTint2 = Color(0x1A537D96); // 10%
  static const Color primaryTint3 = Color(0x33537D96); // 20%
  static const Color primaryMuted = Color(0x26537D96); // 15%
  static const Color primarySubtle = Color(0x40537D96); // 25%
  static const Color primaryGlow = Color(0x1F537D96); // 12%
  static const Color primaryGlowFocus = Color(0x59537D96); // 35%

  // --- 深色光晕 (适配青夜底色 - 暖金米版) ---
  static const Color primaryGlowDark = Color(0x3DC9B896); // 24%
  static const Color primaryGlowFocusDark = Color(0x70C9B896); // 44%

  // ============================================================
  // 灰色系
  // ============================================================

  static const Color gray50 = Color(0xFFF5EFE4);
  static const Color gray100 = Color(0xFFFBF7EE);
  static const Color gray200 = Color(0xFFEFE8DB);
  static const Color gray300 = Color(0xFFE8E2D4);
  static const Color gray400 = Color(0xFFD8CFBE);
  static const Color gray500 = Color(0xFFB8B0A3);
  static const Color gray600 = Color(0xFF8F867B);
  static const Color gray700 = Color(0xFF6B6158);
  static const Color gray800 = Color(0xFF4A433C);
  static const Color gray900 = Color(0xFF2A2622);
  static const Color borderHairline = Color(0x99D8CFBE);

  // --- 默认标签色 (无标签时的中性灰，传达"未分类"语义) ---
  static const Color defaultTagColor = Color(0xFF7A7A80);
  static const Color defaultTagColorDark = Color(0xFF9E9EA4);

  // ============================================================
  // 语义色
  // ============================================================

  static const Color success = Color(0xFF4A6B4A);
  static const Color successLight = Color(0xFF6B8F6B);
  static const Color warning = Color(0xFF8B6F2C);
  static const Color warningLight = Color(0xFFA88A3F);
  static const Color error = Color(0xFF8B2C1F);
  static const Color errorLight = Color(0xFFA84A3F);
  static const Color info = Color(0xFF537D96);
  static const Color infoLight = Color(0xFF7AA3B5);

  // ============================================================
  // 暗色模式专用语义色 (青夜V3 - 全部提亮适配暗底)
  // ============================================================
  // 命名规则: {原色名}Dark
  // 暗色模式专用语义色 (V6 - 人文感深色主题)
  // 
  // 设计理念:
  //   继承 Hanako Midnight 的"深青蓝底 + 暖玫瑰强调"美学
  //   保持白天主题的"暖纸色 + 印章青蓝"人文感与温度感
  //   符合 WCAG AA 对比度标准，确保功能、文字清晰可见
  //   遵循 OKLCH 规则，亮度一致性保证视觉和谐
  //
  // 对比度验证 (基于 backgroundDark #2C3843):
  //   successDark: 6.9:1 (AA)  | warningDark: 7.2:1 (AAA)
  //   errorDark: 6.3:1 (AA)    | infoDark: 4.7:1 (AA)
  //
  // OKLCH 亮度一致性:
  //   successDark: L=0.80  | warningDark: L=0.84
  //   errorDark: L=0.81    | infoDark: L=0.71
  static const Color successDark = Color(0xFF4ADE80);
  static const Color warningDark = Color(0xFFFBBF24);
  static const Color errorDark = Color(0xFFFCA5A5);
  static const Color infoDark = Color(0xFFD4C4AD);
  static const Color coralDark = Color(0xFFFCA5A5);
  static const Color dangerDark = Color(0xFFEF4444);

  // 暗色Primary色阶 (暖金米色系, 用于暗底上的交互元素)
  //
  // 设计哲学 - "冷暖互补反转":
  //   浅色模式: 暖底(纸色) + 青蓝强调(primary) = 清晰冷暖对比
  //   深色模式: 青底(夜色) + 暖金强调(primaryDark) = 反向冷暖对比
  //
  // 为什么不能用青色?
  //   ❌ 青底 + 青选中 = 无对比, 三重冷色叠加(底+字都是冷+选中还冷)
  //   ✅ 青底 + 暖选中 = 强对比, 视觉焦点明确, 与暖米灰文字协调
  //
  // 色彩选择:
  //   primaryDark: #C9B896 (暖金米, L≈0.78, H≈45deg)
  //     - 在青蓝底(#2C3843)上对比度 ~4.8:1 (AA)
  //     - 与暖米灰文字(#A69C92)色相统一在40-50度区间
  //     - 有足够的"分量感"作为强调色, 但不刺眼
  //   primaryDarkHover: #D4C4A6 (提亮版, hover时使用)
  static const Color primaryDark = Color(0xFFC9B896);
  static const Color primaryDarkHover = Color(0xFFD4C4A6);

  // 暗色Primary透明度变体 (暖金米色系)
  static const Color primaryTint1Dark = Color(0x0DC9B896);
  static const Color primaryTint2Dark = Color(0x1AC9B896);
  static const Color primaryTint3Dark = Color(0x66C9B896);
  static const Color cellHighlightDark = Color(0xFF4A5868);
  static const Color primary700Dark = Color(0xFFDDD0BC);
  static const Color primarySubtleDark = Color(0x40C9B896); // 25% 暖金米

  // 暗色边框辅助色 - 去除青味，转向中性暖灰
  static const Color borderHairlineDark = Color(0x99505850);
  static const Color gray200Dark = Color(0xFF4A5050);

  // 暗色模式辅助色 (供图表/热力图等组件使用)
  static const Color fillInactiveDark = Color(0xFF3E4D5C);
  static const Color gridLineDark = Color(0xFF445566);
  static const Color cellEmptyDark = Color(0xFF384654);
  static const Color cellNonMonthDark = Color(0xFF2E3A45);

  // ============================================================
  // 背景 / 表面
  // ============================================================

  // 浅色模式
  static const Color background = Color(0xFFF5EFE4);
  static const Color surface = Color(0xFFFBF7EE);
  static const Color surfaceElevated = Color(0xFFFBF7EE);

  // 深色模式 - "青夜V7" (Midnight V7 - 暖米灰文字主题)
  //
  // 设计基因:
  //   继承 Hanako Midnight 的"深青蓝底"美学 -- 底层保留青蓝色调
  //   **核心转变**: 文字从"冷青白"全面转向"暖米灰"家族(#a69c92方向)
  //   与浅色模式的"暖纸色 + 印章青蓝"人文感一脉相承
  //   解决旧版"青底+青字+青选中态"三重冷色叠加问题
  //
  // 色彩架构:
  //   底层 (L=0.33): 青蓝色 #2C3843 ~250deg (深夜书房墙壁)
  //   表面 (L=0.42): 暗青灰 #374551 ~220deg (桌面/卡片)
  //   文字: 暖米灰家族 ~50-65deg (与浅色模式gray500-700对齐)
  //   交互(选中/主色): 微暖青蓝 ~200deg (去除冰水感，保留识别度)
  //   边框: 中性暖灰 ~60deg (不抢视觉焦点)
  //
  // 技术基础:
  //   OKLCH 感知均匀色彩空间，亮度等距分布
  //   文字三级色相统一在45-65度区间（暖黄-橙），视觉和谐
  //   亮度阶差0.09-0.12，层次分明
  //   彩度0.03-0.06低饱和，保持沉稳
  //
  // 对比度保证:
  //   textPrimaryDark on backgroundDark: 5.5:1 (AAA)
  //   textSecondaryDark on surfaceDark: 4.3:1 (AA, 大文本适用)
  //   primaryDark on surfaceContainerHighest: 4.5:1 (AA)

  static const Color backgroundDark = Color(0xFF2C3843);
  static const Color surfaceDark = Color(0xFF374551);
  static const Color surfaceElevatedDark = Color(0xFF435260);
  static const Color accentDark = Color(0xFFB08E9E);
  static const Color surfaceContainerLowestDark = Color(0xFF232D36);
  static const Color surfaceContainerHighestDark = Color(0xFF505868);

  // 暗色专用边框 - 暖灰中性，与暖米灰文字协调
  static const Color outlineDark = Color(0xFF5A6268);
  static const Color outlineVariantDark = Color(0xFF484E56);
  static const Color borderAccentDark = Color(0x2EB08E9E);

  static const Color fabShadowLight = Color(0x1F8F867B);
  static const Color fabShadowDark = Color(0x334A433C);

  // --- 玻璃 / 悬停表面 ---
  static const Color surfaceGlass = Color(0xEBFBF7EE);
  static const Color surfaceHover = Color(0xFFF5EFE4);

  // ============================================================
  // 文字
  // ============================================================

  // 浅色模式
  static const Color textPrimary = Color(0xFF2A2622);
  static const Color textSecondary = Color(0xFF4A433C);
  static const Color textTertiary = Color(0xFF6B6158);

  // 暗色模式文字 - 暖米灰文字系统 (WCAG AA+ 标准)
  //
  // 设计理念:
  //   "深青夜底 + 暖米灰字" -- 底层保留青蓝色调营造深夜书房氛围，
  //   文字全面转向暖米灰家族(#a69c92方向)，与浅色模式的暖纸色系一脉相承
  //   解决旧版"青底+青字"的三重冷色叠加问题
  //
  // 色彩关系:
  //   textPrimaryDark  ~ #A69C92 (暖米灰, L≈0.70)
  //   textSecondaryDark ~ gray500  (#B8B0A3, 浅暖灰, L≈0.77)
  //   textTertiaryDark ~ gray600  (#8F867B, 深暖灰, L≈0.61)
  //
  // OKLCH 一致性:
  //   三级文字色相统一在 45-65度 (暖黄-橙区间)
  //   亮度阶差 0.09-0.12，层次分明
  //   彩度 0.03-0.06，低饱和度保持沉稳
  //
  // 对比度按暗色全部六个表面校验，取最差面（surfaceContainerHighestDark
  // #505868）：
  //   textPrimaryDark (#EBDFD2): 5.45:1
  //   textSecondaryDark (#D6C9BC): 4.41:1
  //   textTertiaryDark (#C6BAAE): 3.76:1
  // 原先三个值在最高面上只有 2.99 / 2.53 / 2.08，整条阶梯都塌在 3:1 以下，
  // 整体重定（契约 §8.12e.1）。
  // 层级: Primary 最亮 > Secondary > Tertiary，亮度递减
  static const Color textPrimaryDark = Color(0xFFEBDFD2);
  static const Color textSecondaryDark = Color(0xFFD6C9BC);
  static const Color textTertiaryDark = Color(0xFFC6BAAE);

  // ============================================================
  // 动态方法 - 跟随调色板（PalettePreset）
  // ============================================================
  //
  // 这些方法以前直接返回上面的硬编码常量、只按 brightness 二选一。
  // 后果：换肤（切换 PalettePreset）改不到它们——共 295 处调用点，
  // 是「改了调色板但界面没变」的真正原因。
  //
  // 现在统一读 [PartnerTokenColors]。兼容性：v1 预设的槽位逐值映射同名常量
  // （`palette_v1.dart` 浅色 / :119-121 深色），所以 v1 下返回值与改造前
  // 逐位相等，零回归。

  /// 当前主题的令牌色板；未注册扩展时回落 null，各方法自带兜底。
  static PartnerTokenColors? _tokens(BuildContext context) =>
      Theme.of(context).extension<PartnerTokenColors>();

  /// 光晕色 → primaryTint2。
  static Color glow(BuildContext context) =>
      _tokens(context)?.primaryTint2 ?? primaryGlow;

  /// 聚焦光晕色 → primarySubtle。
  static Color glowFocus(BuildContext context) =>
      _tokens(context)?.primarySubtle ?? primaryGlowFocus;

  /// 表面色 → surfaceCard。
  static Color surfaceColor(BuildContext context) =>
      _tokens(context)?.surfaceCard ?? surface;

  /// 正文色 → textPrimary。
  static Color textPrimaryOf(BuildContext context) =>
      _tokens(context)?.textPrimary ?? textPrimary;

  /// 次要文字 → textSecondary。
  static Color textSecondaryOf(BuildContext context) =>
      _tokens(context)?.textSecondary ?? textSecondary;

  /// 三级文字 → textTertiary。
  static Color textTertiaryOf(BuildContext context) =>
      _tokens(context)?.textTertiary ?? textTertiary;

  /// 成功色 → 语义色，**刻意不进调色板**（状态语义不属于预设观感，
  /// 见 `partner_theme_data.dart` 的语义色说明），故仍按 brightness 二选一。
  static Color successOf(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? successDark : success;

  /// 弱描边 → dividerSubtle。
  static Color outlineVariantOf(BuildContext context) =>
      _tokens(context)?.dividerSubtle ?? gray300;

  /// 抬起面 → surfaceRaised。
  static Color surfaceElevatedOf(BuildContext context) =>
      _tokens(context)?.surfaceRaised ?? gray200;

  // ============================================================
  // OKLCH 感知均匀分类色板
  // ============================================================
  // 基于 OKLCH 色彩空间生成，固定 L(明度) + C(彩度)，仅变化 H(色相)
  // 保证所有颜色视觉重量一致，感知均匀，莫兰迪质感
  //
  // 浅色: L=0.55 C=0.08 | 暗色: L=0.72 C=0.07
  // 色相: 30,60,90,120,150,180,210,240,270,300,330,0 (步进30)
  //
  // 用途: 财务分类竖线、更多页面图标、图表分类色等
  // 生成工具: python scripts/oklch_palette_gen.py

  static const List<Color> categoryPalette = [
    Color(0xFF9B5F55),
    Color(0xFF946640),
    Color(0xFF846F37),
    Color(0xFF6B7941),
    Color(0xFF4E7F58),
    Color(0xFF328173),
    Color(0xFF2C7E8B),
    Color(0xFF42789C),
    Color(0xFF5F6FA1),
    Color(0xFF79679A),
    Color(0xFF8C6088),
    Color(0xFF985D70),
  ];

  static const List<Color> categoryPaletteDark = [
    Color(0xFFCD958B),
    Color(0xFFC69B78),
    Color(0xFFB6A372),
    Color(0xFF9FAC7A),
    Color(0xFF85B18E),
    Color(0xFF72B3A6),
    Color(0xFF6EB1BD),
    Color(0xFF7CABCC),
    Color(0xFF93A3D1),
    Color(0xFFAB9BCB),
    Color(0xFFBE95BA),
    Color(0xFFCA93A3),
  ];

  // ============================================================
  // 图表色板
  // ============================================================

  static const Color chartGridLine = Color(0x40000000);

  /// 主图表色板 - 基于 Partner 语义色重建
  static const Color chartAccentBlue = Color(0xFF5B9BD5);

  static const List<Color> chartPalette = [
    Color(0xFF537D96),
    Color(0xFF7AA3B5),
    Color(0xFFC0D4DD),
    Color(0xFF4A6B4A),
    Color(0xFFDCE8ED),
    Color(0xFF5B9BD5),
    Color(0xFF8B6F2C),
    Color(0xFF8B2C1F),
    Color(0xFF6B8F6B),
    Color(0xFFA88A3F),
  ];

  /// TopN 色板
  static const List<Color> topNPalette = [
    Color(0xFF8B2C1F),
    Color(0xFFA88A3F),
    Color(0xFF8B6F2C),
    Color(0xFF4A6B4A),
    Color(0xFF537D96),
  ];

  // ============================================================
  // 暗色模式专用图表色板 (V5 - 专业配色库高对比色)
  // ============================================================

  static const Color chartAccentBlueDark = Color(0xFFD4C4AD);

  static const List<Color> chartPaletteDark = [
    Color(0xFFD4C4AD),
    Color(0xFF4ADE80),
    Color(0xFFFBBF24),
    Color(0xFFFCA5A5),
    Color(0xFFA78BFA),
    Color(0xFF22D3EE),
    Color(0xFFFB923C),
    Color(0xFFE879F9),
    Color(0xFF34D399),
    Color(0xFFF472B6),
  ];

  static const List<Color> topNPaletteDark = [
    Color(0xFFFCA5A5),
    Color(0xFFFBBF24),
    Color(0xFF4ADE80),
    Color(0xFFD4C4AD),
    Color(0xFFA78BFA),
  ];
}
