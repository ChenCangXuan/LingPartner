/// 在运会话清单浮卡：点顶栏左侧远控按钮居中弹出，查看电脑在途任务并支持左滑已读。
///
/// 视觉完全遵循全站「纸与圆石」浮层令牌：
/// - 水平居中弹出，宽 `min(320dp, 屏宽 - 32dp)`；
/// - 外壳走浮层族 `context.shape.overlay`（24dp 超椭圆）+ 柔和浮层阴影 + `surfaceCard`；
/// - 取消内部僵硬横线切割，改用留白与同心 12dp（`context.shape.radiusXl`）柔底行卡；
/// - 运行态采用 6dp 绿色实心核心 + 外圈径向渐变柔光脉冲（减弱动效时静帧零排帧）。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_toast.dart';
import '../../worker/mission_board_aggregator.dart' show MissionActionResult;
import 'partner_active_session_controller.dart';
import 'partner_active_session_panel_parts.dart';

/// 运行态柔光呼吸点：6dp 实心核心 + 外圈径向渐变光晕平滑脉冲（减弱动效或关闭时静帧零排帧）。
///
/// 供在运会话浮卡与远控会话抽屉共用，确保全站运行态动效语言一致。
class RadialBreathingDot extends StatefulWidget {
  const RadialBreathingDot({
    super.key,
    required this.color,
    this.coreSize = ActiveSessionPanelTokens.statusDotSize,
    this.haloSize = ActiveSessionPanelTokens.runningHaloDiameter,
    this.activeListenable,
  });

  final Color color;
  final double coreSize;
  final double haloSize;

  /// 可选活跃门控（例如抽屉打开态）；为 null 时默认随页面挂载运行。
  final ValueListenable<bool>? activeListenable;

  @override
  State<RadialBreathingDot> createState() => _RadialBreathingDotState();
}

class _RadialBreathingDotState extends State<RadialBreathingDot>
    with SingleTickerProviderStateMixin {
  static const Duration _pulseCycle = Duration(milliseconds: 1500);
  AnimationController? _controller;
  Animation<double>? _curve;

  bool get _shouldAnimate =>
      (widget.activeListenable?.value ?? true) &&
      !MotionHelper.shouldReduceMotion(context);

  @override
  void initState() {
    super.initState();
    widget.activeListenable?.addListener(_sync);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller == null) {
      final AnimationController controller = AnimationController(
        vsync: this,
        duration: MotionHelper.effectiveDuration(context, _pulseCycle),
      );
      _curve = CurvedAnimation(
        parent: controller,
        curve: Curves.easeOut,
      );
      _controller = controller;
    }
    _sync();
  }

  @override
  void didUpdateWidget(RadialBreathingDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeListenable != widget.activeListenable) {
      oldWidget.activeListenable?.removeListener(_sync);
      widget.activeListenable?.addListener(_sync);
    }
    _sync();
  }

  void _sync() {
    final AnimationController? controller = _controller;
    if (!mounted || controller == null) return;
    if (!_shouldAnimate) {
      if (controller.isAnimating) controller.stop();
      controller.value = 0.0;
    } else if (!controller.isAnimating) {
      controller.repeat();
    }
  }

  @override
  void dispose() {
    widget.activeListenable?.removeListener(_sync);
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Animation<double>? anim = _curve;
    return SizedBox(
      width: widget.haloSize,
      height: widget.haloSize,
      child: Center(
        child: anim == null
            ? _buildFrame(0.0)
            : AnimatedBuilder(
                animation: anim,
                builder: (BuildContext _, Widget? _) => _buildFrame(anim.value),
              ),
      ),
    );
  }

  Widget _buildFrame(double t) {
    // 1.5s 雷达涟漪脉冲：6dp 实心核心常亮稳健，外圈径向光晕由内向外扩散（0.55 → 0.0）一目了然；
    // 减弱动效或关闭时停在 t=0 静帧，保留柔和底环。
    final bool animating = _controller?.isAnimating ?? false;
    final double rippleScale = animating ? (0.48 + 0.72 * t) : 0.72;
    final double rippleAlpha = animating
        ? (0.58 * (1.0 - t)).clamp(0.0, 0.58)
        : 0.24;
    return Stack(
      alignment: Alignment.center,
      clipBehavior: Clip.none,
      children: <Widget>[
        Transform.scale(
          scale: rippleScale,
          child: Container(
            width: widget.haloSize * 1.25,
            height: widget.haloSize * 1.25,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: <Color>[
                  widget.color.withValues(alpha: rippleAlpha),
                  widget.color.withValues(alpha: rippleAlpha * 0.45),
                  widget.color.withValues(alpha: 0.0),
                ],
                stops: const <double>[0.0, 0.55, 1.0],
              ),
            ),
          ),
        ),
        _SolidDot(color: widget.color, size: widget.coreSize),
      ],
    );
  }
}

/// 四态统一状态点：绿实心径向柔光呼吸（运行中）/ 主题主色实心（待处理/出错）/ 中性灰实心（未读）。
class ActiveSessionStatusDot extends StatelessWidget {
  const ActiveSessionStatusDot({
    super.key,
    required this.status,
    this.dimmed = false,
  });

  final ActiveSessionStatus status;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Widget dot = switch (status) {
      ActiveSessionStatus.running => RadialBreathingDot(
          color: SemanticColors.successOf(context),
        ),
      ActiveSessionStatus.awaitingUser ||
      ActiveSessionStatus.failed => SizedBox(
          width: ActiveSessionPanelTokens.runningHaloDiameter,
          height: ActiveSessionPanelTokens.runningHaloDiameter,
          child: Center(
            child: _SolidDot(color: tokens.primary),
          ),
        ),
      ActiveSessionStatus.conclusionReady => SizedBox(
          width: ActiveSessionPanelTokens.runningHaloDiameter,
          height: ActiveSessionPanelTokens.runningHaloDiameter,
          child: Center(
            child: _SolidDot(color: tokens.textTertiary),
          ),
        ),
    };
    if (!dimmed) return dot;
    return Opacity(
      opacity: ActiveSessionPanelTokens.readStateTintOpacity,
      child: dot,
    );
  }
}

class _SolidDot extends StatelessWidget {
  const _SolidDot({
    required this.color,
    this.size = ActiveSessionPanelTokens.statusDotSize,
  });

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(shape: BoxShape.circle, color: color),
    );
  }
}

/// 顶栏远控按钮角标：取未读条目里最严重的一类；运行中态同样采用柔光径向呼吸。
class ActiveSessionBadge extends StatelessWidget {
  const ActiveSessionBadge({super.key, required this.status});

  final ActiveSessionStatus status;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color color = switch (status) {
      ActiveSessionStatus.running => SemanticColors.successOf(context),
      ActiveSessionStatus.awaitingUser ||
      ActiveSessionStatus.failed => tokens.primary,
      ActiveSessionStatus.conclusionReady => tokens.textTertiary,
    };
    if (status != ActiveSessionStatus.running) {
      return _SolidDot(
        color: color,
        size: ActiveSessionPanelTokens.badgeDotSize,
      );
    }
    return RadialBreathingDot(
      color: color,
      coreSize: ActiveSessionPanelTokens.badgeDotSize,
      haloSize: ActiveSessionPanelTokens.badgeDotSize * 2,
    );
  }
}

/// 后台任务清单浮卡：支持「电脑 | 手机」双端分栏查看与运行中条目一键停止。
class PartnerActiveSessionPanel extends StatefulWidget {
  const PartnerActiveSessionPanel({
    super.key,
    required this.controller,
    required this.onOpenRemote,
    required this.onOpenSession,
    this.initialTab,
  });

  final ActiveSessionController controller;
  final VoidCallback onOpenRemote;
  final ValueChanged<ActiveSessionItem> onOpenSession;
  final WorkerPanelTab? initialTab;

  @override
  State<PartnerActiveSessionPanel> createState() =>
      _PartnerActiveSessionPanelState();
}

class _PartnerActiveSessionPanelState extends State<PartnerActiveSessionPanel> {
  late WorkerPanelTab _selectedTab;
  final Set<String> _stoppingIds = <String>{};

  @override
  void initState() {
    super.initState();
    _selectedTab = widget.initialTab ?? _resolveInitialTab(widget.controller);
  }

  static WorkerPanelTab _resolveInitialTab(ActiveSessionController c) {
    if (c.remoteRunningCount == 0 && c.localRunningCount > 0) {
      return WorkerPanelTab.local;
    }
    if (c.remoteItems.isEmpty && c.localItems.isNotEmpty) {
      return WorkerPanelTab.local;
    }
    return WorkerPanelTab.remote;
  }

  Future<void> _handleStop(ActiveSessionItem item) async {
    if (_stoppingIds.contains(item.id)) return;
    setState(() => _stoppingIds.add(item.id));
    try {
      final MissionActionResult res = await widget.controller.stopItem(item);
      if (!mounted) return;
      final String msg = (res.message != null && res.message!.trim().isNotEmpty)
          ? res.message!.trim()
          : (res.ok ? '已停止「${item.title}」' : '未能停止该任务');
      AppToast.show(
        context,
        message: msg,
        type: res.ok ? ToastType.success : ToastType.error,
      );
    } finally {
      if (mounted) {
        setState(() => _stoppingIds.remove(item.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius outerRadius = BorderRadius.circular(
      context.shape.overlay,
    );
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, Widget? _) {
        final List<ActiveSessionItem> tabItems =
            _selectedTab == WorkerPanelTab.remote
            ? widget.controller.remoteItems
            : widget.controller.localItems;
        final List<_PanelEntry> entries = _buildEntries(tabItems);
        final bool hasActions =
            widget.controller.hasUnread || widget.controller.hasFinished;
        return Container(
          constraints: BoxConstraints(
            maxHeight:
                MediaQuery.sizeOf(context).height *
                ActiveSessionPanelTokens.maxHeightFraction,
          ),
          decoration: smoothDecoration(
            color: tokens.surfaceCard,
            borderRadius: outerRadius,
            borderColor: context.isDarkMode
                ? tokens.glassOverlayBorder
                : tokens.dividerSubtle,
            borderWidth: AppSpacing.dividerWidth,
            shadows: AppElevation.shadowMd(context),
          ),
          child: ClipSmoothRect(
            borderRadius: outerRadius,
            child: Material(
              type: MaterialType.transparency,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    WorkerPanelHeader(
                      selectedTab: _selectedTab,
                      onlineHostCount: widget.controller.onlineHostCount,
                      remoteRunningCount: widget.controller.remoteRunningCount,
                      localRunningCount: widget.controller.localRunningCount,
                      onSelectTab: (WorkerPanelTab tab) {
                        if (_selectedTab == tab) return;
                        setState(() => _selectedTab = tab);
                      },
                      onOpenRemote: widget.onOpenRemote,
                    ),
                    const SizedBox(height: AppSpacing.md),
                    if (entries.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.md,
                        ),
                        child: AppEmptyState(
                          size: EmptyStateSize.section,
                          icon: _selectedTab == WorkerPanelTab.remote
                              ? AppIcons.remoteWorkbench
                              : AppIcons.activity,
                          title: _selectedTab == WorkerPanelTab.remote
                              ? '现在没有电脑任务在跑'
                              : '现在没有手机任务在跑',
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          itemCount: entries.length,
                          separatorBuilder: (BuildContext _, int index) =>
                              SizedBox(
                                height: entries[index].item == null
                                    ? AppSpacing.xs
                                    : AppSpacing.sm,
                              ),
                          itemBuilder: (BuildContext context, int index) =>
                              _buildEntry(entries[index]),
                        ),
                      ),
                    if (hasActions) ...<Widget>[
                      const SizedBox(height: AppSpacing.md),
                      Row(
                        children: <Widget>[
                          if (widget.controller.hasUnread)
                            Expanded(
                              child: AppButton(
                                label: '全部已读',
                                variant: AppButtonVariant.neutralText,
                                width: AppButtonWidth.fill,
                                size: AppButtonSize.small,
                                onPressed: () =>
                                    unawaited(widget.controller.markAllRead()),
                              ),
                            ),
                          if (widget.controller.hasUnread &&
                              widget.controller.hasFinished)
                            const SizedBox(width: AppSpacing.sm),
                          if (widget.controller.hasFinished)
                            Expanded(
                              child: AppButton(
                                label: '清除已结束',
                                variant: AppButtonVariant.neutralText,
                                width: AppButtonWidth.fill,
                                size: AppButtonSize.small,
                                onPressed: () => unawaited(
                                  widget.controller.clearFinished(),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEntry(_PanelEntry entry) {
    final ActiveSessionItem? item = entry.item;
    if (item == null) return WorkerPanelGroupLabel(label: entry.label);
    return WorkerPanelSessionRow(
      item: item,
      stopping: _stoppingIds.contains(item.id),
      onTap: () => widget.onOpenSession(item),
      onMarkRead: () => unawaited(widget.controller.markRead(item.id)),
      onStop: !item.isHistory && item.status == ActiveSessionStatus.running
          ? () => unawaited(_handleStop(item))
          : null,
    );
  }

  static List<_PanelEntry> _buildEntries(List<ActiveSessionItem> items) {
    final List<ActiveSessionItem> running = <ActiveSessionItem>[];
    final List<ActiveSessionItem> awaiting = <ActiveSessionItem>[];
    final List<ActiveSessionItem> concluded = <ActiveSessionItem>[];
    final List<ActiveSessionItem> history = <ActiveSessionItem>[];
    for (final ActiveSessionItem item in items) {
      if (item.isHistory) {
        history.add(item);
      } else if (item.isTerminal && !item.unread) {
        // 已读且已结束的条目归入「最近记录」：它们不再占「有新交付 / 出错」
        // 的位置，也不单独悬在两个分组之间，每个抬头的条数与它下面的行数一致。
        history.add(item);
      } else if (item.status == ActiveSessionStatus.running) {
        running.add(item);
      } else if (item.status == ActiveSessionStatus.awaitingUser) {
        awaiting.add(item);
      } else {
        concluded.add(item);
      }
    }
    final List<_PanelEntry> out = <_PanelEntry>[];
    void addGroup(String label, List<ActiveSessionItem> group) {
      if (group.isEmpty) return;
      out.add(_PanelEntry.header(label));
      for (final ActiveSessionItem item in group) {
        out.add(_PanelEntry.session(item));
      }
    }

    addGroup('正在运行 ${running.length}', running);
    addGroup('等你拍板 ${awaiting.length}', awaiting);
    addGroup('有新交付 / 出错 ${concluded.length}', concluded);
    addGroup('最近记录 ${history.length}', history);
    return out;
  }
}

class _PanelEntry {
  const _PanelEntry.header(this.label) : item = null;

  const _PanelEntry.session(this.item) : label = null;

  final String? label;
  final ActiveSessionItem? item;
}

/// 面板实际宽度：取令牌上限与「屏宽 - [ActiveSessionPanelTokens.sideInset]」的较小者。
double activeSessionPanelWidth(BuildContext context) {
  final double available =
      MediaQuery.sizeOf(context).width - ActiveSessionPanelTokens.sideInset;
  return math.min(available, ActiveSessionPanelTokens.maxWidth);
}

/// 水平居中展开在运会话浮卡：不偏贴单侧，按名牌下缘避让顶部视觉重心。
Future<void> showPartnerActiveSessionPanel(
  BuildContext context, {
  required Rect anchor,
  required double minTop,
  required ActiveSessionController controller,
  required VoidCallback onOpenRemote,
  required ValueChanged<ActiveSessionItem> onOpenSession,
}) {
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      opaque: false,
      barrierDismissible: true,
      barrierColor: context.tokenColors.surfaceBase.withValues(alpha: 0.65),
      transitionDuration: const Duration(milliseconds: 220),
      reverseTransitionDuration: const Duration(milliseconds: 160),
      transitionsBuilder: (
        BuildContext ctx,
        Animation<double> animation,
        Animation<double> _,
        Widget child,
      ) {
        final Animation<double> curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
            alignment: Alignment.topCenter,
            child: child,
          ),
        );
      },
      pageBuilder: (BuildContext ctx, Animation<double> _, Animation<double> _) {
        final double top =
            (anchor.bottom > minTop ? anchor.bottom : minTop) + AppSpacing.sm;
        return Stack(
          children: <Widget>[
            Positioned(
              top: top,
              left: 0,
              right: 0,
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  width: activeSessionPanelWidth(ctx),
                  child: PartnerActiveSessionPanel(
                    controller: controller,
                    onOpenRemote: () {
                      Navigator.of(ctx).pop();
                      onOpenRemote();
                    },
                    onOpenSession: (ActiveSessionItem item) {
                      Navigator.of(ctx).pop();
                      onOpenSession(item);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
