import 'package:flutter/material.dart';

import 'app_elevation.dart';
import 'app_spacing.dart';

export 'cockpit_tokens.dart';

/// Partner 3.0 设计令牌 - 间距、圆角、阴影、动效、布局常量。
///
/// 所有数值集中管理，确保全局一致性。
///
/// 令牌已拆分为独立文件，本文件作为统一入口 re-export：
/// - [AppSpacing] - 间距令牌
/// - [AppElevation] - 阴影/层级令牌
///
/// 旧 API（space0-space16）保持向后兼容。圆角旧名（radiusSM-radiusFull 与
/// borderRadius*）已删除：圆角真源是 `PaletteShape`，调用点读 `context.shape`，
/// 编译期组件主题读 `AppRadius` 兼容层。
class PartnerTheme {
  PartnerTheme._();

  // ============================================================
  // 间距 (px) — 向后兼容别名
  // 值委托给 AppSpacing，旧名保留不中断现有引用。
  // ============================================================

  static const double space0 = AppSpacing.none;
  static const double space05 = AppSpacing.half;
  static const double space1 = AppSpacing.xs;
  static const double space2 = AppSpacing.sm;
  static const double space1_5 = AppSpacing.s1_5;
  static const double space2_5 = AppSpacing.s2_5;
  static const double space3 = AppSpacing.md;
  static const double space4 = AppSpacing.lg;
  static const double space5 = AppSpacing.space5;
  static const double space6 = AppSpacing.xl;
  static const double space8 = AppSpacing.xxl;
  static const double space10 = AppSpacing.section;
  static const double space12 = AppSpacing.space12;
  static const double space16 = AppSpacing.space16;

  // --- 按钮间距语义令牌 ---
  static const double buttonGap = AppSpacing.buttonGap;

  // ============================================================
  // 动效时长 (ms)
  // ============================================================

  static const int durationInstant = 50;
  static const int durationQuick = 100;
  static const int durationFast = 150;
  static const int durationNormal = 200;
  static const int durationMedium = 250;
  static const int durationSlow = 300;
  static const int durationDeliberate = 400;
  static const int durationBreatheCycle = 4000;
  static const int durationToastDisplay = 3000;

  // --- Duration 对象 ---

  static const Duration instant = Duration(milliseconds: durationInstant);
  static const Duration quick = Duration(milliseconds: durationQuick);
  static const Duration fast = Duration(milliseconds: durationFast);
  static const Duration normal = Duration(milliseconds: durationNormal);
  static const Duration medium = Duration(milliseconds: durationMedium);
  static const Duration slow = Duration(milliseconds: durationSlow);
  static const Duration deliberate = Duration(milliseconds: durationDeliberate);
  static const Duration breatheCycle = Duration(milliseconds: durationBreatheCycle);
  static const Duration toastDisplay = Duration(milliseconds: durationToastDisplay);

  // ============================================================
  // 缓动曲线
  // ============================================================

  static const Curve curveStandard = Curves.easeInOut;
  static const Curve curveDecelerate = Curves.easeOut;
  static const Curve curveEaseOut = Cubic(0.22, 1, 0.36, 1);

  // ============================================================
  // Spring 参数
  // ============================================================

  static const SpringDescription springDefault = SpringDescription(
    mass: 1,
    stiffness: 180,
    damping: 28,
  );

  // ============================================================
  // 布局常量
  // ============================================================

  static const double fabSize = 56;
  static const double fabIconSize = 28;
  static const double fabBorderWidth = 1.5;
  static const double fabBorderRadius = 14.0;
  static const double bottomNavHeight = 64;
  static const double modalMaxWidth = 600;

  // --- FAB 位置 ---
  static const double fabDefaultRight = 24;
  static const double fabDefaultBottom = 180;

  // --- FAB 透明度默认值（用户视角 0~100；v0.282.4 滑动变淡已剔除）---
static const int defaultFabRestTransparencyPct = 15;  // 按钮默认 15% 透明

  // ============================================================
  // 透明度
  // ============================================================

  static const double opacityFaint = 0.03;
  static const double opacityMedium = 0.08;
  static const double opacityStrong = 0.15;
  static const double opacityHeavy = 0.25;
  static const double opacityOverlay = 0.50;
  static const double opacitySolid = 0.92;
  static const double opacityModalPanel = 0.92;
  static const double opacityDisabled = 0.08;
  static const double opacityHint = 0.38;
  static const double opacityIconBg = 0.08;
  static const double opacityTint = 0.10;
  static const double opacitySubtleBg = 0.04;
  static const double opacitySoftBg = 0.06;
  static const double opacityDivider = 0.12;
  static const double opacityBackdrop = 0.70;
  static const double opacityChart = 0.30;
  static const double opacityChartStrong = 0.60;

  // ============================================================
  // 边框宽度
  // ============================================================

  static const double borderWidthThin = 1.0;
  static const double borderWidthMedium = 1.5;
  static const double borderWidthThick = 2.0;

  static double borderWidthHairlineOf(BuildContext context) {
    return MediaQuery.of(context).devicePixelRatio < 2 ? 1.0 : 0.5;
  }

  // ============================================================
  // 组件尺寸
  // ============================================================

  static const double sizeIconContainerXS = 28.0;
  static const double sizeIconContainerSM = 32.0;
  static const double sizeIconContainerMD = 32.0;
  static const double sizeIconContainerLG = 36.0;
  static const double sizeTouchTarget = 48.0;
  static const double sizeInputHeight = 48.0;
  static const double sizeEmptyIcon = 56.0;
  static const double metricCardMinHeight = 72.0;
  static const double exampleCardHeight = 140.0;
  static const double buttonHeightSM = 32.0;
  static const double buttonHeightMD = 40.0;
  static const double buttonHeightLG = 48.0;

  static const double buttonFontSizeSM = 13.0;
  static const double buttonFontSizeMD = 14.0;
  static const double buttonFontSizeLG = 16.0;

  static const double buttonIconSizeSM = 16.0;
  static const double buttonIconSizeMD = 18.0;
  static const double buttonIconSizeLG = 20.0;

  static const double buttonPressScale = 0.97;
  static const Duration buttonPressDuration = Duration(milliseconds: 100);
  static const Duration buttonHoverDuration = Duration(milliseconds: 200);
  static const Duration buttonFocusDuration = Duration(milliseconds: 150);

  static const Curve buttonPressCurve = Cubic(0.25, 1, 0.5, 1); // P3-1: easeOutQuart，去 overshoot（原 Cubic(0.34, 1.2, 0.64, 1)）
  static const Curve buttonHoverCurve = Curves.easeOut;
  static const Curve buttonFocusCurve = Curves.easeInOut;

  static const double buttonFocusRingWidth = 2.0;
  static const double buttonFocusRingOffset = 2.0;

  // --- 按钮 padding 令牌 ---
  // 注意：按钮 padding 使用精确值而非 AppSpacing 令牌，因为按钮尺寸需要精确控制，
  // 不适合受 AppSpacing 全局步进约束（AppSpacing 步进为 0/2/4/6/8/12/16/20/24/32/40/48/64）
  //
  // 全宽按钮 (fill): 标准内边距，底部CTA/对话框确认等
  // 行内按钮 (hug): 垂直内边距更小，视觉上比全宽按钮矮，保持和谐比例
  //   原则: 同级别字号统一，非全宽按钮高度 < 全宽按钮高度
  static const EdgeInsets buttonPaddingSM = EdgeInsets.symmetric(horizontal: 12, vertical: 4);
  static const EdgeInsets buttonPaddingMD = EdgeInsets.symmetric(horizontal: 16, vertical: 7);
  static const EdgeInsets buttonPaddingLG = EdgeInsets.symmetric(horizontal: 20, vertical: 10);
  static const EdgeInsets buttonTextPaddingSM = EdgeInsets.symmetric(horizontal: 8, vertical: 4);
  static const EdgeInsets buttonTextPaddingMD = EdgeInsets.symmetric(horizontal: 12, vertical: 7);
  static const EdgeInsets buttonTextPaddingLG = EdgeInsets.symmetric(horizontal: 14, vertical: 10);

  // 全宽按钮专用 padding (垂直内边距比行内按钮多 3-4dp)
  static const EdgeInsets buttonPaddingFillSM = EdgeInsets.symmetric(horizontal: 12, vertical: 8);
  static const EdgeInsets buttonPaddingFillMD = EdgeInsets.symmetric(horizontal: 16, vertical: 11);
  static const EdgeInsets buttonPaddingFillLG = EdgeInsets.symmetric(horizontal: 20, vertical: 14);

  static const double sizeSwitchWidth = 44.0;
  static const double sizeSwitchHeight = 24.0;
  // --- 页面布局 ---
  static const double pagePaddingH = AppSpacing.lg;
  static const double pagePaddingV = AppSpacing.md;
  static const double contentMaxWidth = 720.0;
  static const double formMaxWidth = 560.0;

  // --- 列表项 ---
  static const double listItemPaddingH = AppSpacing.lg;
  static const double listItemPaddingV = AppSpacing.s2_5;
  // **`listItemGap` 已删除**（2026-11-10）。它与 `PaletteShape.listItemGap`
  // （Duration，v3 = 8）同名不同义，且它在参考工程里就是死代码（全仓零引用）。
  // 移植时被当成活令牌用了，导致卡片间距少 2px 且换预设不跟随。
  // 需要间距请读 `context.shape.listItemGap.inMilliseconds.toDouble()`。

  // --- 卡片 ---
  static const double cardPadding = AppSpacing.lg;
  static const double cardGap = AppSpacing.sm; // 横向间距（metric_card 列间距等）
  static const double cardGapVertical = AppSpacing.md; // P2-3: 纵向列表卡片间距，与 pagePadding 3:4 节奏

  // --- 分组标题（Phase 3.5：三视图统一）---
  // 改造前看板用 space4/space3、日程用 space3/space1、清单用 space3/space05，
  // 三套并存。这里收成一组：上 = space3（与卡片节奏一致），下 = space1。
  static const double groupHeaderTop = AppSpacing.md;
  static const double groupHeaderBottom = AppSpacing.xs;

  // --- 区块间距 ---
  static const double sectionGap = AppSpacing.sm;

  // --- 弹窗/浮层 ---
  static const double dialogMinWidth = 280.0;
  static const double dialogMaxHeight = 600.0;

  // --- 特殊尺寸 ---
  static const double indicatorBarWidth = 3.0;
  static const double indicatorBarHeight = 16.0;
  static const double indicatorBarRadius = 1.5;

  // --- 层级引导线（嵌套树的竖线，见 SemanticColors.guideLine）---
  /// 线宽：1px 与参考图一致（参考图实测线宽 1-2px）。
  static const double guideLineWidth = 1.0;
  /// 每层缩进格宽（参考图实测 16-17px；2026-09-26 取 16 压缩层级横向占用，
  /// 深层任务标题可用宽度增加；距 [railInset] 下限仅 1px 余量，勿再下调）。
  ///
  /// 与竖线位置**解耦**：竖线在格内的偏移固定为「圆圈半径」（见
  /// `StructureTreeView.railInset`），故改本值只影响缩进松紧，
  /// 不会让竖线偏离父任务圆圈中心。约束：本值必须 ≥ [railInset]。
  static const double guideIndentPerDepth = 16.0;

  /// 竖线在缩进格内的偏移 = 状态圆圈半径，使竖线落在父任务圆圈正中心。
  static const double railInset = 15.0;

  // --- 关闭按钮 ---
  static const double sizeCloseButton = 32.0;
  static const double fieldLabelWidth = 56.0;

  // --- 流程轴 (Axis) ---
  static const double axisColumnWidth = 28.0;
  static const double axisDotSize = 8.0;
  static const double axisLineWidth = 1.5;
  static const int axisPulseDurationMs = 1200;
  static const double axisPulseMinOpacity = 0.35;
  static const double axisLineOpacity = 0.4;
  static const int axisStageTransitionDelayMs = 200;

  // --- 阶段动画时序 ---
  static const int stageNodeFadeInMs = 200;
  static const int stageCompleteTransitionMs = 100;
  static const int stageTitleStrikeMs = 200;
  static const int stageResultRevealMs = 200;
  static const int stageNextActivateMs = 200;
  static const int stageTotalMinMs = 800;

  // --- 可编辑字段行 (EditableFieldRow) ---
  static const double editableFieldIconSize = 14.0;
  static const double editableFieldHoverRadius = 4.0;
  static const double editableFieldHoverBgOpacity = 0.06;
  static const double editableFieldHoverBorderWidth = 1.5;
  static const double editableFieldDefaultBorderWidth = 1.0;

  static const int durationSmartInputConfirm = 5000;
  static const double spaceSmartInputPhase = 16;
  static const double sizeTaskCheckbox = 16;

  // --- 文字透明度(视觉层次第三维度) ---
  static const double textOpacityPrimary = 1.00;
  static const double textOpacitySecondary = 0.82;
  static const double textOpacityTertiary = 0.60;
  static const double textOpacityMeta = 0.45;

  // ============================================================
  // 补充动效时长
  // ============================================================

  static const int durationSkeleton = 1500;
  static const int durationPulse = 2000;
  static const Duration skeleton = Duration(milliseconds: durationSkeleton);
  static const Duration pulse = Duration(milliseconds: durationPulse);

  // ============================================================
  // 响应式断点
  // ============================================================

  static const double breakpointCompact = 600.0;
  static const double breakpointExpanded = 1200.0;

  // --- 滚轮选择器 ---
  static const double wheelItemExtent = 44.0;
  static const int wheelVisibleItems = 3;
  static const double wheelColumnHeight = 132.0;
  static const double wheelColumnWidth = 72.0;
  static const double wheelColumnGap = AppSpacing.sm;
  static const double wheelSeparatorWidth = 2.0;

  static const double wheelSelectedFontSize = 24.0;
  static const double wheelUnselectedFontSize = 20.0;

  static const double wheelSelectedOpacity = 1.0;
  static const double wheelUnselectedOpacity = 1.0;

  static const double wheelSeparatorThickness = 0.5;

  static const int wheelSnapDurationMs = 250;

  // ============================================================
  // 辅助方法
  // ============================================================

  /// 柔和光晕色 - 深色模式返回 primaryGlowDark，浅色模式返回 primarySubtle。
  static Color subtleGlow(BuildContext context) =>
      AppElevation.subtleGlow(context);
}
