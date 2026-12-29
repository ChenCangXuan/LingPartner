/// 远控工作台状态协调器：连接、主机与抽屉快照、重连窗口、回执与展示格式化。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;
import 'package:flutter/widgets.dart'
    show AppLifecycleState, ChangeNotifier, ValueNotifier, WidgetsBinding;

import '../../../app/runtime/app_runtime_container.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/host_session_mirror_store.dart';
import '../../../core/tts/tts_read_aloud_controller.dart';
import '../../../core/tts/tts_models.dart';
import '../../../core/tts/tts_settings_store.dart';
import '../../../present/partner_notification_center.dart';
import '../../../present/report_inbox_feed.dart';
import '../../../remote/host_link.dart';
import '../../../remote/relay_models.dart';
import '../../../remote/remote_session_cache.dart';
import '../../../remote/remote_session_port.dart';
import '../../../remote/remote_storage_scope.dart';
import '../../../remote/remote_session_transcript.dart';
import '../../../ui/partner/partner_read_aloud_action.dart';
import '../drawer/remote_drawer_source.dart';
import '../remote_workbench_models.dart';
import 'remote_last_model_store.dart';
import 'remote_new_session_draft_view.dart';
import 'remote_workbench_composer_coordinator.dart';
import 'remote_workbench_pickers.dart' show buildRemoteDebugTranscript;

part 'remote_workbench_archived.dart';
part 'remote_workbench_drawer_coordinator.dart';
part 'remote_workbench_read_aloud.dart';
part 'remote_workbench_session_stream.dart';
part 'remote_viewing_mark.dart';
part 'remote_workbench_model_state.dart';
part 'remote_workbench_message_actions.dart';
part 'remote_workbench_send_receipt_ops.dart';

/// 远控工作台未发送新会话草稿态的本地保留键（不对应电脑端真实会话）。
const String kRemoteNewSessionDraftKey = '__new_session__';

/// 远控工作台核心状态协调器，供薄壳页面监听重建。
class RemoteWorkbenchController extends ChangeNotifier {
  RemoteWorkbenchController({
    required this.initialSessionId,
    required this.injectedGateway,
    required this.portProvider,
    this.onMissionUserAction,
    RemoteLastModelStore? lastModelStore,
  }) : _lastModelStore = lastModelStore ?? RemoteLastModelStore() {
    composer = RemoteWorkbenchComposerCoordinator(
      gatewayProvider: () => _gateway,
      activeSessionIdProvider: () => _activeSessionId,
      transcriptProvider: () => _transcript,
      drawerProvider: () => _drawer,
      readOnlyReasonProvider: () => readOnlyReason,
      sessionRowLookup: sessionRow,
      onSetSendReceipt: (RemoteFailureReceipt receipt) {
        _receipts[receipt.slot] = receipt;
        _notify();
      },
      onClearSendReceipt: () {
        _receipts.remove(RemoteFailureSlot.send);
      },
      onChanged: _notify,
      currentSessionTitleProvider: currentSessionTitle,
      replyVersions: replyVersions,
      onSwitchVersionSession: openSession,
      onRecordMissionAction: emitMissionUserAction,
    );
  }

  /// 连接换代后的重建节流间隔：给端口换代与账本回收留出完成时间。
  static const Duration _kRebuildDelay = Duration(milliseconds: 400);

  final String? initialSessionId;
  final RemoteWorkbenchGateway? injectedGateway;
  final RemoteSessionPort? Function()? portProvider;

  /// 用户在远控工作台执行查看/发消息/审批/答提问/停止时的水位线同步钩子。
  final RemoteMissionUserActionCallback? onMissionUserAction;

  String? _lastViewedAckKey;

  late final RemoteWorkbenchComposerCoordinator composer;

  /// 会话事件落地后通知详情页刷新（详情页据此在 300ms 内重建轨迹与改动）。
  final ValueNotifier<int> transcriptRevision = ValueNotifier<int>(0);

  /// 原地多版本回复注册表（`< 1 / N >` 版本切换）。
  final RemoteReplyVersionRegistry replyVersions = RemoteReplyVersionRegistry();

  RemoteWorkbenchGateway? _gateway;
  StreamSubscription<HostLinkState>? _linkSub;
  StreamSubscription<DshEvent>? _sessionSub;

  HostLinkState _linkState = HostLinkState.idle;
  String _transportPath = '';
  RemoteNetworkStatus? _networkStatus;

  List<RemoteHost> _hosts = const <RemoteHost>[];
  RemoteDrawerSnapshot _drawer = RemoteDrawerSnapshot.empty;
  RemoteDrawerSource? _drawerOwner;
  RemoteDrawerSnapshot? _drawerReadout;
  RemoteDrawerSource? _drawerReadoutOwner;
  int _drawerRequest = 0;
  int _drawerPublished = 0;
  bool _connecting = false;

  String? _activeSessionId;
  bool _composingNewSession = false;
  Future<String>? _creatingNewSession;
  String? _lastConnectedHostId;
  String? _mirrorParentSessionId;
  String? _mirrorParentSessionTitle;
  ChatTranscript _transcript = ChatTranscript();

  /// 后台任务入口徽标：电脑端上报的运行中任务数；未读到列表时为 null（不显示徽标）。
  int? _liveJobCount;
  StreamSubscription<List<JobInfo>>? _jobBadgeSub;
  String? _jobBadgeSessionId;
  final Set<String> _unsettledJobIds = <String>{};
  Map<String, MessageFeedback> _feedbackByMessageId =
      <String, MessageFeedback>{};
  bool _loadingMore = false;
  String? _bannerError;

  RemoteSessionTranscript? _screen;
  RemoteStreamPhase? _streamPhase;
  String? _streamDetail;
  bool _streamRetryable = true;

  /// 首屏已先绘 SQLite 缓存、尚未收到首帧在线快照时为真。
  bool _awaitingLiveSnapshot = false;

  /// 静默追尾线开关：目标会话的增量尚未合入时为真。
  bool _streamChasing = false;

  /// 追尾线归属会话；旧会话的晚到回调不得点亮或熄灭新会话的进度线。
  String? _chasingSessionId;

  /// 空闲缓存会话无新事件时的追尾线收敛兜底定时器。
  Timer? _chaseTimeout;

  /// 淡出动画结束前保留构件，结束后撤掉占位，避免常驻 2dp 空档。
  bool _chaseLineMounted = false;
  String? _gapNotice;
  final Map<RemoteFailureSlot, RemoteFailureReceipt> _receipts =
      <RemoteFailureSlot, RemoteFailureReceipt>{};
  String? _readOnlyReason;

  /// 连接换代后重建当前会话流的定时器（单次、可取消）。
  Timer? _rebuildStreamTimer;

  /// 流式增量合并刷新的待触发定时器（单次、可取消）。
  Timer? _streamNotifyTimer;

  /// 本机持久化的「这台电脑上次选用的模型」。
  final RemoteLastModelStore _lastModelStore;

  /// 电脑端模型目录缓存：连接就绪时预拉，换电脑或换网关即作废。
  ModelCatalog? _modelCatalog;
  _ModelLink? _modelLink;
  Future<ModelCatalog?>? _catalogRequest;
  int _modelScope = 0;
  // 同会话串行发往电脑；排队时先展示最后一次点击，回滚仍以已确认的值为准。
  final Map<String, Future<void>> _modelChanges = {};
  final Map<String, ModelSelection> _queuedModels = {};

  /// 未发送新建草稿的结构化配置（工作区 / 新目录 / 权限档位），与权限档位目录缓存。
  RemoteNewSessionDraftConfig _newSessionDraftConfig =
      const RemoteNewSessionDraftConfig();
  RemotePermissionCatalog? _permissionCatalog;
  RemoteWorkbenchGateway? _permissionCatalogGateway;
  bool _permissionCatalogLoading = false;

  /// 真实会话点击切换后的乐观/已确认模型覆盖（按会话 id）。
  final Map<String, ModelSelection> _sessionModelOverrides =
      <String, ModelSelection>{};

  /// 未发送草稿态下用户显式选择的模型。
  ModelSelection? _draftModelSelection;

  /// 按电脑 id 记住的最近一次选用或确认的模型（内存副本）。
  final Map<String, ModelSelection> _lastUsedModelByHost =
      <String, ModelSelection>{};

  /// 进草稿态之前那条会话的模型，作为最后一级兜底。
  ModelSelection? _previousSessionModel;

  /// 单调递增的打开代际（防并发 `openSession` 重入竞态：旧代异步回调一律作废）。
  int _openEpoch = 0;

  final _RemoteViewingMark _view = _RemoteViewingMark();
  bool _disposed = false;

  /// 自动朗读去重集合：缓存回填不进这里。
  final Set<String> _spokenRemoteSources = <String>{};
  int? _liveReadAloudSeq;
  int? _liveReadAloudTurn;

  String? get activeSidForTts => _activeSessionId;
  ChatTranscript get transcriptForTts => _transcript;
  int? get ttsSeq => _liveReadAloudSeq;
  int? get ttsTurn => _liveReadAloudTurn;

  void setTtsAnchor(int? seq, int? turn) {
    _liveReadAloudSeq = seq;
    _liveReadAloudTurn = turn;
  }

  bool markTtsSpoken(String sourceId) =>
      _spokenRemoteSources.add(sourceId);

  RemoteWorkbenchGateway? get gateway => _gateway;
  HostLinkState get linkState => _linkState;
  String get transportPath => _transportPath;
  RemoteNetworkStatus? get networkStatus => _networkStatus;
  List<RemoteHost> get hosts => _hosts;
  RemoteDrawerSource? get currentDrawerSource => remoteDrawerSource(_gateway);
  RemoteDrawerSnapshot get drawer {
    final source = currentDrawerSource;
    if (source == null) return RemoteDrawerSnapshot.empty;
    if (_drawerReadoutOwner == source) return _drawerReadout!;
    return _drawerOwner == source ? _drawer : RemoteDrawerSnapshot.empty;
  }
  bool get connecting => _connecting;
  String? get activeSessionId => _activeSessionId;
  bool get isComposingNewSession => _composingNewSession;
  ChatTranscript get transcript => _transcript;
  int? get liveJobCount => _liveJobCount;
  Map<String, MessageFeedback> get feedbackByMessageId => _feedbackByMessageId;
  bool get loadingMore => _loadingMore;
  String? get bannerError => _bannerError;
  RemoteStreamPhase? get streamPhase => _streamPhase;
  String? get streamDetail => _streamDetail;
  bool get awaitingLiveSnapshot => _awaitingLiveSnapshot;
  bool get streamChasing => _streamChasing;
  bool get chaseLineMounted => _chaseLineMounted;
  String? get gapNotice => _gapNotice;
  Map<RemoteFailureSlot, RemoteFailureReceipt> get receipts => _receipts;

  RemoteStreamBudgetGateway? get budget =>
      _gateway is RemoteStreamBudgetGateway
      ? _gateway as RemoteStreamBudgetGateway
      : null;


  /// 向外发射远控工作台用户处理事实（`origin: 'remote_workbench'`）。
  void emitMissionUserAction(
    String sessionId,
    RemoteMissionActionKind action,
  ) {
    if (_disposed) return;
    final RemoteMissionUserActionCallback? cb =
        onMissionUserAction ?? RemoteMissionUserActionBridge.defaultHandler;
    if (cb == null || sessionId.trim().isEmpty) return;
    final int seq = latestTranscriptSeq();
    if (action == RemoteMissionActionKind.view) {
      final String key = '$sessionId:$seq';
      if (_lastViewedAckKey == key) return;
      _lastViewedAckKey = key;
    }
    cb(
      RemoteMissionUserAction(
        sessionId: sessionId,
        uptoReportSeq: seq,
        action: action,
        at: DateTime.now(),
      ),
    );
  }

  int _peerRevision = 0;
  bool _mayOpenInitial = true;
  void _forgetPeer() {
    _peerRevision++;
    _mayOpenInitial = false;
    _resetSessionState();
    _feedbackByMessageId.clear();
    _sessionModelOverrides.clear();
    _drawer = RemoteDrawerSnapshot.empty;
    _drawerOwner = null;
    _drawerReadout = null;
    _drawerReadoutOwner = null;
    _drawerRequest++;
    _drawerPublished++;
    _networkStatus = null;
    _transportPath = '';
    _hosts = const [];
    _lastViewedAckKey = null;
    _bannerError = null;
    _connecting = false;
    replyVersions.clear();
    composer.clearEchoes();
    composer.resetPresets();
    composer.discardStagedBytes();
  }

  void initGateway() {
    final old = _gateway;
    _linkSub?.cancel();
    if (injectedGateway != null) {
      _gateway = injectedGateway;
    } else {
      final RemoteSessionPort? port =
          portProvider == null ? AppRuntimeContainer.instance.remoteSessionPort : portProvider!();
      _gateway = port == null ? null : DshRemoteWorkbenchGateway(port);
    }
    final RemoteWorkbenchGateway? gw = _gateway;
    if (old != null && !identical(old,gw) &&
        !(old is DshRemoteWorkbenchGateway && gw is DshRemoteWorkbenchGateway && identical(old.port,gw.port))) {
      _forgetPeer();
    }
    composer.resetPresets();
    resetCatalogCaches();
    _cancelStreamNotify();
    _linkState = gw?.linkState ?? HostLinkState.idle;
    _transportPath =
        _linkState == HostLinkState.connected && gw?.isConnected == true
        ? gw?.transportPath ?? ''
        : '';
    _lastConnectedHostId = gw?.activeHostId;
    _linkSub = gw?.linkStates.listen((state) {
      if (identical(_gateway,gw)) _onLinkStateChanged(state);
    });
    _setWarmerForegroundInteracting(true);
    if (old != null) _notify();
  }

  void _setWarmerForegroundInteracting(bool interacting) {
    final RemoteSessionPort? port =
        portProvider == null ? AppRuntimeContainer.instance.remoteSessionPort : portProvider!();
    port?.backgroundWarmer.setForegroundInteracting(interacting);
  }

  void handleAppLifecycleState(AppLifecycleState state) {
    _view.paused = state != AppLifecycleState.resumed;
    _syncViewing();
    if (state == AppLifecycleState.resumed) {
      _setWarmerForegroundInteracting(true);
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _setWarmerForegroundInteracting(false);
      unawaited(composer.flushDrafts()); // 切后台立刻写盘：进程可能就此被冻结
    }
  }

  void _onLinkStateChanged(HostLinkState state) {
    if (_disposed) return;
    final RemoteWorkbenchGateway? gw = _gateway;
    final bool wasLiveConnected = _linkState == HostLinkState.connected;
    final bool becameConnected =
        !wasLiveConnected && state == HostLinkState.connected;
    _linkState = state;
    _syncModelScope();
    // 与页面的断线占位判断一致，重连后由新绑定的内容重新取得查看权。
    if (gw?.isConnected != true) _view.clear();
    final bool live =
        state == HostLinkState.connected && gw?.isConnected == true;
    _transportPath = live ? gw?.transportPath ?? '' : '';
    if (!live || !wasLiveConnected) _networkStatus = null;
    if (state == HostLinkState.connected) {
      _readOnlyReason = null;
      if (_streamPhase == RemoteStreamPhase.reconnecting ||
          _streamPhase == RemoteStreamPhase.offlineCache) {
        _streamPhase = null;
      }
    } else if (state == HostLinkState.reconnecting &&
        _activeSessionId != null) {
      _streamPhase = RemoteStreamPhase.reconnecting;
      if ((_screen?.items.isNotEmpty ?? false) ||
          _transcript.items.isNotEmpty) {
        _readOnlyReason = '离线，恢复后可发送';
      }
    } else if ((_screen?.items.isNotEmpty ?? false) ||
        _transcript.items.isNotEmpty) {
      _readOnlyReason = '离线，恢复后可发送';
      _streamPhase = RemoteStreamPhase.offlineCache;
    }
    _notify();
    if (becameConnected) {
      final String? nextHostId = gw?.activeHostId;
      final bool hostChanged =
          _lastConnectedHostId != null &&
          nextHostId != null &&
          _lastConnectedHostId != nextHostId;
      if (nextHostId != null && nextHostId.isNotEmpty) {
        _lastConnectedHostId = nextHostId;
      }
      if (hostChanged) {
        _forgetPeer();
        _notify();
      } else if (_activeSessionId != null) {
        // 同宿主断线重连：保留当前会话画面与转录不闪空，静默重建跟随流追平增量。
        _reconnectActiveSessionInPlace(_activeSessionId!);
      }
      unawaited(refreshDrawerAndNetwork(selectInitial: hostChanged));
      unawaited(composer.ensureAgentPresets());
      // 连上就补做上次没删完的清理：断网、重启、电脑忙都能在这里接上。
      unawaited(composer.cleanup.retryPending());
      // 连接就绪即预热模型目录：点模型胶囊时秒开，不必每次先等一次往返。
      unawaited(ensureModelCatalog());
      unawaited(ensurePermissionCatalog());
      unawaited(_hydrateLastModels());
    }
  }

  void _resetSessionState() {
    unawaited(TtsReadAloudController.shared.stopForLifecycle());
    _spokenRemoteSources.clear();
    _liveReadAloudSeq = null;
    _liveReadAloudTurn = null;
    _openEpoch++;
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = null;
    _cancelStreamNotify();
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    unawaited(_sessionSub?.cancel());
    _sessionSub = null;
    unawaited(_jobBadgeSub?.cancel());
    _jobBadgeSub = null;
    _jobBadgeSessionId = null;
    _liveJobCount = null;
    _unsettledJobIds.clear();
    _activeSessionId = null;
    _composingNewSession = false;
    _creatingNewSession = null;
    _mirrorParentSessionId = null;
    _mirrorParentSessionTitle = null;
    _view.clear();
    _transcript = ChatTranscript();
    _screen = null;
    _streamPhase = null;
    _streamDetail = null;
    _streamRetryable = true;
    _awaitingLiveSnapshot = false;
    _streamChasing = false;
    _chasingSessionId = null;
    _chaseLineMounted = false;
    _receipts.clear();
    _gapNotice = null;
    _loadingMore = false;
    _readOnlyReason = null;
    // 换电脑后上一台的模型记忆不能沿用：目录与覆盖一律作废，本机记忆按电脑分账保留。
    resetCatalogCaches();
  }

  void applyDebugState(RemoteWorkbenchDebugState dbg) {
    _streamPhase = dbg.phase;
    _streamDetail = dbg.detail;
    _readOnlyReason = dbg.readOnlyReason;
    _gapNotice = dbg.gapNotice;
    if (dbg.receipt != null) {
      _receipts[dbg.receipt!.slot] = dbg.receipt!;
    }
    if (dbg.hasContent) {
      _transcript = buildRemoteDebugTranscript();
    }
    _notify();
  }

  void flushReconnectWindow() {
    final void Function()? single = ReportInboxFeed.shared?.onReconnectWindow;
    if (single != null) {
      single();
      return;
    }
    final Set<String>? keys =
        AppRuntimeContainer.instance.partnerDataLayer?.personaKeys;
    if (keys == null) return;
    for (final String key in keys) {
      ReportInboxFeed.forPersona(key)?.onReconnectWindow?.call();
    }
  }

  Future<void> bootstrap() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    final revision = _peerRevision;
    unawaited(_hydrateLastModels());
    try {
      final List<RemoteHost> hosts = await gw.listHosts().catchError(
        (Object _) => const <RemoteHost>[],
      );
      if (!_disposed && revision == _peerRevision && identical(gw,_gateway)) {
        _hosts = hosts;
        _notify();
      }
    } on Object {
      // 忽略首次读取电脑列表失败，仍允许手动连接。
    }

    if (_disposed || revision != _peerRevision || !identical(gw,_gateway)) return;
    if (gw.isConnected) {
      await refreshDrawerAndNetwork(selectInitial: true);
      unawaited(ensureModelCatalog());
      unawaited(ensurePermissionCatalog());
    }
  }

  Future<void> connectConfigured() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || _connecting) return;
    _connecting = true;
    _bannerError = null;
    _notify();
    try {
      await gw.connectConfiguredHost();
      if (_disposed) return;
      _connecting = false;
      _linkState = gw.linkState;
      _transportPath = gw.isConnected ? gw.transportPath : '';
      _networkStatus = null;
      _notify();
      await refreshDrawerAndNetwork(selectInitial: true);
    } on HostLinkError catch (e) {
      if (_disposed) return;
      _connecting = false;
      _bannerError = e.message;
      _notify();
    } on Object {
      if (_disposed) return;
      _connecting = false;
      _bannerError = '暂时连不上电脑，请前往连接管理核对账号或网络';
      _notify();
    }
  }

  Future<void> refreshDrawerAndNetwork({bool selectInitial = false}) =>
      _refreshDrawerAndNetwork(selectInitial: selectInitial);

  Future<void> switchHost(RemoteHost host) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    _connecting = true;
    _bannerError = null;
    _notify();
    try {
      await gw.connectHost(host);
      if (_disposed) return;
      _connecting = false;
      if (_lastConnectedHostId != host.id) _forgetPeer();
      _lastConnectedHostId = host.id;
      _linkState = gw.linkState;
      _transportPath = gw.isConnected ? gw.transportPath : '';
      _networkStatus = null;
      _notify();
      await refreshDrawerAndNetwork(selectInitial: true);
      unawaited(ensureModelCatalog());
      unawaited(ensurePermissionCatalog());
    } on Object {
      if (_disposed) return;
      _connecting = false;
      _bannerError = '切换到「${host.name}」失败，请确认对方在线';
      _notify();
    }
  }

  Future<bool> toggleFeedback(String messageId, FeedbackRating rating) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    final String? sid = _activeSessionId;
    if (gw == null || sid == null) return true;
    final MessageFeedback? existing = _feedbackByMessageId[messageId];
    try {
      if (existing != null && existing.rating == rating) {
        await gw.deleteMessageFeedback(
          sid,
          messageId,
          ifVersion: existing.version,
        );
        if (_disposed) return true;
        _feedbackByMessageId.remove(messageId);
        _notify();
      } else {
        final MessageFeedback saved = await gw.putMessageFeedback(
          sid,
          messageId,
          rating,
          ifVersion: existing?.version,
        );
        if (_disposed) return true;
        _feedbackByMessageId[messageId] = saved;
        _notify();
      }
      return true;
    } on Object {
      return false;
    }
  }

  Future<String?> forkFromSeq(int seq) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    final String? sid = _activeSessionId;
    if (gw == null || sid == null) return null;
    final String forkedId = await gw.forkSession(sid, atSeq: seq);
    return forkedId;
  }

  void updateHosts(List<RemoteHost> hosts) {
    if (_disposed) return;
    _hosts = hosts;
    _notify();
  }

  void updateNetworkStatus(RemoteNetworkStatus next) {
    if (_disposed) return;
    final RemoteWorkbenchGateway? gw = _gateway;
    final bool live =
        _linkState == HostLinkState.connected && gw?.isConnected == true;
    _networkStatus = next;
    _transportPath = live ? next.path?.name ?? gw?.transportPath ?? '' : '';
    _notify();
  }

  void updateDrawerSnapshot(
    RemoteDrawerSnapshot snapshot, {
    required RemoteDrawerSource source,
    bool fromDrawer = false,
  }) {
    if (_disposed || source != currentDrawerSource) return;
    _drawerPublished++;
    _drawer = snapshot;
    _drawerOwner = source;
    if (fromDrawer) {
      _drawerReadout = snapshot;
      _drawerReadoutOwner = source;
    }
    _notify();
  }

  void markStopping() {
    if (_disposed) return;
    _streamPhase = RemoteStreamPhase.stopping;
    _notify();
  }

  void recordUploadFailure(Object error) {
    if (_disposed) return;
    _receipts[RemoteFailureSlot.upload] = RemoteFailureReceipt(
      slot: RemoteFailureSlot.upload,
      text: '文件没传上去，${formatRemoteStreamFailure(error)}',
      retryable: true,
    );
    _notify();
  }

  RemoteSessionSummary? sessionRow(String sessionId) {
    for (final RemoteSessionSummary row in _drawer.entries) {
      if (row.sessionId == sessionId) return row;
    }
    return null;
  }

  String currentSessionTitle() {
    if (_activeSessionId == null && _composingNewSession) return '新会话';
    final String? t = _transcript.title?.trim();
    if (t != null && t.isNotEmpty) return t;
    final String? sid = _activeSessionId;
    if (sid == null) return '电脑工作台';
    for (final SessionSummary s in _drawer.sessions) {
      if (s.sessionId == sid && s.title != null && s.title!.trim().isNotEmpty) {
        return s.title!.trim();
      }
    }
    final int len = sid.length < 8 ? sid.length : 8;
    return '会话 ${sid.substring(0, len)}';
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(TtsReadAloudController.shared.stopForLifecycle());
    _openEpoch++;
    _setWarmerForegroundInteracting(false);
    _view.clear();
    _chaseTimeout?.cancel();
    _linkSub?.cancel();
    unawaited(_sessionSub?.cancel());
    unawaited(_jobBadgeSub?.cancel());
    _jobBadgeSessionId = null;
    _unsettledJobIds.clear();
    flushReconnectWindow();
    composer.dispose();
    _rebuildStreamTimer?.cancel();
    _cancelStreamNotify();
    transcriptRevision.dispose();
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}
