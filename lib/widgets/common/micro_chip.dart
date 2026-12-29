import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 微胶囊的几何真源。
///
/// 一处只写一次：视觉高度、48dp 触控目标、内边距、图标与文字间距、文本限宽。
/// 任何需要「再画一枚小胶囊」的地方都必须引用这里，不得自备第二套数字。
abstract final class MicroChipMetrics {
  /// 视觉高度：单行紧凑 26dp。
  static const double visualHeight = 26;

  /// 触控目标：视觉 26dp，命中区无位移扩到 48dp（见 [MinTouchTarget]）。
  static const double touchTarget = PartnerTheme.sizeTouchTarget;

  /// 左右内边距。
  static const double horizontalPadding = AppSpacing.s2_5;

  /// 图标与文字、文字与尾部图标的间距。
  static const double gap = AppSpacing.xs;

  /// 尾部 chevron 前的间距。
  static const double chevronGap = AppSpacing.half;

  /// 图标边长。
  static const double iconSize = AppIconSize.xxs;

  /// 文本最大宽度，超出省略。
  static const double maxLabelWidth = PartnerChatMetrics.stagedFileNameMaxWidth;
}

/// 输入胶囊上方的一枚自带底色的微胶囊。
///
/// 三个约束同时成立，缺一即走样：
/// - **视觉 26dp**：只占一行紧凑高度，不做成大按钮；
/// - **触控 48dp**：命中区由 [MinTouchTarget] 无位移外扩，落点仍在胶囊内部
///   （不会因为扩区把中心点击映射到别处）；
/// - **可读状态**：只读、选中、禁用各有语义与配色，不靠颜色单打独斗。
///
/// **胶囊自身必须带底色与 0.5dp 发丝边**（契约 08 §8.17.4，2026-12-11 裁定
/// 第一条）：不铺底的是胶囊**所在的那一行**，不是胶囊本身。只读态只降前景色、
/// 去尾部箭头、去阴影，**不改填充**——早前把「透明」读到胶囊身上，导致只读的
/// 预设胶囊与页面底在 v1 浅色、v3 深色完全同色（比值 1.00），等于没有边界。
class MicroChip extends StatelessWidget {
  const MicroChip({
    super.key,
    required this.label,
    this.icon,
    this.showChevron = false,
    this.onTap,
    this.tooltip,
    this.semanticLabel,
    this.selected = false,
    this.readOnly = false,
    this.enabled = true,
  });

  /// 胶囊上的短文本（已由调用点裁好，不在这里做省略判断）。
  final String label;

  /// 前置图标；为空时只画文本。
  final IconData? icon;

  /// 尾部是否画一个向下的 chevron（表示「点开有选择」）。
  final bool showChevron;

  /// 点按回调；为空时胶囊不可点（仅展示）。
  final VoidCallback? onTap;

  /// 长按提示文案。
  final String? tooltip;

  /// 无障碍朗读文案；为空时退回 [label]。
  final String? semanticLabel;

  /// 是否为「当前已选」。
  final bool selected;

  /// 只读态：配色转弱、不画 chevron、语义标明只读。
  final bool readOnly;

  /// 是否响应点击。
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool interactive = enabled && onTap != null;
    final Color fgColor = readOnly
        ? tokens.textTertiary
        : (interactive ? tokens.textSecondary : tokens.textTertiary);
    final Color iconColor = readOnly
        ? tokens.textTertiary
        : (interactive ? tokens.primaryText : tokens.textTertiary);
    final String? semantics = semanticLabel;

    Widget pill = Material(
      color: SemanticColors.transparent,
      shape: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: interactive ? onTap : null,
        customBorder: SmoothRectangleBorder(borderRadius: AppRadius.borderFull),
        child: Container(
          height: MicroChipMetrics.visualHeight,
          padding: const EdgeInsets.symmetric(
            horizontal: MicroChipMetrics.horizontalPadding,
          ),
          // 填充与描边**不随只读态变化**：只读与可点用同一份同源底色
          // （浮控件填充 + 浮控件描边，浅色即 surfaceCard + 发丝边），
          // 差异只留前景色、尾部箭头与阴影三处。四枚胶囊因此始终是同一层
          // 浮起的面，不再出现「会话一开始预设胶囊就沉进页面底」的观感。
          decoration: smoothDecoration(
            color: AppElevation.floatingControlFill(context, tokens),
            borderRadius: AppRadius.borderFull,
            borderColor: context.isDarkMode
                ? tokens.glassOverlayBorder
                : tokens.dividerLine,
            borderWidth: AppSpacing.dividerWidth,
            shadows: readOnly ? null : AppElevation.shadowSm(context),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                ExcludeSemantics(
                  child: Icon(
                    icon,
                    size: MicroChipMetrics.iconSize,
                    color: iconColor,
                  ),
                ),
                const SizedBox(width: MicroChipMetrics.gap),
              ],
              // 正文不参与语义：整枚胶囊只报外层那一条 label，否则读屏会把
              // 「预设 X，当前已选」和正文 X 拼成一句重复的长标签。
              // 只排除这段文字，胶囊本身的点击动作仍由 InkWell 提供。
              // 文字可压缩：外层给了宽度预算（输入区那一排在 320dp 屏上要
              // 塞下三枚胶囊），Row 里若只给死 maxWidth，超出的部分会直接溢出。
              // 包一层 Flexible 后省略号由 Text 自己收尾，26dp 高度不变。
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: MicroChipMetrics.maxLabelWidth,
                  ),
                  child: ExcludeSemantics(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PartnerTypography.chatBody(tokens).copyWith(
                        fontSize: PartnerTypography.caption,
                        fontWeight: FontWeight.w500,
                        color: fgColor,
                      ),
                    ),
                  ),
                ),
              ),
              if (showChevron && !readOnly) ...<Widget>[
                const SizedBox(width: MicroChipMetrics.chevronGap),
                ExcludeSemantics(
                  child: Icon(
                    AppIcons.chevronDown,
                    size: MicroChipMetrics.iconSize,
                    color: tokens.textTertiary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );

    if (tooltip != null) {
      pill = Tooltip(message: tooltip!, child: pill);
    }

    return Semantics(
      container: true,
      button: interactive,
      selected: selected,
      label: semantics ?? label,
      child: _ChipHitExpander(child: pill),
    );
  }
}

/// 26dp 视觉外扩到 48dp 命中区，**且不挪动落点**。
///
/// 布局尺寸仍等于子件（不撑高、不挤邻行），只在命中判定时把矩形外扩；
/// 落在子件内部的点按原坐标透传，所以点文字、点图标、点空白都是同一处
/// 中心，不会因为扩区把一次「点字」映射到胶囊上沿而落空。
class _ChipHitExpander extends SingleChildRenderObjectWidget {
  const _ChipHitExpander({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderChipHitExpander();
}

class _RenderChipHitExpander extends RenderProxyBox {
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final RenderBox? target = child;
    if (target == null) return false;
    final Size childSize = target.size;
    final double minDim = MicroChipMetrics.touchTarget;
    final double expandDx = math.max(0.0, (minDim - childSize.width) / 2);
    final double expandDy = math.max(0.0, (minDim - childSize.height) / 2);
    if (expandDx <= 0 && expandDy <= 0) {
      return super.hitTest(result, position: position);
    }
    final Rect expandedRect = Rect.fromCenter(
      center: childSize.center(Offset.zero),
      width: childSize.width + expandDx * 2,
      height: childSize.height + expandDy * 2,
    );
    if (!expandedRect.contains(position)) {
      return false;
    }
    final double maxX = childSize.width > 0 ? childSize.width - 0.5 : 0.0;
    final double maxY = childSize.height > 0 ? childSize.height - 0.5 : 0.0;
    final Offset clamped = Offset(
      position.dx.clamp(0.0, maxX),
      position.dy.clamp(0.0, maxY),
    );
    return result.addWithPaintOffset(
      offset: Offset.zero,
      position: clamped,
      hitTest: (BoxHitTestResult r, Offset p) => target.hitTest(r, position: p),
    );
  }
}
