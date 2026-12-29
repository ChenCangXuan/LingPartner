import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';

part 'app_text_selection_menu.dart';

/// 溢出菜单项数据模型。
///
/// 替代 PopupMenuEntry，提供统一的图标+文字菜单项。
class AppOverflowMenuItem {
  final IconData? icon;
  final String label;
  final VoidCallback onTap;

  /// 破坏性操作（删除 / 撤销这类会拿走用户东西的入口）。
  ///
  /// **不用红色**：本项与同级动作同色，只在它前面自动插一条分隔线把它隔开。
  /// 红色留给确认弹窗的最终执行按钮，入口不替用户把话说满。
  final bool isDestructive;

  /// 在本项之前开始新的一组。
  final bool dividerBefore;
  final Widget? trailing;
  final String? semanticsLabel;

  /// 选择菜单中的当前项。普通命令留空，不能根据图标推断选中状态。
  final bool? selected;

  /// 有子项时展开下一层，页面可用 [AppOverflowMenu.onBranchTap] 接管。
  final List<AppOverflowMenuItem> children;

  const AppOverflowMenuItem({
    this.icon,
    required this.label,
    this.onTap = _noop,
    this.isDestructive = false,
    this.dividerBefore = false,
    this.selected,
    this.trailing,
    this.semanticsLabel,
    this.children = const <AppOverflowMenuItem>[],
  });

  /// 有子项即为「目录项」：点了展开下一级，而不是执行动作。
  bool get isBranch => children.isNotEmpty;

  static void _noop() {}

  /// 返回 dividerBefore=true 的副本（调用方注入分组分隔线时使用，不改原项）。
  AppOverflowMenuItem withDividerBefore() => AppOverflowMenuItem(
    icon: icon,
    label: label,
    onTap: onTap,
    isDestructive: isDestructive,
    dividerBefore: true,
    selected: selected,
    trailing: trailing,
    semanticsLabel: semanticsLabel,
    children: children,
  );
}

/// 菜单触发器的视觉语义；不改变命中区域或弹出菜单的形状。
enum AppOverflowMenuTriggerStyle { standard, liftedTopBar, groupedTopBar }

/// 行级或顶栏的次要操作。沿用原触发器的命中区、焦点恢复和键盘导航。
class AppOverflowMenu extends StatelessWidget {
  /// 菜单项。
  final List<AppOverflowMenuItem> items;
  final IconData triggerIcon;
  final String? tooltip;
  final double iconSize;

  /// 触发器效果由组件选取主题令牌，不接收自定义圆角。
  final AppOverflowMenuTriggerStyle triggerStyle;

  /// 自定义触发器。
  ///
  /// 非空时**忽略 [triggerIcon]**，只把这个 widget 当作点击区包进
  /// `PopupMenuButton`。统一顶栏（契约 08 §8.17.3）的圆形细描边按钮走这条路
  /// ——`icon:` 形态画不出外框。
  final Widget? child;

  /// 表单字段从起点对齐选项；普通图标菜单按文字定宽。
  final bool matchField;

  /// 页面可接管下一层的展示。缺省时从原按钮继续展开共用菜单。
  final ValueChanged<AppOverflowMenuItem>? onBranchTap;

  const AppOverflowMenu({
    super.key,
    required this.items,
    this.matchField = false,
    this.triggerIcon = AppIcons.more,
    this.tooltip,
    this.iconSize = AppIconSize.lg,
    this.triggerStyle = AppOverflowMenuTriggerStyle.standard,
    this.child,
    this.onBranchTap,
  });

  /// 在既有按钮长按处打开菜单。anchor 是按钮在屏幕上的全局逻辑坐标，
  /// 与 RenderBox.localToGlobal(Offset.zero) & size 的结果一致。
  /// 空列表和取消不执行动作。目录项沿用共用的二级菜单。
  static Future<void> openAt(
    BuildContext context,
    Rect anchor,
    List<AppOverflowMenuItem> items, {
    String? semanticLabel,
  }) async {
    if (items.isEmpty || !context.mounted) return;
    final overlay =
        Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
    final target = Rect.fromPoints(
      overlay.globalToLocal(anchor.bottomLeft),
      overlay.globalToLocal(anchor.bottomRight),
    ).translate(0, AppSpacing.xs);
    final style = _MenuStyle(context);
    await showMenu<int>(
      context: context,
      position: RelativeRect.fromRect(target, Offset.zero & overlay.size),
      semanticLabel: semanticLabel,
      menuPadding: _MenuStyle.padding,
      constraints: _MenuStyle.constraints,
      shape: style.shape,
      color: style.paper,
      surfaceTintColor: style.tint,
      elevation: _MenuStyle.elevation,
      clipBehavior: Clip.antiAlias,
      popUpAnimationStyle: style.animation,
      requestFocus: true,
      items: _entries(
        context,
        items,
        (branch) => openAt(
          context,
          anchor,
          branch.children,
          semanticLabel: branch.label,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => matchField
      ? LayoutBuilder(
          builder: (context, box) => _trigger(context, box.maxWidth),
        )
      : _trigger(context, null);

  Widget _trigger(BuildContext context, double? fieldWidth) {
    final style = _MenuStyle(context);
    final tokens = context.tokenColors;
    return Theme(
      data: Theme.of(context).copyWith(
        hoverColor: tokens.iconHoverBg,
        focusColor: tokens.primaryTint2,
        highlightColor:
            triggerStyle == AppOverflowMenuTriggerStyle.groupedTopBar
            ? Colors.transparent
            : tokens.iconPressedBg,
        splashFactory: triggerStyle == AppOverflowMenuTriggerStyle.groupedTopBar
            ? NoSplash.splashFactory
            : null,
      ),
      child: PopupMenuButton<int>(
        enabled: items.isNotEmpty,
        icon: child == null ? Icon(triggerIcon, size: iconSize) : null,
        tooltip: tooltip,
        borderRadius: switch (triggerStyle) {
          AppOverflowMenuTriggerStyle.standard => null,
          AppOverflowMenuTriggerStyle.groupedTopBar ||
          AppOverflowMenuTriggerStyle.liftedTopBar => BorderRadius.circular(
            context.shape.topBarPebble,
          ),
        },
        padding: EdgeInsets.zero,
        menuPadding: _MenuStyle.padding,
        constraints: fieldWidth == null
            ? _MenuStyle.constraints
            : BoxConstraints.tightFor(
                width: fieldWidth
                    .clamp(
                      _MenuStyle.constraints.minWidth,
                      PartnerTheme.formMaxWidth,
                    )
                    .toDouble(),
              ),
        iconSize: iconSize,
        shape: style.shape,
        clipBehavior: Clip.antiAlias,
        color: style.paper,
        surfaceTintColor: style.tint,
        position: PopupMenuPosition.under,
        offset: const Offset(0, AppSpacing.xs),
        elevation: _MenuStyle.elevation,
        requestFocus: true,
        popUpAnimationStyle: style.animation,
        itemBuilder: (anchor) => _entries(anchor, items, onBranchTap),
        child: child,
      ),
    );
  }

  static List<PopupMenuEntry<int>> _entries(
    BuildContext anchor,
    List<AppOverflowMenuItem> items,
    ValueChanged<AppOverflowMenuItem>? onBranchTap,
  ) {
    final leading = _hasLeading(items);
    final tokens = anchor.tokenColors;
    return <PopupMenuEntry<int>>[
      for (var i = 0; i < items.length; i++) ...[
        if (_startsGroup(items, i))
          PopupMenuDivider(
            height: AppSpacing.sm,
            thickness: PartnerTheme.borderWidthThin,
            indent: AppSpacing.lg,
            endIndent: AppSpacing.lg,
            color: tokens.dividerLine,
          ),
        _entry(anchor, items[i], i, leading, onBranchTap),
      ],
    ];
  }

  static PopupMenuItem<int> _entry(
    BuildContext anchor,
    AppOverflowMenuItem item,
    int index,
    bool leading,
    ValueChanged<AppOverflowMenuItem>? onBranchTap,
  ) {
    // 点击时以打开菜单那一刻展示的条目为准。异步刷新后同一下标可能已是别的操作。
    return PopupMenuItem<int>(
      value: index,
      height: PartnerTheme.sizeTouchTarget,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
      onTap: () {
        if (!anchor.mounted) return;
        if (item.isBranch) {
          if (onBranchTap != null) {
            onBranchTap(item);
          } else {
            AppOverflowSubmenu.open(anchor, item);
          }
        } else {
          item.onTap();
        }
      },
      child: _MenuLine(item: item, leading: leading),
    );
  }
}

class _MenuStyle {
  _MenuStyle(BuildContext context)
    : paper = context.tokenColors.surfaceCard,
      shape = SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(context.shape.radius2xl),
        side: BorderSide(
          color: context.isDarkMode
              ? context.tokenColors.glassOverlayBorder
              : context.tokenColors.dividerLine,
          width: PartnerTheme.borderWidthThin,
        ),
      ),
      animation = MotionHelper.shouldReduceMotion(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: PartnerTheme.fast,
              reverseDuration: PartnerTheme.quick,
            );

  static const elevation = 2.0;
  static const padding = EdgeInsets.symmetric(vertical: AppSpacing.s1_5);
  static const constraints = BoxConstraints(
    minWidth: 220,
    maxWidth: PartnerTheme.dialogMinWidth,
  );
  final Color paper;
  final ShapeBorder shape;
  final AnimationStyle animation;
  Color get tint => paper.withValues(alpha: 0);
}

bool _hasLeading(List<AppOverflowMenuItem> items) =>
    items.any((item) => item.icon != null || item.selected != null);

// 相邻的危险动作归为一组。显式分组与危险动作重合时只留一条线。
bool _startsGroup(List<AppOverflowMenuItem> items, int i) =>
    i > 0 &&
    (items[i].dividerBefore ||
        items[i].isDestructive != items[i - 1].isDestructive);

class _MenuLine extends StatelessWidget {
  const _MenuLine({required this.item, required this.leading});

  final AppOverflowMenuItem item;
  final bool leading;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final selected = item.selected == true;
    final icon = selected ? AppIcons.check : item.icon;
    return Semantics(
      label: item.semanticsLabel,
      selected: item.selected,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Row(
          children: [
            if (leading) ...[
              SizedBox.square(
                dimension: AppIconSize.md,
                child: icon == null
                    ? null
                    : Icon(
                        icon,
                        size: AppIconSize.md,
                        color: selected
                            ? tokens.primaryText
                            : tokens.textSecondary,
                      ),
              ),
              const SizedBox(width: AppSpacing.md),
            ],
            Expanded(
              child: Text(
                item.label,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: tokens.textPrimary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (item.trailing != null) ...[
              const SizedBox(width: AppSpacing.sm),
              item.trailing!,
            ],
            if (item.isBranch) ...[
              const SizedBox(width: AppSpacing.sm),
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.sm,
                color: tokens.textSecondary,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 每次只保留一层菜单。上一层已关闭，取消、Esc 或返回只退出当前菜单。
abstract final class AppOverflowSubmenu {
  static Future<void> open(
    BuildContext context,
    AppOverflowMenuItem branch,
  ) async {
    if (!context.mounted || !branch.isBranch) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return;
    final bounds = box.localToGlobal(Offset.zero) & box.size;
    // 有些入口传入整条工具栏。用末端定位，避免全宽锚点使菜单跳到屏幕中央。
    final end = Directionality.of(context) == TextDirection.rtl
        ? bounds.bottomLeft
        : bounds.bottomRight;
    final anchor = bounds.width > _MenuStyle.constraints.maxWidth
        ? end & Size.zero
        : bounds;
    await AppOverflowMenu.openAt(
      context,
      anchor,
      branch.children,
      semanticLabel: branch.label,
    );
  }
}
