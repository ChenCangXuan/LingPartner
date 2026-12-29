import 'package:flutter/material.dart';

import '../app_top_bar_geometry.dart';
import '../geometry_scale.dart';
import '../partner_chat_metrics.dart';
import '../smooth_corner.dart';

/// 预设的形状尺度（Phase 3 第 5 步）。
///
/// 与颜色一起绑定到预设：换肤是整体观感，圆角与动效不该独立漂移。
/// v1 取存量值（4/10/2、200ms/200ms），保证默认观感零变化；v2 用更柔和的尺度。
///
/// 只影响 ThemeData 的组件主题（Card/Button/Dialog/BottomSheet 等），
/// 不改 `AppRadius` 常量本身——直接引用常量的地方保持存量值，
/// 避免一次性牵动全仓几十处硬编码。
///
/// 以 [ThemeExtension] 下发（不是独立 provider）：调用点拿到的形状必须与
/// 当前 `ThemeData` 同源，否则换肤瞬间圆角与动效会各走各的。
@immutable
class PaletteShape extends ThemeExtension<PaletteShape> {
  /// 卡片圆角。
  final double card;

  /// 浮层圆角（弹层/浮卡）。
  final double overlay;

  /// 胶囊/标签圆角。
  final double chip;

  /// 页面切换时长。
  final Duration pageTransition;

  /// 列表项入场时长。
  final Duration listItem;

  /// 嵌套圆角步长（外层 = 内层 + step）。
  ///
  /// `AppCard` 的嵌套轨道按 `level_k = card + k*nestingStep` 取值，
  /// `leaf = card - nestingStep`。v1 取 2 时得到 2/4/6/8，与改造前
  /// `AppRadius` 的 leaf/level1/level2/level3 逐值相等。
  final double nestingStep;

  /// 列表项之间的垂直间距。
  ///
  /// 存量三视图各有一套（看板/清单 8、日程 4），统一后都读这里。
  /// v1 取 8 = 存量看板/清单值；**日程从 4 变 8 是唯一被接受的存量视觉变化**。
  final Duration listItemGap;

  // ============================================================
  // 完整圆角阶梯（v3 重构新增）
  //
  // 为什么需要：改造前三字段（card/overlay/chip）只覆盖 Card/Dialog/Chip/
  // BottomSheet 四个组件主题，而 partner_theme_data.dart 里 FilledButton、
  // OutlinedButton、TextButton、IconButton、InputDecoration、ListTile、
  // SnackBar、Tooltip、PopupMenu、Checkbox、SegmentedButton、DropdownMenu
  // 全部直连 `AppRadius.border*` 编译期常量——换肤在架构上碰不到它们，
  // 表现为「只改了卡片圆角」。
  //
  // 这七档按「面的角色」分配，不按嵌套深度递减（参照设计文档 §2.2）：
  //   xs(2) 气泡尖角 | sm(4) 极小 | md(6) 图标按钮
  //   lg(8) 小按钮/列表行/树行 | xl(12) 卡片 | 2xl(16) 输入框/气泡 | 3xl(24) Dialog
  // ============================================================

  /// 气泡尖角 / 极小元素圆角。
  final double radiusXs;

  /// 极小元素圆角。
  final double radiusSm;

  /// 图标按钮（24×24）圆角。
  final double radiusMd;

  /// 小按钮 / 列表行 / 层级树行圆角。
  final double radiusLg;

  /// 卡片 / 变更摘要卡圆角。
  final double radiusXl;

  /// 输入框 / 用户气泡 / 浮卡圆角。
  final double radius2xl;

  /// Dialog / 大面板圆角。
  final double radius3xl;

  const PaletteShape({
    required this.card,
    required this.overlay,
    required this.chip,
    this.pageTransition = const Duration(milliseconds: 200),
    this.listItem = const Duration(milliseconds: 200),
    this.nestingStep = 2,
    this.listItemGap = const Duration(milliseconds: 8),
    this.radiusXs = kRadiusXs,
    this.radiusSm = kRadiusSm,
    this.radiusMd = kRadiusMd,
    this.radiusLg = kRadiusLg,
    this.radiusXl = kRadiusXl,
    this.radius2xl = kRadius2xl,
    this.radius3xl = kRadius3xl,
  });

  // ---- 语义别名（调用点用这些，避免记阶梯编号）----

  /// 图标按钮圆角（24×24）。
  double get iconButton => radiusMd;

  /// 普通按钮圆角（28-36 高，适配 12dp 卡片与常规页面内按钮）。
  double get button => radiusLg;

  /// 弹层内主/次按钮圆角（12dp，与 24dp 弹层外框形成同心比例呼应）。
  double get dialogButton => radiusXl;

  /// 弹层内嵌子区块/代码块/预览卡圆角（12dp，与 24dp 弹层外框同心）。
  double get dialogInnerBlock => radiusXl;

  /// 全站超椭圆平滑度系数（Figma 85% 连续平滑曲线）。
  double get cornerSmoothing => kSmoothCornerSmoothing;

  /// 快捷构造平滑超椭圆 [SmoothRectangleBorder]。
  SmoothRectangleBorder smoothShape(
    double radius, {
    BorderSide side = BorderSide.none,
  }) => SmoothRectangleBorder(
    borderRadius: BorderRadius.circular(radius),
    side: side,
    cornerSmoothing: cornerSmoothing,
  );

  /// 输入框圆角（单层柔和轮廓）。
  double get input => radius2xl;

  /// 列表行 / 层级树行圆角。
  double get listItemRadius => radiusLg;

  /// 用户气泡主体圆角。
  double get bubble => radiusXl;

  /// 选中段圆角（值同 listItemRadius，语义独立，未来可单独调）。
  double get selectionRadius => radiusLg;

  // ---- 几何语义圆角（与预设无关，恒为定值）----
  //
  // 胶囊、圆形、装饰条由**尺寸**决定圆角，不是「面的角色」，任何预设下都
  // 不该变。收在这里是为了让调用点统一走 `context.shape`，不再直连常量。

  /// 胶囊 / 药丸形圆角（徽章、进度条、开关）。
  double get pill => kShapePill;

  /// 圆形圆角（头像、圆形状态点）。
  double get circleRadius => kShapeCircle;

  /// 独立图标动作取正圆。横向操作沿用同高的半圆端头。
  static double pebbleRadiusFor(double side) => side / 2;

  double get navPebble => pebbleRadiusFor(36);
  double get topBarPebble => AppTopBarGeometry.buttonDiameter / 2;
  double get fabPebble => pebbleRadiusFor(56);
  double get scrollButtonPebble => pebbleRadiusFor(38);
  double get drawerIconPebble => pebbleRadiusFor(36);
  double get sendPebble => pebbleRadiusFor(PartnerChatMetrics.sendButtonSize);

  /// 设置行左侧 28×28 彩色小图标底圆石圆角（11.5）。
  double get iconBadgePebble => 11.5;

  /// 日历周视图 22×22 今日高亮圆石圆角（9.0）。
  double get calendarTodayWeekPebble => 9;

  /// 极细指示条圆角（height<=1.5，圆角=直径/2 已是半圆）。
  double get micro => kShapeMicro;

  /// 装饰指示条圆角（3×16 等）。
  double get quarter => kShapeQuarter;

  /// 当前主题的形状尺度；全站统一走 [standard]，换肤只换色不换形状。
  static PaletteShape of(BuildContext context) =>
      Theme.of(context).extension<PaletteShape>() ?? standard;

  /// 全站唯一标准形状尺度（对齐 TaskCard 高密度卡片基准与现代平面壳层）：
  /// 卡片 12、输入框/气泡 16、小按钮/列表行 8、图标按钮 6、微胶囊 4、Dialog 24。
  /// 调色板预设只切色彩槽位，几何圆角全站锁定不变。
  static const PaletteShape standard = PaletteShape(
    card: kShapeCard,
    overlay: kShapeOverlay,
    chip: kShapeChip,
    pageTransition: Duration(milliseconds: 150),
    listItem: Duration(milliseconds: 200),
    nestingStep: kShapeNestingStep,
    listItemGap: Duration(milliseconds: 8),
    radiusXs: kRadiusXs,
    radiusSm: kRadiusSm,
    radiusMd: kRadiusMd,
    radiusLg: kRadiusLg,
    radiusXl: kRadiusXl,
    radius2xl: kRadius2xl,
    radius3xl: kRadius3xl,
  );

  /// 兼容别名：v1 印章青蓝、v2 赤陶、v3 中性统一共享 [standard] 几何尺度。
  static const PaletteShape v1 = standard;
  static const PaletteShape soft = standard;
  static const PaletteShape target = standard;

  @override
  PaletteShape copyWith({
    double? card,
    double? overlay,
    double? chip,
    Duration? pageTransition,
    Duration? listItem,
    double? nestingStep,
    Duration? listItemGap,
    double? radiusXs,
    double? radiusSm,
    double? radiusMd,
    double? radiusLg,
    double? radiusXl,
    double? radius2xl,
    double? radius3xl,
  }) {
    return PaletteShape(
      card: card ?? this.card,
      overlay: overlay ?? this.overlay,
      chip: chip ?? this.chip,
      pageTransition: pageTransition ?? this.pageTransition,
      listItem: listItem ?? this.listItem,
      nestingStep: nestingStep ?? this.nestingStep,
      listItemGap: listItemGap ?? this.listItemGap,
      radiusXs: radiusXs ?? this.radiusXs,
      radiusSm: radiusSm ?? this.radiusSm,
      radiusMd: radiusMd ?? this.radiusMd,
      radiusLg: radiusLg ?? this.radiusLg,
      radiusXl: radiusXl ?? this.radiusXl,
      radius2xl: radius2xl ?? this.radius2xl,
      radius3xl: radius3xl ?? this.radius3xl,
    );
  }

  /// 换肤过渡时**直接切换**而不是插值：圆角/时长插值没有视觉意义
  /// （半个圆角、半速动画都不是设计意图）。
  @override
  PaletteShape lerp(covariant PaletteShape? other, double t) {
    if (other == null) return this;
    return t < 0.5 ? this : other;
  }

  @override
  bool operator ==(Object other) =>
      other is PaletteShape &&
      card == other.card &&
      overlay == other.overlay &&
      chip == other.chip &&
      pageTransition == other.pageTransition &&
      listItem == other.listItem &&
      nestingStep == other.nestingStep &&
      listItemGap == other.listItemGap &&
      radiusXs == other.radiusXs &&
      radiusSm == other.radiusSm &&
      radiusMd == other.radiusMd &&
      radiusLg == other.radiusLg &&
      radiusXl == other.radiusXl &&
      radius2xl == other.radius2xl &&
      radius3xl == other.radius3xl;

  @override
  int get hashCode => Object.hash(
    card,
    overlay,
    chip,
    pageTransition,
    listItem,
    nestingStep,
    listItemGap,
    radiusXs,
    radiusSm,
    radiusMd,
    radiusLg,
    radiusXl,
    radius2xl,
    radius3xl,
  );
}
