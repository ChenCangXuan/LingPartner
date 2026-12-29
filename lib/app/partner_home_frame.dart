import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_top_bar_geometry.dart';
import '../core/theme/partner_chat_metrics.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../devtest/automation_keys.dart';
import '../present/pack_prefs.dart';
import '../present/presentation_state.dart';
import '../ui/partner/partner_chat_runner_bridge.dart' show PartnerChatServices;
import '../ui/partner/partner_chat_view_models.dart';
import '../ui/partner/partner_chat_write_flow.dart' show PartnerChatPackLoader;
import '../ui/partner/partner_seat_badge.dart';
import '../ui/partner/top_bar_dual_action_capsule.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_top_bar.dart';
import 'partner_home_route.dart';

/// 纸面和左右两端渐换；只有中间席位永不跟随整页变淡或移动。
class PartnerHomeFrame extends StatelessWidget {
  const PartnerHomeFrame({
    super.key,
    required this.source,
    required this.progress,
    required this.onDress,
    required this.selector,
    required this.content,
  });

  final PartnerHomeSeatSource? source;
  final Animation<double> progress;
  final VoidCallback onDress;
  final Widget selector;
  final Widget content;

  @override
  Widget build(BuildContext context) {
    final top =
        MediaQuery.paddingOf(context).top + PartnerChatMetrics.topChromeInset;
    // 页底先接管文字区，再印入正文与两侧操作；席位始终沿用完整进度。
    final paper = progress.drive(CurveTween(curve: const Interval(0, .35)));
    final ink = progress.drive(CurveTween(curve: const Interval(.35, 1)));
    final header = Stack(
      alignment: Alignment.topCenter,
      children: [
        const SizedBox(width: double.infinity),
        Positioned(
          left: AppTopBarGeometry.horizontalPadding,
          top: 0,
          child: FadeTransition(
            opacity: ink,
            child: AppTopBarButton.back(context, liftSurface: true),
          ),
        ),
        Positioned(
          right: AppTopBarGeometry.horizontalPadding,
          top: 0,
          child: FadeTransition(
            opacity: ink,
            child: TopBarDualActionCapsule(
              capsuleKey: const ValueKey('partner.home.actions'),
              liftSurface: true,
              leftButtonKey: const ValueKey('partner.home.dress'),
              moreButtonKey: const ValueKey('partner.home.more'),
              leftIcon: AppIcons.partnerHome,
              leftLabel: '切换与装扮',
              onTapRemote: (_) => onDress(),
              onLongPressRemote: (_) => onDress(),
              moreMenuItems: [
                AppOverflowMenuItem(
                  icon: AppIcons.partnerHome,
                  label: '切换或装扮伙伴',
                  onTap: onDress,
                ),
              ],
            ),
          ),
        ),
        _HomeSeat(source: source, progress: progress),
      ],
    );
    return Semantics(
      namesRoute: true,
      label: '伙伴',
      child: Scaffold(
        key: AutomationKeys.partnerHome,
        backgroundColor: Colors.transparent,
        body: Stack(
          fit: StackFit.expand,
          children: [
            FadeTransition(
              opacity: paper,
              child: ColoredBox(color: context.tokenColors.surfaceBase),
            ),
            AnimatedBuilder(
              animation: ink,
              builder: (_, child) =>
                  IgnorePointer(ignoring: ink.value == 0, child: child),
              child: _FolioViewport(
                progress: progress,
                ink: ink,
                header: Padding(
                  padding: EdgeInsets.only(top: top),
                  child: header,
                ),
                selector: selector,
                content: content,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 真实高度足够时整个页头固定，只有正文列表滚动。横屏、键盘或
/// 大字号把可见纸面挤得过小时，外层才产生滚动范围，不缩小席位。
class _FolioViewport extends StatefulWidget {
  const _FolioViewport({
    required this.progress,
    required this.header,
    required this.ink,
    required this.selector,
    required this.content,
  });

  final Animation<double> progress;
  final Widget header;
  final Animation<double> ink;
  final Widget selector;
  final Widget content;

  @override
  State<_FolioViewport> createState() => _FolioViewportState();
}

class _FolioViewportState extends State<_FolioViewport> {
  final _outer = ScrollController(keepScrollOffset: false);
  double? _exitOffset;

  @override
  void initState() {
    super.initState();
    widget.progress.addListener(_restoreSeat);
  }

  @override
  void didUpdateWidget(_FolioViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.progress != widget.progress) {
      oldWidget.progress.removeListener(_restoreSeat);
      widget.progress.addListener(_restoreSeat);
    }
  }

  @override
  void dispose() {
    widget.progress.removeListener(_restoreSeat);
    _outer.dispose();
    super.dispose();
  }

  // 短屏用户主动把席位滚出后，跟着退场手势连续归位；取消返回时也能原路回去。
  void _restoreSeat() {
    if (!_outer.hasClients) return;
    final p = widget.progress;
    if (p.status == AnimationStatus.reverse) _exitOffset ??= _outer.offset;
    final start = _exitOffset;
    if (start == null) return;
    final target = (start * p.value).clamp(
      0.0,
      _outer.position.maxScrollExtent,
    );
    if (_outer.offset != target) _outer.jumpTo(target);
    if (p.isCompleted) _exitOffset = null;
  }

  bool _continueScroll(OverscrollNotification notice) {
    if (notice.metrics.axis == Axis.vertical &&
        notice.dragDetails != null &&
        _outer.hasClients &&
        _outer.position.maxScrollExtent > 0) {
      final target = (_outer.offset + notice.overscroll).clamp(
        0.0,
        _outer.position.maxScrollExtent,
      );
      if (target != _outer.offset) _outer.jumpTo(target);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final needed =
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodyLarge) *
            4 +
        PartnerTheme.sizeTouchTarget * 2;
    final body = NotificationListener<OverscrollNotification>(
      onNotification: _continueScroll,
      child: FadeTransition(opacity: widget.ink, child: widget.content),
    );
    return CustomScrollView(
      primary: false,
      controller: _outer,
      physics: const ClampingScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(child: widget.header),
        SliverToBoxAdapter(
          child: FadeTransition(opacity: widget.ink, child: widget.selector),
        ),
        SliverLayoutBuilder(
          builder: (context, bounds) {
            final remaining =
                bounds.viewportMainAxisExtent - bounds.precedingScrollExtent;
            final minimum = math.max(
              PartnerTheme.sizeTouchTarget * 4,
              math.min(needed, bounds.viewportMainAxisExtent),
            );
            return SliverToBoxAdapter(
              child: SizedBox(
                height: math.max(minimum, remaining),
                child: body,
              ),
            );
          },
        ),
      ],
    );
  }
}

/// 忽略工作/朗读/短动作变化，切换伙伴、素材、尺寸与降级档位仍立即响应。
class _HomeSeat extends StatefulWidget {
  const _HomeSeat({required this.source, required this.progress});

  final PartnerHomeSeatSource? source;
  final Animation<double> progress;

  @override
  State<_HomeSeat> createState() => _HomeSeatState();
}

class _HomeSeatState extends State<_HomeSeat> {
  late PartnerSeatVm _pose;
  final _artwork = PartnerChatPackLoader(services: const PartnerChatServices());

  // 主聊入场沿用原席位。直达专页也只接受当前伙伴选中的资源。
  void _loadArtwork() {
    _artwork.invalidateCurrentLoad();
    if (widget.source != null || currentCompanionPackId == null) return;
    unawaited(
      _artwork.loadForCurrentOwner(
        attached: () => mounted && widget.source == null,
        owner: () => CompanionProfileStore.activePersonaKey,
        selected: () => currentCompanionPackId,
        current: () => _pose.loadedPack,
        syncCoordinator: false,
        onLoaded: (manifest, loaded) {
          if (manifest.packId != currentCompanionPackId) return;
          setState(
            () => _pose = PartnerSeatVm(
              state: PresentationState.idle,
              tier: PresentationTier.animated,
              pack: manifest,
              loadedPack: loaded,
              hidden: false,
              statusLabel: null,
              seatSize: partnerPackConfigNotifier.value.seatSize,
            ),
          );
        },
      ),
    );
  }

  void _onConfig() {
    if (widget.source == null) _onOwner();
  }

  PartnerSeatVm _read() =>
      widget.source?.seat.value ??
      PartnerSeatVm(
        state: PresentationState.idle,
        tier: PresentationTier.text,
        pack: null,
        loadedPack: null,
        hidden: false,
        statusLabel: null,
        seatSize: partnerPackConfigNotifier.value.seatSize,
      );

  @override
  void initState() {
    super.initState();
    _pose = _read();
    widget.source?.seat.addListener(_onChanged);
    activeCompanionNotifier.addListener(_onOwner);
    partnerPackConfigNotifier.addListener(_onConfig);
    _loadArtwork();
  }

  @override
  void didUpdateWidget(_HomeSeat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.source != oldWidget.source) {
      oldWidget.source?.seat.removeListener(_onChanged);
      widget.source?.seat.addListener(_onChanged);
      _pose = _read();
      _loadArtwork();
    }
  }

  @override
  void dispose() {
    _artwork.invalidateCurrentLoad();
    partnerPackConfigNotifier.removeListener(_onConfig);
    activeCompanionNotifier.removeListener(_onOwner);
    widget.source?.seat.removeListener(_onChanged);
    super.dispose();
  }

  void _onOwner() {
    setState(() => _pose = _read());
    _loadArtwork();
  }

  void _onChanged() {
    final next = _read();
    if (_pose.pack == next.pack &&
        _pose.loadedPack == next.loadedPack &&
        _pose.tier == next.tier &&
        _pose.seatSize == next.seatSize) {
      return;
    }
    setState(() => _pose = next);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.progress,
      builder: (context, _) {
        final source = widget.source;
        final t = source == null ? 1.0 : widget.progress.value;
        // 入场只收起点击瞬间的那一行；退场才读取最新状态。
        final entry = source?.entry;
        final sameOwner =
            entry != null &&
            entry.owner == CompanionProfileStore.activePersonaKey &&
            entry.pose.pack == _pose.pack &&
            entry.pose.loadedPack == _pose.loadedPack;
        final returning =
            widget.progress.status == AnimationStatus.reverse && source != null;
        final origin = sameOwner ? entry.pose : null;
        return PartnerSeatBadge.home(
          key: AutomationKeys.partnerHomeAvatar,
          vm: returning
              ? source.seat.value
              : t < 1
              ? origin ?? _pose
              : _pose,
          phaseStatus: returning
              ? source.phase
              : entry?.phase ?? const AlwaysStoppedAnimation<String?>(null),
          homeProgress: returning || sameOwner ? t : 1.0,
          entryPose: origin,
          rightChromeWidth: TopBarDualActionCapsule.totalWidth,
        );
      },
    );
  }
}
