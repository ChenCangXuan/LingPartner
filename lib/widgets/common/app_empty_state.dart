import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_button.dart';
import 'app_icon.dart';
import 'common_copy.dart';
import 'module_copy.dart';

/// 空态三档形态。全应用只允许这三档，页面不许再自写空态骨架：
///
/// - [page]：整页空态，是页面里唯一的内容，图标容器最大、上下留白最宽、可带动作。
/// - [section]：区块内空态，嵌在卡片或列表里，图标容器与留白都收一档。
/// - [inline]：行内空态，只有一行说明，左对齐、不带图标容器与动作。
enum EmptyStateSize { page, section, inline }

class AppEmptyState extends StatefulWidget {
  final IconData? icon;
  final Widget? iconWidget;
  final String title;
  final String? description;

  /// 整页空态的单一动作（历史参数，既有调用点继续用）。
  final String? actionLabel;
  final VoidCallback? onAction;

  /// 历史参数：true 等价 [EmptyStateSize.section]。
  final bool compact;

  /// 形态档位；为空时按 [compact] 推导。
  final EmptyStateSize? size;

  /// 是否显示图标（行内空态与极窄区块可关掉）。
  final bool showIcon;

  /// 主动作：实心主色，是空态里唯一的推进动作。
  final String? primaryActionLabel;
  final VoidCallback? onPrimaryAction;
  final IconData? primaryActionIcon;
  final Key? primaryActionKey;

  /// 次动作：描边中性，只做退路或补充。
  final String? secondaryActionLabel;
  final VoidCallback? onSecondaryAction;

  const AppEmptyState({
    super.key,
    this.icon,
    this.iconWidget,
    required this.title,
    this.description,
    this.actionLabel,
    this.onAction,
    this.compact = false,
    this.size,
    this.showIcon = true,
    this.primaryActionLabel,
    this.onPrimaryAction,
    this.primaryActionIcon,
    this.primaryActionKey,
    this.secondaryActionLabel,
    this.onSecondaryAction,
  });

  /// 按 moduleKey 注入人格化文案
  factory AppEmptyState.forModule(String moduleKey, {VoidCallback? onAction}) {
    final set = ModuleCopy.emptyFor(moduleKey);
    return AppEmptyState(
      title: set.title,
      description: set.description,
      actionLabel: set.actionLabel,
      onAction: onAction,
      icon: set.icon ?? AppIcons.inbox,
    );
  }

  /// 通用空态
  factory AppEmptyState.generic({VoidCallback? onAction}) {
    return AppEmptyState(
      title: CommonCopy.emptyGeneric,
      description: CommonCopy.emptyGenericDesc,
      onAction: onAction,
    );
  }

  /// 筛选态空态
  factory AppEmptyState.forModuleFiltered(
    String moduleKey, {
    VoidCallback? onAction,
  }) {
    final set = ModuleCopy.filteredEmptyFor(moduleKey);
    return AppEmptyState(
      title: set.title,
      description: set.description,
      actionLabel: set.actionLabel,
      onAction: onAction,
      icon: AppIcons.filterClear,
    );
  }

  @override
  State<AppEmptyState> createState() => _AppEmptyStateState();
}

class _AppEmptyStateState extends State<AppEmptyState>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _fadeAnimation;
  late final Animation<double> _scaleAnimation;
  bool _hasAnimated = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: PartnerTheme.normal,
    );
    _fadeAnimation = CurvedAnimation(
      parent: _controller,
      curve: PartnerTheme.curveDecelerate,
    );
    _scaleAnimation = Tween<double>(begin: 1.05, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: PartnerTheme.curveDecelerate),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shouldReduce = MotionHelper.shouldReduceMotion(context);

    if (!shouldReduce && !_hasAnimated) {
      _hasAnimated = true;
      _controller.forward();
    }

    final colors = context.tokenColors;
    final shape = PaletteShape.of(context);

    final resolved =
        widget.size ??
        (widget.compact ? EmptyStateSize.section : EmptyStateSize.page);
    final bool isPage = resolved == EmptyStateSize.page;
    final bool isInline = resolved == EmptyStateSize.inline;

    final containerSize = isPage
        ? PartnerTheme.sizeEmptyIcon
        : PartnerTheme.sizeIconContainerLG;
    final AppIconScale iconScale = isPage
        ? AppIconScale.huge
        : (isInline ? AppIconScale.md : AppIconScale.xxl);
    final containerRadius = isPage ? shape.radiusXl : shape.radiusMd;
    final iconGap = isPage
        ? AppSpacing.lg
        : (isInline ? AppSpacing.xs : AppSpacing.sm);
    final descGap = isPage ? AppSpacing.sm : AppSpacing.xs;
    final hPadding = isPage
        ? AppSpacing.xxl
        : (isInline ? AppSpacing.md : AppSpacing.lg);
    // 页面保留呼吸空间，区块和行内空态随原容器收紧。
    final vPadding = isPage
        ? AppSpacing.xl
        : (isInline ? AppSpacing.sm : AppSpacing.md);

    final titleStyle = isPage
        ? PartnerTypography.emptyTitle(colors.textPrimary)
        : (isInline
              ? PartnerTypography.emptyTitleInline(colors.textSecondary)
              : PartnerTypography.emptyTitleSection(colors.textPrimary));
    final descStyle = PartnerTypography.emptyDescription(colors.textSecondary);

    final IconData effectiveIcon = widget.icon ?? AppIcons.inbox;
    final iconGlyph =
        widget.iconWidget ??
        ExcludeSemantics(
          child: AppIcon(
            effectiveIcon,
            scale: iconScale,
            tone: AppIconTone.textTertiary,
          ),
        );

    final Widget? iconBlock = !widget.showIcon
        ? null
        : (isInline
              ? iconGlyph
              : Container(
                  width: containerSize,
                  height: containerSize,
                  decoration: smoothDecoration(
                    color: colors.surfaceSunken,
                    radius: containerRadius,
                  ),
                  child: iconGlyph,
                ));

    final List<Widget> actions = <Widget>[];
    if (isPage && widget.onAction != null && widget.onPrimaryAction == null) {
      actions.add(
        AppButton(
          label: widget.actionLabel ?? CommonCopy.create,
          onPressed: widget.onAction,
          variant: AppButtonVariant.primary,
          icon:
              widget.actionLabel == null ||
                  widget.actionLabel == CommonCopy.create
              ? AppIcons.add
              : null,
        ),
      );
    }
    if (!isInline && widget.onPrimaryAction != null) {
      actions.add(
        AppButton(
          key: widget.primaryActionKey,
          label: widget.primaryActionLabel ?? CommonCopy.create,
          onPressed: widget.onPrimaryAction,
          variant: AppButtonVariant.primary,
          icon: widget.primaryActionIcon,
          size: isPage ? AppButtonSize.medium : AppButtonSize.small,
        ),
      );
    }
    if (!isInline && widget.onSecondaryAction != null) {
      actions.add(
        AppButton(
          label: widget.secondaryActionLabel ?? CommonCopy.cancel,
          onPressed: widget.onSecondaryAction,
          variant: AppButtonVariant.neutral,
          size: isPage ? AppButtonSize.medium : AppButtonSize.small,
        ),
      );
    }

    final Widget textBlock = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: isInline
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: [
        Text(
          widget.title,
          style: titleStyle,
          textAlign: isInline ? TextAlign.start : TextAlign.center,
        ),
        if (widget.description != null) ...[
          SizedBox(height: descGap),
          Text(
            widget.description!,
            style: descStyle,
            textAlign: isInline ? TextAlign.start : TextAlign.center,
          ),
        ],
      ],
    );

    final Widget body = isInline
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (iconBlock != null) ...[iconBlock, SizedBox(width: iconGap)],
              Expanded(child: textBlock),
            ],
          )
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (iconBlock != null) ...[iconBlock, SizedBox(height: iconGap)],
              textBlock,
              if (actions.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.lg),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: AppSpacing.buttonGap,
                  runSpacing: AppSpacing.sm,
                  children: actions,
                ),
              ],
            ],
          );

    // 标题、说明及各按钮分别保留自身语义，避免把正文重复朗读两遍。
    final padded = Padding(
      padding: EdgeInsets.symmetric(horizontal: hPadding, vertical: vPadding),
      child: body,
    );
    // 软键盘、分屏或横屏时允许整页空态滚到操作区。区块和行内空态由外层滚动。
    final content = Center(
      child: isPage
          ? LayoutBuilder(
              builder: (context, bounds) {
                final page = ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: PartnerTheme.formMaxWidth,
                  ),
                  child: padded,
                );
                // An enclosing scroll view already exposes the entire empty state.
                if (!bounds.hasBoundedHeight) return page;
                return SingleChildScrollView(primary: false, child: page);
              },
            )
          : padded,
    );

    if (shouldReduce) {
      return content;
    }

    return FadeTransition(
      opacity: _fadeAnimation,
      child: ScaleTransition(scale: _scaleAnimation, child: content),
    );
  }
}
