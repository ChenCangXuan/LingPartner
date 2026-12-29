/// 快聊浮窗下缘的居中单手把手（视觉紧凑 + 跨卡片底边向外延伸热区）。
///
/// 人体工学设计：
/// - 视觉上卡片底部只占 [kQuickChatHandleHeight]（20dp）极简细条，不浪费内部留白；
/// - 交互热区向下跨出卡片底边 [kQuickChatHandleOutwardReach]（24dp），横跨下缘中部，
///   总纵向命中区 44dp 恰好骑在卡片下边框上——拇指按直觉去抓卡片底边时 100% 命中把手，
///   不会落到卡片外部误触发收起；
/// - 上滑/上甩跟手收起，下拉超过阈值跟手提示并展开完整对话；
/// - 轻点弹出极简双图标胶囊（左全屏图标 / 右下箭头收起图标），中性配色无多余文字。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../widgets/common/app_top_bar_action_surface.dart';

/// 把手上甩关闭的位移阈值（dp）。
const double kQuickChatHandleDismissDistance = 52;

/// 把手上甩关闭的速度阈值（px/s，负值表示向上）。
const double kQuickChatHandleDismissVelocity = -550;

/// 把手下拉升格的位移阈值（dp）。
const double kQuickChatHandleExpandDistance = 56;

/// 把手在快聊卡片内部占用的视觉高度（dp），紧致不浪费留白。
const double kQuickChatHandleHeight = 20;

/// 把手交互热区向下跨出卡片底边的延伸量（dp），与内部 20dp 合成 44dp 骑边抓握带。
const double kQuickChatHandleOutwardReach = 24;

/// 把手视觉横条尺寸（dp）。
const double _handleBarWidth = 36;
const double _handleBarHeight = 4;

class PartnerQuickChatHandle extends StatefulWidget {
  const PartnerQuickChatHandle({
    super.key,
    required this.onDismiss,
    required this.onExpand,
    this.keyboardVisible = false,
    this.onDragOffsetChanged,
  });

  /// 上甩关闭 / 快捷胶囊里的下箭头收起。
  final VoidCallback onDismiss;

  /// 下拉升格 / 快捷胶囊里的全屏进入完整对话。
  final VoidCallback onExpand;

  /// 键盘是否弹起。弹起时禁用上甩关闭。
  final bool keyboardVisible;

  /// 拖拽位移回调：外壳据此让整张快聊卡片跟手滑动。
  final ValueChanged<double>? onDragOffsetChanged;

  @override
  State<PartnerQuickChatHandle> createState() => _PartnerQuickChatHandleState();
}

class _PartnerQuickChatHandleState extends State<PartnerQuickChatHandle> {
  final LayerLink _link = LayerLink();
  OverlayEntry? _menu;
  double _dragDy = 0;

  @override
  void dispose() {
    _removeMenu();
    super.dispose();
  }

  void _removeMenu() {
    _menu?.remove();
    _menu = null;
  }

  void _toggleMenu() {
    if (_menu != null) {
      _removeMenu();
      setState(() {});
      return;
    }
    final overlay = Overlay.of(context);
    final anchor = context.findRenderObject() as RenderBox;
    final host = overlay.context.findRenderObject() as RenderBox;
    final edge = anchor
        .localToGlobal(Offset(0, anchor.size.height), ancestor: host)
        .dy;
    // SafeArea/Scaffold 会消耗内边距，菜单所在的 Overlay 才保留键盘实际高度。
    final media = MediaQuery.of(overlay.context);
    final safeBottom =
        host.size.height - (media.viewInsets.bottom + media.padding.bottom);
    final above =
        safeBottom - edge < AppTopBarGeometry.buttonDiameter + AppSpacing.sm;
    final entry = OverlayEntry(
      builder: (BuildContext overlayContext) => Stack(
        children: <Widget>[
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: () {
                _removeMenu();
                if (mounted) setState(() {});
              },
            ),
          ),
          CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            targetAnchor: above ? Alignment.topCenter : Alignment.bottomCenter,
            followerAnchor: above
                ? Alignment.bottomCenter
                : Alignment.topCenter,
            offset: Offset(0, above ? -AppSpacing.xs : AppSpacing.xs),
            child: TextFieldTapRegion(
              child: _QuickActionsCapsule(
                onExpand: () {
                  _removeMenu();
                  widget.onExpand();
                },
                onDismiss: () {
                  _removeMenu();
                  widget.onDismiss();
                },
              ),
            ),
          ),
        ],
      ),
    );
    _menu = entry;
    overlay.insert(entry);
    setState(() {});
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final double next = (_dragDy + details.delta.dy).clamp(-120.0, 96.0);
    setState(() => _dragDy = next);
    widget.onDragOffsetChanged?.call(next);
  }

  void _onDragEnd(DragEndDetails details) {
    final double velocity = details.primaryVelocity ?? 0;
    final double dy = _dragDy;
    setState(() => _dragDy = 0);
    widget.onDragOffsetChanged?.call(0);
    if (!widget.keyboardVisible &&
        (dy <= -kQuickChatHandleDismissDistance ||
            velocity <= kQuickChatHandleDismissVelocity)) {
      widget.onDismiss();
      return;
    }
    if (dy >= kQuickChatHandleExpandDistance) {
      widget.onExpand();
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final bool expandHint = _dragDy >= 28;
    // 外层总高 = 卡片内视觉 20dp + 卡片外下延 24dp = 44dp，完整骑在底边上。
    return CompositedTransformTarget(
      link: _link,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleMenu,
        onVerticalDragUpdate: _onDragUpdate,
        onVerticalDragEnd: _onDragEnd,
        child: SizedBox(
          width: double.infinity,
          height: kQuickChatHandleHeight + kQuickChatHandleOutwardReach,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.topCenter,
            children: <Widget>[
              // 视觉横条严格居中于卡片内部底端的 20dp 带中，不占下方外延区。
              SizedBox(
                height: kQuickChatHandleHeight,
                child: Center(
                  child: Container(
                    width: _handleBarWidth,
                    height: _handleBarHeight,
                    decoration: BoxDecoration(
                      color: tokens.textTertiary.withValues(alpha: 0.45),
                      borderRadius: AppRadius.borderFull,
                    ),
                  ),
                ),
              ),
              if (expandHint)
                Positioned(
                  top: kQuickChatHandleHeight + AppSpacing.xs,
                  child: Text(
                    '松手进入完整对话',
                    style: context.textTheme.labelSmall?.copyWith(
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 轻点把手弹出的极简双图标胶囊：左全屏图标 / 右单横线收起图标，中性配色。
class _QuickActionsCapsule extends StatelessWidget {
  const _QuickActionsCapsule({required this.onExpand, required this.onDismiss});

  final VoidCallback onExpand;
  final VoidCallback onDismiss;

  Widget _iconAction(
    BuildContext context, {
    required Key actionKey,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return IconButton(
      key: actionKey,
      tooltip: tooltip,
      onPressed: onTap,
      icon: Icon(
        icon,
        size: AppIconSize.md,
        color: context.tokenColors.textPrimary,
      ),
      style: IconButton.styleFrom(
        padding: EdgeInsets.zero,
        highlightColor: Colors.transparent,
        splashFactory: NoSplash.splashFactory,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AppTopBarActionGroup(
    left: _iconAction(
      context,
      actionKey: const ValueKey<String>('quick_chat_handle_expand'),
      icon: AppIcons.maximize,
      tooltip: '进入完整对话',
      onTap: onExpand,
    ),
    right: _iconAction(
      context,
      actionKey: const ValueKey<String>('quick_chat_close'),
      icon: AppIcons.chevronDown,
      tooltip: '收起',
      onTap: onDismiss,
    ),
  );
}
