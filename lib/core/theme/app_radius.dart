import 'package:flutter/material.dart';

import 'geometry_scale.dart';

/// 圆角兼容层：旧名全部保留，数值一律委托 [geometry_scale] 的唯一数值表。
///
/// 契约 `08` §8.11 把几何真源定为 `PaletteShape`（调用点读 `context.shape`）。
/// 本类只为两类存量调用点保留：
/// 1. `partner_theme_data.dart` 里编译期组件主题（拿不到 `BuildContext`）；
/// 2. 尚未迁到 `context.shape` 的存量控件。
///
/// 收敛后的对应关系（阶梯里没有 3 与 10 两档）：
///   sm 2 / smPlus 4（原 3）/ md 4（原 3）/ lg 4 / xl 6 / xxl 6
///   panel 8 / overlay 16（原 10，无调用点）/ panelLg 12
///   full 999 / circle 50 / micro 1 / quarter 1.5
///
/// 嵌套轨道不再由本类定义：`AppCard` 的嵌套圆角读 `PaletteShape.nestingStep`。
class AppRadius {
  AppRadius._();

  // ============================================================
  // 圆角数值 (px) — 全部委托唯一数值表
  // ============================================================

  static const double sm = kRadiusXs;
  static const double smPlus = kRadiusSm;
  static const double md = kRadiusSm;
  static const double lg = kRadiusSm;
  static const double xl = kRadiusMd;
  static const double xxl = kRadiusMd;
  static const double full = kShapePill;
  static const double circle = kShapeCircle;
  static const double panel = kRadiusLg;
  static const double overlay = kRadius2xl;
  static const double panelLg = kRadiusXl;

  // ============================================================
  // BorderRadius 便捷常量
  // ============================================================

  static final BorderRadius borderSM = BorderRadius.circular(sm);
  static final BorderRadius borderSMPlus = BorderRadius.circular(smPlus);
  static final BorderRadius borderMD = BorderRadius.circular(md);
  static final BorderRadius borderLG = BorderRadius.circular(lg);
  static final BorderRadius borderXL = BorderRadius.circular(xl);
  static final BorderRadius borderXXL = BorderRadius.circular(xxl);
  static final BorderRadius borderFull = BorderRadius.circular(full);
  static final BorderRadius borderCircle = BorderRadius.circular(circle);
  static final BorderRadius borderPanel = BorderRadius.circular(panel);
  static final BorderRadius borderOverlay = BorderRadius.circular(overlay);
  static final BorderRadius borderPanelLg = BorderRadius.circular(panelLg);

  // ============================================================
  // 语义化别名（原子组件按角色取值，不随嵌套深度变化）
  // ============================================================

  static const double button = lg;
  static const double input = md;
  static const double card = lg;
  static const double dialog = xl;
  static const double bottomSheet = xxl;
  static const double chip = sm;
  static const double tag = sm;
  static const double listItem = lg;
  static const double iconContainer = lg;
  static const double none = 0;

  // ---- 嵌套圆角别名（值与 xs / sm / md / lg 阶梯逐档相同）----

  /// 最底层容器圆角（内部无嵌套容器）。
  static const double leaf = sm;

  /// 包裹 [leaf] 的容器圆角。
  static const double level1 = lg;

  /// 包裹 [level1] 的容器圆角。
  static const double level2 = xl;

  /// 包裹 [level2] 的容器圆角。
  static const double level3 = panel;

  static final BorderRadius borderButton = BorderRadius.circular(button);
  static final BorderRadius borderInput = BorderRadius.circular(input);
  static final BorderRadius borderCard = BorderRadius.circular(card);
  static final BorderRadius borderDialog = BorderRadius.circular(dialog);
  static final BorderRadius borderBottomSheet = BorderRadius.circular(bottomSheet);
  static final BorderRadius borderChip = BorderRadius.circular(chip);
  static final BorderRadius borderTag = BorderRadius.circular(tag);
  static final BorderRadius borderListItem = BorderRadius.circular(listItem);
  static final BorderRadius borderIconContainer = BorderRadius.circular(iconContainer);
  static final BorderRadius borderLeaf = BorderRadius.circular(leaf);
  static final BorderRadius borderLevel1 = BorderRadius.circular(level1);
  static final BorderRadius borderLevel2 = BorderRadius.circular(level2);
  static final BorderRadius borderLevel3 = BorderRadius.circular(level3);

  // ---- 装饰元素令牌（由尺寸决定，不参与阶梯）----

  /// 极细指示条圆角（高度不超过 1.5，圆角已是半圆）。
  static const double micro = kShapeMicro;

  /// 装饰指示条圆角（3×16 等）。
  static const double quarter = kShapeQuarter;

  static final BorderRadius borderMicro = BorderRadius.circular(micro);
  static final BorderRadius borderQuarter = BorderRadius.circular(quarter);
}
