import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../core/accessibility/motion_helper.dart';
import '../core/partner/companion_profile.dart';
import '../core/theme/partner_theme.dart';
import '../present/presence_coordinator.dart';
import '../ui/partner/partner_chat_view_models.dart';
import 'runtime/app_runtime_container.dart';

import '../core/theme/app_icons.dart';
import '../devtest/automation_keys.dart';
import 'partner_home_page.dart';

/// 伙伴专属页五键（契约 08 §8.2.2 闭集）。
///
/// 五键的顺序、图标语义、目标页都是**闭集**：不增第六键、不合并两键、
/// 不换图标语义。这份常量是唯一真源——排序、图标、标题都只能从这里读，
/// 页面不得再写一份字面量。
enum PartnerKeySlot { workline, shield, screen, clock, fingerprint }

/// 一个功能键的定义。
class PartnerKeyDef {
  const PartnerKeyDef({
    required this.slot,
    required this.label,
    required this.pageTitle,
    required this.icon,
    required this.selectedIcon,
    required this.key,
    required this.wire,
  });

  final PartnerKeySlot slot;

  /// 键上显示的短名（V1.6-W3 改为通俗 5 标签：动态 / 权限 / 电脑 / 日记 / 档案）。
  final String label;

  /// 目标页顶栏标题（走查判据「标题正确」比对的就是它）。
  final String pageTitle;

  final IconData icon;
  final IconData selectedIcon;
  final ValueKey<String> key;

  /// 落库/日志用的稳定标识，不随界面文案变。
  final String wire;
}

/// 五键恒定顺序：动态 → 权限 → 电脑 → 日记 → 档案。
const List<PartnerKeyDef> kPartnerKeys = <PartnerKeyDef>[
  PartnerKeyDef(
    slot: PartnerKeySlot.workline,
    label: '动态',
    pageTitle: '工作动态',
    icon: AppIcons.partnerWorkline,
    selectedIcon: AppIcons.partnerWorklineBold,
    key: AutomationKeys.partnerKeyWorkline,
    wire: 'workline',
  ),
  PartnerKeyDef(
    slot: PartnerKeySlot.shield,
    label: '权限',
    pageTitle: '权限与拦截',
    icon: AppIcons.partnerShield,
    selectedIcon: AppIcons.partnerShieldBold,
    key: AutomationKeys.partnerKeyShield,
    wire: 'shield',
  ),
  PartnerKeyDef(
    slot: PartnerKeySlot.screen,
    label: '电脑',
    pageTitle: '电脑连接',
    icon: AppIcons.partnerComputer,
    selectedIcon: AppIcons.partnerComputerBold,
    key: AutomationKeys.partnerKeyScreen,
    wire: 'screen',
  ),
  PartnerKeyDef(
    slot: PartnerKeySlot.clock,
    label: '日记',
    pageTitle: '日记与时间轴',
    icon: AppIcons.partnerDiary,
    selectedIcon: AppIcons.partnerDiaryBold,
    key: AutomationKeys.partnerKeyClock,
    wire: 'clock',
  ),
  PartnerKeyDef(
    slot: PartnerKeySlot.fingerprint,
    label: '档案',
    pageTitle: '记忆档案',
    icon: AppIcons.partnerArchive,
    selectedIcon: AppIcons.partnerArchiveBold,
    key: AutomationKeys.partnerKeyFingerprint,
    wire: 'fingerprint',
  ),
];

/// 只读交接：保留聊天自己的状态，不把详情的待机姿态写回控制器。
class PartnerHomeSeatSource {
  PartnerHomeSeatSource({
    required this.seat,
    required this.phase,
    required this.onClaimed,
  }) : entry = (
         owner: CompanionProfileStore.activePersonaKey,
         pose: seat.value,
         phase: AlwaysStoppedAnimation<String?>(phase.value),
       );

  const PartnerHomeSeatSource.quick(this.seat)
    : phase = const AlwaysStoppedAnimation<String?>(null),
      onClaimed = null,
      entry = null;

  final ({String owner, PartnerSeatVm pose, ValueListenable<String?> phase})?
  entry;

  final ValueListenable<PartnerSeatVm> seat;
  final ValueListenable<String?> phase;
  final ValueChanged<bool>? onClaimed;
}

Future<void> openPartnerHome(
  BuildContext context, {
  PartnerKeySlot initialTab = PartnerKeySlot.workline,
  PartnerHomeSeatSource? source,
}) async {
  final nav = Navigator.of(context);
  // 快聊不是全屏席位；仅借用只读素材，不隐藏快聊，也不将卡片坐标
  // 当作完整对话页的坐标。
  if (source != null && source.onClaimed == null) {
    await nav.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PartnerHomePage(initialTab: initialTab, source: source),
      ),
    );
    return;
  }
  final duration = MotionHelper.effectiveDuration(context, PartnerTheme.normal);
  final route = _HomeRoute(
    initialTab: initialTab,
    source: source,
    duration: duration,
  );
  // 同步占席先于 RouteObserver.didPushNext，避免完整对话离场时闪现悬浮窗。
  route.claim();
  try {
    // 宿主整体销毁时没有 pop，不能先等待 popped 才回收席位。
    unawaited(nav.push<void>(route));
    await route.completed;
  } finally {
    route.release();
  }
}

class _HomeRoute extends PageRouteBuilder<void> {
  _HomeRoute({
    required PartnerKeySlot initialTab,
    required this.source,
    required Duration duration,
  }) : super(
         pageBuilder: (context, animation, secondary) => PartnerHomePage(
           initialTab: initialTab,
           source: source,
           progress: animation.drive(
             CurveTween(curve: PartnerTheme.curveStandard),
           ),
         ),
         transitionDuration: duration,
         reverseTransitionDuration: duration,
         allowSnapshotting: false,
         // 席位不参与整页平移、缩放或透明度变化，纸面和两侧按钮自己淡入。
         transitionsBuilder: (context, primary, secondary, page) => page,
       );

  final PartnerHomeSeatSource? source;
  final _runtime = AppRuntimeContainer.instance;
  PresenceCoordinator? _coordinator;
  bool _covered = false;
  bool _claimed = false;
  bool _released = false;
  Animation<double>? _cover;
  AppLifecycleListener? _lifecycle;

  @override
  bool canTransitionFrom(TransitionRoute<dynamic> previousRoute) => false;

  void claim() {
    _claimed = true;
    source?.onClaimed?.call(true);
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _synchronize());
    _runtime.presenceCoordinatorNotifier.addListener(_synchronize);
    _synchronize();
  }

  @override
  void install() {
    super.install();
    animation?.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed) _handoffBack();
  }

  void _handoffBack() {
    if (!_claimed) return;
    _claimed = false;
    source?.onClaimed?.call(false);
  }

  void _synchronize() {
    if (_released) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final bool visible =
        !_covered &&
        lifecycle != AppLifecycleState.paused &&
        lifecycle != AppLifecycleState.detached &&
        lifecycle != AppLifecycleState.hidden;
    final next = _runtime.presenceCoordinator;
    if (!identical(_coordinator, next)) {
      _coordinator?.relinquishDetailSeat(this);
      _coordinator = next;
    }
    unawaited(_coordinator?.setDetailSeatVisible(this, visible));
  }

  void _coverStatus(AnimationStatus status) {
    _covered = status == AnimationStatus.completed;
    _synchronize();
  }

  // 透明菜单/确认框没有盖住席位；实心二级页面完全到位才交还悬浮窗。
  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    _cover?.removeStatusListener(_coverStatus);
    _cover = nextRoute is TransitionRoute<dynamic> && nextRoute.opaque
        ? nextRoute.animation
        : null;
    _cover?.addStatusListener(_coverStatus);
    _coverStatus(_cover?.status ?? AnimationStatus.dismissed);
  }

  @override
  void didPopNext(Route<dynamic> nextRoute) {
    super.didPopNext(nextRoute);
    _coverStatus(AnimationStatus.dismissed);
  }

  @override
  void dispose() {
    _cover?.removeStatusListener(_coverStatus);
    animation?.removeStatusListener(_onStatus);
    _detach();
    super.dispose();
  }

  void _detach() {
    if (_lifecycle == null) return;
    _runtime.presenceCoordinatorNotifier.removeListener(_synchronize);
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  void release() {
    if (_released) return;
    _released = true;
    _detach();
    _handoffBack();
    // 路由退场与对话首帧报告可能在同一帧；以真实可见性为准。
    unawaited(_releaseAfterFrame());
  }

  Future<void> _releaseAfterFrame() async {
    await WidgetsBinding.instance.endOfFrame;
    await _coordinator?.setDetailSeatVisible(this, false);
  }
}
