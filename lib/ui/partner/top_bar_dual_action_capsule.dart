import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../devtest/automation_keys.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_top_bar_action_surface.dart';
import 'partner_active_session_controller.dart' show ActiveSessionStatus;
import 'partner_active_session_panel.dart' show ActiveSessionBadge;

import 'package:dshpartner/core/theme/app_icons.dart';

/// 顶栏双动作胶囊：把一枚主操作与「更多」收进一枚连续胶囊。
///
/// 左槽默认是伙伴对话页的「电脑工作台」；掌控页与清单页用 [leftIcon] /
/// [leftLabel] 换成本页的主操作（目标页图标），槽位几何与胶囊外观不变。
///
/// 为什么不用 [AppTopBarButton] 拼两枚 44dp 圆按钮：
/// 参考图 `01` §2.2 是 44dp 高、左右各 42dp 的一体胶囊，中间一条发丝分隔线。
/// 44dp 圆按钮并排会多出 4dp 重叠、语义上也变成两个独立悬浮件，
/// 与设计稿的「一枚胶囊、两个槽位」不符。
///
/// 为什么必须是 StatefulWidget：
/// 左槽长按要从自身 RenderBox 取全局坐标 [Rect]，需要一个稳定的 [GlobalKey]。
/// 对话页顶栏每次 build 都会重建本组件；若把 key 放在 StatelessWidget 的
/// 实例字段里就会随重建换新，故用 State 持有。
class TopBarDualActionCapsule extends StatefulWidget {
  const TopBarDualActionCapsule({
    super.key,
    required this.onTapRemote,
    required this.onLongPressRemote,
    required this.moreMenuItems,
    this.badgeStatus,
    this.moreButtonKey,
    this.leftIcon,
    this.leftIconColor,
    this.leftLabel = '电脑工作台',
    this.leftButtonKey,
    this.capsuleKey,
    this.onBranchTap,
    this.onTapReadAloud,
    this.readAloudActive = false,
    this.readAloudTooltip,
    this.onLongPressReadAloud,
    this.liftSurface = false,
  });

  /// 42 = 44 高减去上下各 1dp 视觉留白后的视觉平衡宽度。
  static const double _slotWidth = AppTopBarGeometry.actionSlot;

  /// 双动作胶囊整体占用宽度（双槽 + 中间分隔线），供顶栏居中状态名牌动态限宽同源读取。
  static const double totalWidth = _slotWidth * 2 + AppSpacing.dividerWidth;

  /// 三槽形态总宽（朗读 + 主操作 + 更多，中间两条发丝）。
  ///
  /// 只有给了 [onTapReadAloud] 才会走到这个形态；不给时仍是 [totalWidth]，
  /// 既有调用点与几何断言不受影响。
  static const double totalWidthWithReadAloud =
      _slotWidth * 3 + AppSpacing.dividerWidth * 2;

  /// 状态点贴图标右上角的偏移，走既有间距令牌避免裸数字散落。
  static const double _dotInset = AppSpacing.half;

  /// 轻点左槽：回传左槽的屏幕矩形，面板从它下沿展开。
  final ValueChanged<Rect> onTapRemote;
  final ValueChanged<Rect> onLongPressRemote;
  final List<AppOverflowMenuItem> moreMenuItems;

  /// 在途事项角标：取未读条目里最严重的一类；null 表示没有要你管的事，不画角标。
  final ActiveSessionStatus? badgeStatus;
  final Key? moreButtonKey;

  /// 左槽图标。null 表示走伙伴对话页默认的 [AppIcons.remoteWorkbench]。
  final IconData? leftIcon;

  /// 左槽图标颜色覆盖（例如自动朗读开启态的主色高亮）；null 时沿用默认前景色。
  final Color? leftIconColor;

  /// 左槽语义标签，同时作为读屏文案。默认「电脑工作台」。
  final String leftLabel;

  /// 左槽自动化 key。null 表示沿用 [AutomationKeys.partnerTopBarRemoteButton]。
  final Key? leftButtonKey;

  /// 胶囊整体自动化 key。null 表示沿用 [AutomationKeys.partnerTopBarDualCapsule]。
  ///
  /// 为什么允许覆写：伙伴页与掌控/清单页同屏不同页，若共用同一个 key，
  /// 用例里 findsOneWidget 会在两页都挂载时变成 findsNWidgets。
  final Key? capsuleKey;

  /// 目录型菜单项的下级打开方式。null 表示目录项点了什么都不发生
  /// （[AppOverflowMenu.onBranchTap] 的显式缺口语义）。
  final ValueChanged<AppOverflowMenuItem>? onBranchTap;

  /// 轻点朗读槽。null 表示本胶囊不出现朗读槽，仍是原来的双槽形态。
  final VoidCallback? onTapReadAloud;

  /// 朗读槽是否处于「正在念」：决定喇叭用 [AppIcons.readAloud] 还是
  /// [AppIcons.readAloudActive]，由调用方订阅播放状态后传入。
  final bool readAloudActive;

  /// 朗读槽 tooltip。null 时按 [readAloudActive] 在「朗读」「停止朗读」间切换。
  final String? readAloudTooltip;

  /// 长按朗读槽（打开快捷设置半页）。
  final VoidCallback? onLongPressReadAloud;

  /// 对整枚胶囊显式采用轻悬浮表面，不为各槽分别画壳。
  final bool liftSurface;

  @override
  State<TopBarDualActionCapsule> createState() =>
      _TopBarDualActionCapsuleState();
}

class _TopBarDualActionCapsuleState extends State<TopBarDualActionCapsule> {
  /// State 持有稳定 key：跨顶栏 rebuild 不变，长按才能定位到同一个 RenderBox。
  final GlobalKey _remoteSlotKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final Color iconColor = AppElevation.floatingControlForeground(
      context,
      tokens,
    );

    final activeInk =
        widget.liftSurface && widget.leftIcon == AppIcons.readAloudActive
        ? AppTopBarActionSurface.activeReadAloudInk(context)
        : null;
    final Widget remoteSlot = Semantics(
      key: widget.leftButtonKey ?? AutomationKeys.partnerTopBarRemoteButton,
      button: true,
      label: widget.leftLabel,
      child: SizedBox(
        key: _remoteSlotKey,
        width: TopBarDualActionCapsule._slotWidth,
        height: AppTopBarGeometry.buttonDiameter,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            customBorder: const StadiumBorder(),
            splashFactory: NoSplash.splashFactory,
            hoverColor: activeInk?.hover,
            focusColor: activeInk?.focus,
            highlightColor: Colors.transparent,
            splashColor: activeInk?.splash,
            onTap: () {
              final RenderBox box =
                  _remoteSlotKey.currentContext!.findRenderObject()!
                      as RenderBox;
              widget.onTapRemote(box.localToGlobal(Offset.zero) & box.size);
            },
            onLongPress: () {
              final RenderBox box =
                  _remoteSlotKey.currentContext!.findRenderObject()!
                      as RenderBox;
              widget.onLongPressRemote(
                box.localToGlobal(Offset.zero) & box.size,
              );
            },
            child: Center(
              child: SizedBox(
                width: AppIconSize.md,
                height: AppIconSize.md,
                child: Stack(
                  alignment: Alignment.center,
                  // 状态点靠 top/right = -2dp 探出图标方框，Stack 默认
                  // Clip.hardEdge 会把 6dp 圆点裁掉一半（2026-12-03 截图实测：
                  // 只剩 4.2x3.8dp 的直角块）。这里必须放开裁剪，让圆点
                  // 完整压在图标右上角。
                  clipBehavior: Clip.none,
                  children: <Widget>[
                    Icon(
                      widget.leftIcon ?? AppIcons.remoteWorkbench,
                      size: AppIconSize.md,
                      color: widget.leftIconColor ?? iconColor,
                    ),
                    if (widget.badgeStatus != null)
                      Positioned(
                        top: -TopBarDualActionCapsule._dotInset,
                        right: -TopBarDualActionCapsule._dotInset,
                        child: ActiveSessionBadge(status: widget.badgeStatus!),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final Widget moreSlot = AppOverflowMenu(
      items: widget.moreMenuItems,
      triggerStyle: AppOverflowMenuTriggerStyle.groupedTopBar,
      tooltip: '更多',
      // 在途事项面板从胶囊下沿展开（伙伴页要求）；掌控与清单页也走同一
      // 面板，几何同源，换页不跳位。
      onBranchTap: widget.onBranchTap,
      // PopupMenuButton 为 child 分支自动包一层 Tooltip；本胶囊不额外写
      // Tooltip，避免 find.byTooltip('更多') 命中两个（历史坑，见
      // lib/widgets/common/app_top_bar.dart::AppTopBarButton）。
      child: SizedBox(
        key: widget.moreButtonKey,
        width: TopBarDualActionCapsule._slotWidth,
        height: AppTopBarGeometry.buttonDiameter,
        child: Center(
          child: Icon(
            widget.liftSurface ? AppIcons.topBarMore : AppIcons.more,
            size: AppIconSize.md,
            color: iconColor,
          ),
        ),
      ),
    );

    // 朗读槽：只在给了 [TopBarDualActionCapsule.onTapReadAloud] 时出现。
    //
    // 为什么不直接嵌 [TtsReadAloudButton]：那枚按钮自带圆形底色与描边，
    // 放进胶囊会变成「胶囊里套一个圆钮」，两层填充叠出脏边。这里只画槽位，
    // 底色/描边/圆角仍由胶囊本体一次画完，视觉上仍是一枚连续胶囊。
    final Widget? readAloudSlot = widget.onTapReadAloud == null
        ? null
        : Semantics(
            button: true,
            label: widget.readAloudTooltip ?? '朗读',
            child: Tooltip(
              message:
                  widget.readAloudTooltip ??
                  (widget.readAloudActive ? '停止朗读' : '朗读'),
              child: SizedBox(
                width: TopBarDualActionCapsule._slotWidth,
                height: AppTopBarGeometry.buttonDiameter,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    customBorder: const StadiumBorder(),
                    splashFactory: NoSplash.splashFactory,
                    highlightColor: Colors.transparent,
                    onTap: widget.onTapReadAloud,
                    onLongPress: widget.onLongPressReadAloud,
                    child: Center(
                      child: Icon(
                        widget.readAloudActive
                            ? AppIcons.readAloudActive
                            : AppIcons.readAloud,
                        size: AppIconSize.md,
                        color: iconColor,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );

    return Semantics(
      key: widget.capsuleKey ?? AutomationKeys.partnerTopBarDualCapsule,
      container: true,
      child: AppTopBarActionGroup(
        first: readAloudSlot,
        left: remoteSlot,
        right: moreSlot,
        lifted: widget.liftSurface,
      ),
    );
  }
}
