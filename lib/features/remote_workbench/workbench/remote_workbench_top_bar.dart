/// 远控工作台顶栏与追尾进度线。
library;

import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import '../../../core/extensions/context_extension.dart';

import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_top_bar_geometry.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/app_top_bar_action_surface.dart';
import '../../../ui/partner/top_bar_dual_action_capsule.dart';
import '../../../widgets/common/min_touch_target.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 远控工作台顶栏：左侧抽屉键 + 会话标题药丸 + 右槽「更多」，提供朗读时为双槽。
///
/// 模型选择与连接路径在 2026-12-09 波次 B1 里从顶栏撤出：模型胶囊整体下迁到
/// 输入区那一排微胶囊（离手更近），路径与测速进「更多」菜单的「这台电脑」组。
/// 顶栏因此回到契约 §8.17.3 的「左 1 槽 + 中标题 + 右 1 槽」。
class RemoteWorkbenchTopBar extends StatelessWidget {
  const RemoteWorkbenchTopBar({
    super.key,
    required this.connected,
    required this.connecting,
    required this.sessionId,
    required this.sessionTitle,
    required this.statusWord,
    required this.transportPath,
    required this.pathPillLabel,
    required this.modelPillLabel,
    required this.menuItems,
    required this.onOpenDrawer,
    required this.onTapConnect,
    required this.onTapSessionPicker,
    required this.onLongPressDebug,
    required this.onOpenNetworkDetails,
    required this.onOpenModelPicker,
    this.onToggleReadAloud,
    this.readAloudActive = false,
    this.onOpenReadAloudSettings,
  });

  final bool connected;
  final bool connecting;
  final String? sessionId;
  final String sessionTitle;
  final String statusWord;
  final String transportPath;
  final String pathPillLabel;
  final String modelPillLabel;

  /// 右槽「更多」的三组菜单（当前会话 / 这台电脑 / 停止全部在途任务）。
  final List<AppOverflowMenuItem> menuItems;
  final VoidCallback onOpenDrawer;
  final VoidCallback onTapConnect;
  final VoidCallback onTapSessionPicker;
  final VoidCallback? onLongPressDebug;
  final VoidCallback onOpenNetworkDetails;
  final VoidCallback onOpenModelPicker;

  /// 轻点朗读：开/关本页播报。null 表示本页不提供朗读入口，右槽维持
  /// 原来的单枚「更多」（既有调用点与用例零改动）。
  final VoidCallback? onToggleReadAloud;

  /// 朗读是否正在进行：决定喇叭图标用 [AppIcons.readAloud] 还是
  /// [AppIcons.readAloudActive]。由调用方订阅播放状态后传入。
  final bool readAloudActive;

  /// 长按朗读：打开快捷设置。
  final VoidCallback? onOpenReadAloudSettings;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppTopBar(
      leading: AppTopBarButton(
        key: const ValueKey<String>('remote.topbar.menu'),
        icon: AppIcons.panelLeft,
        tooltip: '打开会话列表',
        onPressed: onOpenDrawer,
        liftSurface: true,
      ),
      // The middle chooser uses the same action surface without changing slots.
      titleWidget: Align(
        alignment: Alignment.centerLeft,
        child: _buildTitlePill(context, tokens),
      ),
      // 有朗读入口时右槽换成双槽胶囊：左槽喇叭、右槽仍是原来那枚「更多」。
      // 单槽由 AppTopBar 绘制，双槽只为整枚胶囊绘制一层表面。
      liftMenuSurface: true,
      rightSlot: onToggleReadAloud == null
          ? AppTopBarRightSlot.single
          : AppTopBarRightSlot.dual,
      trailing: onToggleReadAloud == null
          ? null
          : TopBarDualActionCapsule(
              liftSurface: true,
              leftIcon: readAloudActive
                  ? AppIcons.readAloudActive
                  : AppIcons.readAloud,
              leftIconColor: readAloudActive ? tokens.primary : null,
              leftLabel: readAloudActive ? '关闭自动朗读' : '开启自动朗读',
              leftButtonKey: const ValueKey<String>('remote.topbar.readAloud'),
              onTapRemote: (_) => onToggleReadAloud!(),
              onLongPressRemote: (_) => onOpenReadAloudSettings?.call(),
              moreMenuItems: menuItems,
            ),
      menuItems: menuItems,
    );
  }

  /// 顶栏标题药丸：与顶栏按钮同高（44dp）、顶栏圆石圆角（18dp），
  /// 吃掉剩余宽度并按「一行 → 两行 → 省略号」自适应（契约 08 §8.17.3）。
  Widget _buildTitlePill(BuildContext context, PartnerTokenColors tokens) {
    final bool canPickSession = connected;
    final VoidCallback? onTap = !connected
        ? (connecting ? null : onTapConnect)
        : onTapSessionPicker;
    return Align(
      alignment: Alignment.centerLeft,
      child: Semantics(
        label: '$sessionTitle $statusWord',
        button: onTap != null,
        child: MinTouchTarget(
          tooltip: onTap == null
              ? null
              : connected
              ? '切换会话'
              : '连接电脑',
          child: AppTopBarActionSurface(
            enabled: onTap != null,
            tintOnPress: false,
            clipContent: false,
            child: Material(
              key: const ValueKey<String>('remote.topbar.title'),
              type: MaterialType.transparency,
              shape: SmoothRectangleBorder(
                borderRadius: BorderRadius.circular(
                  context.shape.topBarPebble,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                customBorder: SmoothRectangleBorder(
                  borderRadius: BorderRadius.circular(
                    context.shape.topBarPebble,
                  ),
                ),
                onTap: onTap,
                onLongPress: onLongPressDebug,
                child: SizedBox(
                  height: AppTopBarGeometry.titlePillHeight,
                  child: LayoutBuilder(
                    builder:
                        (BuildContext context, BoxConstraints constraints) {
                          return ExcludeSemantics(
                            child: _RemoteTitlePillContent(
                              sessionTitle: sessionTitle,
                              statusWord: statusWord,
                              connected: connected,
                              canPickSession: canPickSession,
                              availableWidth: constraints.maxWidth,
                              tokens: tokens,
                            ),
                          );
                        },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 标题药丸的内容行：状态点 + 标题（1 或 2 行）+ 未连接时的状态词 + 切换箭头。
///
/// 为什么单独成组件：行数必须按**真实可用宽**量，而可用宽只有进到药丸内部
/// （`AppTopBar` 的 `Expanded` 之下）才拿得到。做成独立 StatelessWidget 后，
/// 测量逻辑与纯函数 [AppTopBarGeometry.titlePillLineCount] 只在这里连一次，
/// 顶栏本身不掺布局细节。
class _RemoteTitlePillContent extends StatelessWidget {
  const _RemoteTitlePillContent({
    required this.sessionTitle,
    required this.statusWord,
    required this.connected,
    required this.canPickSession,
    required this.availableWidth,
    required this.tokens,
  });

  final String sessionTitle;
  final String statusWord;
  final bool connected;
  final bool canPickSession;

  /// 药丸外壳给出的可用宽（已含外壳左右内距之前的整条宽）。
  final double availableWidth;
  final PartnerTokenColors tokens;

  @override
  Widget build(BuildContext context) {
    final ink = RemoteEditorialTokens(tokens);
    final TextStyle titleStyle = ink.heading;
    final TextStyle statusStyle = ink.note;
    // 文字可用宽 W = 药丸宽 − 左右内距 − 状态点 − 点与字间距 −（尾部 2 + 箭头 12）。
    // 未连接时再扣掉状态词的实测宽：状态词只占标题行末，不占第二行容量。
    const double innerPadding = RemoteEditorialTokens.headingInset * 2;
    final double dotAndGap = AppSpacing.s1_5 * 2;
    final double chevronTail = canPickSession
        ? AppSpacing.xs + AppIconSize.xxs
        : 0;
    final double statusWidth = connected
        ? 0
        : _measureTextWidth(context, statusWord, statusStyle) + AppSpacing.xs;
    final double titleWidth =
        availableWidth -
        innerPadding -
        dotAndGap -
        chevronTail -
        statusWidth;
    final TextScaler scaler = MediaQuery.textScalerOf(context);
    final double twoLineHeight =
        scaler.scale(titleStyle.fontSize!) * titleStyle.height! * 2;
    final int lines =
        twoLineHeight > AppTopBarGeometry.titlePillHeight - AppSpacing.xs
        ? 1
        : titlePillLineCount(
            sessionTitle,
            titleStyle,
            titleWidth,
            textScaler: MediaQuery.textScalerOf(context),
          );
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: RemoteEditorialTokens.headingInset,
        vertical: AppSpacing.half,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: AppSpacing.s1_5,
            height: AppSpacing.s1_5,
            decoration: BoxDecoration(
              color: connected ? tokens.primary : tokens.textTertiary,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: AppSpacing.s1_5),
          Expanded(
            // 单行与两行都垂直居中：药丸高度固定 44dp，切换会话时只换文字量。
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                sessionTitle,
                maxLines: lines,
                overflow: TextOverflow.ellipsis,
                softWrap: true,
                textAlign: TextAlign.left,
                style: titleStyle,
              ),
            ),
          ),
          if (!connected) ...<Widget>[
            const SizedBox(width: AppSpacing.xs),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth:
                    (availableWidth - innerPadding - dotAndGap - AppSpacing.xs)
                        .clamp(0, availableWidth)
                        .toDouble(),
              ),
              child: Text(
                statusWord,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: statusStyle,
              ),
            ),
          ],
          if (canPickSession) ...<Widget>[
            const SizedBox(width: AppSpacing.xs),
            ExcludeSemantics(
              child: Icon(
                AppIcons.chevronsUpDown,
                size: AppIconSize.xxs,
                color: tokens.textTertiary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 量一段文字的实测宽（状态词与标题同一套字号令牌）。
  double _measureTextWidth(BuildContext context, String text, TextStyle style) {
    if (text.isEmpty) {
      return 0;
    }
    final TextPainter painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: Directionality.maybeOf(context) ?? TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final double width = painter.width;
    painter.dispose();
    return width;
  }
}

/// 顶栏下方的静默追尾线：2dp 高，不进 AppTopBar、不加按钮。
/// 增量合入后 180ms 淡出并撤掉占位，消息列表与滚动位置不受影响。
class RemoteWorkbenchChaseIndicator extends StatelessWidget {
  const RemoteWorkbenchChaseIndicator({
    super.key,
    required this.mountedLine,
    required this.chasing,
    required this.onFadeEnded,
  });

  final bool mountedLine;
  final bool chasing;
  final VoidCallback onFadeEnded;

  @override
  Widget build(BuildContext context) {
    if (!mountedLine) return const SizedBox.shrink();
    final PartnerTokenColors tokens = context.tokenColors;
    return AnimatedOpacity(
      key: const ValueKey<String>('remote.session.chase'),
      opacity: chasing ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      onEnd: onFadeEnded,
      child: ExcludeSemantics(
        // 用固定值而非不定长动画：追尾线只表达"正在补增量"，结束即淡出；
        // 固定值不会持续打帧，既有测试的 pumpAndSettle 也不受影响。
        child: LinearProgressIndicator(
          key: const ValueKey<String>('remote.session.chase.line'),
          minHeight: 2,
          value: 1.0,
          color: tokens.primary,
          backgroundColor: Colors.transparent, // token-exempt: 透明不是颜色语义，进度线底槽留空
        ),
      ),
    );
  }
}
