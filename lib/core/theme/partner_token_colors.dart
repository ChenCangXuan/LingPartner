import 'package:flutter/material.dart';

import 'palette/palette_v1.dart';
import 'palette/palette_v2.dart';
import 'palette/palette_slots.dart';

/// 主题令牌色（Phase 3：由调色板预设构建，不再是 `static const`）。
///
/// 数据来源：`PalettePreset`（v1 印章青蓝 / v2 赤陶…）产出的
/// [PartnerPalette] 槽位表。字段名与槽位 key 一一对应。
///
/// **零视觉变化保证**：`PartnerTokenColors.v1Light` / `.v1Dark` 与改造前的
/// `static const light` / `.dark` 逐值相等（`palette_presets_test` 用
/// `toJson` 断言）。新预设只影响后续步骤，不改 v1。
@immutable
class PartnerTokenColors extends ThemeExtension<PartnerTokenColors> {
  final Color primary;
  final Color primaryText;
  final Color primaryHover;
  final Color primaryTint1;
  final Color primaryTint2;
  final Color primaryMuted;
  final Color primarySubtle;
  final Color primaryGlow;
  final Color primaryGlowFocus;
  final Color primary200;
  final Color primary300;
  final Color primary600;
  final Color primary700;
  final Color borderHairline;
  final Color surfaceGlass;
  final Color surfaceHover;
  final Color accent;
  final Color chartAccentBlue;
  final Color primaryPressed;
  final Color primaryDisabled;
  final Color secondaryHoverBg;
  final Color secondaryPressedBg;
  final Color secondaryDisabledBorder;
  final Color ghostBg;
  final Color ghostHoverBg;
  final Color ghostPressedBg;
  final Color dangerHoverBg;
  final Color dangerPressedBg;
  final Color iconHoverBg;
  final Color iconPressedBg;
  final Color focusRing;
  final Color disabledWarmBg;
  final Color disabledWarmFg;

  // ============================================================
  // 表面 / 文字 / 描边（Phase 3.5）
  //
  // 改造前这些值由 `PartnerThemeData` 直连 `PartnerColors` 常量下发，换预设
  // 时纹丝不动——这是「换肤毫无效果」的直接成因。纳入槽位后，预设与单槽
  // 覆盖都能改到画布本身。
  // ============================================================
  final Color surfaceBase;
  final Color surfaceCard;
  final Color surfaceSunken;
  final Color surfaceRaised;
  final Color surfaceHighest;
  final Color surfaceLowest;
  final Color inverseSurface;
  final Color onInverseSurface;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color primary900;
  final Color dividerLine;
  final Color dividerSubtle;
  /// 强描边（选中/聚焦态）。
  final Color borderStrong;
  /// 用户气泡底（灰底无边框形态）。
  final Color bubbleFill;
  final Color fieldFill;
  final Color drawerSurface;
  final Color groupTabSurface;

  // ============================================================
  // 对话气泡 / 输入胶囊 / 原生浮窗磨砂 / 筛选胶囊（2026-11-22 UI-W1）
  //
  // 这一组替掉「气泡底靠 10% alpha 混色、输入框靠硬描边、浮窗靠写死
  // v1 色」三条旧路径，全部纳入槽位以便换肤与原生侧下发。
  // ============================================================
  /// 伙伴气泡底。
  final Color bubblePartnerBg;
  /// 用户气泡底。
  final Color bubbleUserBg;
  /// 气泡正文。
  final Color bubbleTextPrimary;
  /// 输入胶囊底。
  final Color composerSurface;
  /// 浮窗磨砂底。
  final Color glassOverlayBg;
  /// 浮窗降级底。
  final Color glassOverlayFallbackBg;
  /// 浮窗发丝边。
  final Color glassOverlayBorder;
  /// 筛选胶囊底。
  final Color pillFilterBg;
  /// 筛选胶囊选中底。
  final Color pillFilterSelectedBg;
  /// 筛选胶囊选中字。
  final Color pillFilterSelectedFg;

  // ============================================================
  // 状态色（2026-12-06 进调色板）
  //
  // 原先四个状态色是 semantic_colors.dart 里的写死常量，同一状态在浅色与
  // 深色下各有一套取值（例如危险色深色曾同时存在 0xFFFCA5A5 与 0xFFD4A0A0）。
  // 进调色板后每个状态只允许一个实色、一个前景、一个淡染，且由预设决定。
  // ============================================================
  /// Success 实色（状态底 / 危险按钮底 / 状态图标）。
  final Color statusSuccess;
  /// Success 实色上的前景（字与图标）。
  final Color statusSuccessFg;
  /// Success 淡染（状态底色块 / 高亮行）。
  final Color statusSuccessTint;
  /// Warning 实色（状态底 / 危险按钮底 / 状态图标）。
  final Color statusWarning;
  /// Warning 实色上的前景（字与图标）。
  final Color statusWarningFg;
  /// Warning 淡染（状态底色块 / 高亮行）。
  final Color statusWarningTint;
  /// Error 实色（状态底 / 危险按钮底 / 状态图标）。
  final Color statusError;
  /// Error 实色上的前景（字与图标）。
  final Color statusErrorFg;
  /// Error 淡染（状态底色块 / 高亮行）。
  final Color statusErrorTint;
  /// Info 实色（状态底 / 危险按钮底 / 状态图标）。
  final Color statusInfo;
  /// Info 实色上的前景（字与图标）。
  final Color statusInfoFg;
  /// Info 淡染（状态底色块 / 高亮行）。
  final Color statusInfoTint;
  final Color iconPrimary;
  final Color iconSecondary;
  final Color iconDuotoneFill;

  const PartnerTokenColors({
    required this.primary,
    required this.primaryText,
    required this.primaryHover,
    required this.primaryTint1,
    required this.primaryTint2,
    required this.primaryMuted,
    required this.primarySubtle,
    required this.primaryGlow,
    required this.primaryGlowFocus,
    required this.primary200,
    required this.primary300,
    required this.primary600,
    required this.primary700,
    required this.borderHairline,
    required this.surfaceGlass,
    required this.surfaceHover,
    required this.accent,
    required this.chartAccentBlue,
    required this.primaryPressed,
    required this.primaryDisabled,
    required this.secondaryHoverBg,
    required this.secondaryPressedBg,
    required this.secondaryDisabledBorder,
    required this.ghostBg,
    required this.ghostHoverBg,
    required this.ghostPressedBg,
    required this.dangerHoverBg,
    required this.dangerPressedBg,
    required this.iconHoverBg,
    required this.iconPressedBg,
    required this.focusRing,
    required this.disabledWarmBg,
    required this.disabledWarmFg,
    required this.surfaceBase,
    required this.surfaceCard,
    required this.surfaceSunken,
    required this.surfaceRaised,
    required this.surfaceHighest,
    required this.surfaceLowest,
    required this.inverseSurface,
    required this.onInverseSurface,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.primary900,
    required this.dividerLine,
    required this.dividerSubtle,
    required this.borderStrong,
    required this.bubbleFill,
    required this.fieldFill,
    required this.drawerSurface,
    required this.groupTabSurface,
    required this.bubblePartnerBg,
    required this.bubbleUserBg,
    required this.bubbleTextPrimary,
    required this.composerSurface,
    required this.glassOverlayBg,
    required this.glassOverlayFallbackBg,
    required this.glassOverlayBorder,
    required this.pillFilterBg,
    required this.pillFilterSelectedBg,
    required this.pillFilterSelectedFg,
    required this.statusSuccess,
    required this.statusSuccessFg,
    required this.statusSuccessTint,
    required this.statusWarning,
    required this.statusWarningFg,
    required this.statusWarningTint,
    required this.statusError,
    required this.statusErrorFg,
    required this.statusErrorTint,
    required this.statusInfo,
    required this.statusInfoFg,
    required this.statusInfoTint,
    required this.iconPrimary,
    required this.iconSecondary,
    required this.iconDuotoneFill,
  });

  /// 从调色板槽位表构建。缺槽位直接抛错（预设必须自洽，
  /// 不允许静默回落到别的预设色值）。
  factory PartnerTokenColors.fromSlotMap(
    Map<String, Color> slots, {
    required String presetId,
  }) {
    Color need(String key) {
      final v = slots[key];
      if (v == null) {
        throw ArgumentError('preset $presetId missing palette slot: $key');
      }
      return v;
    }

    return PartnerTokenColors(
      primary: need('primary'),
      primaryText: need('primaryText'),
      primaryHover: need('primaryHover'),
      primaryTint1: need('primaryTint1'),
      primaryTint2: need('primaryTint2'),
      primaryMuted: need('primaryMuted'),
      primarySubtle: need('primarySubtle'),
      primaryGlow: need('primaryGlow'),
      primaryGlowFocus: need('primaryGlowFocus'),
      primary200: need('primary200'),
      primary300: need('primary300'),
      primary600: need('primary600'),
      primary700: need('primary700'),
      borderHairline: need('borderHairline'),
      surfaceGlass: need('surfaceGlass'),
      surfaceHover: need('surfaceHover'),
      accent: need('accent'),
      chartAccentBlue: need('chartAccentBlue'),
      primaryPressed: need('primaryPressed'),
      primaryDisabled: need('primaryDisabled'),
      secondaryHoverBg: need('secondaryHoverBg'),
      secondaryPressedBg: need('secondaryPressedBg'),
      secondaryDisabledBorder: need('secondaryDisabledBorder'),
      ghostBg: need('ghostBg'),
      ghostHoverBg: need('ghostHoverBg'),
      ghostPressedBg: need('ghostPressedBg'),
      dangerHoverBg: need('dangerHoverBg'),
      dangerPressedBg: need('dangerPressedBg'),
      iconHoverBg: need('iconHoverBg'),
      iconPressedBg: need('iconPressedBg'),
      focusRing: need('focusRing'),
      disabledWarmBg: need('disabledWarmBg'),
      disabledWarmFg: need('disabledWarmFg'),
      surfaceBase: need('surfaceBase'),
      surfaceCard: need('surfaceCard'),
      surfaceSunken: need('surfaceSunken'),
      surfaceRaised: need('surfaceRaised'),
      surfaceHighest: need('surfaceHighest'),
      surfaceLowest: need('surfaceLowest'),
      inverseSurface: need('inverseSurface'),
      onInverseSurface: need('onInverseSurface'),
      textPrimary: need('textPrimary'),
      textSecondary: need('textSecondary'),
      textTertiary: need('textTertiary'),
      primary900: need('primary900'),
      dividerLine: need('dividerLine'),
      dividerSubtle: need('dividerSubtle'),
      borderStrong: need('borderStrong'),
      bubbleFill: need('bubbleFill'),
      fieldFill: need('fieldFill'),
      drawerSurface: need('drawerSurface'),
      groupTabSurface: need('groupTabSurface'),
      bubblePartnerBg: need('bubblePartnerBg'),
      bubbleUserBg: need('bubbleUserBg'),
      bubbleTextPrimary: need('bubbleTextPrimary'),
      composerSurface: need('composerSurface'),
      glassOverlayBg: need('glassOverlayBg'),
      glassOverlayFallbackBg: need('glassOverlayFallbackBg'),
      glassOverlayBorder: need('glassOverlayBorder'),
      pillFilterBg: need('pillFilterBg'),
      pillFilterSelectedBg: need('pillFilterSelectedBg'),
      pillFilterSelectedFg: need('pillFilterSelectedFg'),
      statusSuccess: need('statusSuccess'),
      statusSuccessFg: need('statusSuccessFg'),
      statusSuccessTint: need('statusSuccessTint'),
      statusWarning: need('statusWarning'),
      statusWarningFg: need('statusWarningFg'),
      statusWarningTint: need('statusWarningTint'),
      statusError: need('statusError'),
      statusErrorFg: need('statusErrorFg'),
      statusErrorTint: need('statusErrorTint'),
      statusInfo: need('statusInfo'),
      statusInfoFg: need('statusInfoFg'),
      statusInfoTint: need('statusInfoTint'),
      iconPrimary: need('iconPrimary'),
      iconSecondary: need('iconSecondary'),
      iconDuotoneFill: need('iconDuotoneFill'),
    );
  }

  /// v1 印章青蓝浅色（与原 `static const light` 逐值相等）。
  static final PartnerTokenColors v1Light =
      PartnerTokenColors.fromSlotMap(kV1Preset.light, presetId: kV1Preset.id);

  /// v1 印章青蓝暗色（与原 `static const dark` 逐值相等）。
  static final PartnerTokenColors v1Dark =
      PartnerTokenColors.fromSlotMap(kV1Preset.dark, presetId: kV1Preset.id);

  /// 默认预设的浅色令牌（`PalettePresets.defaultId` 的产物）。
  ///
  /// 这是「无 token 参数」时的回落值，必须与默认预设同源：回落值一旦和默认
  /// 预设分家，**任何没传 token 的装配路径**（`main.dart` 的闹钟页、单测裸
  /// MaterialApp）就会渲染出另一套配色，正是「体系漏回去」的第二条通道。
  /// 2026-11-10 起默认预设是 v2（暖米底，对齐参照图）；需要 v1 的调用点显式
  /// 传 [v1Light]。
  static final PartnerTokenColors light = PartnerTokenColors.fromSlotMap(
    kV2Preset.light,
    presetId: kV2Preset.id,
  );

  /// 默认预设的暗色令牌。语义同 [light]。
  static final PartnerTokenColors dark = PartnerTokenColors.fromSlotMap(
    kV2Preset.dark,
    presetId: kV2Preset.id,
  );

  /// 槽位表（回写调色板 / 覆盖层对比用）。
  Map<String, Color> toSlotMap() => {
        'primary': primary,
        'primaryText': primaryText,
        'primaryHover': primaryHover,
        'primaryTint1': primaryTint1,
        'primaryTint2': primaryTint2,
        'primaryMuted': primaryMuted,
        'primarySubtle': primarySubtle,
        'primaryGlow': primaryGlow,
        'primaryGlowFocus': primaryGlowFocus,
        'primary200': primary200,
        'primary300': primary300,
        'primary600': primary600,
        'primary700': primary700,
        'borderHairline': borderHairline,
        'surfaceGlass': surfaceGlass,
        'surfaceHover': surfaceHover,
        'accent': accent,
        'chartAccentBlue': chartAccentBlue,
        'primaryPressed': primaryPressed,
        'primaryDisabled': primaryDisabled,
        'secondaryHoverBg': secondaryHoverBg,
        'secondaryPressedBg': secondaryPressedBg,
        'secondaryDisabledBorder': secondaryDisabledBorder,
        'ghostBg': ghostBg,
        'ghostHoverBg': ghostHoverBg,
        'ghostPressedBg': ghostPressedBg,
        'dangerHoverBg': dangerHoverBg,
        'dangerPressedBg': dangerPressedBg,
        'iconHoverBg': iconHoverBg,
        'iconPressedBg': iconPressedBg,
        'focusRing': focusRing,
        'disabledWarmBg': disabledWarmBg,
        'disabledWarmFg': disabledWarmFg,
        'surfaceBase': surfaceBase,
        'surfaceCard': surfaceCard,
        'surfaceSunken': surfaceSunken,
        'surfaceRaised': surfaceRaised,
        'surfaceHighest': surfaceHighest,
        'surfaceLowest': surfaceLowest,
        'inverseSurface': inverseSurface,
        'onInverseSurface': onInverseSurface,
        'textPrimary': textPrimary,
        'textSecondary': textSecondary,
        'textTertiary': textTertiary,
        'primary900': primary900,
        'dividerLine': dividerLine,
        'dividerSubtle': dividerSubtle,
        'borderStrong': borderStrong,
        'bubbleFill': bubbleFill,
        'fieldFill': fieldFill,
        'drawerSurface': drawerSurface,
        'groupTabSurface': groupTabSurface,
        'bubblePartnerBg': bubblePartnerBg,
        'bubbleUserBg': bubbleUserBg,
        'bubbleTextPrimary': bubbleTextPrimary,
        'composerSurface': composerSurface,
        'glassOverlayBg': glassOverlayBg,
        'glassOverlayFallbackBg': glassOverlayFallbackBg,
        'glassOverlayBorder': glassOverlayBorder,
        'pillFilterBg': pillFilterBg,
        'pillFilterSelectedBg': pillFilterSelectedBg,
        'pillFilterSelectedFg': pillFilterSelectedFg,
        'statusSuccess': statusSuccess,
        'statusSuccessFg': statusSuccessFg,
        'statusSuccessTint': statusSuccessTint,
        'statusWarning': statusWarning,
        'statusWarningFg': statusWarningFg,
        'statusWarningTint': statusWarningTint,
        'statusError': statusError,
        'statusErrorFg': statusErrorFg,
        'statusErrorTint': statusErrorTint,
        'statusInfo': statusInfo,
        'statusInfoFg': statusInfoFg,
        'statusInfoTint': statusInfoTint,
        'iconPrimary': iconPrimary,
        'iconSecondary': iconSecondary,
        'iconDuotoneFill': iconDuotoneFill,
      };

  /// 槽位完整性自检：每个 `kPaletteSlotKeys` 都必须有对应字段。
  /// （字段与 key 的映射由 [toSlotMap] 维护；两者漂移即报错。）
  static List<String> validateSlotCoverage() {
    final mapped = v1Light.toSlotMap().keys.toSet();
    return kPaletteSlotKeys.where((k) => !mapped.contains(k)).toList();
  }

  @override
  PartnerTokenColors copyWith({
    Color? primary,
    Color? primaryText,
    Color? primaryHover,
    Color? primaryTint1,
    Color? primaryTint2,
    Color? primaryMuted,
    Color? primarySubtle,
    Color? primaryGlow,
    Color? primaryGlowFocus,
    Color? primary200,
    Color? primary300,
    Color? primary600,
    Color? primary700,
    Color? borderHairline,
    Color? surfaceGlass,
    Color? surfaceHover,
    Color? accent,
    Color? chartAccentBlue,
    Color? primaryPressed,
    Color? primaryDisabled,
    Color? secondaryHoverBg,
    Color? secondaryPressedBg,
    Color? secondaryDisabledBorder,
    Color? ghostBg,
    Color? ghostHoverBg,
    Color? ghostPressedBg,
    Color? dangerHoverBg,
    Color? dangerPressedBg,
    Color? iconHoverBg,
    Color? iconPressedBg,
    Color? focusRing,
    Color? disabledWarmBg,
    Color? disabledWarmFg,
    Color? surfaceBase,
    Color? surfaceCard,
    Color? surfaceSunken,
    Color? surfaceRaised,
    Color? surfaceHighest,
    Color? surfaceLowest,
    Color? inverseSurface,
    Color? onInverseSurface,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? primary900,
    Color? dividerLine,
    Color? dividerSubtle,
    Color? borderStrong,
    Color? bubbleFill,
    Color? fieldFill,
    Color? drawerSurface,
    Color? groupTabSurface,
    Color? bubblePartnerBg,
    Color? bubbleUserBg,
    Color? bubbleTextPrimary,
    Color? composerSurface,
    Color? glassOverlayBg,
    Color? glassOverlayFallbackBg,
    Color? glassOverlayBorder,
    Color? pillFilterBg,
    Color? pillFilterSelectedBg,
    Color? pillFilterSelectedFg,
    Color? statusSuccess,
    Color? statusSuccessFg,
    Color? statusSuccessTint,
    Color? statusWarning,
    Color? statusWarningFg,
    Color? statusWarningTint,
    Color? statusError,
    Color? statusErrorFg,
    Color? statusErrorTint,
    Color? statusInfo,
    Color? statusInfoFg,
    Color? statusInfoTint,
    Color? iconPrimary,
    Color? iconSecondary,
    Color? iconDuotoneFill,
  }) {
    return PartnerTokenColors(
      primary: primary ?? this.primary,
      primaryText: primaryText ?? this.primaryText,
      primaryHover: primaryHover ?? this.primaryHover,
      primaryTint1: primaryTint1 ?? this.primaryTint1,
      primaryTint2: primaryTint2 ?? this.primaryTint2,
      primaryMuted: primaryMuted ?? this.primaryMuted,
      primarySubtle: primarySubtle ?? this.primarySubtle,
      primaryGlow: primaryGlow ?? this.primaryGlow,
      primaryGlowFocus: primaryGlowFocus ?? this.primaryGlowFocus,
      primary200: primary200 ?? this.primary200,
      primary300: primary300 ?? this.primary300,
      primary600: primary600 ?? this.primary600,
      primary700: primary700 ?? this.primary700,
      borderHairline: borderHairline ?? this.borderHairline,
      surfaceGlass: surfaceGlass ?? this.surfaceGlass,
      surfaceHover: surfaceHover ?? this.surfaceHover,
      accent: accent ?? this.accent,
      chartAccentBlue: chartAccentBlue ?? this.chartAccentBlue,
      primaryPressed: primaryPressed ?? this.primaryPressed,
      primaryDisabled: primaryDisabled ?? this.primaryDisabled,
      secondaryHoverBg: secondaryHoverBg ?? this.secondaryHoverBg,
      secondaryPressedBg: secondaryPressedBg ?? this.secondaryPressedBg,
      secondaryDisabledBorder: secondaryDisabledBorder ?? this.secondaryDisabledBorder,
      ghostBg: ghostBg ?? this.ghostBg,
      ghostHoverBg: ghostHoverBg ?? this.ghostHoverBg,
      ghostPressedBg: ghostPressedBg ?? this.ghostPressedBg,
      dangerHoverBg: dangerHoverBg ?? this.dangerHoverBg,
      dangerPressedBg: dangerPressedBg ?? this.dangerPressedBg,
      iconHoverBg: iconHoverBg ?? this.iconHoverBg,
      iconPressedBg: iconPressedBg ?? this.iconPressedBg,
      focusRing: focusRing ?? this.focusRing,
      disabledWarmBg: disabledWarmBg ?? this.disabledWarmBg,
      disabledWarmFg: disabledWarmFg ?? this.disabledWarmFg,
      surfaceBase: surfaceBase ?? this.surfaceBase,
      surfaceCard: surfaceCard ?? this.surfaceCard,
      surfaceSunken: surfaceSunken ?? this.surfaceSunken,
      surfaceRaised: surfaceRaised ?? this.surfaceRaised,
      surfaceHighest: surfaceHighest ?? this.surfaceHighest,
      surfaceLowest: surfaceLowest ?? this.surfaceLowest,
      inverseSurface: inverseSurface ?? this.inverseSurface,
      onInverseSurface: onInverseSurface ?? this.onInverseSurface,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      primary900: primary900 ?? this.primary900,
      dividerLine: dividerLine ?? this.dividerLine,
      dividerSubtle: dividerSubtle ?? this.dividerSubtle,
      borderStrong: borderStrong ?? this.borderStrong,
      bubbleFill: bubbleFill ?? this.bubbleFill,
      fieldFill: fieldFill ?? this.fieldFill,
      drawerSurface: drawerSurface ?? this.drawerSurface,
      groupTabSurface: groupTabSurface ?? this.groupTabSurface,
      bubblePartnerBg: bubblePartnerBg ?? this.bubblePartnerBg,
      bubbleUserBg: bubbleUserBg ?? this.bubbleUserBg,
      bubbleTextPrimary: bubbleTextPrimary ?? this.bubbleTextPrimary,
      composerSurface: composerSurface ?? this.composerSurface,
      glassOverlayBg: glassOverlayBg ?? this.glassOverlayBg,
      glassOverlayFallbackBg: glassOverlayFallbackBg ?? this.glassOverlayFallbackBg,
      glassOverlayBorder: glassOverlayBorder ?? this.glassOverlayBorder,
      pillFilterBg: pillFilterBg ?? this.pillFilterBg,
      pillFilterSelectedBg: pillFilterSelectedBg ?? this.pillFilterSelectedBg,
      pillFilterSelectedFg: pillFilterSelectedFg ?? this.pillFilterSelectedFg,
      statusSuccess: statusSuccess ?? this.statusSuccess,
      statusSuccessFg: statusSuccessFg ?? this.statusSuccessFg,
      statusSuccessTint: statusSuccessTint ?? this.statusSuccessTint,
      statusWarning: statusWarning ?? this.statusWarning,
      statusWarningFg: statusWarningFg ?? this.statusWarningFg,
      statusWarningTint: statusWarningTint ?? this.statusWarningTint,
      statusError: statusError ?? this.statusError,
      statusErrorFg: statusErrorFg ?? this.statusErrorFg,
      statusErrorTint: statusErrorTint ?? this.statusErrorTint,
      statusInfo: statusInfo ?? this.statusInfo,
      statusInfoFg: statusInfoFg ?? this.statusInfoFg,
      statusInfoTint: statusInfoTint ?? this.statusInfoTint,
      iconPrimary: iconPrimary ?? this.iconPrimary,
      iconSecondary: iconSecondary ?? this.iconSecondary,
      iconDuotoneFill: iconDuotoneFill ?? this.iconDuotoneFill,
    );
  }

  @override
  PartnerTokenColors lerp(covariant PartnerTokenColors? other, double t) {
    if (other == null) return this;
    return PartnerTokenColors(
      primary: Color.lerp(primary, other.primary, t)!,
      primaryText: Color.lerp(primaryText, other.primaryText, t)!,
      primaryHover: Color.lerp(primaryHover, other.primaryHover, t)!,
      primaryTint1: Color.lerp(primaryTint1, other.primaryTint1, t)!,
      primaryTint2: Color.lerp(primaryTint2, other.primaryTint2, t)!,
      primaryMuted: Color.lerp(primaryMuted, other.primaryMuted, t)!,
      primarySubtle: Color.lerp(primarySubtle, other.primarySubtle, t)!,
      primaryGlow: Color.lerp(primaryGlow, other.primaryGlow, t)!,
      primaryGlowFocus: Color.lerp(primaryGlowFocus, other.primaryGlowFocus, t)!,
      primary200: Color.lerp(primary200, other.primary200, t)!,
      primary300: Color.lerp(primary300, other.primary300, t)!,
      primary600: Color.lerp(primary600, other.primary600, t)!,
      primary700: Color.lerp(primary700, other.primary700, t)!,
      borderHairline: Color.lerp(borderHairline, other.borderHairline, t)!,
      surfaceGlass: Color.lerp(surfaceGlass, other.surfaceGlass, t)!,
      surfaceHover: Color.lerp(surfaceHover, other.surfaceHover, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      chartAccentBlue: Color.lerp(chartAccentBlue, other.chartAccentBlue, t)!,
      primaryPressed: Color.lerp(primaryPressed, other.primaryPressed, t)!,
      primaryDisabled: Color.lerp(primaryDisabled, other.primaryDisabled, t)!,
      secondaryHoverBg: Color.lerp(secondaryHoverBg, other.secondaryHoverBg, t)!,
      secondaryPressedBg: Color.lerp(secondaryPressedBg, other.secondaryPressedBg, t)!,
      secondaryDisabledBorder: Color.lerp(secondaryDisabledBorder, other.secondaryDisabledBorder, t)!,
      ghostBg: Color.lerp(ghostBg, other.ghostBg, t)!,
      ghostHoverBg: Color.lerp(ghostHoverBg, other.ghostHoverBg, t)!,
      ghostPressedBg: Color.lerp(ghostPressedBg, other.ghostPressedBg, t)!,
      dangerHoverBg: Color.lerp(dangerHoverBg, other.dangerHoverBg, t)!,
      dangerPressedBg: Color.lerp(dangerPressedBg, other.dangerPressedBg, t)!,
      iconHoverBg: Color.lerp(iconHoverBg, other.iconHoverBg, t)!,
      iconPressedBg: Color.lerp(iconPressedBg, other.iconPressedBg, t)!,
      focusRing: Color.lerp(focusRing, other.focusRing, t)!,
      disabledWarmBg: Color.lerp(disabledWarmBg, other.disabledWarmBg, t)!,
      disabledWarmFg: Color.lerp(disabledWarmFg, other.disabledWarmFg, t)!,
      surfaceBase: Color.lerp(surfaceBase, other.surfaceBase, t)!,
      surfaceCard: Color.lerp(surfaceCard, other.surfaceCard, t)!,
      surfaceSunken: Color.lerp(surfaceSunken, other.surfaceSunken, t)!,
      surfaceRaised: Color.lerp(surfaceRaised, other.surfaceRaised, t)!,
      surfaceHighest: Color.lerp(surfaceHighest, other.surfaceHighest, t)!,
      surfaceLowest: Color.lerp(surfaceLowest, other.surfaceLowest, t)!,
      inverseSurface: Color.lerp(inverseSurface, other.inverseSurface, t)!,
      onInverseSurface:
          Color.lerp(onInverseSurface, other.onInverseSurface, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textTertiary: Color.lerp(textTertiary, other.textTertiary, t)!,
      primary900: Color.lerp(primary900, other.primary900, t)!,
      dividerLine: Color.lerp(dividerLine, other.dividerLine, t)!,
      dividerSubtle: Color.lerp(dividerSubtle, other.dividerSubtle, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      bubbleFill: Color.lerp(bubbleFill, other.bubbleFill, t)!,
      fieldFill: Color.lerp(fieldFill, other.fieldFill, t)!,
      drawerSurface: Color.lerp(drawerSurface, other.drawerSurface, t)!,
      groupTabSurface: Color.lerp(groupTabSurface, other.groupTabSurface, t)!,
      bubblePartnerBg: Color.lerp(bubblePartnerBg, other.bubblePartnerBg, t)!,
      bubbleUserBg: Color.lerp(bubbleUserBg, other.bubbleUserBg, t)!,
      bubbleTextPrimary: Color.lerp(bubbleTextPrimary, other.bubbleTextPrimary, t)!,
      composerSurface: Color.lerp(composerSurface, other.composerSurface, t)!,
      glassOverlayBg: Color.lerp(glassOverlayBg, other.glassOverlayBg, t)!,
      glassOverlayFallbackBg: Color.lerp(glassOverlayFallbackBg, other.glassOverlayFallbackBg, t)!,
      glassOverlayBorder: Color.lerp(glassOverlayBorder, other.glassOverlayBorder, t)!,
      pillFilterBg: Color.lerp(pillFilterBg, other.pillFilterBg, t)!,
      pillFilterSelectedBg: Color.lerp(pillFilterSelectedBg, other.pillFilterSelectedBg, t)!,
      pillFilterSelectedFg: Color.lerp(pillFilterSelectedFg, other.pillFilterSelectedFg, t)!,
      statusSuccess: Color.lerp(statusSuccess, other.statusSuccess, t)!,
      statusSuccessFg: Color.lerp(statusSuccessFg, other.statusSuccessFg, t)!,
      statusSuccessTint: Color.lerp(statusSuccessTint, other.statusSuccessTint, t)!,
      statusWarning: Color.lerp(statusWarning, other.statusWarning, t)!,
      statusWarningFg: Color.lerp(statusWarningFg, other.statusWarningFg, t)!,
      statusWarningTint: Color.lerp(statusWarningTint, other.statusWarningTint, t)!,
      statusError: Color.lerp(statusError, other.statusError, t)!,
      statusErrorFg: Color.lerp(statusErrorFg, other.statusErrorFg, t)!,
      statusErrorTint: Color.lerp(statusErrorTint, other.statusErrorTint, t)!,
      statusInfo: Color.lerp(statusInfo, other.statusInfo, t)!,
      statusInfoFg: Color.lerp(statusInfoFg, other.statusInfoFg, t)!,
      statusInfoTint: Color.lerp(statusInfoTint, other.statusInfoTint, t)!,
      iconPrimary: Color.lerp(iconPrimary, other.iconPrimary, t)!,
      iconSecondary: Color.lerp(iconSecondary, other.iconSecondary, t)!,
      iconDuotoneFill: Color.lerp(iconDuotoneFill, other.iconDuotoneFill, t)!,
    );
  }
}
