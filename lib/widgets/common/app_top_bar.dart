import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_overflow_menu.dart';
import 'app_top_bar_action_surface.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'app_top_bar_pair.dart';

/// 手机页头。左右操作始终保留各自的触区，中央放页名或页面专用内容。
/// 纯文字标题自动提供读屏标题语义，分段、年月和搜索由自身提供交互语义。
class AppTopBar extends StatelessWidget {
  /// 页面标题。传入 [titleWidget] 时由它取代文字标题。
  final String? title;

  /// 自定义标题（如清单名 + 下拉）。为 null 时用 [title]。
  final Widget? titleWidget;

  /// 左侧按钮。**至多一个**；传 null 表示左侧留空（默认）。
  ///
  /// 为什么是单个而不是列表：契约 08 §8.17.3 只允许一个例外按钮，
  /// 用列表接口会让人以为「多塞几个也行」。
  final Widget? leading;

  /// 空菜单不渲染触发器，右侧仍保留槽宽。
  final List<AppOverflowMenuItem> menuItems;

  /// 右槽自定义形态：使用 [AppOverflowMenu]、[AppTopBarPair] 或带菜单的组合按钮。
  ///
  /// 为什么不给「任意 Widget」：顶栏容积契约是「右槽两种形态二选一」
  /// （契约 08 §8.17.3）。放一个裸 IconButton 进来，就等于绕开了
  /// 「页面级操作必须收入更多」这条纪律，scripts/check_top_bar.py 会判红。
  final Widget? trailing;

  /// A single direct top-level action, mutually exclusive with the menu slot.
  final AppTopBarButton? rightAction;

  /// Center short titles on the screen, shifting only as needed to clear a slot.
  final bool centerTitleWhenPossible;

  /// 右槽形态。只有 [AppTopBarRightSlot.single] 与 [AppTopBarRightSlot.dual]
  /// 两种合法值，宽度由 [AppTopBarGeometry] 给出，调用方不传数值。
  ///
  /// 为什么不在这里按 Widget 类型推断：lib/widgets/common/ 不得反向依赖
  /// lib/ui/partner/，顶栏组件不认识胶囊类型。
  final AppTopBarRightSlot rightSlot;

  /// 右槽实际占用宽度（dp）。由 [rightSlot] 决定，不可单独覆写。
  double get rightSlotWidth => rightSlot.width;

  /// 「更多」菜单 trigger 的语义标签（无障碍）。默认「更多」。
  final String menuTooltip;

  /// 只为本栏的内置更多按钮启用共用轻悬浮表面。
  final bool liftMenuSurface;

  /// 标题对齐方式。清单页与记录页居中，下钻面也居中。
  final TextAlign titleAlign;

  /// 目录项（`item.isBranch`）点击：展开下一级。
  ///
  /// 内置更多默认打开共用子菜单，特殊入口可提供不同的展开方式。
  final ValueChanged<AppOverflowMenuItem>? onBranchTap;

  /// 是否画底部分隔线。**默认不画**（契约 `08` §8.11，2026-11-22 裁定）：
  /// 顶栏与页面底同取 `surfaceBase`，整屏同色，不再靠横线分家。
  /// 参数保留，供极少数需要边界的场景显式声明。
  final bool showDivider;

  const AppTopBar({
    super.key,
    this.title,
    this.titleWidget,
    this.leading,
    this.menuItems = const <AppOverflowMenuItem>[],
    this.trailing,
    this.rightAction,
    this.centerTitleWhenPossible = false,
    this.rightSlot = AppTopBarRightSlot.single,
    this.menuTooltip = '更多',
    this.liftMenuSurface = false,
    this.titleAlign = TextAlign.center,
    this.showDivider = false,
    this.onBranchTap,
  }) : assert(
         title != null || titleWidget != null,
         'title 或 titleWidget 必须提供其一',
       ),
       assert(
         rightAction == null ||
             (trailing == null && rightSlot == AppTopBarRightSlot.single),
         'A direct action occupies exactly one right slot.',
       );

  Widget _buildMore(BuildContext context, PartnerTokenColors tokens) {
    final String tooltip = menuTooltip;
    final Widget menu = AppOverflowMenu(
      items: menuItems,
      tooltip: tooltip,
      onBranchTap:
          onBranchTap ?? (item) => AppOverflowSubmenu.open(context, item),
      triggerStyle: liftMenuSurface
          ? AppOverflowMenuTriggerStyle.liftedTopBar
          : AppOverflowMenuTriggerStyle.standard,
      child: liftMenuSurface
          ? Semantics(
              button: true,
              label: tooltip,
              child: SizedBox.square(
                dimension: AppTopBarButton.diameter,
                child: Icon(
                  AppIcons.topBarMore,
                  size: AppIconSize.lg,
                  color: AppElevation.floatingControlForeground(
                    context,
                    tokens,
                  ),
                ),
              ),
            )
          : AppTopBarButton(
              icon: AppIcons.more,
              tooltip: tooltip,
              isMenuTrigger: true,
            ),
    );
    // 菜单沿用原始命中区，视觉反馈裁在同一轮廓。
    return liftMenuSurface
        ? AppTopBarActionSurface(
            tintOnPress: false,
            clipContent: false,
            child: Material(type: MaterialType.transparency, child: menu),
          )
        : menu;
  }

  @override
  Widget build(BuildContext context) {
    assert(rightAction == null || menuItems.isEmpty);
    final PartnerTokenColors tokens = context.tokenColors;
    final titleContent =
        titleWidget ??
        Semantics(
          header: true,
          child: Text(
            title!,
            textAlign: titleAlign,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.textTheme.titleMedium?.copyWith(
              fontSize: PartnerTypography.titleLarge,
              color: tokens.textPrimary,
            ),
          ),
        );
    // **顶栏与页面底同色**（契约 `08` §8.11，2026-11-22 用户裁定）：
    // 取 `surfaceBase`——与 `scaffoldBackgroundColor` 同一个令牌，整屏读成
    // 一张纸，层次交给图标双态、滚动渐隐与卡片自身描边。2026-11-10 那版取
    // `surfaceCard`（靠换底色分家），代价是每个页面顶部一条通栏硬边。
    final row = SafeArea(
      bottom: false,
      child: SizedBox(
        // 顶栏本体高度来自令牌（`AppTopBarGeometry.barHeight`）。
        // 修前是裸字面量 56，与底部导航栏的 `barHeight = 56` 同值不同源；
        // 现在两处都取令牌，改一处不会让另一处漂移。
        height: AppTopBarGeometry.barHeight,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppTopBarGeometry.horizontalPadding,
          ),
          child: Row(
            children: <Widget>[
              // 左槽按自身槽位取宽（恒一个槽位，左槽空置也保留）：
              // 各页标题位置因此不随左侧按钮数量漂移。左槽不再镜像右槽宽度，
              // 只有右槽为双槽时标题区才比单槽页更宽。
              SizedBox(
                width: AppTopBarGeometry.leftSlotWidth,
                child: leading == null
                    ? null
                    : Align(alignment: Alignment.centerLeft, child: leading),
              ),
              // 标题区两侧各留最小间距（契约 08 §8.17.3）：不再零间距贴着
              // 右槽，也不靠左右等宽去凑「严格居中」。单槽页仍居中；双槽页
              // 标题中心会相对屏幕中线偏 20.25dp，这是槽位不等宽的必然结果，
              // 也是裁定接受的形态。
              Expanded(
                // **`titleWidget` 必须再包一层 `Center`**（2026-11-10 修）。
                //
                // 修前这里是 `Expanded(child: titleWidget ?? Text(...))`：
                // 走 `title` 那条路时 `Text` 自带 `textAlign: center` 能居中，
                // 但走 `titleWidget` 时传进来的是裸 widget（`Text` / `GestureDetector`
                // 包的文字），它按**自身尺寸**靠 `Expanded` 左上角摆——
                // 实测标题落在 x=197–239，而屏幕中心是 540，偏左一大截。
                //
                // `Center` 只影响 `titleWidget` 分支；`title` 分支的 `Text`
                // 已自带 `textAlign`，包不包都一样，统一处理更省一处判断。
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTopBarGeometry.titleGap,
                  ),
                  child: centerTitleWhenPossible
                      ? CustomSingleChildLayout(
                          delegate: _CenteredTopBarTitle(
                            (rightSlotWidth - AppTopBarGeometry.leftSlotWidth) /
                                2,
                          ),
                          child: titleContent,
                        )
                      : Center(child: titleContent),
                ),
              ),
              SizedBox(
                width: rightSlotWidth,
                child: Align(
                  alignment: Alignment.centerRight,
                  child:
                      rightAction ??
                      trailing ??
                      (menuItems.isEmpty ? null : _buildMore(context, tokens)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (AppTopBarConversationOverlay._of(context)) return row;
    return Container(
      decoration: BoxDecoration(
        color: tokens.surfaceBase,
        // 结构性边界用唯一一档 `dividerLine`（10%）。修前是 `dividerSubtle`
        // （5%），强度只有参考实现的一半——`dividerSubtle` 只用于「凹陷暗示」，
        // 不得用于面与面的分界。
        border: showDivider
            ? Border(
                bottom: BorderSide(
                  color: tokens.dividerLine,
                  width: AppSpacing.hairline,
                ),
              )
            : null,
      ),
      child: row,
    );
  }
}

class _CenteredTopBarTitle extends SingleChildLayoutDelegate {
  const _CenteredTopBarTitle(this.centerOffset);

  final double centerOffset;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final freeWidth = size.width - childSize.width;
    final x = (freeWidth / 2 + centerOffset).clamp(0.0, freeWidth);
    return Offset(x, (size.height - childSize.height) / 2);
  }

  @override
  bool shouldRelayout(_CenteredTopBarTitle oldDelegate) =>
      centerOffset != oldDelegate.centerOffset;
}

/// Opt in only when a live transcript is laid out under this bar.
class AppTopBarConversationOverlay extends InheritedWidget {
  const AppTopBarConversationOverlay({super.key, required super.child});

  static bool _of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<AppTopBarConversationOverlay>() !=
      null;

  @override
  bool updateShouldNotify(AppTopBarConversationOverlay oldWidget) => false;
}

/// 顶栏右槽形态。闭集，调用方只能二选一（契约 08 §8.17.3）。
///
/// 宽度不开放给调用方：一旦能传任意 double，就等于允许「第三种形态」，
/// 而顶栏容积纪律正是靠「只有这两个值」守住的。
enum AppTopBarRightSlot {
  /// 单槽：一枚 44dp 按钮（默认「更多」菜单）。
  single(AppTopBarGeometry.rightSlotSingle),

  /// 双槽：一枚 84.5dp 的一体胶囊（主操作 + 更多）。
  dual(AppTopBarGeometry.rightSlotDual);

  const AppTopBarRightSlot(this.width);

  /// 该形态占用的宽度（dp）。左槽另按 `AppTopBarGeometry.leftSlotWidth`
  /// 取宽，两侧不等宽——标题中心因此允许相对屏幕中线偏移（契约 08 §8.17.3）。
  final double width;
}

/// 顶栏按钮原有两种承载面：floating 为零投影圆石，plain 为透明裸图标。
enum AppTopBarButtonSurface { floating, plain }

/// 直径 44、图标 20。保持默认 [AppTopBarButtonSurface.floating] 的平面承载；
/// 呼应新版顶栏须显式启用 [liftSurface]。
class AppTopBarButton extends StatelessWidget {
  /// 圆形直径。顶栏左右两槽的固定宽度也用它。
  ///
  /// **值来自令牌** `AppTopBarGeometry.buttonDiameter`，本字段保留为别名是
  /// 为了让既有调用点（`AppTopBarButton.diameter`）不用改。
  static const double diameter = AppTopBarGeometry.buttonDiameter;

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  /// 是否为「更多」形态（菜单触发器仍用本按钮包一层手势）。
  final bool isMenuTrigger;

  /// 默认是平面圆钮；内嵌裸图标可显式用 [AppTopBarButtonSurface.plain]。
  final AppTopBarButtonSurface surface;

  /// 在有承载面的按钮上使用新版轻悬浮表面；裸图标仍不套外壳。
  final bool liftSurface;

  const AppTopBarButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.isMenuTrigger = false,
    this.surface = AppTopBarButtonSurface.floating,
    this.liftSurface = false,
  });

  /// 二级推送页左上角标准圆形返回钮。
  factory AppTopBarButton.back(
    BuildContext context, {
    VoidCallback? onPressed,
    String tooltip = '返回',
    bool liftSurface = false,
  }) => AppTopBarButton(
    icon: AppIcons.chevronLeft,
    tooltip: tooltip,
    onPressed: onPressed ?? () => Navigator.of(context).maybePop(),
    liftSurface: liftSurface,
  );

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final grouped = _TopBarPairScope.of(context);
    final bool floating =
        !grouped && surface == AppTopBarButtonSurface.floating;
    final bool lifted = floating && liftSurface;
    // 命中区恒 44dp（契约 §8.17.8），承载面只换视觉不换尺寸：
    // plain 态没有底色，若跟着缩小命中区，顶栏可点面积就会随审美变化。
    // 形状取令牌，不写字面量（契约 08 §8.17.3「顶栏容积通则」）。
    final BorderRadius shape = BorderRadius.circular(
      context.shape.topBarPebble,
    );
    final BorderSide floatingBorder = context.isDarkMode
        ? AppElevation.floatingControlBorder(context)
        : BorderSide(color: tokens.dividerLine, width: AppSpacing.dividerWidth);
    final ShapeDecoration decoration = smoothDecoration(
      // 平面顶栏圆钮：零阴影纯平面，浅色取纯净 surfaceCard + 0.5dp 发丝边，暗色走衍生面 + 0.5dp 亮边；plain 态保持透明。
      color: floating
          ? AppElevation.floatingControlFill(context, tokens)
          : Colors.transparent,
      borderRadius: shape,
      side: floating ? floatingBorder : BorderSide.none,
    );
    final SmoothRectangleBorder pebbleBorder = SmoothRectangleBorder(
      borderRadius: shape,
    );
    final Widget action = Material(
      color: Colors.transparent,
      shape: pebbleBorder,
      clipBehavior: lifted ? Clip.none : Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        customBorder: pebbleBorder,
        // plain 态点击给 iconHoverBg 圆形高亮；浮钮靠阴影/底色交代层次。
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: lifted || grouped
            ? Colors.transparent
            : tokens.iconHoverBg,
        child: Ink(
          width: diameter,
          height: diameter,
          decoration: lifted ? const BoxDecoration() : decoration,
          child: Icon(
            icon,
            size: AppIconSize.lg,
            color: floating
                ? AppElevation.floatingControlForeground(context, tokens)
                : tokens.textPrimary,
          ),
        ),
      ),
    );
    final Widget body = lifted
        ? AppTopBarActionSurface(
            enabled: onPressed != null || isMenuTrigger,
            tintOnPress: !isMenuTrigger,
            child: action,
          )
        : action;
    // **菜单触发器不再自带 Tooltip**：它作为 [AppOverflowMenu] 的 `child:` 传入时，
    // `PopupMenuButton` 已经用同一个 message 包了一层 Tooltip 与点击区。这里再包
    // 一层会让整棵树出现两个 RawTooltip，`find.byTooltip('更多')` 命中 2 个而报错
    // （2026-11-24 右槽统一浮钮后实测 6 条页面用例因此失败）。
    return Semantics(
      button: true,
      label: tooltip,
      child: isMenuTrigger ? body : Tooltip(message: tooltip, child: body),
    );
  }

  /// 从给定菜单项构造一个「更多」按钮（浮卡菜单由 [AppOverflowMenu] 承载）。
  ///
  /// **不直接渲染成按钮**：`AppOverflowMenu` 自带 `PopupMenuButton` 触发区，
  /// 想套圆形描边壳就得让它只画图标。这里不给快捷构造，调用方用
  /// [AppTopBar] 的右槽，形态由 `AppTopBar` 统一保证。
  static Widget menu(List<AppOverflowMenuItem> items) =>
      AppOverflowMenu(items: items);
}

/// 让「更多」菜单看起来像参考图那样从顶栏右缘下方展开的辅助项。
///
/// 契约 08 §8.17.3 要求：浮卡、圆角、白底、图标+文字、可分组带子项。
/// `AppOverflowMenu` 已满足前三项；这里补「带子项」的菜单项构造。
///
/// 用法：`AppOverflowMenu` 里 `trailing` 传 `AppOverflowChevron()` 表示
/// 这一项还有下一级（点击后由调用方用 [showCenterDialog] 展开下一级）。
class AppOverflowChevron extends StatelessWidget {
  const AppOverflowChevron({super.key});

  @override
  Widget build(BuildContext context) {
    return Icon(
      AppIcons.chevronRight,
      size: AppIconSize.md,
      color: context.tokenColors.textTertiary,
    );
  }
}
