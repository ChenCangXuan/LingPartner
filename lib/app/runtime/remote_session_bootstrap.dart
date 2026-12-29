/// 远程宿主会话的装配与重建（W5-1 第 3 笔 3c / 3e 从 `lib/main.dart` 下沉）。
///
/// 本文件持有端口重建链、链路健康桥、全局审批桥、宿主观察器的公开出口，
/// 以及观察器 / 兜底归还 / 巡检三件的挂与摘（3e 从入口文件就地迁入）。
/// 状态一律落在 [AppRuntimeContainer] 与 `prefs_watchers.dart` 的访问器上，
/// 本文件不持第二份；容器只持状态，装配逻辑不进容器。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart'
    show DshClient, SessionLogEvent, SessionSummary;
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteHostSession, RemoteTunnelCarrier;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../core/config/keystore_secret_store.dart';
import '../../core/logging/app_logger.dart';
import '../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../data/db/databases.dart' show PartnerDatabase, WorkerAssignmentRow;
import '../../data/db/worker_assignment_store.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/db/partner_told_store.dart';
import '../../data/partner_data_layer.dart';
import '../../present/host_link_health_bridge.dart';
import '../../present/report_inbox_feed.dart';
import '../../present/steward_turn_gate.dart';
import '../../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../../remote/remote.dart';
import '../../router/attention_inbox.dart';
import '../../router/conversation_runner.dart' show PartnerConversationRunner;
import '../../router/event_batch.dart' show AttentionKind;
import '../../worker/host_ask_debounce.dart' show HostAskDebounce;
import '../../worker/host_session_observer.dart';
import '../../worker/host_session_view.dart';
import '../../worker/host_workspace_sync.dart';
import '../../worker/dsh_execution_port.dart' show DshExecutionPort;
import '../../worker/mission_board/mission_ack_sync.dart';
import '../../worker/partner_workspace_store.dart';
import '../../worker/phone/phone_worker_assembly.dart' show PhoneWorkerRuntime;
import '../../worker/report_ingest.dart'
    show IngestResult, ReportIngest, reportCursorKey;
import '../../worker/startup_reconcile.dart';
import '../../worker/stopped_unreported_tracker.dart';
import '../../worker/workspace_digest.dart' show WorkspaceDigestCache;
import 'app_runtime_container.dart';
import 'attention_feeds.dart' as attention_feeds;
import 'host_ask_authority.dart' show HostAskAuthority;
import 'lightweight_runner.dart' as lightweight_runner;
import 'memory_reads.dart' as memory_reads;
import 'prefs_watchers.dart' as prefs_watchers;

part 'remote_session_partner_sync.dart';

/// 进程级链路健康桥：端口重建 / 清空配置时必须先摘再挂。
HostLinkHealthBridge? _hostLinkHealthBridge;

/// 进程级建连监听：无论启动建连还是用户在运行中配对后再连，连上即补齐报告回收与审批桥。
StreamSubscription<HostLinkState>? _hostConnectSub;
StreamSubscription<PartnerCapabilities>? _partnerCapabilitiesSub;
DshClient? _wiredConnectedClient;
RemoteHostSession? _wiredHostSession;
Timer? _backgroundWarmTimer;

/// 进程级工作区同步：连上宿主就拉一份盘点，断开即停（契约 05 §5.1.6）。
HostWorkspaceSync? _hostWorkspaceSync;

RemoteHostSession? _hostSessionOf(DshClient client) {
  final Object carrier = client.carrier;
  return carrier is RemoteTunnelCarrier ? carrier.session : null;
}

void _stopBackgroundWarmerTimer() {
  _backgroundWarmTimer?.cancel();
  _backgroundWarmTimer = null;
}

void _scheduleBackgroundWarmOnce(RemoteSessionPort? port) {
  _stopBackgroundWarmerTimer();
  if (port == null || port.cache == null) return;
  _backgroundWarmTimer = Timer(const Duration(seconds: 4), () {
    _backgroundWarmTimer = null;
    unawaited(runConnectedIdleBackgroundWarm(port));
  });
}

/// 在已连接空闲态执行一轮受控后台会话缓存预热（`BackgroundWarmer.warmOnce`）。
///
/// 仅在连接健康、存在本地缓存且弱网/前台门控未暂停时，取近期活跃顶层会话做单飞预热。
Future<int> runConnectedIdleBackgroundWarm(
  RemoteSessionPort port, {
  String? excludeSessionId,
}) async {
  final RemoteSessionCache? cache = port.cache;
  final DshClient? live = port.client;
  if (cache == null || live == null || port.state != HostLinkState.connected) {
    return 0;
  }
  final scope = port.storageScope;
  bool stillCurrent() =>
      port.state == HostLinkState.connected &&
      identical(live, port.client) &&
      identical(cache, port.cache) &&
      port.storageScope == scope;
  final BackgroundWarmer warmer = port.backgroundWarmer;
  warmer.setTransportPath(port.diagnostics.path);
  if (warmer.isPaused) return 0;
  try {
    final List<SessionSummary> sessions = await port.sessionDirectory
        .listSessions();
    if (sessions.isEmpty || !stillCurrent()) return 0;
    final Map<String, SessionSummary> byId = <String, SessionSummary>{
      for (final SessionSummary s in sessions) s.sessionId: s,
    };
    return await warmer.warmOnce(
      sessions: sessions,
      cache: cache,
      excludeSessionId: excludeSessionId,
      fetcher: (String sessionId, {required int maxMessages}) async {
        if (!stillCurrent()) return const <SessionLogEvent>[];
        int throughSeq = byId[sessionId]?.projections.asOfSeq ?? -1;
        if (throughSeq < 0) {
          final projections = await live.projections(sessionId);
          throughSeq = projections?.asOfSeq ?? -1;
        }
        if (throughSeq < 0 || !stillCurrent()) return const <SessionLogEvent>[];
        final page = await live.history(
          sessionId,
          throughSeq: throughSeq,
          maxMessages: maxMessages,
        );
        return stillCurrent() ? page.events : const <SessionLogEvent>[];
      },
    );
  } on Object catch (error) {
    AppLogger.instance.w('后台缓存预热跳过 type=${error.runtimeType}', tag: LogTag.ipc);
    return 0;
  }
}

/// 在数据层就绪阶段或建连前确保 [MissionControlSyncCoordinator.shared] 已持久化装配并完成水合。
Future<void> ensureMissionControlSyncConfigured(PartnerDataLayer layer) async {
  if (MissionControlSyncCoordinator.isSharedConfigured) {
    await MissionControlSyncCoordinator.ensureSharedReady();
    return;
  }
  await MissionControlSyncCoordinator.configureShared(
    store: FileMissionAckStore(
      File(p.join(layer.filesDir, 'runtime', 'mission_acks.json')),
    ),
    toldStoreOf: () => PartnerToldLedgerStore(database: layer.partnerDatabase),
    mirrorStoreOf: () => HostSessionMirrorStore(db: layer.partnerDatabase),
    activePersonaKeyOf: () => memory_reads.activePersonaKeyOrGlobal(layer),
    recordReceipt:
        ({required String summary, anchor, Map<String, Object?>? extraMeta}) =>
            PartnerConversationRunner.recordUiActionReceiptToHistory(
              db: layer.partnerDatabase,
              personaKey: memory_reads.activePersonaKeyOrGlobal(layer),
              sessionId: memory_reads.activeMainConversationId(layer),
              summary: summary,
              contextAnchor: anchor,
              extraMeta: extraMeta,
            ),
  );
}

void _stopHostConnectWatcher() {
  unawaited(_hostConnectSub?.cancel() ?? Future<void>.value());
  _hostConnectSub = null;
  unawaited(_partnerCapabilitiesSub?.cancel() ?? Future<void>.value());
  _partnerCapabilitiesSub = null;
  _wiredConnectedClient = null;
  _wiredHostSession = null;
  _stopBackgroundWarmerTimer();
  _stopPartnerSyncClient();
  _stopHostWorkspaceSync();
}

/// 停掉工作区同步并清掉速查缓存：换了宿主就不能再拿旧宿主的盘点当现状。
///
/// 两处都可调用（断开监听、重建端口），`stop` 本身可重复调用，重复停不会出错。
void _stopHostWorkspaceSync() {
  unawaited(_hostWorkspaceSync?.stop() ?? Future<void>.value());
  WorkspaceDigestCache.instance.clear();
}

void _onRemoteHostConnected(DshClient client) {
  final RemoteHostSession? hostSession = _hostSessionOf(client);
  final bool sameClient = identical(_wiredConnectedClient, client);
  final bool sameHostSession = identical(_wiredHostSession, hostSession);

  final RemoteSessionPort? port =
      AppRuntimeContainer.instance.remoteSessionPort;
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final bool missingReportFeed =
      layer != null &&
      layer.personaKeys.any(
        (String k) => ReportInboxFeed.forPersona(k) == null,
      );
  final bool syncExpectedButNotActive =
      port != null &&
      port.partnerCapabilities.sync &&
      hostSession != null &&
      !hostSession.isClosed &&
      _partnerSyncClient == null;
  if (sameClient &&
      sameHostSession &&
      !syncExpectedButNotActive &&
      !missingReportFeed) {
    return;
  }

  // 同一个 DshClient 实例在网络抖动 / 04:30 宿主重启触发原地重连时，底层 RemoteHostSession
  // 会被替换：此时必须重绑 partner.sync 通道并补启已自停的 ReportInboxFeed。
  if (sameClient) {
    _wiredHostSession = hostSession;
    if (layer != null) {
      if (missingReportFeed) {
        DshClient? currentClient() =>
            AppRuntimeContainer.instance.remoteSessionPort?.client;
        attention_feeds.startAttentionFeeds(
          client,
          layer,
          onWake: lightweight_runner.wakeFromInboxLightweight,
          currentClient: currentClient,
          resetExisting: false,
          turnGate: _deliveryTurnGate(),
        );
      }
      if (!sameHostSession || syncExpectedButNotActive) {
        unawaited(_startPartnerSyncIfSupported(port, client, layer));
      }
    }
    _scheduleBackgroundWarmOnce(port);
    return;
  }

  _wiredConnectedClient = client;
  _wiredHostSession = hostSession;
  // 连接切换或重连拿到新客户端时无条件重置报告流，杜绝旧闭包继续调用已关闭客户端。
  ReportInboxFeed.resetShared();
  if (layer != null) {
    DshClient? currentClient() =>
        AppRuntimeContainer.instance.remoteSessionPort?.client;
    attention_feeds.ensureProductionWorkDeliveryBridge(
      layer,
      currentClient: currentClient,
    );
    HostSessionDirectory? currentDirectory() =>
        AppRuntimeContainer.instance.remoteSessionPort?.sessionDirectory;
    final startupGeneration = port?.generation;
    String? startupHost() {
      final live = AppRuntimeContainer.instance.remoteSessionPort;
      if (!identical(live, port) ||
          live?.generation != startupGeneration ||
          !identical(_hostSessionOf(client), hostSession)) {
        return null;
      }
      return attention_feeds.activeReportHost(live, client);
    }

    unawaited(
      runStartupReconcile(
        hostIdOf: startupHost,
        execution: DshExecutionPort.dynamicClient(
          () => startupHost() == null ? null : client,
        ),
        lookup: DshStartupSessionLookup.dynamic(
          () => startupHost() == null ? null : client,
          directory: currentDirectory,
        ),
        layer: layer,
        workIdentity: AppRuntimeContainer.instance.assignmentWorkIdentity,
        // 本机行收尾的判活口（裁定「判活看进程内登记」）：登记表里没有它，
        // 就是本进程没在跑它。
        hasLocalExecutor: (String assignmentId) =>
            PhoneWorkerRuntime.current?.hasExecutor(assignmentId) ?? false,
      ).then((StartupReconcileReport report) {
        // 收场完只做一件事：把「跑着跑着没了」如实告诉伙伴。不补造报告
        // （`latest_report_state` 保持 NULL），也不重投。
        // 启动对账已把报告落库并推进了游标：结果必须交给唯一投递者，
        // 不能在这里悄悄吞掉（否则启动后那一批报告永远进不了收件箱）。
        final List<IngestResult> startupIngested = report.ingest;
        if (startupIngested.isNotEmpty) {
          final WorkerAssignmentStore startupAssignments =
              WorkerAssignmentStore(db: layer.partnerDatabase);
          unawaited(
            ReportInboxFeed.absorbOwned(
              startupIngested,
              dataScope: ReportInboxFeed.dataScopeOf(layer.partnerDatabase),
              ownershipOf: (IngestResult result) =>
                  ReportIngest.resolveOwnership(startupAssignments, result),
            ),
          );
        }
        for (final WorkerAssignmentRow row in report.localClosed) {
          final String title = row.title.trim().isEmpty
              ? row.id
              : row.title.trim();
          AttentionInbox.instance.offerText(
            id: 'local-process-gone:${row.id}',
            kind: AttentionKind.workerReportTerminal,
            urgent: true,
            text:
                '「$title」在本机跑到一半就没了（进程被杀或后台被系统冻结），'
                '没有留下结果。可以重开这条工作线再跑一次。',
          );
        }
      }),
    );
    // 报告回收从「启动时跑一次」改成「跑起来之后接着跑」（D45），并动态读取当前客户端。
    attention_feeds.startAttentionFeeds(
      client,
      layer,
      onWake: lightweight_runner.wakeFromInboxLightweight,
      currentClient: currentClient,
      resetExisting: true,
      // 刚 `resetShared()` 过：重建的每人格链必须同样带上闸门。
      turnGate: _deliveryTurnGate(),
    );
    unawaited(_startPartnerSyncIfSupported(port, client, layer));
    // 工作区盘点（契约 05 §5.1.6）：连上就同步一份给伙伴速查用。
    // 读宿主、写登记全在 sync 内部兜住异常，这里只管调起来，不 await、不挡建连。
    final PartnerDatabase db = layer.partnerDatabase;
    final String personaKey = memory_reads.activePersonaKeyOrGlobal(layer);
    final HostWorkspaceSync? existing = _hostWorkspaceSync;
    if (existing == null ||
        !identical(existing.store.db, db) ||
        existing.personaKey != personaKey) {
      _hostWorkspaceSync = HostWorkspaceSync(
        store: PartnerWorkspaceStore(db: db),
        personaKey: personaKey,
      );
    }
    unawaited(
      _hostWorkspaceSync!.start(
        client,
        hostId:
            AppRuntimeContainer.instance.remoteSessionPort?.activeHostId ?? '',
      ),
    );
  }
  attachGlobalHostAsks();
  _scheduleBackgroundWarmOnce(port);
}

void _attachHostConnectWatcher(RemoteSessionPort? port) {
  _stopHostConnectWatcher();
  if (port == null) return;
  _hostConnectSub = port.stateChanges.listen((HostLinkState state) {
    if (state != HostLinkState.connected) return;
    final DshClient? live = port.client;
    if (live != null) _onRemoteHostConnected(live);
  });
  // 原地隧道重建（carrier.sessions -> refreshPartnerCapabilities）时，即使 DshClient 实例
  // 与 HostLinkState 均未切换，也会推送新能力快照，借此立即重绑 partner.sync。
  _partnerCapabilitiesSub = port.partnerCapabilitiesChanges.listen((
    PartnerCapabilities _,
  ) {
    if (port.state != HostLinkState.connected) return;
    final DshClient? live = port.client;
    if (live != null) _onRemoteHostConnected(live);
  });
  if (port.state == HostLinkState.connected) {
    final DshClient? live = port.client;
    if (live != null) _onRemoteHostConnected(live);
  }
}

/// 先摘旧桥再挂新桥；[port] 为 null 表示宿主没配，只摘不挂。
void _attachHostLinkHealthBridge(RemoteSessionPort? port) {
  final HostLinkHealthBridge? previous = _hostLinkHealthBridge;
  _hostLinkHealthBridge = null;
  if (previous != null) unawaited(previous.stop());
  if (port == null) return;
  _hostLinkHealthBridge = HostLinkHealthBridge(
    inbox: AttentionInbox.instance,
    states: port.stateChanges,
    lastErrorOf: () => port.lastError,
  )..start();
}

/// 摘掉链路健康桥并等它真正停掉。
Future<void> _stopHostLinkHealthBridge() async {
  final HostLinkHealthBridge? bridge = _hostLinkHealthBridge;
  _hostLinkHealthBridge = null;
  await bridge?.stop();
}

/// 观察器对外的只读视图（九键里的 running / waitingChildren 来源）。
HostSessionViewAdapter get hostSessionObserver => HostSessionViewAdapter(
  observer: () => prefs_watchers.hostSessionObserverInstance,
);

/// 观察器当前是否已挂上（3c 提升项 11）。
bool get hostSessionObserverAttached =>
    prefs_watchers.hostSessionObserverInstance != null;

/// 进程级唯一的一份审批桥与防抖层，成对存在。
HostAskBridge? _globalHostAskBridge;
HostAskDebounce? _globalHostAskDebounce;

HostAskBridge? get globalHostAskBridge => _globalHostAskBridge;

/// 全局审批条目流（页面订阅它展示卡片）。
///
/// 桥还没装配时返回一条**已关闭的空流**：页面可以在任何时刻订阅，
/// 不必先判断桥在不在（判断与订阅之间的空窗会漏掉第一帧）。
Stream<List<HostAskEntry>> get globalHostAskChanges =>
    _globalHostAskBridge?.changes ?? const Stream<List<HostAskEntry>>.empty();

/// 远控面退出时补问一次，防抖层自己按档位决定要不要真的提醒。
/// 重新补问待办审批（防抖层不在时是空操作）。
void rescanGlobalHostAsks() => _globalHostAskDebounce?.rescanPending();

/// 摘掉全局审批桥与防抖层（端口重建 / 进程退出前调）。
void detachGlobalHostAsks() {
  _globalHostAskDebounce?.dispose();
  _globalHostAskDebounce = null;
  final HostAskBridge? bridge = _globalHostAskBridge;
  _globalHostAskBridge = null;
  if (bridge != null) {
    HostAskCoordination.instance.unregisterBridge(bridge);
    unawaited(bridge.dispose());
  }
}

/// 造一份审批桥（事件源 + 回投口子 + 断线补种 + 回执回调）。
///
/// 抽出来是为了让装配点与测试注入点共用**同一份**构造口径：审批桥的
/// [HostAskBridge.pendingSeed] 与 [HostAskBridge.onAnswered] 一旦两处各写一遍，
/// 「断线补种」与「回执进收件箱」就会慢慢走成两套行为。
HostAskBridge makeGlobalHostAskBridge(DshClient client) {
  final RemoteSessionPort? port =
      AppRuntimeContainer.instance.remoteSessionPort;
  final String host =
      attention_feeds.activeReportHost(port, client)?.trim() ?? '';
  final bool accountReady =
      host.isNotEmpty && port != null && !port.isStorageScopeTemporary;
  return HostAskBridge(
    events: client.hostEvents,
    responder: DshHostAskResponder(client).call,
    bindRequest: HostAskAuthority.instance.bindRequest,
    pendingSeed: () => client.mux.pendingRequests,
    onAnswered: onGlobalAskAnswered,
    onLifecycle: HostAskCoordination.instance.emit,
    sourceConnection: client,
    sourceHostId: host,
    sourceAccountScope: accountReady ? port.storageScope : '',
  );
}

/// 审批回执进收件箱（W4-4 §4.5：回执路径仍在进程级，页面不再自己投）。
void onGlobalAskAnswered(String eventId, String answerSummary) {
  AttentionInbox.instance.offerText(
    id: 'answered-$eventId',
    kind: AttentionKind.approvalRequest,
    text: '你刚答过一条：$answerSummary',
  );
}

/// 装配全局审批桥（宿主连上之后调；与 `_startAttentionFeeds` 同级）。
///
/// 幂等：先摘旧的再装新的，端口重建 / 重连都能安全重入。
void attachGlobalHostAsks() {
  detachGlobalHostAsks();
  final DshClient? client =
      AppRuntimeContainer.instance.remoteSessionPort?.client;
  if (client == null) return;
  final HostAskBridge bridge = makeGlobalHostAskBridge(client);
  _globalHostAskBridge = bridge;
  HostAskCoordination.instance.registerBridge(bridge);
  bridge.start();
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  if (layer != null) {
    final HostAskDebounce debounce = HostAskDebounce(
      mirrorStore: HostSessionMirrorStore(db: layer.partnerDatabase),
      debounceSeconds: () =>
          AppRuntimeContainer.instance.hostAskDebounceSecondsCache,
    );
    _globalHostAskDebounce = debounce;
    debounce.bind(bridge.changes);
    unawaited(prefs_watchers.refreshHostAskDebounceSecondsFromPrefs());
  }
}

/// 仅供测试：只把全局审批桥装到给定客户端上，不碰端口与防抖层。
///
/// 生产的装配口 [attachGlobalHostAsksForTesting] 要真实端口 + 真实数据层，
/// 而「页面不在时桥还能不能收审批」这件事只跟桥与 `DshClient` 有关。
/// 这个口子把后者单独交出来，测试不必为了验证一条事件而搭一整套宿主。
@visibleForTesting
void attachGlobalHostAskBridgeForTesting(DshClient client) {
  detachGlobalHostAsks();
  final HostAskBridge bridge = makeGlobalHostAskBridge(client);
  _globalHostAskBridge = bridge;
  HostAskCoordination.instance.registerBridge(bridge);
  bridge.start();
}

/// 仅供测试：按生产口径装配全局审批桥（桥 + 防抖层，与 [attachGlobalHostAsks] 同一份代码）。
///
/// 判据「宿主发来的审批在页面不在时也进全局流」必须走这条路，而不是上面那个
/// 只装桥的口子：防抖层缺席时提醒是哑的，只装桥测出来的绿是假绿。
@visibleForTesting
void attachGlobalHostAsksForTesting() => attachGlobalHostAsks();

/// 仅供测试：摘掉全局审批桥与防抖层（每个用例收尾调，避免串味）。
///
/// 3f-2 起与 [detachGlobalHostAsks] 同一份实现——生产摘桥与测试摘桥
/// 各写一遍会让「用例之间串味」与「重连漏摘」走成两套行为。
@visibleForTesting
void detachGlobalHostAsksForTesting() => detachGlobalHostAsks();

/// 只读远程宿主配置；没配就保持 null，不编默认服务器。
RemoteHostSettings? _readRemoteSettings() {
  final prefs = SharedPreferencesCache.instance;
  if (prefs == null) return null;
  return readRemoteHostSettings(prefs, secrets: KeystoreSecretStore());
}

/// 让观察器、兜底归还、巡检三件跟着端口走：**先摘旧的再挂新的**。
///
/// [port] 为 null 表示宿主没配，只摘不挂。三者都是「读宿主 / 读控制态」的常驻
/// 定时器，摘旧这一步与链路健康桥同理：旧实例握着旧客户端的 watch 流，两代同时
/// 跑会对同一会话写出互相覆盖的控制态。
///
/// 为什么三者绑在同一个函数里：它们共享同一份前提（有端口、有数据层），
/// 拆成三个 attach 只会让「装了一半」变成可能的状态。
///
/// 装配片段（构造实参的写法与顺序）被源码级测试逐字钉住，改这里要看
/// `test/ui/main_lightweight_wake_wiring_test.dart` 与 `test/worker/` 下的接线测试。
void _attachHostSessionObserver(RemoteSessionPort? port) {
  _stopHostSessionObserverNow();
  if (port == null) return;
  final PartnerDataLayer? layer = AppRuntimeContainer.instance.partnerDataLayer;
  final PartnerDatabase? db = layer?.partnerDatabase;
  if (layer == null || db == null) {
    // 数据层没起来：观察器无处写镜像、归还无处读控制态。如实不挂，等数据层恢复。
    AppLogger.instance.i('数据层不可用，暂不挂会话观察器', tag: LogTag.ipc);
    return;
  }

  final WorkerAssignmentStore assignments = WorkerAssignmentStore(db: db);
  final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(db: db);

  final RemoteSessionHostGateway observerGateway = RemoteSessionHostGateway(
    portProvider: () => AppRuntimeContainer.instance.remoteSessionPort,
  );

  final HostSessionObserver observer = HostSessionObserver(
    gateway: () => observerGateway,
    mirrorStore: mirrorStore,
    // 只为「远端且真正发往过宿主的工作线」开 watch（跳过手机本地工作线与前置不可达行）。
    trackedSessionIds: () async {
      final List<WorkerAssignmentRow> rows = await assignments.listForPersona(
        memory_reads.activePersonaKeyOrGlobal(layer),
      );
      return <String>{
        for (final WorkerAssignmentRow row in rows)
          if (row.kind == 'remote' &&
              row.dispatchFailureCode != kDispatchFailureHostUnreachable &&
              row.sessionId.trim().isNotEmpty)
            row.sessionId,
      };
    },
    hostEventStream: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.client?.hostEvents,
    // 观察器自身持有唯一一把观察租约，端口仅开原始观察流，彻底消除双重持租。
    openWatch: (String sessionId) => AppRuntimeContainer
        .instance
        .remoteSessionPort
        ?.openObservedStream(sessionId),
    hostId: () =>
        AppRuntimeContainer.instance.remoteSessionPort?.activeHostId ?? '',
    leaseLedger: port.leaseLedger,
    generationOf: () => port.generation,
    // 远程无报告收工收敛（2026-12-02 问题 A）。三个注入点缺一不可：
    // 观察器要按 sessionId 找到在途行、要能转调收敛、还要能读到待答数。
    // 修前这里一个都没传，机制在真机上等于没装——会话跑完没发终态报告时
    // 工作线会永久停在「进行中」，只能等用户手动 stop（契约 08 §8.4.4）。
    liveWorklineOf: (String sessionId) =>
        assignments.findBySessionId(sessionId),
    onConvergeWithoutReport: (String assignmentId) =>
        assignments.markConvergedWithoutReport(assignmentId),
    // 待答数走同一份适配器：它会先问防抖层缓存，再回落到进程级计数。
    sessionView: hostSessionObserver,
    // 归档集合是「等待子代理」冻结行的唯一收敛依据（列表会分页与截断，
    // 「本轮没出现」不能当成已消失）。拿不到就返回 null，观察器整段跳过。
    archivedSessionIds: () async {
      try {
        final List<String> ids = await observerGateway.readArchivedSessionIds(
          timeout: kSessionArchiveProbeTimeout,
        );
        return ids.toSet();
      } on Object {
        return null;
      }
    },
    onHandoffMigrate: assignments.migrateSessionOnHandoff,
    onLineageUpdated: rescanGlobalHostAsks,
    tenacityAutoContinueGraceMs: () =>
        AppRuntimeContainer
            .instance
            .remoteSessionPort
            ?.partnerCapabilities
            .tenacityAutoContinueGraceMs ??
        PartnerCapabilities.defaultTenacityAutoContinueGraceMs,
  );
  prefs_watchers.setHostSessionObserverInstance(observer);
  StoppedUnreportedRegistry.shared.bindLiveLookup(observer.stoppedUnreportedOf);
  observer.start();
  // 空闲预过滤（契约 `02` §2.12.1「空闲预过滤与防复读的两个接缝」）：
  // 观察器每拍把镜像写完之后，这里再按三条前提与唯一判据决定投不投一条。
  attention_feeds.startIdleCheckWatch(
    mirrorStore: mirrorStore,
    observerOf: () => prefs_watchers.hostSessionObserverInstance,
    // 投递前闸门：同轮事实 + 真实在场 + 连接代次，只读现成端口与观察器。
    turnGate: _deliveryTurnGate(),
  );
  // 不再启动旧巡检定时器；实际报告与超时提醒由各自的唯一入口处理。
}

/// 投递前闸门：回收链与空闲核查共用同一份口径（只读现成端口与观察器）。
///
/// 单独一个函数是为了让「建连回调重建链」与「空闲核查」两处不各写一遍——
/// 少写一处就等于那条链没闸门。每次调用现取端口与观察器实例，不缓存连接状态。
StewardTurnGate _deliveryTurnGate() => StewardTurnGate.production(
  portOf: () => AppRuntimeContainer.instance.remoteSessionPort,
  observerOf: () => prefs_watchers.hostSessionObserverInstance,
);

/// 摘掉观察器（同步版：只发停止信号，不等异步收尾）。
void _stopHostSessionObserverNow() {
  // 空闲预过滤与观察器同生共死：镜像不再刷新时它也没有可信前提可谈。
  attention_feeds.stopIdleCheckWatch();
  final HostSessionObserver? observer =
      prefs_watchers.hostSessionObserverInstance;
  prefs_watchers.setHostSessionObserverInstance(null);
  StoppedUnreportedRegistry.shared.bindLiveLookup(null);
  if (observer != null) unawaited(observer.stop());
}

/// 只装配旧主机只读端口：读配置 → 建端口 → 保留本地缓存。
void assembleRemoteSessionPort() {
  final RemoteHostSettings? settings = _readRemoteSettings();
  if (settings == null) {
    AppRuntimeContainer.instance.remoteSessionPort = null;
    ReportInboxFeed.resetShared();
    _attachHostConnectWatcher(null);
    _attachHostLinkHealthBridge(null);
    _attachHostSessionObserver(null);
    AppLogger.instance.recordBreadcrumb('host', 'not_configured');
    AppLogger.instance.i('远程宿主未配置，跳过装配', tag: LogTag.ipc);
    return;
  }
  final db = AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
  final RemoteSessionCache? cache = db == null ? null : RemoteSessionCache(db);
  if (cache != null) {
    // 会话历史保留期清理：装配阶段跑一次，失败不阻断启动（契约 07 §7.3、方案 §3.4）。
    unawaited(() async {
      try {
        final int purged = await cache.pruneExpired();
        if (purged > 0) {
          AppLogger.instance.i('会话历史清理 purged=$purged', tag: LogTag.ipc);
        }
      } on Object catch (error) {
        AppLogger.instance.w(
          '会话历史清理失败 type=${error.runtimeType}',
          tag: LogTag.ipc,
        );
      }
    }());
  }
  final RemoteSessionPort port = RemoteSessionPort(
    settings: settings,
    cacheForPeer: db == null
        ? null
        : (scope) => RemoteSessionCache.scoped(db, scope),
  );
  AppRuntimeContainer.instance.remoteSessionPort = port;
  // 启动不拨号、不自动重试；只保留连接事件订阅，让用户显式重连后
  // 本机 Worker 报告与收件链路仍能接上。旧观察器、健康桥与审批桥
  // 改由显式动作或测试钩子驱动，不再随装配自动上岗。
  _attachHostConnectWatcher(port);
  // 连接状态桥只读：不拨号，只把当前链路状态喂给本机报告投递判断，
  // 保证既有手机 Worker 的汇报收件不受旧主机退役影响。
  _attachHostLinkHealthBridge(port);
  AppLogger.instance.recordBreadcrumb('host', 'assembled');
  AppLogger.instance.i(
    '远程会话端口已装配 server=${settings.serverUrl} host=${settings.hostId ?? '-'}',
    tag: LogTag.ipc,
  );
}

/// 旧主机自动连接已退役：启动链即使仍调用本函数，也不再向旧宿主拨号。
///
/// 保留签名只为让启动阶段不必与本文件同步改序。旧对话与工作记录仍可经
/// [AppRuntimeContainer.remoteSessionPort] 的本地缓存只读回看，重新连旧主机
/// 只能由页面上的显式动作发起。
Future<void> connectConfiguredHost() async {
  AppLogger.instance.recordBreadcrumb('host', 'legacy_auto_connect_retired');
  AppLogger.instance.i('旧主机自动连接已退役，跳过启动建连', tag: LogTag.ipc);
}

/// 仅供测试与 UI Atlas 调试态锁定端口重建，防止偏好变更覆盖已注入的模拟远控端口。
@visibleForTesting
bool debugLockRemotePortRebuild = false;

/// 配置变化后重建远程端口；签名保持同步 void（自检注入端点按 void Function() 用）。
Future<void> rebuildRemoteSessionPort() async {
  if (debugLockRemotePortRebuild) return;
  final RemoteSessionPort? previous =
      AppRuntimeContainer.instance.remoteSessionPort;
  await _rebindRemoteSessionPort(previous);
}

/// 真实顺序：重置报告流 → 摘审批桥 → 摘观察器 → 摘链路健康桥 → 关旧端口 → 装配新端口。
Future<void> _rebindRemoteSessionPort(RemoteSessionPort? previous) async {
  AppLogger.instance.recordBreadcrumb('host', 'rebind');
  ReportInboxFeed.resetShared();
  _stopHostConnectWatcher();
  _stopHostWorkspaceSync();
  detachGlobalHostAsks();
  _stopHostSessionObserverNow();
  await _stopHostLinkHealthBridge();
  if (previous != null) await previous.close();
  assembleRemoteSessionPort();
}

/// 仅供测试：驱动端口重绑流程并校验 ReportInboxFeed 被无条件重置。
@visibleForTesting
Future<void> rebindRemoteSessionPortForTesting(RemoteSessionPort? previous) =>
    _rebindRemoteSessionPort(previous);

/// 仅供测试：读取当前活跃的 `partner.sync` 客户端实例。
@visibleForTesting
PartnerSyncClient? get partnerSyncClientForTesting => _partnerSyncClient;

/// 仅供测试：清理连接绑定状态，确保用例隔离。
@visibleForTesting
void resetHostConnectWiringForTesting() {
  _stopHostConnectWatcher();
}

/// 仅供测试：驱动连接成功回调，校验切换新客户端或同客户端换隧道会话时重绑 `partner.sync` 与报告流。
@visibleForTesting
void onRemoteHostConnectedForTesting(DshClient client) =>
    _onRemoteHostConnected(client);
