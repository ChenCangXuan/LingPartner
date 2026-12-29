/// 进程级运行时容器（W5-1 从 `lib/main.dart` 下沉）。
///
/// ## 为什么要有它
///
/// 拆 `main.dart` 之前，`lib/` 下 31 个文件靠 `import '../main.dart' show xxx`
/// 反向拿全局单例——依赖方向是「页面 → 入口」，入口因此无法收缩。
/// 容器把这份状态从入口文件里摘出来，依赖变成「页面 → 容器」，
/// `lib/main.dart` 才有机会只留 `main()` 与 `bootstrap()`。
///
/// ## 纪律
///
/// - 本文件**只持状态与薄转发**，装配逻辑在 `lib/app/bootstrap.dart` 与
///   `lib/app/runtime/` 下各域文件里。
/// - 本文件**不得 import `lib/app/bootstrap.dart`**（否则入口与容器成环，
///   且启动顺序会被 import 图隐式决定）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/partner_control_prefs_store.dart';
import '../../data/partner_data_layer.dart';
import '../../observe/observe_bridge_impl.dart';
import '../../observe/observation_runtime.dart';
import '../../core/tts/tts_input_gate.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../present/presence_coordinator.dart';
import '../../remote/remote.dart';
import '../../remote/partner_link/partner_link_lifecycle.dart';
import '../../router/consolidation_schedule.dart';
import '../../services/reminder/reminder_service.dart';
import '../../ui/partner/partner_context_anchor.dart';
import '../../widgets/common/story_art_scope.dart';
import '../../worker/consolidation_assembly.dart';
import '../../worker/remote_assignment_work_identity.dart';
import '../route_probe.dart';
import 'day_close_pipeline_coordinator.dart';

/// 路线 B 快聊遮罩宿主形态。
enum QuickChatHostMode {
  /// 未打开快聊。
  none,

  /// 应用内前台毛玻璃浮层。
  inAppOverlay,

  /// 跨应用透明悬浮 Activity。
  externalTransparent,

  /// 跨应用透明宿主退场过渡态：保持 `HomeShell` 离屏直至原生 `onDestroy` 回执复位，避免闪帧。
  externalDismissing,
}

/// 完整对话页的可见三态（容器侧的真源）。
///
/// ## 为什么是三态而不是一个布尔
///
/// 「完整对话页已经出现」与「完整对话页首帧已提交」不是同一件事：
/// 前者只是路由到了，后者才允许收起悬浮伙伴（契约 `07` §7.3.4 H1）。
/// 合成一个布尔就会出现「先消失再等目标加载」——那正是 H1 明令禁止的观感。
enum FullConversationVisibility {
  /// 完整对话页不在屏（默认态）：没有交接在进行。
  none,

  /// 完整对话页已被路由到、正在出现，但**首帧尚未提交**——
  /// 此刻只允许发起交接，源表面（悬浮伙伴）必须保持可见。
  visiblePendingFirstFrame,

  /// 完整对话页**首帧已提交**——交接可以收口，源表面才允许消失。
  firstFrameCommitted,
}

class AppRuntimeContainer with PartnerLinkLifecycle {
  AppRuntimeContainer._();

  /// 进程内唯一实例。
  static final AppRuntimeContainer instance = AppRuntimeContainer._();

  /// 进程级数据层句柄。
  PartnerDataLayer? _partnerDataLayer;
  @override
  PartnerDataLayer? get partnerDataLayer => _partnerDataLayer;

  /// 数据层切换通知；笔记封面等按资料目录隔离的本机偏好据此重新绑定。
  final ValueNotifier<PartnerDataLayer?> partnerDataLayerNotifier =
      ValueNotifier<PartnerDataLayer?>(null);

  set partnerDataLayer(PartnerDataLayer? value) {
    if (identical(_partnerDataLayer, value)) return;
    StoryArtScope.shared.clear();
    _partnerDataLayer = value;
    partnerDataLayerNotifier.value = value;
    unawaited(startPartnerSync());
  }

  /// 进程级远程会话端口（M0 的接缝，契约 01 §1.2.1）——经由 setter 同步广播给订阅页。
  RemoteSessionPort? _remoteSessionPort;

  /// 远程会话端口的响应式通知（冷启异步装配或重连换实例时通知对话页重绑）。
  final ValueNotifier<RemoteSessionPort?> remoteSessionPortNotifier =
      ValueNotifier<RemoteSessionPort?>(null);

  /// 账号实际更换、登出、配对完成或凭据失效的应用层代次。
  final ValueNotifier<int> remoteAccountRevision = ValueNotifier<int>(0);

  RemoteSessionPort? get remoteSessionPort => _remoteSessionPort;

  set remoteSessionPort(RemoteSessionPort? value) {
    if (identical(_remoteSessionPort, value)) return;
    _remoteSessionPort = value;
    remoteSessionPortNotifier.value = value;
    remoteAccountRevision.value += 1;
    unawaited(startPartnerSync());
  }

  /// 账号页完成真实账号操作后立即让旧范围失效，不等待下一次宿主连接。
  void notifyRemoteAccountChanged() {
    remoteAccountRevision.value += 1;
    unawaited(PartnerLinkLifecycle.stopSync());
  }

  RemoteAssignmentWorkIdentity? _assignmentWorkIdentity;

  /// 派工与看板共用同一已认证连接代次。
  RemoteAssignmentWorkIdentity get assignmentWorkIdentity =>
      _assignmentWorkIdentity ??= RemoteAssignmentWorkIdentity(
        () => remoteSessionPort,
      );

  /// 提醒排程服务（**每进程一份**，`07` §7.8 / `12` §12.4）。
  ReminderService? reminderService;

  /// 在场协调器（契约 `07` §7.5.1）——**私有字段 + 读写器**。
  ///
  /// 为什么不能是裸公有字段：协调器是**冷启异步装配**的
  /// （`lib/app/runtime/presence_bootstrap.dart`），而完整对话页可能早已
  /// 提交首帧。赋值入口必须能补做一次交接，所以状态只能经由 setter 落库。
  PresenceCoordinator? _presenceCoordinator;

  /// 在场协调器的响应式通知（冷启异步装配完成后通知对话页补挂监听）。
  final ValueNotifier<PresenceCoordinator?> presenceCoordinatorNotifier =
      ValueNotifier<PresenceCoordinator?>(null);

  /// 完整对话页的可见三态（容器侧的真源）。
  FullConversationVisibility _fullConversationVisibility =
      FullConversationVisibility.none;

  /// 内层嵌套 Navigator 是否正压着二级页（如 `RemoteWorkbenchPage`/设置二级页）遮住完整对话页。
  bool _innerRouteCovered = false;

  /// 内层嵌套 Navigator 是否正遮挡完整对话页（只读）。
  bool get innerRouteCovered => _innerRouteCovered;

  /// 由 `PartnerConversationPage` 结合 `AppShell.innerRouteObserver` 上报内层遮挡状态。
  void setInnerRouteCovered(bool covered) {
    _innerRouteCovered = covered;
  }

  /// 在场协调器的读口。
  PresenceCoordinator? get presenceCoordinator => _presenceCoordinator;

  /// 在场协调器的写口（**装配完成后补做交接**）。
  ///
  /// `presence_bootstrap` 在冷启异步装配完成之后才把协调器写进容器，
  /// 那一刻完整对话页可能早就提交了首帧。若这里只是存值，
  /// 「首帧已提交」这个事实就没有出口——悬浮伙伴会一直挂在屏幕上与完整页同框。
  /// 所以每次赋值都补做一次 [reconcileFullConversationHandoff]。
  set presenceCoordinator(PresenceCoordinator? value) {
    _presenceCoordinator = value;
    presenceCoordinatorNotifier.value = value;
    unawaited(reconcileFullConversationHandoff());
  }

  /// 完整对话页当前的可见三态（只读）。
  FullConversationVisibility get fullConversationVisibility =>
      _fullConversationVisibility;

  /// 观察运行时（契约 `08` §8.1.1、§8.5.5）。
  ObservationRuntime? observationRuntime;

  /// 观察桥接（Dart 侧）。
  ObserveBridgeImpl? observeBridge;

  /// 观察库句柄（触达侧与观察闭包共用同一实例）。
  ObsDatabase? obsStoreHandle;

  /// 巩固装配（为 null 表示还没跑到装配点）。
  ConsolidationAssembly? consolidationAssembly;

  /// 全应用唯一的单串行日结协调器（合并巩固/画像/巡检/备份，响应设置页换日点变更）。
  DayClosePipelineCoordinator? dayCloseCoordinator;

  /// 巩固配置的常驻可变读取器（谁改谁生效）。
  final MutableConsolidationConfigReader consolidationConfigReader =
      MutableConsolidationConfigReader();

  /// 根 Navigator 的 key。**全进程唯一，`resetForTesting()` 不清**。
  final GlobalKey<NavigatorState> rootNavigatorKey =
      GlobalKey<NavigatorState>();

  /// 审批防抖档位的进程内快照（秒）。
  ///
  /// 防抖层的形参是同步取值函数，设置页写盘后必须
  /// 让正在监听的那一侧**下一次判定就读到新值**，只能靠「写盘即刷新」的同步快照。
  int hostAskDebounceSecondsCache = kPartnerHostAskDebounceDefaultSeconds;

  /// 等待 HomeShell 挂监听的回调（App 冷启动、首帧还没建时用）。
  void Function(String draft)? homeShellDraftListener;

  /// 待投递给 HomeShell 的完整对话草稿（原生侧发起时写入）。
  String? pendingFullConversationDraft;

  /// 待投递给 HomeShell 的完整对话事项引用锚点（由快聊展开或全界面入口写入）。
  PartnerContextAnchor? pendingFullConversationAnchor;

  /// 当前快聊载体状态（V1.6-W1 路线 B）。
  final ValueNotifier<QuickChatHostMode> quickChatMode =
      ValueNotifier<QuickChatHostMode>(QuickChatHostMode.none);

  /// 快聊浮层初始草稿。
  String? quickChatInitialDraft;

  /// 由悬浮气泡点开快聊时注入的只读上下文提示。
  String? quickChatBubbleContext;

  /// 由全界面「问伙伴」点开快聊时挂载的纯引用胶囊锚点。
  PartnerContextAnchor? quickChatContextAnchor;

  /// 打开应用内或跨应用快聊。
  void openQuickChat({
    required bool external,
    String? initialDraft,
    String? contextNote,
    PartnerContextAnchor? contextAnchor,
  }) {
    if (initialDraft != null) {
      quickChatInitialDraft = initialDraft;
    }
    if (contextNote != null && contextNote.trim().isNotEmpty) {
      quickChatBubbleContext = contextNote.trim();
    }
    if (contextAnchor != null) {
      quickChatContextAnchor = contextAnchor;
    }
    quickChatMode.value = external
        ? QuickChatHostMode.externalTransparent
        : QuickChatHostMode.inAppOverlay;
  }

  /// 全界面统一入口：携带事项引用锚点原地浮起毛玻璃快聊（或移交完整对话）。
  void openPartnerWithContext(
    PartnerContextAnchor anchor, {
    bool preferQuickOverlay = true,
    String? initialDraft,
  }) {
    if (preferQuickOverlay) {
      openQuickChat(
        external: false,
        initialDraft: initialDraft,
        contextAnchor: anchor,
      );
      return;
    }
    pendingFullConversationAnchor = anchor;
    if (initialDraft != null && initialDraft.isNotEmpty) {
      pendingFullConversationDraft = initialDraft;
    }
  }

  /// 跨应用透明快聊开始退场：先撤掉快聊卡片但保持 `HomeShell` 离屏，待原生销毁完成再复位。
  void beginExternalQuickChatDismiss() {
    quickChatInitialDraft = null;
    quickChatBubbleContext = null;
    quickChatContextAnchor = null;
    if (quickChatMode.value == QuickChatHostMode.externalTransparent) {
      quickChatMode.value = QuickChatHostMode.externalDismissing;
    }
  }

  /// 收起快聊遮罩并清临时草稿，并立即恢复协调器的快聊在场态。
  void closeQuickChat() {
    quickChatInitialDraft = null;
    quickChatBubbleContext = null;
    quickChatContextAnchor = null;
    if (quickChatMode.value != QuickChatHostMode.none) {
      quickChatMode.value = QuickChatHostMode.none;
    }
    unawaited(
      presenceCoordinator?.setQuickOverlayVisible(false) ??
          Future<void>.value(),
    );
  }

  /// 由 HomeShell 在 initState 调：登记监听并取走暂存草稿。
  void attachHomeShellDraftListener(void Function(String draft) listener) {
    homeShellDraftListener = listener;
    final String? pending = pendingFullConversationDraft;
    if (pending == null) return;
    pendingFullConversationDraft = null;
    listener(pending);
  }

  /// 由 HomeShell 在 dispose 调：注销监听。
  void detachHomeShellDraftListener() {
    homeShellDraftListener = null;
  }

  /// 从偏好重读审批防抖档位。盘上没有可用值时回到默认档位。
  Future<void> refreshHostAskDebounceSecondsFromPrefs() async {
    try {
      final int? value = await PartnerControlPrefsStore()
          .readHostAskDebounceSeconds();
      hostAskDebounceSecondsCache =
          value ?? kPartnerHostAskDebounceDefaultSeconds;
    } catch (error) {
      AppLogger.instance.w(
        '审批防抖档位读取失败 type=${error.runtimeType}',
        tag: LogTag.worker,
      );
    }
  }

  /// 完整对话页**开始出现**（两段式交接的第一段）。
  ///
  /// 只把状态推到 [FullConversationVisibility.visiblePendingFirstFrame]：
  /// 此时只允许**发起**交接，悬浮伙伴必须还在（契约 `07` §7.3.4 H1）。
  ///
  /// 幂等：已经是 [FullConversationVisibility.firstFrameCommitted] 时**不回退**——
  /// 首帧一旦提交就再也回不去，回退会让交接门控重新变成「未就绪」。
  Future<void> markFullConversationVisible() async {
    if (_fullConversationVisibility !=
        FullConversationVisibility.firstFrameCommitted) {
      _fullConversationVisibility =
          FullConversationVisibility.visiblePendingFirstFrame;
    }
    await reconcileFullConversationHandoff();
  }

  /// 完整对话页**首帧已提交**（两段式交接的放行条件）。
  ///
  /// 到这一步才允许收起悬浮伙伴；在此之前源表面必须保持可见。
  Future<void> markFullConversationFirstFrameCommitted() async {
    _fullConversationVisibility =
        FullConversationVisibility.firstFrameCommitted;
    await reconcileFullConversationHandoff();
  }

  /// 完整对话页**不在屏**（离开对话页 / 壳被销毁）。
  ///
  /// 状态归零，并让协调器把悬浮伙伴还回来。
  /// **不下发无谓的通道调用**：协调器既没有完整页可见、也没有进行中的交接时，
  /// [PresenceCoordinator.endHandoffFromFullPage] 只会重复写一次同样的期望值。
  Future<void> resetFullConversationVisibility() async {
    _fullConversationVisibility = FullConversationVisibility.none;
    _innerRouteCovered = false;
    final PresenceCoordinator? coordinator = _presenceCoordinator;
    if (coordinator == null) return;
    if (!coordinator.fullPageVisible && coordinator.handoff == null) return;
    await coordinator.endHandoffFromFullPage();
  }

  /// 应用退到后台时释放对桌面悬浮伙伴的完整页抑制，保留可见度状态以便回前台自动恢复。
  ///
  /// 同时收干净朗读：退后台停播、清挂起、复位输入闸门。少了这一步，回到前台
  /// 时可能出现「页面已经不在，声音自己又响起来」——播放轨还活着，而挂起条
  /// 等到抑制解除就被补播了。
  Future<void> onAppBackgrounded() async {
    TtsInputGate.shared.resetAll(reason: 'appBackgrounded');
    unawaited(TtsReadAloudController.shared.stopForLifecycle());
    final PresenceCoordinator? coordinator = _presenceCoordinator;
    if (coordinator == null) return;
    if (!coordinator.fullPageVisible && coordinator.handoff == null) return;
    try {
      await coordinator.endHandoffFromFullPage();
    } catch (error) {
      AppLogger.instance.w(
        '后台释放完整对话页浮窗抑制失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
  }

  /// 按当前三态补做在场交接（**幂等的唯一出口**）。
  ///
  /// ## 为什么要「补做」
  ///
  /// 协调器是冷启异步装配的，而对话页的首帧可能在它装配完成之前就提交了。
  /// 那时页面侧的交接调用落空——悬浮伙伴与完整页同框（契约 `07` §7.3.1
  /// 明令禁止的「同屏两个伙伴」）。协调器到位后必须补一次。
  ///
  /// ## 什么时候**不**补
  ///
  /// - 应用不在前台：这时收起悬浮伙伴等于把伙伴藏到后台去；
  /// - 当前路由不是对话页：完整页不是在场表面，交接没有意义；
  /// - 协调器已经认定完整页可见：重复上报会撞上**已完成**交接的门控，
  ///   被判成「门控拒绝」并留下一条误导性告警。
  Future<void> reconcileFullConversationHandoff() async {
    try {
      final PresenceCoordinator? coordinator = _presenceCoordinator;
      if (coordinator == null) return;
      final FullConversationVisibility visibility = _fullConversationVisibility;
      if (visibility == FullConversationVisibility.none) return;
      final AppLifecycleState? lifecycle = _currentLifecycleState();
      if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
      final String? route = routeProbeState.currentRoute;
      if (route != null && route != 'conversation') return;
      if (_innerRouteCovered || routeProbeState.canPop) return;
      if (visibility == FullConversationVisibility.visiblePendingFirstFrame) {
        if (coordinator.fullPageVisible) return;
        await coordinator.beginHandoffToFullPage();
        return;
      }
      if (coordinator.fullPageVisible) return;
      // 首帧已提交 = 交接放行条件已满足：**跳过交接门控**直接放行。
      //
      // 走到这里的前提是本容器知道「首帧真的画完了」（页面侧在
      // `SchedulerBinding.instance.endOfFrame` 之后才调
      // [markFullConversationFirstFrameCommitted]）。此时协调器可能刚装配好、
      // 手上没有任何进行中的交接，[PresenceCoordinator.reportFullPageFirstFrame]
      // 会按「无交接即目标未就绪」拒绝——那样补做永远做不成。
      await coordinator.completeHandoffFromCommittedFirstFrame();
    } catch (error) {
      // 交接失败不该拖垮页面：只记日志，不外抛。
      AppLogger.instance.w(
        '完整对话页交接协调失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
  }

  /// 当前应用生命周期（**绑定未初始化时按「无限制」处理**）。
  ///
  /// 纯单元测试环境里 [WidgetsBinding] 尚未初始化，直接取会抛；
  /// 那时没有「后台」这回事，按允许交接处理即可。
  AppLifecycleState? _currentLifecycleState() {
    try {
      return WidgetsBinding.instance.lifecycleState;
    } catch (_) {
      return null;
    }
  }

  /// 清空全部状态（测试用；生产代码不得调用）。
  ///
  /// 两个 `final` 字段不动：`rootNavigatorKey` 保持同一实例，
  /// `consolidationConfigReader` 也保持同一实例。
  @visibleForTesting
  void resetForTesting() {
    partnerDataLayer = null;
    _partnerDataLayer = null;
    partnerDataLayerNotifier.value = null;
    unawaited(PartnerLinkLifecycle.stopSync());
    _remoteSessionPort = null;
    remoteSessionPortNotifier.value = null;
    _assignmentWorkIdentity = null;
    reminderService = null;
    _presenceCoordinator = null;
    presenceCoordinatorNotifier.value = null;
    _fullConversationVisibility = FullConversationVisibility.none;
    _innerRouteCovered = false;
    observationRuntime = null;
    observeBridge = null;
    obsStoreHandle = null;
    consolidationAssembly = null;
    hostAskDebounceSecondsCache = kPartnerHostAskDebounceDefaultSeconds;
    homeShellDraftListener = null;
    pendingFullConversationDraft = null;
    pendingFullConversationAnchor = null;
    quickChatInitialDraft = null;
    quickChatBubbleContext = null;
    quickChatContextAnchor = null;
    quickChatMode.value = QuickChatHostMode.none;
  }
}
