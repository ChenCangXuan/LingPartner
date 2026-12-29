import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/smooth_corner.dart';

/// 嵌套深度（管圆角，与视觉权重正交）。
///
/// 双轨制核心：圆角由嵌套深度决定，不由视觉权重决定。
/// 取值走 [PaletteShape] 的语义轨道：leaf=列表行/树行、level1=卡片。
/// 只保留这两个值——level2/level3 全库零调用点，留着就是给下一次「随便填」
/// 预留的口子。
enum AppCardNesting {
  /// 内部无嵌套子容器的叶子卡片（圆角 = listItemRadius）。
  leaf,

  /// 页面级最外层卡片（圆角 = card，默认值）。
  level1,
}

/// 卡片内部留白。
///
/// 内距是卡片的**语义**，不是调用点的自由参数：调用方只声明自己属于哪一档，
/// 具体像素由本枚举决定。这样全库的卡片内距只有三个值，写不出第四个。
enum AppCardInset {
  /// 标准卡内距 16（[AppSpacing.lg]）。
  standard,

  /// 紧凑内距 12（[AppSpacing.md]），详情页区块卡用。
  compact,

  /// 无内距：内容自带排版（列表行、折叠编辑器、任务卡）。
  none,
}

/// 卡片的选择态（管底色与描边）。
///
/// 选中是**一种状态**，不是三个可调参数。改造前调用点各自传
/// `color` / `borderColor` / `borderWidth` 三件套，于是同一套选中语义在
/// 两个列表里写出两种线宽、两种底色——这就是「有令牌也一致不了」的直接原因。
enum AppCardSelection {
  /// 普通面：surface 底 + dividerLine 1dp 描边。
  none,

  /// 可选集合里的未选中项：selectionBorderSoft 1dp 描边。
  soft,

  /// 选中项：selectionSurface 底 + selectionBorder 2dp 描边。
  active,

  /// 选中但描边由外部装饰绘制（多选根卡由 _withRails 画框）：只剩面底。
  bare,

  /// 纸面条目：字与分隔线直接排在页面上，仍保留点击、语义及长按反馈。
  paper,
}

/// 卡片容器：面 + 描边 + 圆角，视觉决策全部由闭集与令牌决定。
///
/// 无裸视觉参数：不暴露 padding / color / borderColor / borderWidth /
/// accentColor。需要新形态时扩 [AppCardInset] / [AppCardSelection] 闭集，
/// 不要在调用点绕过去（契约 08 §8.12「自由度只减不增」）。
class AppCard extends StatefulWidget {
  /// 嵌套深度（管圆角）。默认 [AppCardNesting.level1]（页面级外层卡片）。
  final AppCardNesting nesting;

  /// 内部留白档位。
  final AppCardInset inset;

  /// 选择态。
  final AppCardSelection selection;

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final String? semanticsLabel;
  final String? semanticsHint;

  const AppCard({
    super.key,
    this.nesting = AppCardNesting.level1,
    this.inset = AppCardInset.standard,
    this.selection = AppCardSelection.none,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.semanticsLabel,
    this.semanticsHint,
  });

  @override
  State<AppCard> createState() => _AppCardState();
}

class _AppCardState extends State<AppCard> {
  bool _pressed = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final tokens = context.tokenColors;

    // 圆角由 nesting 驱动（双轨制：nesting 管圆角，视觉权重不参与）。
    //
    // 走 [PaletteShape] 的语义轨道：leaf=列表行/树行、level1=卡片。
    // 不能把内层映射到 overlay/chip——那两个是语义轨道（浮层/胶囊）的角色，
    // v2 下 chip(20) 会小于 overlay(24)，出现内层圆角反超外层。
    final shape = PaletteShape.of(context);
    final BorderRadius borderRadius = BorderRadius.circular(
      switch (widget.nesting) {
        AppCardNesting.leaf => shape.listItemRadius,
        AppCardNesting.level1 => shape.card,
      },
    );

    // 描边唯一档 1dp（v3 重构 §3.1：层级靠描边不靠底色差，阴影豁免仅浮层/FAB）；
    // 选中态加粗到 2dp，让「选中」在列表里真的读得出来。
    final Color borderColor = switch (widget.selection) {
      AppCardSelection.none =>
        (_hovered && widget.onTap != null)
            ? SemanticColors.borderInteractive(context)
            : tokens.dividerLine,
      AppCardSelection.soft => SemanticColors.selectionBorderSoft(context),
      AppCardSelection.active => SemanticColors.selectionBorder(context),
      AppCardSelection.bare || AppCardSelection.paper => tokens.dividerLine,
    };
    // 线宽也归语义：普通面/选中面各一档，soft 是「可选但未选中」的弱提示，
    // 用 hairline（高清屏 0.5dp）——这一档在改造前两个列表各写了 0.5 与 1.0，
    // 是「同一语义两种长相」的典型。
    final double borderWidth = switch (widget.selection) {
      AppCardSelection.none => PartnerTheme.borderWidthThin,
      AppCardSelection.soft => PartnerTheme.borderWidthHairlineOf(context),
      AppCardSelection.active => PartnerTheme.borderWidthThick,
      AppCardSelection.bare || AppCardSelection.paper => 0,
    };

    // 显式用「面」色而非 surfaceContainerLow：参照体系的层级靠页面底与
    // 面的明度差表达，卡片必须是那个更亮的面；用 container 色会导致卡片
    // 与页面底同色（实测存量 #FBF7EE 对 #FBF7EE，像素完全相同，父子关系
    // 因此完全读不出来）。
    final Color background = switch (widget.selection) {
      AppCardSelection.active => SemanticColors.selectionSurface(context),
      AppCardSelection.paper => tokens.surfaceBase,
      _ => colorScheme.surface,
    };

    final EdgeInsetsGeometry padding = switch (widget.inset) {
      AppCardInset.standard => const EdgeInsets.all(AppSpacing.lg),
      AppCardInset.compact => const EdgeInsets.all(AppSpacing.md),
      AppCardInset.none => EdgeInsets.zero,
    };

    // 保持装饰和内层 Padding 在纸面、选中态之间的层次不变；
    // 否则长按后整棵缩略图子树会被重建，滚动时出现占位图闪烁。
    Widget content = Container(
      padding: EdgeInsets.zero,
      decoration: widget.selection == AppCardSelection.paper
          ? const BoxDecoration()
          : smoothDecoration(
              color: background,
              borderRadius: borderRadius,
              borderColor: borderColor,
              borderWidth: borderWidth,
            ),
      child: Padding(padding: padding, child: widget.child),
    );

    if (widget.onTap != null || widget.onLongPress != null) {
      content = InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onHover: (hovering) => setState(() => _hovered = hovering),
        customBorder: SmoothRectangleBorder(borderRadius: borderRadius),
        child: AnimatedScale(
          scale: _pressed ? MotionHelper.effectiveScale(context, 0.985) : 1.0,
          duration: MotionHelper.effectiveDuration(context, PartnerTheme.fast),
          curve: PartnerTheme.curveStandard,
          child: content,
        ),
      );
    }

    if (widget.semanticsLabel != null) {
      return Semantics(
        label: widget.semanticsLabel,
        hint: widget.semanticsHint,
        button: widget.onTap != null || widget.onLongPress != null,
        container: true,
        child: content,
      );
    }

    if (widget.onTap != null || widget.onLongPress != null) {
      return Semantics(button: true, child: content);
    }

    return content;
  }
}
