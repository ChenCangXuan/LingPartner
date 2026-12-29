/// 在场协调器：把「pack 加载 → 状态推导 → 快照下发」串成一条
/// （契约 `07` §7.5.1 的写入方向；S1、S10、S13）。
///
/// **这是唯一允许下发快照的地方**：两处下发会产生两个 generation 序列，
/// Kotlin 侧丢弃旧 generation 的规则就变成「看谁先到」，那是最难复现的一类竞态。
///
/// 它做四件事：
/// 1. 加载 pack（失败不阻塞，整面降 text）；
/// 2. 按推导器算当前呈现状态；
/// 3. 用 pack 投影算出六槽资源 key 与档位；
/// 4. 下发给 Kotlin。
library;

import 'dart:async';
import 'dart:io' show Directory;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart'
    show getApplicationSupportDirectory;

import '../core/config/appearance_settings.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../observe/care/care_delivery_handoff.dart';
import '../data/partner_idle_quiet_store.dart';
import 'bridge_impl.dart';
import 'bridge_protocol.dart';
import 'derivation.dart';
import 'idle_rhythm.dart';
import 'overlay_presence_control.dart';
import '../core/tts/tts_read_aloud_controller.dart';
import 'overlay_status_copy.dart';
import 'pack_loader.dart';
import 'pack_paths.dart';
import 'pack_prefs.dart';
import 'pack_projection.dart';
import 'presentation_state.dart';
import 'short_event_bus.dart';
import 'surface_handoff.dart';
import 'theme_colors.dart';
import 'action_path.dart';
import 'action_policy.dart';
import 'activity_aggregator.dart';
import 'action_picker.dart';
import 'action_scheduler.dart';
import 'action_sink.dart';
import 'active_action.dart';
import 'activity_signal.dart';
import 'playback_decision.dart';
import 'scene_catalog.dart';
import 'status_copy.dart';
import 'seat_art_tuning.dart';
import 'webp_round.dart';

part 'presence_action_pool_writer.dart';

/// 伙伴消息外部触达的严格四路分流决策（主对话无条件先落库，外部仅做分流提醒）。
enum ExternalDeliveryRoute {
  /// 路径 1：用户正在主对话或快聊卡片且亮屏 -> 仅流内实时渲染，不弹外部重复气泡或通知。
  inStreamOnly,

  /// 路径 2：非主对话、亮屏且悬浮窗处于标准陪伴（或临时露面激活）-> 弹悬浮气泡。
  overlayBubble,

  /// 路径 3：亮屏且悬浮窗处于安静待着（QUIET）-> 仅递增未读角标，不弹正文气泡。
  unreadBadgeOnly,

  /// 路径 4：关闭悬浮窗（HIDDEN_MANUAL）、定时收起未露面或锁屏/息屏 -> 走锁屏卡或系统通知。
  lockScreenOrNotification,
}

/// 在场协调器。
class PresenceCoordinator extends ChangeNotifier {
  PresenceCoordinator({
    required this.personaKey,
    required this.writer,
    required this.packAssetRoot,
    this.externalPackRoot,
    DerivationInputs Function()? inputs,
    DateTime Function()? clock,
    StalenessPolicy? staleness,
  }) : _inputs = inputs ?? (() => DerivationInputs(now: DateTime.now())),
       _clock = clock ?? DateTime.now,
       _staleness = staleness ?? const StalenessPolicy() {
    // 装饰器必须在构造体里建：它要惰性读 `_extraAnimationSpecs` 与扩展视口配置。
    _writer = _ActionPoolWriter(
      inner: writer,
      resolvePool: () => _extraAnimationSpecs,
      resolveMeta: () {
        final PartnerPackConfig cfg = partnerPackConfigNotifier.value;
        final LoadedPack? p = _pack;
        return (
          packId: p != null && !p.isPlaceholder ? p.manifest.packId : null,
          personaKey: activeCompanionNotifier.value.activePersonaKey,
          seatViewport: p != null && !p.manifest.seatViewport.isIdentity
              ? p.manifest.seatViewport.toJson()
              : null,
          seatSizeDp: cfg.seatSize.composerDiameterDp,
          overlaySizeDp: cfg.overlaySize.sizeDp,
          dragAction: p?.manifest.gestures.drag,
        );
      },
    );
  }

  /// 本协调器服务的人格键（W2-1：键显式化，不吃默认值）。
  ///
  /// 浮窗物理上只有一个，所以**一个协调器只服务一个人格**；换人是另一份
  /// 协调器的职责，这里只负责把自己这一份的 pack 与快照带对。
  final String personaKey;

  /// 原始写通道（装配点注入的那个，保留供对账/诊断分辨）。
  final PresentBridgeWriter writer;

  /// 实际下发的写通道：**同一实例外面只套一层「补动作池」**。
  ///
  /// 单向下发路径没有增加——它把每次 `apply` 转交给 [writer]，
  /// 只是顺带补上 pack 的 `extraAnimations`（见 `_ActionPoolWriter`）。
  late final PresentBridgeWriter _writer;

  /// 当前 pack 的动作池表（`03` §3.10.3a）。pack 未加载时为空表。
  Map<String, Map<String, Object?>> _extraAnimationSpecs =
      const <String, Map<String, Object?>>{};

  /// 包内 pack 根（`assets/pets/_placeholder/`），**兜底**用。
  final String packAssetRoot;

  /// 外置 pack 根（`<filesDir>/pets/dafeiyu-core/`），**优先**用（契约 `01` §1.7.5）。
  ///
  /// 为 null = 不做外置判定（单测里直接给 asset 根）。非 null 但目录不在时
  /// 自动回落 [packAssetRoot]——「装没装包」不该让伙伴表现不同，只该让画质不同。
  ///
  /// **不是 final**：装配点在构造时算一次（首装必然是 null，包还没下），
  /// 下载完成后由 [reloadPack] 用 `externalRoot` 参数就地填上。做成 final 的话
  /// 这里会永远停在构造那一刻的 null，`reloadPack` 就会「重载」回占位包——
  /// 实测就是这么演了一次：日志写着 `伙伴素材已安装 version=7.0.0`，
  /// 紧接着 `pack 已换根 root=assets/pets/_placeholder/`。
  String? externalPackRoot;

  final DerivationInputs Function() _inputs;

  /// 时钟（**注入**：陈旧判定要能在单测里跨过 30 秒上界，不靠 sleep）。
  final DateTime Function() _clock;

  /// 陈旧策略（上界唯一真源；见 `presentation_state.dart` 的 `StalenessPolicy`）。
  final StalenessPolicy _staleness;

  /// 上一次快照**被 Kotlin 确认应用**的时刻（陈旧判定的 age 真源）。
  ///
  /// 为 null = 还没有过一张被应用的快照 → **不判陈旧**（没有「上一张」就没有年龄）。
  ///
  /// 为什么不用「上一次 refresh 的时刻」：refresh 由 2 秒定时器驱动，
  /// 用它算 age 会恒 ≈ 2s，30 秒上界永不触发——判据变成死代码。
  DateTime? _lastAppliedAt;

  /// 诊断：距上次快照被应用的年龄（`null` = 还没有过）。
  Duration? get lastSnapshotAge {
    final DateTime? at = _lastAppliedAt;
    if (at == null) return null;
    return _clock().difference(at);
  }

  /// 是否已经报过一次「进入陈旧」（日志去重，不参与判定）。
  bool _staleReported = false;

  /// 上次**真实用户交互**的时刻（节奏深度的起点，设计 §2.2.2）。
  ///
  /// ## 为什么本类自己记一份
  ///
  /// 聚合器里有一个同名字段（`_lastActivityAt`），但它是**私有且无 getter**，
  /// 而且语义不同：它被 worker 的工具调用、回合开始、引擎状态一并刷新。
  /// 「用户离开了多久」若用它算，会出现「用户手机放桌上、worker 还在跑工具，
  /// 于是深度永远停在 fresh」——那正好让「越闲越安静」这条设计失效。
  ///
  /// ## 哪些信号算「真人动过」
  ///
  /// 见 [_isRealInteraction]。键盘和输入框不参与伙伴状态或活动时间的计算。
  DateTime _lastRealInteractionAt = DateTime.now();

  /// 诊断/测试：当前空闲深度的起点。
  DateTime get lastRealInteractionAt => _lastRealInteractionAt;

  void _noteRealInteraction() {
    final DateTime now = _clock();
    if (now.isAfter(_lastRealInteractionAt)) _lastRealInteractionAt = now;
  }

  /// 这条信号是不是「真人动过」（决定要不要重置节奏深度）。
  static bool _isRealInteraction(ActivitySignalKind kind) =>
      kind == ActivitySignalKind.userGesture ||
      kind == ActivitySignalKind.emotionRequested;

  LoadedPack? _pack;
  late final PresentationPublisher _publisher = PresentationPublisher(
    writer: _writer,
    derive: _derive,
  );

  PresentationState _state = PresentationState.idle;
  String? _nameLine;
  String _tier = 'text';

  /// 当前是否有**完整对话页**可见（§7.3.1 唯一例外）。
  ///
  /// 完整页可见时悬浮层必须收起——同屏两个同身份伙伴是产品事故。
  /// 由页面通过 [setFullPageVisible] 告知。
  bool _fullPageVisible = false;
  bool _quickOverlayVisible = false;

  /// 用户是否**临时关掉了伙伴**（气泡 / 菜单里的「隐藏伙伴」）。
  ///
  /// ## 为什么是第二个输入而不是直接发 `setDesiredVisible(false)`
  ///
  /// `desired` 必须只有一个决策点：只要能绕过去直发通道，就会出现
  /// 「用户关了，紧接着 `refresh()` 或交接恢复又把它打开」的拉锯。
  /// 所以这里只加一个**事实输入**，两个事实合成一个结论：
  ///
  ///     desired = 完整页不可见 && 用户没关
  ///
  /// ## 为什么是「临时」不是持久开关
  ///
  /// 用户原话要的是「临时关闭入口和开启入口」——关掉之后**本次会话内有效**，
  /// 重启应用回到默认（可见）。持久化留给用户明确要求时再做，
  /// 免得「上次关了，这次开机看不到宠物，也不知道去哪开」。
  bool _userHidden = false;

  /// 用户是否临时关掉了伙伴。
  bool get userHidden => _userHidden;

  /// 完整对话页是否可见。
  ///
  /// **与 [desiredVisible] 不是互补量**：用户临时关掉伙伴时
  /// `desiredVisible == false` 而 `fullPageVisible == false`。
  /// 触达路由要的是这两个**独立事实**，不能拿 [`desiredVisible`] 的取反冒充。
  bool get fullPageVisible => _fullPageVisible;

  /// 路线 B 快聊悬浮卡片是否在屏。
  bool get quickOverlayVisible => _quickOverlayVisible;

  /// 未读消息角标计数（QUIET 安静模式下外部触达仅递增加此计数，用户回到主对话即清零）。
  final ValueNotifier<int> unreadCountNotifier = ValueNotifier<int>(0);

  /// 当前未读消息计数。
  int get unreadCount => unreadCountNotifier.value;

  /// 递增未读角标（安静模式外部消息到达时调用）。
  void incrementUnread([int delta = 1]) {
    if (_disposed || delta <= 0) return;
    unreadCountNotifier.value += delta;
    notifyListeners();
  }

  /// 清零未读角标（进入主对话或快聊可见时调用）。
  void clearUnread() {
    if (_disposed || unreadCountNotifier.value == 0) return;
    unreadCountNotifier.value = 0;
    notifyListeners();
  }

  void _onEnteredStreamView() {
    if (_disposed) return;
    CareDeliveryHandoff.instance.confirmAllVisibleInStream('in-stream-visible');
  }

  /// 纯函数四路外部触达路由判据（不依赖原生通道，便于单元测试逐分支断言）。
  static ExternalDeliveryRoute routeExternalDelivery({
    required bool fullPageVisible,
    required bool quickOverlayVisible,
    required OverlayPresenceMode overlayMode,
    bool tempPeekActive = false,
    bool screenLockedOrOff = false,
  }) {
    if (screenLockedOrOff) {
      return ExternalDeliveryRoute.lockScreenOrNotification;
    }
    if (fullPageVisible || quickOverlayVisible) {
      return ExternalDeliveryRoute.inStreamOnly;
    }
    switch (overlayMode) {
      case OverlayPresenceMode.companion:
        return ExternalDeliveryRoute.overlayBubble;
      case OverlayPresenceMode.quiet:
        return ExternalDeliveryRoute.unreadBadgeOnly;
      case OverlayPresenceMode.hiddenTimed:
        return tempPeekActive
            ? ExternalDeliveryRoute.overlayBubble
            : ExternalDeliveryRoute.lockScreenOrNotification;
      case OverlayPresenceMode.hiddenManual:
        return ExternalDeliveryRoute.lockScreenOrNotification;
    }
  }

  /// 基于当前在场状态与悬浮窗模式判定外部触达路径。
  ExternalDeliveryRoute resolveExternalDeliveryRoute({
    OverlayPresenceState? overlayState,
    bool screenLockedOrOff = false,
  }) {
    final OverlayPresenceState effectiveOverlay =
        overlayState ?? overlayPresenceController.value;
    return routeExternalDelivery(
      fullPageVisible: _fullPageVisible,
      quickOverlayVisible: _quickOverlayVisible,
      overlayMode: effectiveOverlay.mode,
      tempPeekActive: effectiveOverlay.tempPeekActive,
      screenLockedOrOff: screenLockedOrOff,
    );
  }

  /// 告知协调器：路线 B 快聊卡片可见性变更（隐藏桌宠以免同屏两只）。
  Future<void> setQuickOverlayVisible(bool visible) async {
    if (_quickOverlayVisible == visible) return;
    _quickOverlayVisible = visible;
    if (visible) {
      clearUnread();
      _onEnteredStreamView();
    }
    await _applyDesired();
    AppLogger.instance.i(
      '快聊悬浮卡片=$visible -> desired=$desiredVisible',
      tag: LogTag.ui,
    );
    notifyListeners();
  }

  /// 当前进行中的交接（H1 的门控载体）。
  SurfaceHandoff? _handoff;

  /// 当前交接状态（诊断用）。
  SurfaceHandoff? get handoff => _handoff;

  /// 告知协调器：完整对话页**开始出现**（H1 第一步）。
  ///
  /// **这一步不收起悬浮层**——目标还没就绪。
  /// 首版 `setFullPageVisible(true)` 立即 `setDesiredVisible(false)`，
  /// 那就是 H1 明令禁止的「先消失再等目标加载」：
  /// 表现是「伙伴凭空消失一段时间」。
  ///
  /// 正确流程：
  /// 1. [beginHandoffToFullPage]（源仍在）；
  /// 2. 完整页首帧提交后调 [reportFullPageFirstFrame]；
  /// 3. 那时才 `setDesiredVisible(false)`。
  ///
  /// ## 为什么必须幂等
  ///
  /// 完整对话页的交接现在由 `AppRuntimeContainer` 编排（容器侧三态 +
  /// 两段式）：协调器是**冷启异步装配**的，容器会在协调器到位后补发一次，
  /// 页面侧首帧也会发起一次。两次发起若都重建交接，就会把进度重置回
  /// 「未就绪」——源表面已经消失时这会让门控失效，完整页与悬浮伙伴同屏
  /// （契约 `07` §7.3.1 的事故）。
  Future<void> beginHandoffToFullPage() async {
    final SurfaceHandoff? existing = _handoff;
    if (existing != null && !existing.isCompleted) {
      AppLogger.instance.d('交接已在进行中，忽略重复发起', tag: LogTag.ui);
      return;
    }
    _handoff = SurfaceHandoff(
      sourceSurface: 'overlay',
      targetSurface: 'full-page',
    )..beginHandoff();
    AppLogger.instance.d('交接开始 overlay -> full-page（源保持可见）', tag: LogTag.ui);
  }

  /// 完整页**首帧已提交**（H1 的放行条件）。
  ///
  /// **只有这一刻才允许收起悬浮层**。
  ///
  /// [assertedReadiness] 是调用方**声称**的就绪阶段。生产唯一调用方
  /// （`partner_conversation_page.dart` 的 `_reportFullPageFirstFrame`）在
  /// `addPostFrameCallback` + `endOfFrame` 之后传 [SurfaceReadiness.firstFrameCommitted]。
  ///
  /// **为什么要这个参数而不是内部写死 firstFrameCommitted**：写死的话本方法
  /// 永远返回 true，「门控拒绝」分支变成不可达的死代码——那是伪门控。
  /// 参数化之后，「路由已发出」「Activity 已启动」这两态真的会被拒绝
  /// （[SurfaceReadiness.countsAsReady] 只认第三态），H1 的判据在类型上成立。
  ///
  /// 返回是否真的收起了（false 表示门控拒绝，源应保持可见）。
  Future<bool> reportFullPageFirstFrame({
    SurfaceReadiness assertedReadiness = SurfaceReadiness.firstFrameCommitted,
  }) async {
    final SurfaceHandoff? h = _handoff;
    if (h == null) {
      // 没有进行中的交接：说明页面直接可见了（例如热重启后首帧）。
      // 这种情况仍然要收起，否则会双伙伴同框（H2）。
      _fullPageVisible = true;
      clearUnread();
      _onEnteredStreamView();
      await _applyDesired();
      return true;
    }
    h.reportReadiness(assertedReadiness);
    if (!h.maySourceDisappear) {
      // **门控拒绝**：目标未就绪时不得让源消失。
      AppLogger.instance.w(
        '交接门控拒绝：目标未就绪，源保持可见 '
        'readiness=${h.readiness.wire} asserted=${assertedReadiness.wire}',
        tag: LogTag.ui,
      );
      return false;
    }
    final bool ok = h.completeHandoff();
    if (!ok) return false;
    _fullPageVisible = true;
    clearUnread();
    _onEnteredStreamView();
    await _applyDesired();
    AppLogger.instance.i('交接完成 overlay -> full-page（源已消失）', tag: LogTag.ui);
    return true;
  }

  /// 完整页**首帧已提交**的补做放行（容器侧编排用）。
  ///
  /// 与 [reportFullPageFirstFrame] 的区别只有一条：**不走交接门控**。
  ///
  /// ## 为什么需要它
  ///
  /// 协调器是冷启异步装配的：容器先记下「完整页已经可见 / 首帧已经提交」，
  /// 等协调器到位后再补发。补发时协调器手上很可能**没有**进行中的交接
  /// （页面发起的那次在两段式里已经完成，或根本还没发起）。
  /// [reportFullPageFirstFrame] 在无交接时会直接放行——那只是碰巧对；
  /// 一旦容器补发得早、页面那次交接还在「已发起未就绪」，它会按门控拒绝，
  /// 于是「首帧已提交」这个强事实被一个更弱的状态挡回去，补做永远做不成。
  ///
  /// 所以这里不读 [SurfaceHandoff]，直接把「首帧已提交」当既成事实：
  /// 清掉残留交接、置可见、下发期望可见性。
  Future<void> completeHandoffFromCommittedFirstFrame() async {
    if (_fullPageVisible) return;
    _handoff = null;
    _fullPageVisible = true;
    clearUnread();
    _onEnteredStreamView();
    await _applyDesired();
    AppLogger.instance.i(
      '交接补做完成 overlay -> full-page（首帧已提交）',
      tag: LogTag.ui,
    );
  }

  /// 完整页**消失**：反向交接（完整页 → overlay）。
  ///
  /// 反向同样受 H1 约束：**overlay 就绪（窗口已 attach）后才让完整页消失**。
  /// 但完整页消失是用户动作（按返回键），我们无法阻止；
  /// 所以这里做的是「完整页一消失就立刻恢复 overlay」，
  /// 而不是「先让完整页消失再等 overlay」。
  Future<void> endHandoffFromFullPage() async {
    _handoff = null;
    _fullPageVisible = false;
    // overlay 一直存在（它是 FGS 持有的窗口，只是 desired 被置为 false）。
    await _applyDesired();
    AppLogger.instance.i('交接完成 full-page -> overlay', tag: LogTag.ui);
  }

  /// 告知协调器：完整对话页是否可见。
  ///
  /// **页面只告知事实，不发通道调用**——`desired` 的决策集中在这里，
  /// 两处决策会分歧（与双写 generation 是同一类问题）。
  ///
  /// **这个入口保留但不再直接收起**：它现在是「完整页已可见」的事实上报，
  /// 真正的收起由 [reportFullPageFirstFrame] 的门控决定。
  Future<void> setFullPageVisible(bool visible) async {
    if (_fullPageVisible == visible) return;
    if (visible) {
      _fullPageVisible = true;
      clearUnread();
      await _applyDesired();
      return;
    }
    await endHandoffFromFullPage();
  }

  /// 用户临时隐藏 / 重新显示伙伴（「更多」菜单的「隐藏伙伴」）。
  ///
  /// 这是**第二个** `desired` 输入，与 [setFullPageVisible] 的完整页事实
  /// 合成同一个结论（见 [_userHidden] 的注释）。
  ///
  /// 幂等：同值直接返回，不重复下发通道调用。
  Future<void> setUserHidden(bool hidden) async {
    if (_userHidden == hidden) return;
    _userHidden = hidden;
    await _applyDesired();
    AppLogger.instance.i(
      '用户${hidden ? '隐藏' : '显示'}伙伴 -> desired=$desiredVisible',
      tag: LogTag.ui,
    );
    notifyListeners();
  }

  /// 把当前两个事实合成结论并下发。
  ///
  /// **全类只有这一处调 [PresentBridgeWriter.setDesiredVisible]**：
  /// 四个决策点（两段式交接的两个、反向交接、事实上报）都走这里，
  /// 否则「用户关了又被别的路径打开」这类分歧会重新长出来。
  Future<void> _applyDesired() => writer.setDesiredVisible(desiredVisible);

  /// 当前 `desired` 可见性的期望值。
  ///
  /// 三个事实的合取：完整页不可见 **且** 快聊卡片不可见 **且** 用户没有临时关掉。
  bool get desiredVisible =>
      !_fullPageVisible &&
      !_quickOverlayVisible &&
      !_userHidden &&
      _detailSeats.isEmpty;

  // 详情里有席位，但不是聊天。只抑制屏边小宠；不改未读、消息投递或用户设置。
  // 每条路由持有自己的身份，防止快速重入时较早的 pop 释放了新页面。
  final Set<Object> _detailSeats = <Object>{};
  // 替换协调器时，新旧对象共用一个原生窗口；旧对象仅忘记令牌，
  // 不得在新对象接管之前反向写一次“显示悬浮”。
  void relinquishDetailSeat(Object owner) => _detailSeats.remove(owner);

  Future<void> setDetailSeatVisible(Object owner, bool visible) async {
    if (_disposed) return;
    final bool before = desiredVisible;
    if (visible) {
      _detailSeats.add(owner);
    } else {
      _detailSeats.remove(owner);
    }
    if (before != desiredVisible) await _applyDesired();
  }

  /// 当前呈现状态（**UI 只读这个**）。
  PresentationState get state => _state;

  /// 名字区一句话（如「在做 X」）。
  String? get nameLine => _nameLine;

  /// 当前档位。
  String get tier => _tier;

  /// 已加载的 pack（可能为 null）。
  LoadedPack? get pack => _pack;

  // 批 IDLE-LAND 第 7 步：旧的「待机轮播驱动器」已整文件删除。
  //
  // 它曾按 `manifest.scenePools['idle']` 一条接一条滚播（真包 61 条里混着
  // 吃喝玩乐的大动作），正是用户说的「待机时一路滚播别的东西」。
  // 现在待机由 [ActionScheduler] 的三层抽取承担：呼吸常驻、小节目偶发、
  // 表演更低频，层内候选来自 manifest 的 `idleTier` 白名单。

  /// 短事件到达时的「打断停顿」入口（`07` §7.5.7「播完回当前槽」的执行点）。
  ///
  /// 批 IDLE-LAND 第 7 步之后这里**只做一件事**：短事件优先，把正在进行的
  /// 呼吸段取消掉，让席位立刻演那条短事件。旧的「暂停/恢复待机轮播」整段
  /// 已随旧轮播驱动器一起删除——现在不存在第二条会自己到点发 cue 的链。
  StreamSubscription<ShortEventCue>? _shortEventSubscription;

  /// 订阅总线上的四类短事件。
  ///
  /// **只认 `cues`（四类短事件），不认 `actionCues`（待机变体）**：
  /// 后者是待机层自己的动作，认它等于自己打断自己。
  void _listenShortEvents() {
    _shortEventSubscription ??= ShortEventBus.instance.cues.listen(
      _onShortEvent,
    );
  }

  /// 短事件到来：把正在进行的呼吸段取消掉，让席位立刻演这条。
  ///
  /// **短事件优先**（设计 §2.3.3）：待机停顿期间来了短事件，先让短事件播，
  /// 播完**不补停顿**（补停顿会让用户觉得「刚动了一下又卡住」）。
  ///
  /// 这里只调 `cancelRestForInteraction()`：它取消当前停顿并按剩余节奏重排，
  /// 且**不发新决策**——短事件的画面由短事件通道自己下发。
  void _onShortEvent(ShortEventCue cue) {
    _actionScheduler?.cancelRestForInteraction();
  }

  bool _disposed = false;

  /// 当前活跃在场协调器单例引用（供 UI 设置页按层调用，不反向 import `main.dart`）。
  static PresenceCoordinator? active;

  /// 是否已开始（避免重复 start）。
  bool _started = false;

  /// 启动：加载 pack、订阅窗口事件、下发首帧。
  Future<void> start() async {
    if (_started) return;
    _started = true;
    active = this;

    // pack 加载失败**不阻塞**（§3.10.5 末句）。
    //
    // **必须把结果写回 `_pack`**：早前为了消一条 unused_local_variable 把
    // `final PackLoadResult result = ...` 改成了裸 `await _loadPack();`，
    // 于是 pack 加载成功也等于没加载——日志表现是
    // `在场协调器就绪 ... pack=false`，席位一直画字母头像。
    final PackLoadResult loaded = await _loadPack();
    _pack = loaded.pack;
    // 用户气泡编码要读同一份 pack；传闭包而不是快照，换根后自动跟随新 pack。
    MethodChannelPresentBridge.installPackProvider(() => _pack);
    if (loaded.pack == null) {
      AppLogger.instance.w('pack 加载失败：${loaded.error}', tag: LogTag.ui);
    } else if (!loaded.pack!.isValid) {
      AppLogger.instance.w(
        'pack 校验未通过（${loaded.pack!.validation.violations.length} 条），按槽降级',
        tag: LogTag.ui,
      );
    }
    // 动作池投影（`03` §3.10.3a）：**在 pack 就绪后算一次**，
    // 由 `_ActionPoolWriter` 随每张快照自动带上。空表 = 该 pack 没有动作池，
    // 那时 Kotlin 收到 `playExtra` 只会记「动作未声明」并忽略（不是错误）。
    _extraAnimationSpecs = PackProjection.extraAnimationSpecs(_pack);
    // 下行口要**自己**能查到动作名对应的资源路径才能解析一圈时长
    // （`ShortEventPublisher` 手里只有动作名）。
    // 本类是 pack 与动作池投影的持有者，所以由这里装入口。
    ChannelExtraAnimationSink.installPool(() => _extraAnimationSpecs);
    ChannelExtraAnimationSink.installSemanticResolver(_resolveSemanticCue);

    _publisher.start();
    // **短事件闸门必须在这里挂上**（E1/E2）：`start()` 之后轮播才可能存在，
    // 订阅早于它只会白白多一次「没有轮播可暂停」的早退。
    _listenShortEvents();
    // **动作调度器**（SPEC 第 2 章）：pack 就绪后建一次。
    //
    // 为什么在这里而不是 `main.dart`：调度器需要 `PackManifest`（动作池的
    // 真实内容）来建 `SceneCatalog`，而 pack 只由本类加载。在 `main` 里建
    // 会拿不到 manifest，只能传一个空目录——那会让候选池恒空、
    // 「调度器在跑但永远没动作」。
    //
    // pack 加载失败时**不建**（`_pack == null`）：那时没有可播动作，
    // 建出来的调度器只会把每条 pick 都判成「拿不到路径」。
    // **安静模式先读一次**（第 6 步）：调度器建好之后每个停顿都会问
    // [_quietMode]，所以缓存必须在第一个停顿之前填好，否则首次停顿按「关」
    // 算——用户刚打开开关就看见一次短停顿，是那种「开关像没生效」的观感。
    await refreshQuietMode();
    _installActionScheduler();
    _installActivityAggregator();
    _installInputsRefreshTimer();
    partnerPackConfigNotifier.addListener(_onPackConfigChanged);
    // **主题监听**（UI-W1 §4.1）：原生轻量层/悬浮窗的颜色是随快照下发的，
    // 只有「切主题 → 立刻重推一次」才能让它和 Flutter 那一屏同时变色。
    //
    // 修前没有这条监听：用户切调色板或切深色，Flutter 立刻换肤，原生浮窗
    // 要等到下一次快照（2s 轮询或别的状态变化）才跟上，最坏情况看起来
    // 就是「原生这一层没换肤」。而 themeColors 本身已进 _snapshotSignature，
    // 所以这里只需要把「该重推」这个信号送进去，不必另写一条下发路径。
    appearanceNotifier.addListener(_onAppearanceChanged);
    // **活跃伙伴监听**（W2-1 裁定 E）：换了人或换了装，pack 与名字都得重读重推。
    // 与上面两条监听同一个改法：只走既有 `refresh()`，不新增下发路径。
    activeCompanionNotifier.addListener(_onActiveCompanionChanged);
    TtsReadAloudController.shared.presentationReading.addListener(_onReadingChanged);
    TtsReadAloudController.shared.playback.addListener(_onReadingChanged);
    _lastConfigPackId = currentCompanionPackId;
    _lastArtworkPersona = activeCompanionNotifier.value.activePersonaKey;
    await refresh();
  }

  String? _lastConfigPackId;
  int _packLoadGeneration = 0;
  String? _lastArtworkPersona;

  /// 外观（主题模式 / 调色板）变更 → 立刻重推一次快照。
  ///
  /// 走的是既有的 [refresh]，因此 generation 仍由 `PresentationPublisher`
  /// 唯一递增，不产生第二条下发路径。去抖签名里含 themeColors，所以：
  /// 真的换了色 → 签名变 → 下发；只是重建了等值设置对象 → 签名不变 →
  /// 被既有去抖吞掉（不会每点一次设置就多推一张快照）。
  void _onAppearanceChanged() {
    if (_disposed) return;
    unawaited(refresh());
  }

  /// 活跃伙伴变更 → 重读 pack 再重推一次快照（W2-1 裁定 E）。
  ///
  /// 两条分支都只碰既有路径（[@_loadPack] 与 [refresh]）：换装换名要重发
  /// 名字行，换成别人要重读另一份 pack——两件事都不需要新的下发通道，
  /// generation 仍由同一个 publisher 递增。
  void _onReadingChanged() {
    if (!_disposed) unawaited(refresh());
  }

  void _onActiveCompanionChanged() {
    if (_disposed) return;
    unawaited(_reloadForActiveCompanion());
  }

  Future<void> _reloadForActiveCompanion() async {
    final String active = activeCompanionNotifier.value.activePersonaKey;
    if (active != personaKey) {
      // 如实记一笔：本协调器不就地换人，但要让排障的人看见两边已经不一样。
      AppLogger.instance.i(
        '活跃伙伴已切到 $active，本协调器仍服务 persona=$personaKey',
        tag: LogTag.ui,
      );
    }
    final String? selected = currentCompanionPackId;
    if (_lastArtworkPersona == active && _lastConfigPackId == selected) {
      await refresh();
      return;
    }
    _lastArtworkPersona = active;
    _lastConfigPackId = selected;
    _packLoadGeneration++;
    _pack = null;
    _extraAnimationSpecs = const <String, Map<String, Object?>>{};
    await refresh();
    await _reloadPackFromConfig();
  }

  void _onPackConfigChanged() {
    if (_disposed) return;
    final PartnerPackConfig cfg = partnerPackConfigNotifier.value;
    if (currentCompanionPackId != _lastConfigPackId) {
      _packLoadGeneration++;
      _lastConfigPackId = currentCompanionPackId;
      // 只有切 pack 时触发磁盘重读；尺寸档位切换直接重刷下发快照。
      AppLogger.instance.i(
        '检测到活跃角色变更 packId=${cfg.activePackId ?? "<auto>"}',
        tag: LogTag.ui,
      );
      unawaited(_reloadPackFromConfig());
      return;
    }
    unawaited(refresh());
  }

  Future<void> _reloadPackFromConfig() async {
    String? supportDir;
    final String? currentExt = externalPackRoot;
    if (currentExt != null && currentExt.isNotEmpty) {
      final Directory petsDir = Directory(currentExt).parent;
      if (petsDir.path.endsWith('pets')) {
        supportDir = petsDir.parent.path;
      }
    }
    if (supportDir == null) {
      try {
        supportDir = (await getApplicationSupportDirectory()).path;
      } catch (_) {
        // 单测环境无平台目录插件时直接刷新现有 pack。
      }
    }
    await switchPackFromConfig(supportDir: supportDir);
  }

  /// 按「外置优先、包内兜底」加载 pack（契约 `01` §1.7.5 的加载优先级）。
  ///
  /// 三条判定按序：
  /// 1. [externalPackRoot] 非 null 且目录里有 `manifest.json` → 从磁盘加载
  ///    （7 个路径方法给出的都是私有目录绝对路径，渲染层走 `FileImage`）；
  /// 2. 否则回落 [packAssetRoot]（包内 `_placeholder`），**不报错**——
  ///    首装还没下完是正常状态，不是故障；
  /// 3. 包内也加载不出来才返回失败，呈现层整面降 `text`。
  Future<PackLoadResult> _loadPack() async {
    final String? external = externalPackRoot;
    if (external != null && externalPackPresent(external)) {
      final PackLoadResult fromDisk = await PackLoader.loadDirectory(external);
      if (fromDisk.ok) return fromDisk;
      // 外置包坏了：**不要**就地降 text，先回落包内占位（画质降级优于空白）。
      AppLogger.instance.w(
        '外置 pack 加载失败（${fromDisk.error}），回落包内占位',
        tag: LogTag.ui,
      );
    }
    return PackLoader.load(packAssetRoot);
  }

  /// 监听多角色切换并执行磁盘重载 + 快照重推。
  Future<void> switchPackFromConfig({String? supportDir}) async {
    if (_disposed) return;
    final String? explicitPackId = currentCompanionPackId;
    _lastConfigPackId = explicitPackId;
    if (supportDir == null) {
      await refresh();
      return;
    }
    externalPackRoot = explicitPackId == null
        ? null
        : externalPackRootIfPresent(supportDir, explicitPackId);
    if (_pack?.manifest.packId != explicitPackId) {
      _pack = null;
      _extraAnimationSpecs = const <String, Map<String, Object?>>{};
    }
    await reloadPack();

  }

  String? _resolveSemanticCue(String id) {
    final LoadedPack? p = _pack;
    if (p == null) return null;
    // 语义池统一从情景目录取（SceneCatalog.forPack 按 contentHash 缓存），
    // 与情景候选、点名到达走同一份池子：目录已在 pickForSemantic 里做过
    // 四层过滤，这里若仍直读 manifest 就会绕开那层过滤。
    final List<String>? pool = SceneCatalog.forPack(p)?.semanticPools[id];
    if (pool == null || pool.isEmpty) return null;
    final List<String> valid = pool
        .where((String k) => _extraAnimationSpecs.containsKey(k))
        .toList(growable: false);
    if (valid.isEmpty) return null;
    // 情绪通道只拿到池子，没有走 pickForSemantic，所以移动类排除必须自己
    // 再判一次：漏了这一处，语义池里若混进 act_move_*，情绪通道就会绕过
    // 政策过滤把它演出来（设计 §4.5 路径 E 的防御断言）。
    final List<String> playable = valid
        .where((String k) => isActionPlayable(k, assetPath: k))
        .toList(growable: false);
    if (playable.isEmpty) return null;
    return playable[_emotionRng.nextInt(playable.length)];
  }

  /// 换 pack 根并重算动作池（外置包下载完成后调用）。
  ///
  /// ## 为什么要重算而不是只换引用
  ///
  /// `_extraAnimationSpecs` 是**动作名 → 资源路径**的表，路径里带着 pack 根。
  /// 下载完成后根从 `assets/pets/_placeholder/` 变成
  /// `<filesDir>/pets/dafeiyu-core/`，旧表里的每条路径都指向不存在的 asset
  /// ——不重算的话表现是「包下好了，但点什么都播不出来」。
  ///
  /// 动作调度器同理：它的 `assetPathOf` 闭包捕获了旧的 [LoadedPack]。
  /// 所以这里**销毁重建**，不是就地改字段。
  /// [externalRoot] 非 null 时就地更新 [externalPackRoot]（下载完成后由装配点传）。
  Future<void> reloadPack({String? externalRoot}) async {
    if (_disposed) return;
    if (externalRoot != null) externalPackRoot = externalRoot;
    final int generation = ++_packLoadGeneration;
    final PackLoadResult result = await _loadPack();
    if (_disposed || generation != _packLoadGeneration) return;
    if (!result.ok) {
      AppLogger.instance.w('pack 重载失败：${result.error}', tag: LogTag.ui);
    }
    _pack = result.pack;
    _extraAnimationSpecs = PackProjection.extraAnimationSpecs(_pack);
    // 待机轮播与「一圈时长」缓存都是按**旧包**算出来的结论：
    // - 占位包阶段四条待机变体在投影里没有路径，旧实现把它们写死成
    //   「解析过但不可播」，换根后 containsKey 仍然命中 → 轮播永远停在
    //   「待机轮播未启动：pack 没有可用的待机变体」（2026-11-11 日志实证：
    //   pack 已换根 extras=23 之后仍每 2 秒一行，直到进程退出）；
    // - WebpRound 的缓存键是**路径字符串**，换包后旧条目没有意义，
    //   一并清掉省内存也避免误命中。
    WebpRound.clearCache();
    // 调度器捕获了旧 pack：停掉重建（它内部有 round timer 与 broadcast 流）。
    //
    // **订阅必须先取消**：旧的广播流在 `dispose` 里 close，但取消订阅是本类
    // 的责任——留着它会一直持有已关闭的流，重建时又叠一条新订阅，
    // 结果是同一条决策被扇出两次（席位会连着收到两条一模一样的决策）。
    final StreamSubscription<PlaybackDecision>? previousDecision = _decisionSubscription;
    final ActionScheduler? previousScheduler = _actionScheduler;
    _decisionSubscription = null;
    _seatSink = null;
    _overlaySink = null;
    _actionScheduler = null;
    await previousDecision?.cancel();
    await previousScheduler?.dispose();
    if (_disposed || generation != _packLoadGeneration) return;
    _seatDecision.value = null;
    _installActionScheduler();
    AppLogger.instance.i(
      'pack 已换根 root=${result.pack?.assetRoot ?? "none"} '
      'slots=${PackProjection.slotAssetKeys(_pack).length} '
      'extras=${_extraAnimationSpecs.length}',
      tag: LogTag.ui,
    );
    // 立刻按新包重发一张快照：Kotlin 侧的槽位表与头像都来自快照。
    await refresh();
  }

  /// 周期性重算推导输入（**W2a 的最后一环**，2026-11-08 审核发现）。
  ///
  /// ## 为什么必须有它
  ///
  /// `DerivationInputsSource` 把「有没有活在跑 / 有没有事等人处置 / 是不是卡住了」
  /// 从 Worker 两表读成 [DerivationInputs]。但 `refresh()` 在生产里**只有两个
  /// 调用点**：
  ///
  /// | 调用点 | 何时跑 |
  /// |---|---|
  /// | `start()` | 启动一次 |
  ///
  /// 于是：Worker 开始跑、ask 落库、Worker 出错——**这些都不会让状态变**。
  /// 席位永远停在启动那一刻推出来的那个态。W2a 把输入接上了，
  /// 却没有东西去**再读一次**，等于「表通了但没人查表」。
  ///
  /// ## 为什么是 2 秒
  ///
  /// 判据是「用户感知到状态跟着事实走」，不是「实时」：
  /// - 1Hz 与已有的聚合器 tick 同频，会让每帧都有一次 sqlite 同步读；
  /// - 2s 让「Worker 开始跑」到「席位变在做」的延迟落在一次呼吸之内；
  /// - 它远小于触达的 45s，所以两条定时器不会叠在同一帧上。
  ///
  /// ## 为什么读失败不报警
  ///
  /// `DerivationInputsSource.read()` 自己吞异常并留痕（`lastFailure`）。
  /// 本定时器**只调 refresh，不做错误处理**——它不该因为一次读失败就停表，
  /// 否则「库短暂被锁」会变成「状态永久冻结」。
  void _installInputsRefreshTimer() {
    _inputsRefreshTimer?.cancel();
    _inputsRefreshTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(refresh()),
    );
    AppLogger.instance.d('推导输入周期重算就绪 tick=2s', tag: LogTag.ui);
  }

  /// 建聚合器并把它接到调度器（幂等）。
  ///
  /// ## 这条链的三段
  ///
  /// ```
  /// ActivitySignal ──► ActivityAggregator ──► ActionScheduler ──► 席位
  ///   （ActivityTap 转译）   十情景+三防抖        唯一动作决策点
  /// ```
  ///
  /// 本方法接的是**第二段到第三段**。第一段（`ActivityTap`）的事件源由
  /// `main.dart` / Router 在拿得到 `DshClient` 的地方推进来——那属 W3 的
  /// 收口项，不在本类能力范围内（见类头注释里的取舍说明）。
  void _installActivityAggregator() {
    if (_aggregator != null) return;
    final ActivityAggregator agg = ActivityAggregator(
      clock: () => DateTime.now(),
      copy: StatusCopy.compose,
    );
    _aggregator = agg;
    // 只在「情景或焦点变了」时产出（SPEC §1.3.3 的同级不换）。
    agg.aggregated.listen((AggregatedActivity next) {
      onActivityAggregated(next);
    });
    // 把 `latestNotifier` 的初值也同步一次：聚合器构造时是 `unknown`，
    // 调度器那边也是 `unknown`，两边一致；这里只为「已建」的日志。
    _latestActivity = agg.latest;
    // 1Hz tick：驱动 drowsy / completed 的窗口判定。
    _idleTickTimer?.cancel();
    _idleTickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _aggregator?.onIdleTick(DateTime.now());
    });
    AppLogger.instance.d('活动聚合器就绪 tick=1Hz', tag: LogTag.ui);
  }

  /// 推一条活动信号进聚合器（`ActivityTap` 的出口）。
  ///
  /// [urgent] 走旁路（不排队、立即重算），只用于 SPEC §1.3.4 列的五类
  /// 「用户必须马上知道」的信号。
  void pushActivity(ActivitySignal signal, {bool urgent = false}) {
    // **节奏深度的起点在这里刷新**（设计 §2.2.2）：只有真人动作算，
    // worker 的工具调用不算——否则「用户放下手机但 worker 还在跑」会被
    // 当成「用户一直在用」，待机永远停在最短的停顿档。
    if (_isRealInteraction(signal.kind)) _noteRealInteraction();
    final ActivityAggregator? agg = _aggregator;
    if (agg == null) return;
    if (urgent) {
      agg.addUrgent(signal);
    } else {
      agg.add(signal);
    }
  }

  /// 安静模式（用户开关，设计 §2.4；本批第 6 步）。
  ///
  /// ## 为什么是「缓存一个布尔」而不是每次停顿都读盘
  ///
  /// 停顿决策发生在 `ActionScheduler._enterRest` 里，那是同步路径（定时器
  /// 回调），而读盘是异步的。同步路径上只能读缓存值。
  ///
  /// 缓存由 [_loadQuietMode] 在启动时填一次，并由 [refreshQuietMode] 在用户
  /// 拨开关之后重读。**不轮询**：这个开关只会被设置页改，轮询是白耗电。
  bool _quietMode = false;

  /// 诊断/测试：当前安静模式是否开启。
  bool get quietMode => _quietMode;

  final PartnerIdleQuietStore _quietStore = PartnerIdleQuietStore();

  /// 读一次盘上的安静模式开关（失败按「关」处理）。
  Future<void> refreshQuietMode() async {
    bool value = false;
    try {
      value = await _quietStore.read() ?? false;
    } catch (error) {
      AppLogger.instance.w(
        '安静模式读盘失败，按关闭处理 kind=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
    if (_disposed) return;
    _quietMode = value;
  }

  /// 建装配动作调度器（幂等：已建则跳过）。
  ///
  /// 三条依赖的语义：
  /// - `assetPathOf`：动作名 → 资源路径。**不能传 null**——传 null 会让
  ///   所有动作因「拿不到路径」被判不可播，表现是「调度器在跑、永远没动作」。
  /// - `durations`：路径 → 一圈实测时长（`WebpRound.resolve` 的唯一实现）。
  /// - `surfaceOf`：此刻哪个表面在屏。席位默认（完整页打开时浮层已收起）。
  /// 动作 RNG 的种子盐（与 [IdleLayerConfig.layerSalt] 必须不同）。
  ///
  /// 同盐会让「抽中哪一层」和「层里抽哪条」用同一串随机数：
  /// 两层各自的序列会同步走，观感上就是「每次小节目都配同一条表演」。
  static const int _kPickerSeedSalt = 0x9E37_79B9;

  /// 当日时钟（播种用；同一天内多次重建调度器必须拿到同一颗种子）。
  DateTime _clockNow() => DateTime.now();

  void _installActionScheduler() {
    final LoadedPack? pack = _pack;
    if (pack == null) return;
    if (_actionScheduler != null) return;
    // 目录按内容摘要缓存（`SceneCatalog.forPack`）：动作调度器与行内语义池、
    // 诊断日志必须拿到**同一份**表，否则「换了包，池子什么时候生效」说不清。
    final SceneCatalog? cached = SceneCatalog.forPack(pack);
    if (cached == null) return;
    final SceneCatalog catalog = cached;
    _actionScheduler = ActionScheduler(
      clock: () => DateTime.now(),
      // **播完那刻采最新情景**（SPEC G5：不排队、只取最新）。
      // 聚合器由外部注入（见 [onActivityAggregated]），这里只读它的最新值。
      readScene: () => _latestActivity,
      // ## 三个随机源必须互相独立（设计 §2.8）
      //
      // 节奏 RNG 在调度器里（IdleRhythmPolicy.forDate），分层 RNG 用
      // 日期种子异或分层盐，动作 RNG 用日期种子异或另一个常量。
      // 三者共用同一个 Random 实例会让「这一轮要不要演」和「演哪条」互相关联：
      // 抽中的层越少见，选中的动作就越固定——用户会看出「总是那几条」。
      picker: ActionPicker(
        catalog: catalog,
        random: Random(
          IdleLayerConfig.layerSeedFor(_clockNow()) ^ _kPickerSeedSalt,
        ),
        stickyWithinScene: !catalog.hasRichScenePools,
      ),
      catalog: catalog,
      durations: const WebpRoundDurationCache(),
      tuning: SeatArtTuningStore.instance,
      assetPathOf: (String actionId) => ActionPath.of(pack, actionId),
      surfaceOf: () => 'seat',
      // 分层 RNG：日期种子异或分层盐（设计 §2.8）。不传就退化成
      // 「每次启动一个新的 Random()」——同一天两次运行结果不同，G5 会红。
      layerRandom: Random(IdleLayerConfig.layerSeedFor(_clockNow())),
      // 节奏 RNG 显式注入：不依赖调度器构造里 rhythm 缺省回落的隐式行为，
      // 免得将来有人改掉那行缺省而这里悄悄漂移。
      rhythm: IdleRhythmPolicy.forDate(_clockNow()),
      // ## 节奏参数的三个来源（设计 §2.4）
      //
      // - `idleDepth`：**时钟事实**。起点是「上次真实用户交互」，本类记
      //   （聚合器没有公开 getter，见 [_noteRealInteraction]）。
      // - `quietMode`：**用户开关**。来源与上一条完全不同（盘上的一个键），
      //   所以是两个独立注入点，不在调度器里合并成一个数字。
      // - `slotOfScene` / `animatedPathOf` / `staticPathOf`：**槽位解析**。
      //   调度器不认识 pack，只认这三个闭包。
      idleDepth: _idleDepthNow,
      quietMode: () => _quietMode,
      slotOfScene: _restSlotOf,
      animatedPathOf: _usableSlotAnimPath,
      staticPathOf: (String slot) => pack.staticPathFor(slot),
      trace: (String event) {
        AppLogger.instance.d(event, tag: LogTag.ui);
      },
    );
    // ## 一条决策流，两个表面（设计 §2.3.2 / G9）
    //
    // 扇出只在这里发生：同一个 stream 事件先喂席位、再喂浮窗。**不是两处
    // 各自抽一次**——各自抽会让两个表面演出不同的动作，也会让停顿长度对不上。
    //
    // 交接期两个 sink 都丢弃（`handoffActive`）：那一刻源表面正在消失、
    // 目标表面还没首帧，谁播都看不见，播了只是白耗一次通道调用。
    _seatSink = SeatActionSink(
      // 批 PLAY-2：必须接完整 PlayDecision，否则重建时 fadeMs 会被清零；
      // 这是「仅额外透传」的白名单改动，不改变调度/扇出顺序。
      onPlayDecision: (PlayDecision decision) {
        _seatDecision.value = decision;
      },
      onPlay: (ActiveAction action) {
        _seatDecision.value = PlayDecision(action);
      },
      onStop: () {
        // 当前唯一的 StopDecision 来源是「手动钉住」（见
        // `ActionScheduler.onManualSelectionChanged`），所以这里的原因常量
        // 就是 `pinned`；将来若有第二种来源，得给 `onStop` 加参数。
        _seatDecision.value = const StopDecision('pinned');
      },
      onRest: (RestDecision decision) {
        _seatDecision.value = decision;
      },
      handoffActive: _handoffActive,
    );
    _overlaySink = OverlayActionSink(
      sink: const ChannelExtraAnimationSink(),
      handoffActive: _handoffActive,
    );
    _decisionSubscription = _actionScheduler!.active.listen(_fanOutDecision);
    AppLogger.instance.d(
      '动作调度器就绪 candidates=${catalog.playableIds.length}',
      tag: LogTag.ui,
    );
  }

  /// 把一条决策同时交给两个表面。
  ///
  /// **顺序固定：先席位、后浮窗**。不是性能考虑——是让「席位先更新」这件事
  /// 可复现：两个表面在同一帧都变，但记录下来的顺序一致，判据才能逐字比对。
  void _fanOutDecision(PlaybackDecision decision) {
    _logDecision(decision);
    unawaited(_seatSink?.play(decision) ?? Future<void>.value());
    unawaited(_overlaySink?.play(decision) ?? Future<void>.value());
  }

  /// 把决策记一行日志（设计 §2.5.2 取证②的判据来源）。
  ///
  /// ## 为什么在协调器记而不在调度器记
  ///
  /// 调度器是纯逻辑单元（零 Flutter 依赖、单测直接构造），往里塞 AppLogger
  /// 会把日志设施拖进它的依赖面；而「这一条决策真的扇出去了」是协调器的
  /// 事实——记在这里，日志行与两个表面的调用是同一条因果链。
  ///
  /// ## 固定前缀
  ///
  /// `event=rest` / `event=play` / `event=stop` 是现场取证的 grep 锚点：
  /// 同一段 logcat 里数 `event=rest` 与 `channel call: playExtra` 的条数，
  /// 就能对出「静止段不播动作」（G3）。
  void _logDecision(PlaybackDecision decision) {
    switch (decision) {
      case PlayDecision(:final ActiveAction action):
        AppLogger.instance.d(
          'event=play action=${action.actionId} roundMs=${action.roundMs} '
          'scene=${action.sceneId.wire} surface=${action.surface} '
          'fadeMs=${decision.fadeMs}',
          tag: LogTag.ui,
        );
      case RestDecision():
        AppLogger.instance.d(
          'event=rest kind=${decision.kind.wire} durationMs=${decision.durationMs} '
          'slot=${decision.slotWire} '
          'path=${decision.slotAnimatedPath ?? '-'} degraded=${decision.degraded} '
          'fadeMs=${decision.fadeMs}',
          tag: LogTag.ui,
        );
      case StopDecision():
        AppLogger.instance.d(
          'event=stop reason=${decision.reason}',
          tag: LogTag.ui,
        );
    }
  }

  /// 当前是否有交接窗口开着（两个 sink 的丢弃判据）。
  ///
  /// `SurfaceHandoff` 没有 `isActive`：**已完成**的交接不算「开着」，
  /// 那时源表面已经按协议消失，新决策应当正常下发。
  bool _handoffActive() => _handoff != null && !_handoff!.isCompleted;

  /// 当前空闲深度（设计 §2.2.2 的 depth 乘子）。
  ///
  /// 起点是 [_lastRealInteractionAt]，**不是**聚合器的 `_lastActivityAt`：
  /// 后者被 worker 事件（工具调用、回合开始）刷新，那样「用户离开了多久」
  /// 会被「worker 还在干活」冒充成「刚交互过」。
  IdleDepth _idleDepthNow() =>
      IdleDepth.fromIdleDuration(_clock().difference(_lastRealInteractionAt));

  /// 停顿期回哪个槽（设计 §2.3.1）。
  ///
  /// **drowsy 不是槽**：`ArtSlot` 是六格闭集（idle / listening / thinking /
  /// speaking / executing / waiting_confirmation），没有 drowsy 一格。
  /// drowsy 只决定**停多久**（公式更长的那个档），画面仍是 idle 槽——
  /// 那 120 帧的呼吸本身就已经是「没精神」的样子。
  ///
  /// 取值走 `SlotMapping.slotFor`，**不在这里另写一份「情景→槽」的表**：
  /// 那张表在 Dart 侧只有一份实现，席位与浮窗都按它对齐（旧契约 07 §7.5.5）。
  /// 停顿只发生在待机类情景，对应的就是 idle 呈现态那一格；`streaming` 传
  /// false 是因为 `slotFor` 的 idle 分支不看它（只有 thinking/working 才看）。
  String _restSlotOf(SceneId scene) {
    final ArtSlot? slot = SlotMapping.slotFor(
      state: PresentationState.idle,
      streaming: false,
    );
    return (slot ?? ArtSlot.idle).wire;
  }

  /// 某槽**可用**的动画路径（null = 该槽动画被判降级/缺失）。
  ///
  /// 走 `PackProjection.slotAssetKeys`：那是「某槽动画可用」的唯一公开出口，
  /// 与降级投影（`tier=animated/static/text`）用的是同一道门。自己拼路径
  /// 会绕开 hash 校验与降级名单，表现为「判据说能用、屏上是空白」。
  String? _usableSlotAnimPath(String slot) =>
      PackProjection.slotAssetKeys(_pack)[slot];

  /// 席位消费口（批 IDLE-IMPL：从「一条动作」改成「一条决策」）。
  ///
  /// ## 为什么必须换类型
  ///
  /// 旧形态 `ValueNotifier<ActiveAction?>` 只能表达「播这条」与「什么都不播」
  /// 两种事。而节奏落地后有三种：**播一条**（PlayDecision）、**回到槽里
  /// 循环着停一会儿**（RestDecision）、**停掉**（StopDecision）。
  ///
  /// 「停顿」不是「null」：null 会让席位回落到槽位图（一张静态图），
  /// 而停顿要的是**槽动画继续播**（`slots/idle.webp` 那 120 帧自带呼吸）。
  /// 用 null 表达停顿，用户看到的就是「她突然不动了」——正好是要修的那个病。
  ///
  /// ## 席位与浮窗拿到的是同一份决策
  ///
  /// 扇出发生在 [_installActionScheduler]：同一个 stream 事件同时喂
  /// [SeatActionSink] 与 [OverlayActionSink]。**不是两处各自抽一次**——
  /// 各自抽会让两个表面演出不同的动作（设计 §2.3.2 / G9）。
  final ValueNotifier<PlaybackDecision?> _seatDecision =
      ValueNotifier<PlaybackDecision?>(null);

  /// 当前决策（诊断/测试用）。**不代表「在播」**：停顿也是决策。
  PlaybackDecision? get activeDecision => _seatDecision.value;

  /// 当前在播的动作（诊断/测试用）。停顿与停掉时为 null。
  ActiveAction? get activeAction => switch (_seatDecision.value) {
    PlayDecision(:final ActiveAction action) => action,
    _ => null,
  };

  /// 席位消费口（UI 层监听它）。
  ValueListenable<PlaybackDecision?> get seatDecision => _seatDecision;

  ActionScheduler? _actionScheduler;

  /// 决策流的订阅（`dispose` 里必须 cancel）。
  StreamSubscription<PlaybackDecision>? _decisionSubscription;

  /// 席位与浮窗两个消费口（诊断/测试用；**不是队列**）。
  SeatActionSink? _seatSink;
  OverlayActionSink? _overlaySink;

  /// 诊断/测试：席位 sink（交接期丢弃计数、收到的停顿列表在这里）。
  SeatActionSink? get seatSink => _seatSink;

  /// 诊断/测试：浮窗 sink。
  OverlayActionSink? get overlaySink => _overlaySink;

  /// 最新聚合活动（覆盖写；不缓存「上一条」）。
  AggregatedActivity _latestActivity = AggregatedActivity.initial;

  /// 事件聚合器（SPEC 第 1 章）。
  ActivityAggregator? _aggregator;

  /// 1Hz 的 idle tick（`drowsy` 与 `completed` 的判定靠它）。
  ///
  /// **为什么是 1Hz**（SPEC §1.3.5）：`drowsy` 粒度 90s、`completed` 8s，
  /// 1s 抖动相对这两个量级可忽略；10Hz 只是白耗电。
  Timer? _idleTickTimer;

  /// 周期重算推导输入的定时器（见 [_installInputsRefreshTimer]）。
  ///
  /// **必须与 [_idleTickTimer] 一样在 `dispose` 里 cancel**：它是
  /// `Timer.periodic`，不停会一直持有本对象，页面切几次就攒几个定时器
  /// （SPEC §1.3.5 明确要求 dispose 里 cancel）。
  Timer? _inputsRefreshTimer;

  /// 聚合器（诊断/测试用）。
  ActivityAggregator? get activityAggregator => _aggregator;

  /// 调度器（诊断/测试用）。
  ActionScheduler? get actionScheduler => _actionScheduler;

  /// 情景聚合入口（`ActivityAggregator` 的产出接进调度器）。
  ///
  /// **这是「调度器真的收到情景」的唯一入口**：谁持有聚合器就调它。
  void onActivityAggregated(AggregatedActivity next) {
    // **覆盖写**：后到的赢，中间全丢（SPEC §5.2「没有 Queue」）。
    _latestActivity = next;
    _actionScheduler?.onActivityAggregated(next);
  }

  /// 模型 `[[emo:<id>]]` 的情绪入口（SPEC §4.4.2，含语义标签一对多随机挑选）。
  void onEmotion(String actionId) {
    final ActionScheduler? sched = _actionScheduler;
    if (sched == null) return;
    final String resolved =
        sched.catalog.pickForSemantic(actionId, _emotionRng) ?? actionId;
    sched.onEmotion(resolved);
  }

  /// 对话回合结束或被用户中止时强制归位瞬态动作覆盖键（情绪/思考/回复 -> idle 呼吸）。
  void onTurnCompleted() {
    _actionScheduler?.releaseTurnCovers();
  }

  final Random _emotionRng = Random();

  /// 重新推导并下发一张快照。
  ///
  /// ## 陈旧判定在这里做（S6 的发射器；2026-11-08 接线）
  ///
  /// 契约 §7.5.2 要求「引擎停止后不得让宠物继续撒谎」。修前 `StalenessPolicy`
  /// 与 `staleEventWire` 在 `lib/` 内**零生产引用**（只有定义与文档注释），
  /// 于是 S6 的「日志出现 stale」永远不可能成立——不是「停刷新源不可控」，
  /// 是**没有发射器**。
  ///
  /// ### age 从哪来（这条判据的前置问题）
  ///
  /// `DerivationInputs.lastSnapshotAge` 恒 null（`DerivationInputsSource`
  /// 如实留空）。但本类**自己就是下发方**：每次 `publish` 都拿得到 Kotlin 的
  /// 应用回报（[SnapshotAppliedReport.applied]）。所以 age 的真源在这里——
  /// **「距上一次确认被应用」**，不是「距上一次推导」。
  ///
  /// 两者差别不是措辞：
  /// - 距上次推导：本类每 2 秒 refresh 一次，age 恒 ≈ 2s，判据永不成立；
  /// - 距上次**被应用**：Kotlin 侧窗口/服务不在时 `applied` 恒 false，
  ///   age 单调增长 → 30 秒后判 stale。那正是「伙伴在屏上还挂着旧状态」
  ///   的真实条件。
  ///
  /// **首次启动不判**（`_lastAppliedAt == null`）：没有「上一张」就没有年龄，
  /// 拿 `now` 冒充会让陈旧判定永远不成立（那是伪证据）。
  Future<void> refresh() async {
    final DerivationResult result = _derive();
    // ---- 陈旧判定（先算，再定最终状态）----
    final DateTime now = _clock();
    final DateTime? lastApplied = _lastAppliedAt;
    final Duration? age = lastApplied == null ? null : now.difference(lastApplied);
    final bool stale = age != null && _staleness.isAgeStale(age);
    final PresentationState effective = stale
        ? StalenessPolicy.downgradeTo(result.state)
        : result.state;
    if (stale && !_staleReported) {
      // **只在「进入陈旧」那一次记**：refresh 由 2 秒定时器驱动，
      // 每轮都记会让日志每秒半行 WARN，把真正的一次事件埋掉。
      _staleReported = true;
      // 一行可 grep 的 WARN：`event=stale` 是契约给的稳定 wire 值
      // （`StalenessPolicy.staleEventWire()`），设备取证按它筛日志。
      // 只记 age 与状态迁移，不记任何正文（`13` §13.5 L1）。
      AppLogger.instance.w(
        '呈现快照陈旧 event=${StalenessPolicy.staleEventWire()} '
        'ageMs=${age.inMilliseconds} maxAgeMs=${_staleness.maxAge.inMilliseconds} '
        'from=${result.state.wire} to=${effective.wire}',
        tag: LogTag.ui,
      );
    } else if (!stale && _staleReported) {
      // 恢复：下一轮若再次陈旧要能再记一次。
      _staleReported = false;
      AppLogger.instance.i('呈现快照恢复新鲜', tag: LogTag.ui);
    }
    _state = effective;
    _nameLine = result.explanation;

    final SurfaceProjection projection = PackProjection.project(
      state: effective,
      streaming: result.streaming,
      pack: _pack,
      nameLine: result.explanation,
    );
    _tier = projection.tier;

    // **待机层完全归 [ActionScheduler]**（批 IDLE-LAND 第 7 步完成退场）。
    //
    // 旧行为是「只要在 idle 槽就轮播待机变体，一条接一条，永不停」——正是
    // 用户说的「一直循环播放」。那个轮播驱动器已整文件删除；现在节奏与
    // 选片都由调度器的三层抽取负责，两表面共用同一份决策流。
    //
    // 因此这里没有任何「待机轮播要不要跟着槽位走」的问题可处理。

    notifyListeners();

    // ---- 内容没变就不下发（2026-11-11 用户报障：浮窗动画几秒就断）----
    final Map<String, String> slotAssetKeys = PackProjection.slotAssetKeys(_pack);
    final Map<String, String> handoffAssetKeys =
        PackProjection.handoffAssetKeys(_pack);
    final Map<String, String> themeColors = PresentThemeColors.fromCurrent();
    final LoadedPack? artwork = _pack;
    final String? avatarAsset = artwork != null && !artwork.isPlaceholder
        ? artwork.avatarPath
        : null;
    final String? packRevision = artwork?.manifest.contentHash;
    final TtsReadAloudController readAloud = TtsReadAloudController.shared;
    final reading = readAloud.presentationReading.value;
    final String overlayStatus = overlayStatusCopy(
      state: effective,
      reason: result.reason,
      streaming: result.streaming,
      waitingForAnswer: result.explanation == 'pending-user-question',
      reconnecting: result.explanation == 'reconnect-pending',
      readingPartnerReply: !stale && reading != null &&
          reading.personaKey == activeCompanionNotifier.value.activePersonaKey,
    );
    // 名字是身份的一部分：换 persona 时必须重发，否则原生面还挂着上一个人的名字。
    final String displayName = PartnerCopy.name;
    final PartnerPackConfig cfg = partnerPackConfigNotifier.value;
    final String signature = _snapshotSignature(
      result: result,
      projection: projection,
      slotAssetKeys: slotAssetKeys,
      handoffAssetKeys: handoffAssetKeys,
      avatarAsset: avatarAsset,
      overlayStatus: overlayStatus,
      packRevision: packRevision,
      themeColors: themeColors,
      displayName: displayName,
      packId: _pack?.manifest.packId ?? '-',
      seatSizeWire: cfg.seatSize.wire,
      overlaySizeWire: cfg.overlaySize.wire,
    );
    // 去抖只在「上一张刚被确认过不久」时生效。离上次确认超过半个上界就必须
    // 真发一张：否则屏上那份的年龄只靠本地推断，陈旧判据永远拿不到新的应用
    // 回执，而「屏上到底还是不是这份」也就成了无证据的断言。
    final bool canDebounce = age != null && age < _reconfirmInterval;
    if (signature == _lastPublishedSignature && canDebounce) {
      // 屏上已经是这份内容，这一拍什么都不用做。
      //
      // **age 照常按 now 记**：跳过下发本身就说明屏上那份仍是我们想要的，
      // 把它当作刚确认过；不记的话，长时间静止（例如一直 idle）会在 30 秒
      // 后误报 stale，而那时的 stale 是假的。
      _lastAppliedAt = now;
      return;
    }

    final SnapshotAppliedReport report = await _publisher.publish(
      slotAssetKeys: slotAssetKeys,
      handoffAssetKeys: handoffAssetKeys,
      avatarAsset: avatarAsset,
      overlayStatus: overlayStatus,
      packRevision: packRevision,
      tier: projection.tier,
      displayName: displayName,
    );
    // **只认 `applied`**：`applied=false`（旧 generation / 通道未注册 /
    // 服务没起来）意味着这张快照没有到达屏上，不能刷新 age——
    // 刷新就等于「我发出去过就算它还新鲜」，那正是陈旧判据要防的。
    // 同理：签名也只记成功的那一次，否则下一拍会被误判「重复」而永远不再发。
    if (report.applied) {
      _lastAppliedAt = now;
      _lastPublishedSignature = signature;
    }
  }

  /// 去抖的「必须重确认」间隔：超过它就不能再靠去抖省下发。
  ///
  /// 取陈旧上界的一半（缺省 30s → 15s）。留一半余量是给 2s tick 的抖动与
  /// 单轮 refresh 内的 await 开销：即便某一拍晚了，也远不会碰到上界，
  /// 于是「一直没变」的长静止不会被误判陈旧；而 `applied=false` 仍然会在
  /// 下一次强制下发里暴露（age 不刷新）。
  Duration get _reconfirmInterval => Duration(
    milliseconds: _staleness.maxAge.inMilliseconds ~/ 2,
  );

  /// 上一次**真正下发成功**（Kotlin 回 `applied=true`）的快照内容签名。
  ///
  /// ## 为什么必须有这一层（2026-11-11 用户报障：浮窗动画几秒就截断）
  ///
  /// 2 秒一轮的推导 tick 绝大多数轮次什么都没变，但旧实现每轮都整张下发；
  /// Kotlin 侧 `apply()` 无条件重放槽位图，而 `PartnerSlotPlayer.play` 第一句
  /// 就是 `stopCurrent()` —— 正在演的 extra（一圈 3984ms，sleepy/waking
  /// 9960ms）必然被 2 秒的 tick 打断并回落到 `slots/idle.webp`。
  /// 这里是**第一层**去抖（省掉无意义的下发）；Kotlin 侧的同值幂等是
  /// **承重层**（别的下发源、别的时序下也要挡住）。
  ///
  /// 只记成功的那一次：`applied=false` 说明屏上没拿到这张快照，
  /// 不能冒充「已经是这份内容」。
  String? _lastPublishedSignature;

  /// 给一张快照算内容签名（**必须覆盖下发负载的每一个可见维度**）。
  ///
  /// 覆盖：推导结果（state / reason / streaming）、由它合成的快照可见性、
  /// 头像、六槽表、交接两帧表、档位、主题色、动作池、**伙伴显示名**。
  /// 少一个维度就会「变了但不重发」，那比多发一张更糟；
  /// 多一个维度最多多发一张，代价只是一次幂等 apply。
  ///
  /// 刻意**不含** `explanation` / `derivedAt` / `generation`：
  /// 它们不进可见负载（`nameLine` 当前恒为 null，时间与序号每拍都变）。
  ///
  /// `displayName` 则**必须**在签名里：它是身份，换 persona 后原生面若拿不到
  /// 新名字，席位会一直挂着上一个人的名字，而且没有任何门禁能发现。
  String _snapshotSignature({
    required DerivationResult result,
    required SurfaceProjection projection,
    required Map<String, String> slotAssetKeys,
    required Map<String, String> handoffAssetKeys,
    required String? avatarAsset,
    required String overlayStatus,
    required String? packRevision,
    required Map<String, String> themeColors,
    required String displayName,
    required String packId,
    required String seatSizeWire,
    required String overlaySizeWire,
  }) {
    return <String>[
      result.state.wire,
      result.reason?.wire ?? '-',
      result.streaming ? 'streaming' : 'steady',
      PresentationPublisher.desiredFor(result.state, result.reason)
          ? 'desired'
          : 'hidden',
      projection.tier,
      avatarAsset ?? '-',
      overlayStatus,
      packRevision ?? '-',
      activeCompanionNotifier.value.activePersonaKey,
      _flatSignature(slotAssetKeys),
      _flatSignature(handoffAssetKeys),
      _flatSignature(themeColors),
      _poolSignature(_extraAnimationSpecs),
      displayName,
      packId,
      seatSizeWire,
      overlaySizeWire,
    ].join('\u0001');
  }

  /// 扁平表的稳定签名（按键排序，避免 Map 迭代顺序带来的假变化）。
  static String _flatSignature(Map<String, String> map) {
    if (map.isEmpty) return '-';
    final List<String> keys = map.keys.toList()..sort();
    return keys.map((String key) => '$key=${map[key]}').join(',');
  }

  /// 动作池（action → spec）的稳定签名。
  static String _poolSignature(Map<String, Map<String, Object?>> pool) {
    if (pool.isEmpty) return '-';
    final List<String> actions = pool.keys.toList()..sort();
    return actions.map((String action) {
      final Map<String, Object?> spec = pool[action] ?? const <String, Object?>{};
      final List<String> keys = spec.keys.toList()..sort();
      return '$action:'
          '${keys.map((String key) => '$key=${spec[key]}').join(',')}';
    }).join(';');
  }

  /// 对账器（`desired` 与 `actual` 的唯一汇合点）。
  VisibilityReconciler get reconciler => _publisher.reconciler;

  DerivationResult _derive() => PresentationDeriver.derive(_inputs());

  @override
  Future<void> dispose() async {
    _disposed = true;
    if (identical(active, this)) active = null;
    partnerPackConfigNotifier.removeListener(_onPackConfigChanged);
    appearanceNotifier.removeListener(_onAppearanceChanged);
    activeCompanionNotifier.removeListener(_onActiveCompanionChanged);
    TtsReadAloudController.shared.presentationReading.removeListener(_onReadingChanged);
    TtsReadAloudController.shared.playback.removeListener(_onReadingChanged);
    // **1Hz tick 必须停**：它是 `Timer.periodic`，不停会一直持有本对象，
    // 页面切换几次就攒几个定时器（SPEC §1.3.5 明确要求 dispose 里 cancel）。
    _idleTickTimer?.cancel();
    _idleTickTimer = null;
    // 2s 的推导输入重算定时器同样必须停（否则页面切走后还在每 2 秒读一次库）。
    _inputsRefreshTimer?.cancel();
    _inputsRefreshTimer = null;
    // 调度器也要释放：它内部有 round timer 与一条 broadcast 流。
    await _actionScheduler?.dispose();
    _actionScheduler = null;
    await _decisionSubscription?.cancel();
    _decisionSubscription = null;
    _seatSink = null;
    _overlaySink = null;
    _seatDecision.dispose();
    unreadCountNotifier.dispose();
    await _shortEventSubscription?.cancel();
    _shortEventSubscription = null;
    await _publisher.stop();
    // 卸载投影取用口：本协调器已经不持有 pack，留着会让下一条 cue 去查
    // 一张属于已销毁页面时的旧表（拿到的路径可能指向已被替换的素材）。
    // 只在装的还是自己那一份时才卸（同级页面重建的竞态下不要误删别人的）。
    ChannelExtraAnimationSink.installPool(null);
    ChannelExtraAnimationSink.installSemanticResolver(null);
    super.dispose();
  }
}
