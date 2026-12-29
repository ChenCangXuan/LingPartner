import 'package:flutter/material.dart';

import 'palette_slots.dart';

/// `v3 中性` 预设（全量 UI 体系重构 A1，2026-10-28）。
///
/// 方向：把 v1 的「暖纸青蓝」换成**中性灰 + 赤陶**，对齐 Zcode 网页版参照体系
/// （白底、细描边、零阴影平铺、极少彩色）。
///
/// **层级如何成立**（像素实测，不是推测）：
/// - 页面底 `#F8F8F8` vs 卡片底 `#FFFFFF` → 1.062:1（弱，只提供「面」的存在感）
/// - 描边 黑@10% 对页面底 → 1.255:1（**主要边界承载者**）
/// - 强描边 黑@15% → 1.410:1（选中/聚焦）
/// 所以本预设的重点不是「底色差更大」，而是**中性色相**（消除暖纸偏色）
/// 与**描边口径统一**。
///
/// 文字对比度实测（对 `#F8F8F8`）：
/// - `textPrimary` `#3D3D3D` → 10.9:1
/// - `textSecondary` @72% → 4.596:1（过 4.5 正文底线）
/// - `textTertiary` @57% → 3.125:1（过 3:1 三级文字底线）
const PalettePreset kV3Preset = PalettePreset(
  id: 'v3',
  name: 'v3 中性',
  light: _v3Light,
  dark: _v3Dark,
  // 全站锁定统一几何圆角体系，主题切换仅变更色彩槽位。
  shape: PaletteShape.standard,
);

/// v3 浅色：中性灰底 + 赤陶主色。
const Map<String, Color> _v3Light = <String, Color>{
  // --- 主色（赤陶，只承担品牌与强调职责，不参与页面底派生）---
  'primary': Color(0xFFB0553A),
  'primaryText': Color(0xFFB0553A),
  'primaryHover': Color(0xFF974D38),
  'primaryPressed': Color(0xFF8C4530),
  'primaryDisabled': Color(0xFFD4BDB7),
  'primaryTint1': Color(0x0DB0553A),
  'primaryTint2': Color(0x1AB0553A),
  'primaryMuted': Color(0x26B0553A),
  'primarySubtle': Color(0x40B0553A),
  'primaryGlow': Color(0x1FB0553A),
  'primaryGlowFocus': Color(0x59B0553A),
  'primary200': Color(0xFFE8A184),
  'primary300': Color(0xFFCC785C),
  'primary600': Color(0xFF7C3824),
  'primary700': Color(0xFF652612),
  'primary900': Color(0xFF6B3324),

  // --- 交互态（主色淡染，走四档 alpha）---
  'secondaryHoverBg': Color(0x0DB0553A),
  'secondaryPressedBg': Color(0x1AB0553A),
  'secondaryDisabledBorder': Color(0xFFD9D9D9),
  'ghostBg': Color(0x0DB0553A),
  'ghostHoverBg': Color(0x1AB0553A),
  'ghostPressedBg': Color(0x26B0553A),
  'dangerHoverBg': Color(0x14E03131),
  'dangerPressedBg': Color(0x1FE03131),
  'iconHoverBg': Color(0x0D0D0D0D),
  'iconPressedBg': Color(0x1A0D0D0D),
  'focusRing': Color(0x33B0553A),
  'disabledWarmBg': Color(0xFFF0F0F0),
  'disabledWarmFg': Color(0xFF8C8C8C),

  // --- 表面：中性灰，两个不透明色 + 四档 alpha ---
  'surfaceBase': Color(0xFFF8F8F8),
  'surfaceCard': Color(0xFFFFFFFF),
  'surfaceSunken': Color(0xFFF0F0F0),
  'surfaceRaised': Color(0xFFFFFFFF),
  'surfaceHighest': Color(0xFFF0F0F0),
  'surfaceLowest': Color(0xFFFFFFFF),
  'surfaceHover': Color(0x0D0D0D0D),
  'surfaceGlass': Color(0xEBF8F8F8),

  // --- 文字（实测对比度见文件头）---
  'textPrimary': Color(0xFF3D3D3D),
  'textSecondary': Color(0xB83D3D3D),
  'textTertiary': Color(0x913D3D3D),
  'inverseSurface': Color(0xFF000000),
  'onInverseSurface': Color(0xFFFFFFFF),

  // --- 描边：唯一 0.10 档 + 0.15 强档 ---
  'dividerLine': Color(0x1A0D0D0D),
  'dividerSubtle': Color(0x0D0D0D0D),
  'borderStrong': Color(0x260D0D0D),
  'borderHairline': Color(0x1A0D0D0D),
  // 用户气泡底：比页面底深一档（实测 1.112:1，可辨且不读成线框盒）
  'bubbleFill': Color(0x140D0D0D),

  // --- 其它面 ---
  'fieldFill': Color(0xFFFFFFFF),
  'drawerSurface': Color(0xFFF8F8F8),
  'groupTabSurface': Color(0xFFF0F0F0),

  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  // 色值逐字取自方案 §1.1 六模色值表，不要在这里二次调和。
  // ============================================================
  'bubblePartnerBg': Color(0xFFEFEFEF),
  'bubbleUserBg': Color(0xFFDCEBF5),
  'bubbleTextPrimary': Color(0xFF222222),
  'composerSurface': Color(0xFFFFFFFF),
  'glassOverlayBg': Color(0xCCF8F8F8),
  'glassOverlayFallbackBg': Color(0xEDF8F8F8),
  'glassOverlayBorder': Color(0x12000000),
  'pillFilterBg': Color(0xFFEDEDED),
  'pillFilterSelectedBg': Color(0xFF222222),
  'pillFilterSelectedFg': Color(0xFFFFFFFF),

  // --- 分类/图表色（沿用 v2 的赤陶系，保证图表不跳色）---
  'accent': Color(0xFFB0553A),
  'chartAccentBlue': Color(0xFF3D6E8F),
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
  'iconPrimary': Color(0xFFB0553A),
  'iconSecondary': Color(0xFF6E6E6E),
  'iconDuotoneFill': Color(0x40D86E4B),
};

/// v3 深色：中性黑底（逐槽镜像）。
const Map<String, Color> _v3Dark = <String, Color>{
  'primary': Color(0xFFCC785C),
  'primaryText': Color(0xFFE8A184),
  'primaryHover': Color(0xFFE8A184),
  'primaryPressed': Color(0xFFF2BBA4),
  'primaryDisabled': Color(0xFF4A3A34),
  'primaryTint1': Color(0x0DCC785C),
  'primaryTint2': Color(0x1ACC785C),
  'primaryMuted': Color(0x26CC785C),
  'primarySubtle': Color(0x40CC785C),
  'primaryGlow': Color(0x1FCC785C),
  'primaryGlowFocus': Color(0x59CC785C),
  'primary200': Color(0xFF4A2E24),
  'primary300': Color(0xFF6B4335),
  'primary600': Color(0xFFE8A184),
  'primary700': Color(0xFFF2BBA4),
  'primary900': Color(0xFF1A1210),

  'secondaryHoverBg': Color(0x0DCC785C),
  'secondaryPressedBg': Color(0x1ACC785C),
  'secondaryDisabledBorder': Color(0xFF3A3A3A),
  'ghostBg': Color(0x0DCC785C),
  'ghostHoverBg': Color(0x1ACC785C),
  'ghostPressedBg': Color(0x26CC785C),
  'dangerHoverBg': Color(0x14FF5C5C),
  'dangerPressedBg': Color(0x1FFF5C5C),
  'iconHoverBg': Color(0x0DFFFFFF),
  'iconPressedBg': Color(0x1AFFFFFF),
  'focusRing': Color(0x33CC785C),
  'disabledWarmBg': Color(0xFF202020),
  'disabledWarmFg': Color(0xFF6E6E6E),

  // 中性黑底：页面底 #161616、卡片底 #2B2B2B（对比度 1.29:1，比浅色侧更明显）
  'surfaceBase': Color(0xFF161616),
  'surfaceCard': Color(0xFF2B2B2B),
  'surfaceSunken': Color(0xFF161616),
  'surfaceRaised': Color(0xFF202020),
  'surfaceHighest': Color(0xFF202020),
  'surfaceLowest': Color(0xFF111111),
  'surfaceHover': Color(0x0DFFFFFF),
  'surfaceGlass': Color(0xEB161616),

  'textPrimary': Color(0xFFDEDEDE),
  'textSecondary': Color(0xB8DEDEDE),
  'textTertiary': Color(0x91DEDEDE),
  'inverseSurface': Color(0xFFFFFFFF),
  'onInverseSurface': Color(0xFF161616),

  'dividerLine': Color(0x1AFFFFFF),
  'dividerSubtle': Color(0x1AFFFFFF),
  'borderStrong': Color(0x26FFFFFF),
  'borderHairline': Color(0x1AFFFFFF),
  'bubbleFill': Color(0x14FFFFFF),

  'fieldFill': Color(0xFF2B2B2B),
  'drawerSurface': Color(0xFF161616),
  'groupTabSurface': Color(0xFF202020),

  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  // 色值逐字取自方案 §1.1 六模色值表，不要在这里二次调和。
  // ============================================================
  'bubblePartnerBg': Color(0xFF242424),
  'bubbleUserBg': Color(0xFF243847),
  'bubbleTextPrimary': Color(0xFFEAEAEA),
  'composerSurface': Color(0xFF262626),
  'glassOverlayBg': Color(0xCC161616),
  'glassOverlayFallbackBg': Color(0xF0161616),
  'glassOverlayBorder': Color(0x1CFFFFFF),
  'pillFilterBg': Color(0xFF242424),
  'pillFilterSelectedBg': Color(0xFFEAEAEA),
  'pillFilterSelectedFg': Color(0xFF161616),

  'accent': Color(0xFFCC785C),
  'chartAccentBlue': Color(0xFF70AEE0),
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
  'iconPrimary': Color(0xFFE8A184),
  'iconSecondary': Color(0xFFA3A3A3),
  'iconDuotoneFill': Color(0x48E58B6D),
};
