import 'package:flutter/material.dart';

import '../partner_colors.dart';
import 'palette_slots.dart';

/// `v1 印章青蓝` 预设：现有 [PartnerColors] 色值原样转成槽位数据。
///
/// **零视觉变化**是这一步的唯一验收标准：这里每个槽位都必须与改造前
/// `PartnerTokenColors.light/dark` 的既有常量逐值相等（含 0x.. 透明度前缀）。
/// 任何色值调整都属后续步骤（v2 预设），不得改本文件。
///
/// 保留 v1 的意义（handoff §五）：它是可切回的回退预设，也是
/// 「预设 + 覆盖」架构里唯一被证明与存量 UI 像素一致的基线。
const PalettePreset kV1Preset = PalettePreset(
  id: 'v1',
  name: 'v1 印章青蓝',
  light: _v1Light,
  dark: _v1Dark,
  shape: PaletteShape.standard,
);

/// v1 浅色槽位（逐项对应改造前 `PartnerTokenColors.light`）。
const Map<String, Color> _v1Light = <String, Color>{
  'primary': PartnerColors.primary,
  // 主色文字：浅色主色对卡片底只有 4.14:1，文字取深一档的主色 600。
  'primaryText': PartnerColors.primary600,
  'primaryHover': PartnerColors.primaryHover,
  'primaryTint1': PartnerColors.primaryTint1,
  'primaryTint2': PartnerColors.primaryTint2,
  'primaryMuted': PartnerColors.primaryMuted,
  'primarySubtle': PartnerColors.primarySubtle,
  'primaryGlow': PartnerColors.primaryGlow,
  'primaryGlowFocus': PartnerColors.primaryGlowFocus,
  'primary200': PartnerColors.primary200,
  'primary300': PartnerColors.primary300,
  'primary600': PartnerColors.primary600,
  'primary700': PartnerColors.primary700,
  'borderHairline': PartnerColors.borderHairline,
  'surfaceGlass': PartnerColors.surfaceGlass,
  'surfaceHover': PartnerColors.surfaceHover,
  // TODO(P1-4): 原实现 light 模式 accent 误用 accentDark，无业务使用点，保留原值待清理。
  'accent': PartnerColors.accentDark,
  'chartAccentBlue': PartnerColors.chartAccentBlue,
  'primaryPressed': PartnerColors.primaryHover,
  'primaryDisabled': Color(0xFFE8E0D4),
  'secondaryHoverBg': PartnerColors.primaryTint1,
  'secondaryPressedBg': PartnerColors.primaryTint2,
  'secondaryDisabledBorder': Color(0xFFD4CCC0),
  'ghostBg': PartnerColors.primaryTint1,
  'ghostHoverBg': PartnerColors.primaryTint2,
  'ghostPressedBg': PartnerColors.primaryMuted,
  'dangerHoverBg': Color(0xFFD44444),
  'dangerPressedBg': Color(0xFFC43434),
  'iconHoverBg': PartnerColors.primaryTint1,
  'iconPressedBg': PartnerColors.primaryTint2,
  'focusRing': PartnerColors.primaryGlowFocus,
  'disabledWarmBg': Color(0xFFE8E0D4),
  'disabledWarmFg': Color(0xFF9C9388),
  // 表面 / 文字 / 描边：逐值对应改造前 ThemeData 直连的 PartnerColors 常量。
  'surfaceBase': PartnerColors.gray50,          // = background #F5EFE4
  'surfaceCard': PartnerColors.gray100,         // = surface    #FBF7EE
  'surfaceSunken': PartnerColors.gray50,        // surfaceContainerLow
  'surfaceRaised': PartnerColors.gray200,       // surfaceContainerHigh
  'surfaceHighest': PartnerColors.gray300,      // surfaceContainerHighest
  'surfaceLowest': Color(0xFFFFFFFF),          // surfaceContainerLowest = Colors.white
  'inverseSurface': PartnerColors.gray900,
  'onInverseSurface': PartnerColors.gray50,
  'textPrimary': PartnerColors.textPrimary,
  'textSecondary': PartnerColors.textSecondary,
  'textTertiary': PartnerColors.textTertiary,
  'primary900': PartnerColors.primary900Dark,
  'dividerLine': PartnerColors.gray400,
  'dividerSubtle': PartnerColors.gray300,
  // 强描边：v1 无对应存量常量，取 gray500 的 15% 等效（保持零视觉变化时
  // 该槽位在 v1 下几乎不出现，只用于新增的选中态）。
  'borderStrong': Color(0x26B8B0A3),
  // 用户气泡底：v1 下用户气泡用主色实底，本槽位仅 v3 启用；
  // 给一个与主色淡染等价的兜底，避免派生器报缺槽。
  'bubbleFill': PartnerColors.primaryTint2,
  'fieldFill': PartnerColors.gray100,           // surfaceContainer = gray100
  'drawerSurface': PartnerColors.gray100,
  'groupTabSurface': PartnerColors.gray50,
  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  // 色值逐字取自方案 §1.1 六模色值表，不要在这里二次调和。
  // ============================================================
  'bubblePartnerBg': Color(0xFFECE5D8),
  'bubbleUserBg': Color(0xFFDCE8F0),
  'bubbleTextPrimary': Color(0xFF23201D),
  'composerSurface': Color(0xFFFBF7EE),
  'glassOverlayBg': Color(0xCCF5EFE4),
  'glassOverlayFallbackBg': Color(0xEDF5EFE4),
  'glassOverlayBorder': Color(0x14000000),
  'pillFilterBg': Color(0xFFEAE3D5),
  'pillFilterSelectedBg': Color(0xFF2A2520),
  'pillFilterSelectedFg': Color(0xFFFBF7EE),
  // --- 状态色（2026-12-06 进调色板；三套预设先统一为现行值，可按预设各自调）---
  'statusSuccess': Color(0xFF4A6B4A),
  'statusSuccessFg': Color(0xFFFFFFFF),
  'statusSuccessTint': Color(0x1F4A6B4A),
  'statusWarning': Color(0xFF8B6F2C),
  'statusWarningFg': Color(0xFFFFFFFF),
  'statusWarningTint': Color(0x1F8B6F2C),
  'statusError': Color(0xFF8B2C1F),
  'statusErrorFg': Color(0xFFFFFFFF),
  'statusErrorTint': Color(0x1F8B2C1F),
  'statusInfo': Color(0xFF4C738C),
  'statusInfoFg': Color(0xFFFFFFFF),
  'statusInfoTint': Color(0x1F4C738C),
  // --- 图标双层色槽（2026-12-07）---
  'iconPrimary': Color(0xFF2B5651),
  'iconSecondary': Color(0xFF5E574F),
  'iconDuotoneFill': Color(0x40356B65),
};

/// v1 暗色槽位（逐项对应改造前 `PartnerTokenColors.dark`）。
const Map<String, Color> _v1Dark = <String, Color>{
  'primary': PartnerColors.primaryDark,
  'primaryText': PartnerColors.primaryDark,
  'primaryHover': PartnerColors.primaryDarkHover,
  'primaryTint1': PartnerColors.primaryTint1Dark,
  'primaryTint2': PartnerColors.primaryTint2Dark,
  'primaryMuted': PartnerColors.primaryGlowDark,
  'primarySubtle': PartnerColors.primaryGlowDark,
  'primaryGlow': PartnerColors.primaryGlowDark,
  'primaryGlowFocus': PartnerColors.primaryGlowFocusDark,
  'primary200': PartnerColors.primary700Dark,
  'primary300': PartnerColors.primary700Dark,
  'primary600': PartnerColors.primaryDark,
  'primary700': PartnerColors.primaryDark,
  'borderHairline': PartnerColors.borderHairlineDark,
  'surfaceGlass': PartnerColors.surfaceGlass,
  'surfaceHover': PartnerColors.surfaceDark,
  'accent': PartnerColors.accentDark,
  'chartAccentBlue': PartnerColors.chartAccentBlueDark,
  'primaryPressed': Color(0xFF5A8AA4),
  'primaryDisabled': Color(0xFF4A4036),
  'secondaryHoverBg': Color(0x1A6898B4),
  'secondaryPressedBg': Color(0x266898B4),
  'secondaryDisabledBorder': Color(0x1A8F867B),
  'ghostBg': Color(0x0D6898B4),
  'ghostHoverBg': Color(0x1A6898B4),
  'ghostPressedBg': Color(0x266898B4),
  'dangerHoverBg': Color(0xFF7A3A3A),
  'dangerPressedBg': Color(0xFF6A2A2A),
  'iconHoverBg': Color(0x0D6898B4),
  'iconPressedBg': Color(0x1A6898B4),
  'focusRing': PartnerColors.primaryGlowFocusDark,
  'disabledWarmBg': Color(0xFF4A5C6C),
  'disabledWarmFg': Color(0xFF7A7268),
  // 表面 / 文字 / 描边：逐值对应改造前 ThemeData 暗色直连常量。
  'surfaceBase': PartnerColors.surfaceDark,                  // surface #374551
  'surfaceCard': PartnerColors.surfaceDark,                  // surface
  'surfaceSunken': PartnerColors.backgroundDark,             // surfaceContainerLow
  'surfaceRaised': PartnerColors.surfaceElevatedDark,        // surfaceContainerHigh
  'surfaceHighest': PartnerColors.surfaceContainerHighestDark, // surfaceContainerHighest
  'surfaceLowest': PartnerColors.surfaceContainerLowestDark,
  'inverseSurface': PartnerColors.gray100,
  'onInverseSurface': PartnerColors.gray900,
  'textPrimary': PartnerColors.textPrimaryDark,
  'textSecondary': PartnerColors.textSecondaryDark,
  'textTertiary': PartnerColors.textTertiaryDark,
  'primary900': PartnerColors.primaryDark,
  'dividerLine': PartnerColors.outlineDark,
  'dividerSubtle': PartnerColors.outlineVariantDark,
  'borderStrong': Color(0x40FFFFFF),
  'bubbleFill': PartnerColors.primaryTint2,
  'fieldFill': PartnerColors.surfaceElevatedDark,            // 暗色 surfaceContainer
  'drawerSurface': PartnerColors.surfaceDark,
  'groupTabSurface': PartnerColors.backgroundDark,
  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  // 色值逐字取自方案 §1.1 六模色值表，不要在这里二次调和。
  // ============================================================
  'bubblePartnerBg': Color(0xFF425260),
  'bubbleUserBg': Color(0xFF2D4C61),
  'bubbleTextPrimary': Color(0xFFECE7DF),
  'composerSurface': Color(0xFF425260),
  'glassOverlayBg': Color(0xCC2B3640),
  'glassOverlayFallbackBg': Color(0xF02B3640),
  'glassOverlayBorder': Color(0x1FFFFFFF),
  'pillFilterBg': Color(0xFF2E3A44),
  'pillFilterSelectedBg': Color(0xFFE8E2D4),
  'pillFilterSelectedFg': Color(0xFF1E262D),
  // --- 状态色（2026-12-06 进调色板；三套预设先统一为现行值，可按预设各自调）---
  'statusSuccess': Color(0xFF4ADE80),
  'statusSuccessFg': Color(0xFF1A2E1C),
  'statusSuccessTint': Color(0x294ADE80),
  'statusWarning': Color(0xFFFBBF24),
  'statusWarningFg': Color(0xFF2E2410),
  'statusWarningTint': Color(0x29FBBF24),
  'statusError': Color(0xFFFCA5A5),
  'statusErrorFg': Color(0xFF2E1818),
  'statusErrorTint': Color(0x29FCA5A5),
  'statusInfo': Color(0xFF6FA8C7),
  'statusInfoFg': Color(0xFF12222C),
  'statusInfoTint': Color(0x296FA8C7),
  // --- 图标双层色槽（2026-12-07）---
  'iconPrimary': Color(0xFF8AB8D0),
  'iconSecondary': Color(0xFF9EAAB4),
  'iconDuotoneFill': Color(0x406898B4),
};
