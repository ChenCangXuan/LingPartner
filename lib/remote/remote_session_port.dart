/// 远程宿主接入的唯一接缝（契约 01 §1.2.1、07 §7.1）。
///
/// 这一层的全部职责只有一句：**把远程 Host 变成一个 `DshClient`**。
/// 因为 [DshClient] 是本地引擎与远程宿主共用的同一个类，
/// `lib/worker/dsh_session_port.dart` 里的 `DshClientTransport` 一行都不用改，
/// 本地/远程就自动走同一条 Worker 通道（契约 01 §1.6.3 的保留项）。
///
/// 三条纪律：
/// 1. **主机参数从配置读**（[RemoteHostSettings]），代码里不写死 host id 与服务器地址。
/// 2. **判活只看链路**：`isHostConnected` 取 mux 的连接状态，
///    不看 `RemoteHost.online` / `lastSeenAt`——「宿主在线」不等于「链路活着」（07 §7.1.4）。
/// 3. **信任固定**：首连时接受并钉住宿主身份（日志留痕），此后身份变化一律拒绝。
///    不传确认回调时上游会直接以 `HOST_NOT_TRUSTED` 失败，等于谁也连不上。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart' show sha256;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:dsh_remote/dsh_remote.dart'
    show
        RemoteAccount,
        RemoteConnectException,
        RemoteConnectionPhase,
        RemoteConnectionState,
        RemoteDshClient,
        RemoteFailure,
        RemoteHost,
        RemoteHostSession,
        RemoteHostTrust,
        RemoteNetworkDiagnostics,
        RemotePeerConnector,
        RemoteTunnelCarrier,
        RemoteUser;

import '../core/logging/app_logger.dart';
import 'background_warmer.dart';
import 'host_link.dart';
import 'host_ref.dart';
import 'host_session_directory.dart';
import 'partner_capabilities.dart';
import 'remote_background_keepalive.dart';
import 'remote_connection_tuner.dart';
import 'remote_diagnostics.dart';
import 'history_repair_budget.dart';
import 'history_traffic.dart';
import 'remote_history_window.dart';
import 'remote_host_settings.dart';
import 'remote_host_settings_prefs.dart';
import 'remote_network_kicks.dart';
import 'remote_peer_connector.dart';
import 'remote_traffic_meter.dart';
import 'remote_session_cache.dart';
import 'stream_lease_ledger.dart';

part 'remote_session_port_streams.dart';
part 'remote_session_history.dart';
part 'remote_session_port_default_host.dart';
part 'remote_session_port_identity.dart';
part 'remote_session_port_transport.dart';

/// kick 后的动作（D51）。
enum KickDecision {
  /// 不动手：已在同一窗口内重建过，或当前状态本来就不该动。
  ignore,

  /// 先探活，探活失败才重建（`connected` 时切网常常链路还活着）。
  probe,

  /// 直接重建。
  rebuild,
}
class RemoteSessionPort {
  RemoteSessionPort({
    required RemoteHostSettings settings,
    RemoteConnectionTuner tuner = const RemoteConnectionTuner(),
    RemoteSessionCache? cache,
    RemoteSessionCache Function(String)? cacheForPeer,
    RemoteAccount? account,
    RemotePeerConnector? peerConnector,
    RemoteDiagnostics? diagnostics,
    RemoteNetworkKicks? kicks,
    this._rememberHostId,
    StreamLeaseLedger? leaseLedger,
    Future<Object?> Function(DshClient client)? describeTransport,
    SessionsDeltaRpc? sessionsDeltaRpc,
    RawEventRpc? rawEventRpc,
    BackgroundWarmer? backgroundWarmer,
  }) : _settings = settings,
       // 以下旧参数保留显式初始化；Dart 3.13 的私有初始化形参也可保留公开参数名。
       // ignore: prefer_initializing_formals
       _tuner = tuner,
       // ignore: prefer_initializing_formals
       _cache = cache,
       _resolvePeerCache = cacheForPeer,
       _diagnostics = diagnostics ?? RemoteDiagnostics(),
       _kicks = kicks ?? RemoteNetworkKicks(),
       _leaseLedger = leaseLedger ?? StreamLeaseLedger.shared,
       // ignore: prefer_initializing_formals
       _describeTransport = describeTransport,
       // ignore: prefer_initializing_formals
       _sessionsDeltaRpc = sessionsDeltaRpc,
       // ignore: prefer_initializing_formals
       _rawEventRpc = rawEventRpc,
       _backgroundWarmer = backgroundWarmer ?? BackgroundWarmer(),
       _account = _makeAccount(account, peerConnector, settings);

  final RemoteHostSettings _settings;
  final RemoteConnectionTuner _tuner;
  RemoteSessionCache? _cache;
  final RemoteSessionCache Function(String)? _resolvePeerCache;
  bool _closed = false;
  int _connectingAttempt = 0;
  final _hostIdentity = _HostIdentityGate();
  String _storageScope = _temporaryScope();

  /// 当前作用域是不是临时身份（没登录、或链路已断开）。
  ///
  /// 临时作用域是一次性随机值，拿它当本地存储的归属键会把一次临时登录的正文
  /// 留在盘上；下游据此决定只进内存还是写盘。
  bool _storageScopeTemporary = true;
  bool get isStorageScopeTemporary => _storageScopeTemporary;

  String get storageScope => _storageScope;

  static String _temporaryScope() {
    final random = Random.secure();
    return sha256.convert(List.generate(32, (_) => random.nextInt(256))).toString();
  }

  static String scopeFor(Uri server, RemoteUser user, String host) =>
      sha256.convert(utf8.encode(jsonEncode(
        [server.origin, user.provider, user.account, user.deviceId, host],
      ))).toString();
  final RemoteAccount _account;
  final RemoteDiagnostics _diagnostics;
  final RemoteNetworkKicks _kicks;
  final Future<Object?> Function(DshClient client)? _describeTransport;
  final SessionsDeltaRpc? _sessionsDeltaRpc;
  final RawEventRpc? _rawEventRpc;
  final BackgroundWarmer _backgroundWarmer;

  /// 进程级流租约账本：端口与观察器共用同一份 16 条上限。
  final StreamLeaseLedger _leaseLedger;

  /// 链路代次：每次回收旧代后递增，跟随流重开由调用方按代申请。
  int _generation = 0;

  /// 唯一一台宿主被自动选为默认时，把它的 id 落回 `remote.host.id`（契约 07 §7.2.1）。
  final Future<void> Function(String hostId)? _rememberHostId;

  /// 本次进程内自动选中的默认宿主（什么都不写也要能立刻复用，不重复问）。
  String? _autoHostId;

  /// 最近一次建连成功的实际宿主 id（含首次自动选定与显式指定两种路径）。
  String? _connectedHostId;

  /// 最近一次建连成功的实际宿主显示名（供顶栏连接详情等无主机列表场景展示）。
  String? _connectedHostName;

  /// 自动选中的默认宿主 id；测试与日志读它，不必反射私有字段。
  String? get autoHostId => _autoHostId;

  /// 当前活跃连接的宿主 id（优先已建连真身，回落配置与自动选定值）。
  String? get activeHostId => _connectedHostId ?? _settings.hostId ?? _autoHostId;

  /// 当前活跃宿主的展示名称（优先已建连主机名，回落活跃宿主 id）。
  String? get activeHostLabel {
    final String? name = _connectedHostName?.trim();
    if (name != null && name.isNotEmpty) return name;
    return activeHostId;
  }

  /// 当前账号。装配测试据此读 `peerConnector`，不必反射私有字段。
  RemoteAccount get account => _account;

  /// 生产默认连接器只在端口自建账号时装上；显式传入的账号保留自己的策略。
  ///
  /// 不能把默认值塞进 `lib/main.dart`：那个文件不在本笔债的白名单里。
  /// 这里只赋函数值，不会在构造时触碰平台通道；Web 没有对应实现，
  /// 所以 Web 上保持 null，让上游按改动前的形态只走 Relay。
  /// 显式传入账号时一律原样返回：调用方自己的 `peerConnector`
  /// （null 也代表它明确选择只走 Relay）由调用方负责，端口不覆盖。
  static RemoteAccount _makeAccount(
    RemoteAccount? account,
    RemotePeerConnector? peerConnector,
    RemoteHostSettings settings,
  ) {
    if (account != null) {
      // D6：历史压缩在本工程恒关。调用方自带的账号也必须守住这条。
      assert(!account.compactHistory, 'D6: RemoteAccount.compactHistory 必须为 false');
      return account;
    }
    final RemoteAccount created = RemoteAccount(
      secrets: settings.secrets,
      serverUrl: settings.serverUrl,
      deviceName: settings.deviceName,
    );
    // D6：构造处断言。上游默认 false，但显式写出来，防止将来传参绕过。
    assert(!created.compactHistory, 'D6: RemoteAccount.compactHistory 必须为 false');
    if (!kIsWeb) {
      created.peerConnector = peerConnector ?? flutterPeerConnector;
    }
    return created;
  }

  final StreamController<HostLinkState> _states = StreamController<HostLinkState>.broadcast();
  final StreamController<PartnerCapabilities> _partnerCapabilitiesController =
      StreamController<PartnerCapabilities>.broadcast();
  StreamSubscription<RemoteConnectionState>? _stateSub;
  StreamSubscription<void>? _kickSub;
  StreamSubscription<RemoteHostSession>? _carrierSessionSub;
  DshClient? _client;
  HostLinkState _state = HostLinkState.idle;
  HostLinkError? _lastError;
  PartnerCapabilities _partnerCapabilities = PartnerCapabilities.legacy;

  /// 全进程唯一宿主会话目录（收敛全部 session/list 拉取链，支持 delta 与 2 MiB 缓存）。
  late final HostSessionDirectory sessionDirectory = HostSessionDirectory(
    clientProvider: () => _client,
    capabilitiesProvider: () => _partnerCapabilities,
    deltaRpcOverride: _sessionsDeltaRpc,
  );

  /// 当前连接协商出的宿主能力清单；未连接或旧版 0.6.9 宿主时为 [PartnerCapabilities.legacy]。
  PartnerCapabilities get partnerCapabilities => _partnerCapabilities;

  /// 能力清单变更流（首次建连与隧道重建后推送）。
  Stream<PartnerCapabilities> get partnerCapabilitiesChanges =>
      _partnerCapabilitiesController.stream;

  /// 受控后台缓存预热器（弱网且前台交互时自动暂停）。
  BackgroundWarmer get backgroundWarmer => _backgroundWarmer;
  /// D51：一次网络切换窗口内是否已经因 kick 重建过链路。
  ///
  /// 飞行模式 60 秒实测里，`connectivity_plus` 会在断开过程中连续抛多次
  /// 网络变化，每次都 `reconnect()` 就是每次重建一次链路（一次断网记成
  /// 多条 `event=reconnect`，还在重连进行中把刚建好的半条链路又掐断）。
  /// 这里按「窗口」而不是按秒数去抖：只有链路回到 `connected` 才重新开窗。
  bool _kickRebuildOpen = false;

  /// kick 后多久算「同一次断网」的兜底上限；窗口由 [_kickRebuildOpen] 主动
  /// 关闭，这个时长只用于日志与自测读数。
  static const Duration kKickRebuildWindow = Duration(seconds: 60);

  RemoteHostSettings get settings => _settings;

  RemoteConnectionTuner get tuner => _tuner;

  /// 十键结构化日志的收集器（契约 07 §7.8.3）。自检端点读它出报告。
  RemoteDiagnostics get diagnostics => _diagnostics;

  /// 进程级流租约账本（装配层据此把端口与观察器接到同一额度表）。
  StreamLeaseLedger get leaseLedger => _leaseLedger;

  /// 当前链路代次（测试与观察器据此对齐跟随流）。
  int get generation => _generation;

  /// 本地会话缓存。未装配时 null（首屏就没有游标可续，走全新窗口）。
  RemoteSessionCache? get cache => _cache;

  /// 历史下载的流量计数器（诊断快照与「还在不在偷跑流量」的判据）。
  final HistoryTrafficCounters historyTraffic = HistoryTrafficCounters();

  /// 历史下载的失败退避表（按会话）。
  final HistoryRequestBackoff _historyBackoff = HistoryRequestBackoff();

  /// 同一 `(sessionId, beforeSeq)` 的并发请求合并表。
  ///
  /// 用户连续上滑（或两个入口同时翻同一段）时，旧实现会各发一次
  /// `session/page`；这里让后来的调用直接等前一个的结果。
  final Map<String, Future<HistoryPage>> _historyInFlight =
      <String, Future<HistoryPage>>{};

  /// 诊断快照用：历史下载的计数与上限（不含会话 id、不含正文）。
  Map<String, Object?> historyTrafficSnapshot() => <String, Object?>{
    ...historyTraffic.snapshot(),
    'backingOff': _historyBackoff.backingOffCount,
    'inFlight': _historyInFlight.length,
    'maxPageBytes': HistoryPageBudget.maxPageBytes,
    'maxPageMessages': HistoryPageBudget.maxPageMessages,
  };

  /// 补洞闸：开流前量缺口，超阈值就不让上游按 500 条/页连环回填。
  final HistoryRepairBudget repairBudget = const HistoryRepairBudget();

  /// 补洞路径的计数器（诊断快照用）。
  final HistoryRepairCounters repairTraffic = HistoryRepairCounters();

  /// 同一会话的缺口探测合并表（首屏与观察器可能同时问同一会话）。
  final HistoryProbeCoalescer _repairProbes = HistoryProbeCoalescer();

  /// 诊断快照用：补洞闸的阈值与计数（不含会话 id、不含正文）。
  Map<String, Object?> historyRepairSnapshot() => <String, Object?>{
    ...repairTraffic.snapshot(),
    'maxGapRecords': repairBudget.maxGapRecords,
    'upstreamFillPageMessages': HistoryRepairBudget.upstreamFillPageMessages,
    'probesInFlight': _repairProbes.inFlight,
  };

  HostLinkState get state => _state;

  Stream<HostLinkState> get stateChanges => _states.stream;

  HostLinkError? get lastError => _lastError;

  DshClient? get client => _client;

  /// 链路上一次真实往返是否成立。以 mux 状态为判据（07 §7.1.4）。
  bool get isHostConnected => _client?.mux.state == DshConnectionState.connected;

  /// 当前登录账号。未登录返回 null（不抛：调用方据此决定是否引导登录）。
  Future<RemoteUser?> currentUser() async {
    try {
      return await _account.currentUser();
    } on RemoteConnectException catch (error) {
      _lastError = _toHostLinkError(error);
      return null;
    } on Object catch (error) {
      AppLogger.instance.w(
          '远程账号读取失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
          tag: LogTag.ipc,
        );
      return null;
    }
  }

  /// 宿主列表。失败抛 [HostLinkError]。
  Future<List<RemoteHost>> listHosts() async {
    try {
      return await _account.listHosts();
    } on RemoteConnectException catch (error) {
      throw _record(_toHostLinkError(error));
    } on Object catch (error) {
      throw _record(HostLinkError(
        HostLinkErrorKind.unreachable,
        '电脑列表读取失败',
        detail: AppLogger.summarizeError(error, code: hostErrorCodeOf(error)),
        retryable: true,
      ));
    }
  }

  /// 建连并返回 [DshClient]。失败抛 [HostLinkError]。
  ///
  /// 宿主由配置决定：配了 host id 就连那一台；没配就连列表里第一台在线宿主。
  /// 这个「没配就取第一台」是**取不到就报错**的前置：列表为空或全离线照样失败，
  /// 不会凭空造一个宿主出来。
  Future<DshClient> connectHost(HostRef host) {
    if (host.kind == HostKind.local &&
        _settings.hostId == null && _autoHostId == null && !isHostConnected) {
      return _connectDefaultOnce();
    }
    return _connectHost(host);
  }

  /// Resolve the exact saved target (or the sole unconfigured host) once.
  /// A panel opened before the local selection changed cannot acquire it.
  Future<DshClient> connectResolvedDefault({
    required Future<RemoteDefaultHostPreferences?> openingPreferences,
    required bool Function(RemoteHost selected) approve,
    required bool Function() stillRequested,
    required void Function() onDispatch,
  }) => _connectDefaultOnce(
    openingPreferences: openingPreferences,
    approve: approve,
    stillRequested: stillRequested,
    onDispatch: onDispatch,
  );

  Future<DshClient> _connectHost(
    HostRef host, {
    RemoteHost? resolved,
    RemoteUser? preparedOwner,
    int? preparedAttempt,
    bool Function()? beforeDispatch,
    bool Function()? afterDispatch,
  }) async {
    if (_closed) throw StateError('远控连接已关闭');
    final DshClient? existing = _client;
    final bool sameTarget =
        host.kind == HostKind.local || _connectedHostId == host.id;
    if (existing != null && isHostConnected && sameTarget && _hostIdentity.snapshot.allowLive) {
      return existing;
    }
    final attempt = preparedAttempt ?? ++_connectingAttempt;
    final intent = _HostIdentityIntent(this, attempt, host);
    var transportInstalled = false;
    String? openingTransport;
    bool transportCurrent() => intent.isCurrent &&
        (transportInstalled || (afterDispatch?.call() ?? true));
    try {
      _emit(HostLinkState.connecting);
      if (existing != null && !sameTarget) await _retireHostIdentity(intent, existing);
      intent.requireCurrent();
      final RemoteHost remote = resolved ?? await _resolveHost(host);
      intent.requireCurrent();
      final owner = resolved == null ? await currentUser() : preparedOwner;
      intent.requireCurrent();
      if (!(beforeDispatch?.call() ?? true)) throw _hostIdentityChanged;
      intent.requireCurrent();
      intent.resolvedHost = remote;
      intent.hasAccountScope = owner != null;
      final ({Duration healthInterval, Duration healthTimeout, Duration timeout}) args = _tuner.connectHostArguments;
      // 载荷流量的 onTraffic 不在这里传：`remote_account.connectHost` 的签名
      // 没有这个形参，而那个文件不在本单白名单内。两条建连路径统一由
      // `RemoteTunnelCarrier.defaultOnTraffic`（应用启动时设一次）兜底。
      final DshClient client = await _account.connectHost(
        remote,
        onState: (state) {
          if (transportCurrent() && state.hostId == remote.id) {
            if (state.phase == RemoteConnectionPhase.connected) openingTransport ??= state.transport;
            _onConnectionState(state);
          }
        },
        confirmNewHost: _confirmNewHost,
        timeout: args.timeout,
        healthInterval: args.healthInterval,
        healthTimeout: args.healthTimeout,
        // 十键日志的数据源：上游在每次 rpc 与每帧 mux 上回调 tracer，
        // 响应体里就是 `records` 数组本身（07 §7.8.3 的 count/bytes 只能从这里拿）。
        tracer: _diagnostics.onTrace,
      );
      if (!transportCurrent()) {
        if (!identical(client,_client)) await client.close();
        throw const HostLinkError(HostLinkErrorKind.notConfigured, '连接目标已变化');
      }
      _storageScopeTemporary = owner == null;
      _storageScope = owner == null
          ? _temporaryScope()
          : scopeFor(_settings.serverUrl, owner, remote.id);
      if (_resolvePeerCache != null) _cache = _resolvePeerCache(_storageScope);
      _client = client;
      intent.expectedClient = client;
      transportInstalled = true;
      _connectedHostId = remote.id;
      _connectedHostName = remote.name;
      _lastError = null;
      sessionDirectory.attachClient(client, hostId: remote.id);
      _listenCarrierSessions(client);
      intent.installed(client);
      await refreshPartnerCapabilities();
      intent.requireCurrent();
      _applyInstalledTransport(this, client, openingTransport);
      final StreamLease? eventLease = _leaseLedger.acquireEventStream(_generation);
      if (eventLease == null) {
        _diagnostics.record(
          event: RemoteLogEvent.connect,
          result: 'event_lease_busy',
          reason: 'generation_$_generation',
        );
      }
      _emit(HostLinkState.connected);
      _listenStates();
      _listenKicks();
      _diagnostics.record(
        event: RemoteLogEvent.connect,
        result: 'ok',
        reason: 'configured',
        durationMs: 0,
      );
      final String reportedPath = _diagnostics.path.isEmpty ? '未上报' : _diagnostics.path;
      AppLogger.instance.i('远程宿主已连接 host=${remote.id} path=$reportedPath', tag: LogTag.ipc);
      return client;
    } on HostLinkError catch (error) {
      if (transportCurrent()) {
        _record(error);
        _emit(HostLinkState.failed);
      }
      rethrow;
    } on RemoteConnectException catch (error) {
      if (!transportCurrent()) {
        throw const HostLinkError(HostLinkErrorKind.notConfigured, '连接目标已变化');
      }
      final HostLinkError mapped = _toHostLinkError(error);
      intent.failed(error, mapped);
      _emit(HostLinkState.failed);
      _diagnostics.record(event: RemoteLogEvent.connect, result: error.code, reason: 'configured');
      throw _record(mapped);
    } on Object catch (error) {
      if (!transportCurrent()) {
        throw const HostLinkError(HostLinkErrorKind.notConfigured, '连接目标已变化');
      }
      final HostLinkError mapped = HostLinkError(
        HostLinkErrorKind.unreachable,
        '远程电脑连接失败',
        detail: AppLogger.summarizeError(error, code: hostErrorCodeOf(error)),
        retryable: true,
      );
      _emit(HostLinkState.failed);
      _diagnostics.record(event: RemoteLogEvent.connect, result: error.runtimeType.toString(), reason: 'configured');
      throw _record(mapped);
    } finally {
      intent.finish();
    }
  }

  /// 按配置建连。
  ///
  /// 配了 host id 就连那一台；没配就传 [HostRef.local] 交给 [_resolveHost]：
  /// 账号下只有一台就自动选它并落回配置，多台就报 `DEFAULT_HOST_REQUIRED`。
  /// **这里不能造一个占位 id**：占位 id 会在 [_resolveHost] 里被当成真实
  /// host id 去匹配，结果必然是「配置的宿主不在账号下」。
  Future<DshClient> connectConfiguredHost() {
    final HostRef? ref = _settings.hostRef;
    return connectHost(ref ?? HostRef.local);
  }

  /// 前台跟随流的固定端点名（租约身份的一部分）。
  static const String kSessionFollowEndpoint = 'session/follow';

  /// 观察流的最小窗口：观察器只吃日志事件，不需要首屏那一百条历史。
  static const int kObserveWindowMessages = 1;

  /// 订阅会话事件（前台交互流）。本地有缓存时**边收边落库**，并把本地游标作为续接起点。
  ///
  /// 返回的流与上游 `DshClient.watch` 语义一致：首帧必是快照，
  /// 之后的日志事件已去重（seq 不大于游标的丢弃）。
  ///
  /// 前台额度已满时先按契约 07 §7.11.3 回收一条观察用后台租约再试；
  /// 仍满就返回可重试的 `FOREGROUND_STREAM_BUSY`，由调用方决定要不要
  /// [waitForForegroundSlot] 等一个空位。
  Stream<DshEvent> watch(String sessionId, {required WatchOptions options}) {
    final _WatchStream? opened = _openSessionStream(
      sessionId,
      purpose: StreamPurpose.sessionFollow,
      priority: StreamPriority.foreground,
      options: options,
      reclaimBackground: true,
    );
    if (opened != null) return opened.stream;
    return Stream<DshEvent>.error(
      HostLinkError(
        HostLinkErrorKind.unreachable,
        '本机同时打开的会话太多，正在等一个空位',
        retryable: true,
        code: 'FOREGROUND_STREAM_BUSY',
      ),
    );
  }

  /// 首屏订阅：窗口按 B2 收窄，续接点取本地游标（B1）。
  ///
  /// 续接点不再无条件用本地游标：先量一次缺口（见 [HistoryRepairBudget]）。
  /// 缺口小就增量续接，缺口大就丢游标开干净窗口——否则上游会按
  /// 500 条/页把整段历史连环回填，一次能翻出十几 MB。
  Stream<DshEvent> watchFirstScreen(String sessionId) async* {
    final RemoteSessionCache? cache = _cache;
    if (cache == null) {
      yield* watch(sessionId, options: RemoteHistoryWindow.buildWatchOptions());
      return;
    }
    final WatchOptions base = await RemoteHistoryWindow.buildWatchOptionsFor(
      cache,
      sessionId,
    );
    final int cursor = base.initialLastSeq;
    final HistoryGapVerdict verdict = await _gapVerdictFor(sessionId, cursor);
    // 禁止凭可能滞后的 projections.asOfSeq 在开流前预清缓存；真实回滚交由首帧快照锚点自愈。
    final int initialLastSeq = repairBudget.initialLastSeqFor(verdict, cursor);
    if (initialLastSeq == cursor) {
      yield* watch(sessionId, options: base);
      return;
    }
    yield* watch(
      sessionId,
      options: RemoteHistoryWindow.buildWatchOptions(
        maxMessages: base.maxMessages ?? RemoteHistoryWindow.firstScreenMessages,
        turnWindow: base.turnWindow ?? RemoteHistoryWindow.firstScreenTurns,
        initialLastSeq: initialLastSeq,
      ),
    );
  }

  /// 量一次「本地游标 vs 服务端尾号」的缺口。
  ///
  /// 用 `session/projections`（只回 asOfSeq 与投影值，几百字节、不含 records）
  /// 而不是拉一页历史来比。探测失败一律按「探不到」处理，不阻塞开流。
  Future<HistoryGapVerdict> _gapVerdictFor(String sessionId, int cursor) async {
    if (cursor < 0) return HistoryGapVerdict.unknown;
    final int? remoteTail = await _probeRemoteTail(sessionId);
    final HistoryGapVerdict verdict = repairBudget.verdictFor(
      localCursor: cursor,
      remoteTail: remoteTail,
    );
    switch (verdict) {
      case HistoryGapVerdict.incremental:
        repairTraffic.incremental++;
      case HistoryGapVerdict.freshWindow:
        repairTraffic.fullResyncs++;
      case HistoryGapVerdict.rollback:
        // 不在此处提前计回滚：待首帧快照经 (seq, timeMs, type) 锚点实锤后再记与清理。
        break;
      case HistoryGapVerdict.unknown:
        break;
    }
    return verdict;
  }

  /// 探服务端尾号；同一会话的并发探测合并成一次。
  Future<int?> _probeRemoteTail(String sessionId) {
    return _repairProbes.run(
      sessionId,
      () async {
        final DshClient? client = _client;
        if (client == null) return null;
        repairTraffic.probes++;
        try {
          final SessionProjections? projections = await client
              .projections(sessionId)
              .timeout(repairBudget.probeTimeout);
          return projections?.asOfSeq;
        } on Object catch (error) {
          repairTraffic.probeFailures++;
          AppLogger.instance.w(
            '补洞缺口探测失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
            tag: LogTag.ipc,
          );
          return null;
        }
      },
      onCoalesced: () => repairTraffic.coalesced++,
    );
  }

  /// 后台观察订阅（观察器专用）：**只从后台保留区取额度，绝不占前台保留位**。
  ///
  /// 返回 null 表示这一拍开不了流，调用方静默跳过即可（契约 07 §7.11.3：
  /// 后台额度失败不是错误，不发 open、不计失败，只记一条诊断）。
  /// 没连上电脑同样返回 null——观察器不该为「还没连」报错。
  Stream<DshEvent>? watchObserved(String sessionId) {
    final _WatchStream? opened = _openSessionStream(
      sessionId,
      purpose: StreamPurpose.observe,
      priority: StreamPriority.observe,
      // 观察流**固定不带游标、且不带 turnWindow**：只要增量 1 条，永不参与上游补洞。
      //
      // 宿主严格校验 `turnWindow.minMessages <= maxMessages`（超界直接回
      // `gateway/bad-request`）。旧实现只传 `maxMessages: 1` 却沿用默认
      // `TurnWindow(20, 2)`，导致全部观察流每 30 秒被拒一次。
      options: RemoteHistoryWindow.buildWatchOptions(
        maxMessages: kObserveWindowMessages,
        turnWindow: null,
      ),
    );
    if (opened != null) repairTraffic.observeFresh++;
    return opened?.stream;
  }

  /// 前台额度已满时等一个空位（有界等待，给重试入口用）。
  ///
  /// 返回 true 表示等到空位，false 表示超时仍未腾出。等待期间不动别人的前台
  /// 租约：契约 07 §7.11.3 只允许回收后台租约。
  Future<bool> waitForForegroundSlot({
    Duration timeout = const Duration(seconds: 3),
    Duration poll = const Duration(milliseconds: 100),
  }) async {
    final int gen = _generation;
    if (!_leaseLedger.isSlotFull(gen, StreamLeaseSlot.foreground)) return true;
    _leaseLedger.reclaimBackgroundForForeground(gen);
    final DateTime deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (!_leaseLedger.isSlotFull(gen, StreamLeaseSlot.foreground)) return true;
      if (gen != _generation) return false;
      await Future<void>.delayed(poll);
    }
    return !_leaseLedger.isSlotFull(gen, StreamLeaseSlot.foreground);
  }

  /// 会话列表（统一经唯一 [HostSessionDirectory] 收敛单飞、增量与 2 MiB 有界缓存）。
  Future<List<SessionSummary>> listSessions() async {
    final DshClient? client = _client;
    if (client == null) {
      throw HostLinkError(HostLinkErrorKind.notConfigured, '尚未连接电脑', retryable: true);
    }
    return sessionDirectory.listSessions();
  }

  /// 懒加载已归档会话并并入目录缓存（供远控抽屉开启「显示已归档」时调用）。
  Future<void> loadArchivedSessions() async {
    if (_client == null) return;
    await sessionDirectory.loadArchivedSessions();
  }

  /// 探测并刷新当前连接的 `partnerCapabilities`；旧宿主 0.6.9 自动落到 [PartnerCapabilities.legacy]。
  Future<PartnerCapabilities> refreshPartnerCapabilities() async {
    final DshClient? live = _client;
    final revision = _hostIdentity.snapshot.revision;
    final PartnerCapabilities next = live == null
        ? PartnerCapabilities.legacy
        : await PartnerCapabilityProbe.probeClient(
            live,
            describeOverride: _describeTransport == null
                ? null
                : () => _describeTransport(live),
          );
    if (_closed || !identical(live, _client) || revision != _hostIdentity.snapshot.revision) {
      return _partnerCapabilities;
    }
    _partnerCapabilities = next;
    _leaseLedger.applyNegotiatedLimits(maxStreams: next.limits.maxStreams);
    if (!_partnerCapabilitiesController.isClosed) {
      _partnerCapabilitiesController.add(next);
    }
    return next;
  }

  void _listenCarrierSessions(DshClient client) {
    unawaited(_carrierSessionSub?.cancel());
    _carrierSessionSub = null;
    final RemoteTunnelCarrier? carrier = _tunnelCarrier(client);
    if (carrier == null) return;
    _carrierSessionSub = carrier.sessions.listen((RemoteHostSession _) {
      unawaited(refreshPartnerCapabilities());
    });
  }

  /// 往上翻一页历史（20 条 / 2 轮），先命中本地缓存，缺的再走网络（07 §7.3.2）。
  ///
  /// [beforeSeq] 是当前已持有的最老 seq；返回的记录已按 seq 升序，
  /// 且不会插入占位空行。
  Future<HistoryPage> loadBefore(
    String sessionId, {
    required int beforeSeq,
    int maxMessages = RemoteHistoryWindow.pageMessages,
  }) {
    // ---- 1. 缓存直返：完整覆盖就一次网络都不发 ----
    //
    // 旧实现先查缓存、然后**仍然无条件**发请求，命中缓存等于没命中。实测
    // 同一窗口被重拉 2239 次、唯一窗口只有 173 种，就是这么来的。
    final scope = _storageScope;
    final int from = beforeSeq - maxMessages > 0 ? beforeSeq - maxMessages : 0;
    final int to = beforeSeq - 1;
    final Future<HistoryPage?> cached = _loadFromCacheOnly(
      sessionId,
      from: from,
      to: to,
      want: maxMessages,
    );
    // 缓存查询是异步的，先发起；下面按结果决定要不要走网络。
    return cached.then((HistoryPage? local) async {
      if (_closed || scope != _storageScope) throw StateError('连接目标已变化');
      if (local != null) {
        historyTraffic.cacheHits++;
        return local;
      }
      final List<SessionLogEvent> localEvents = await _loadLocalEvents(
        sessionId,
        from: from,
        to: to,
      );
      if (_closed || scope != _storageScope) throw StateError('连接目标已变化');
      final DshClient? client = _client;
      if (client == null) {
        if (localEvents.isEmpty) {
          throw HostLinkError(
            HostLinkErrorKind.notConfigured,
            '尚未连接电脑',
            retryable: true,
          );
        }
        // 未走网络：没有服务端 hasMore，按本窗口之外是否还有更早序号粗判。
        return HistoryPage(localEvents, from > 0);
      }
      // ---- 2. 退避期内不撞网络 ----
      if (!_historyBackoff.isAllowed(sessionId)) {
        historyTraffic.backoffSkipped++;
        if (localEvents.isNotEmpty) {
          return HistoryPage(localEvents, true);
        }
        throw HostLinkError(
          HostLinkErrorKind.unreachable,
          '历史暂时取不到，稍后重试',
          retryable: true,
          code: 'HISTORY_BACKOFF',
        );
      }
      // ---- 3. 同一 (sessionId, beforeSeq) 的并发请求合并 ----
      final String key = '$scope:$sessionId@$beforeSeq';
      final Future<HistoryPage>? running = _historyInFlight[key];
      if (running != null) {
        historyTraffic.coalesced++;
        final HistoryPage page = await running;
        return _mergePage(localEvents, page.events, page.hasMore);
      }
      final Future<HistoryPage> pending = _fetchAndMerge(
        client,
        sessionId,
        beforeSeq: beforeSeq,
        maxMessages: maxMessages,
        localEvents: localEvents,
      );
      _historyInFlight[key] = pending;
      try {
        return await pending;
      } finally {
        _historyInFlight.remove(key);
      }
    });
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _connectingAttempt++;
    _hostIdentity.close();
    await _stateSub?.cancel();
    _stateSub = null;
    await _kickSub?.cancel();
    _kickSub = null;
    await _carrierSessionSub?.cancel();
    _carrierSessionSub = null;
    await _kicks.close();
    _backgroundWarmer.stop();
    await sessionDirectory.close();
    _partnerCapabilities = PartnerCapabilities.legacy;
    if (!_partnerCapabilitiesController.isClosed) {
      await _partnerCapabilitiesController.close();
    }
    _leaseLedger.clear();
    _client = null;
    _connectedHostId = null;
    _connectedHostName = null;
    RemoteBackgroundKeepalive.instance.deactivate();
    await _account.close();
    await _states.close();
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  /// 把配置里的宿主 id 落到账号下的真实宿主。
  ///
  /// 三种情形，界面必须能分清（契约 07 §7.2.1）：
  /// - 配了 id：按 id 精确匹配，配错就报错，不偷偷换一台连上；
  /// - 没配 id 且账号下只有一台：就是它，并把 id 落回 `remote.host.id`——
  ///   否则每次启动都要再去列表里猜一次，用户看到的默认宿主也会跟着变；
  /// - 没配 id 且账号下有多台：不替用户选，报 [HostLinkErrorKind.notConfigured]
  ///   且 code 为 `DEFAULT_HOST_REQUIRED`，由界面要求先选一台。
  Future<RemoteHost> _resolveHost(HostRef host) async {
    final List<RemoteHost> hosts = await listHosts();
    final String? wanted = host.kind == HostKind.local ? (_settings.hostId ?? _autoHostId) : host.id;
    return pickHost(hosts, wanted);
  }

  /// 账号下只有一台宿主、且调用方没指定具体 id 时，它就是默认宿主。
  ///
  /// 拆成纯函数是为了能直接断言「会不会回写配置」，不必伪造账号网络。
  static bool wantsDefaultHost(List<RemoteHost> hosts, String? wanted) =>
      hosts.length == 1 && (wanted == null || wanted.isEmpty);

  /// 从账号下的宿主里挑一台（纯函数，便于单测；失败返回结构化错误）。
  ///
  /// - 指定了 id：必须精确命中，不替用户换一台；
  /// - 没指定且只有一台：选它；
  /// - 没指定且有多台：`DEFAULT_HOST_REQUIRED`，由界面要求先选。
  static RemoteHost pickHost(List<RemoteHost> hosts, String? wanted) {
    if (hosts.isEmpty) {
      throw const HostLinkError(HostLinkErrorKind.notConfigured, '账号下没有电脑', retryable: false);
    }
    final bool hasWanted = wanted != null && wanted.isNotEmpty;
    if (hasWanted) {
      for (final RemoteHost candidate in hosts) {
        if (candidate.id == wanted) return candidate;
      }
      throw const HostLinkError(HostLinkErrorKind.notConfigured, '配置的电脑不在账号下', retryable: false);
    }
    if (hosts.length == 1) return hosts.single;
    throw const HostLinkError(
      HostLinkErrorKind.notConfigured,
      '账号下有多台电脑，需先选定默认电脑',
      code: 'DEFAULT_HOST_REQUIRED',
      retryable: false,
    );
  }

  /// 默认实现：把自动选中的宿主 id 写回配置（下一次启动读到同一台）。
  ///
  /// 只写非敏感的 id，凭据仍只在 [RemoteHostSettings.secrets]。写失败不阻断
  /// 本次连接——本次进程内已经有 [_autoHostId]，下次启动大不了再自动选一次。
  static Future<void> writeDefaultHostId(String hostId) async {
    try {
      await writeExplicitRemoteDefaultHost(null, hostId);
    } catch (error) {
      // 存储不可用不影响本次连接，但不能静默：写回失败会让下次启动重新选宿主，
      // 留下带错误码的日志才能区分是存储权限还是设备侧异常。
      AppLogger.instance.w(
        '默认宿主 id 写回失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.ipc,
      );
    }
  }

  /// 首连接受并钉住宿主身份，之后由上游做固定校验（变更即拒绝）。
  Future<bool> _confirmNewHost(RemoteHost host) async {
    AppLogger.instance.i(
      '首次连接并钉住宿主身份 host=${host.id} trust=${host.trust.name}',
      tag: LogTag.ipc,
    );
    return true;
  }

  void _listenKicks() {
    _kickSub ??= _kicks.networkKicks().listen((_) => unawaited(_onKick()));
  }

  /// kick 之后该做什么（D51 的判据落到可执行的最小单元）。
  ///
  /// 单测直接断言这张表：`rebuildOpen=true` 时必须 `ignore`（同一次网络切换
  /// 只重建一次），这也是设备判据「飞行模式 60 秒一轮只出现一次
  /// `event=reconnect`」里「一次」的那一半。
  static KickDecision decideKick({
    required bool rebuildOpen,
    required HostLinkState state,
    required bool retryable,
  }) {
    if (rebuildOpen || (!retryable && state != HostLinkState.connected)) return KickDecision.ignore;
    switch (state) {
      case HostLinkState.connected:
        return KickDecision.probe;
      case HostLinkState.reconnecting:
        return KickDecision.rebuild;
      case HostLinkState.failed:
        return retryable ? KickDecision.rebuild : KickDecision.ignore;
      case HostLinkState.idle:
      case HostLinkState.connecting:
        return KickDecision.ignore;
    }
  }

  /// 收到一次 kick（回前台或切网）：立刻看一眼链路，不等 25 秒探测周期（§7.4.1）。
  ///
  /// 三态分派照上游 RelayHostLink.kick 的语义：
  /// - `connected`：先探活。探活失败说明链路已死，立刻重连；探活成功什么都不做
  ///   （切网后链路仍活的情况很常见，此时重连纯属自找断流）。
  /// - `reconnecting` / `failed`：不等退避计时器，直接重连。
  ///   不可重试（授权、身份不符、被替换）在非连接相位一律 ignore，重连只会刷日志。
  ///
  /// 不在 `idle`/`connecting` 上动作：前者还没连过，后者已经在连。
  Future<void> _onKick() async {
    final DshClient? client = _client;
    if (client == null) return;
    final KickDecision decision = decideKick(
      rebuildOpen: _kickRebuildOpen,
      state: _state,
      retryable: _lastError?.retryable ?? true,
    );
    if (decision == KickDecision.ignore) {
      // 同一次网络切换：已经重建过一次，后续 kick 只记诊断、不再动手。
      _diagnostics.record(
        event: RemoteLogEvent.healthProbe,
        result: 'skipped',
        reason: 'kick_dedup',
      );
      return;
    }
    if (decision == KickDecision.probe) {
      final RemoteTunnelCarrier? carrier = _tunnelCarrier(client);
      if (carrier == null) return;
      final bool alive = await carrier.probe(timeout: _tuner.healthTimeout);
      _diagnostics.record(
        event: RemoteLogEvent.healthProbe,
        result: alive ? 'ok' : 'dead',
        reason: 'kick',
      );
      if (!alive) _reconnectOnKick(client, reason: 'kick_probe_failed');
      return;
    }
    _reconnectOnKick(client, reason: 'kick_${_state.name}');
  }
  /// kick 触发的重建（D51 去抖）。
  ///
  /// 判据（设备）：飞行模式 60 秒一轮只出现一次 `event=reconnect`。
  /// 只在链路回到 `connected` 时重新开窗——用秒数开窗会在长断网里再放一次，
  /// 那正是「60 秒两三条重连」的成因。
  void _reconnectOnKick(DshClient client, {required String reason}) {
    _kickRebuildOpen = true;
    // 回收必须在 carrier.reconnect() 之前开始；跟随流按批重开由调用方在重连后自行申请。
    unawaited(_recycleBeforeReconnect());
    AppLogger.instance.i('远程 kick 重建链路 reason=$reason', tag: LogTag.ipc);
    _reconnectNow(client, reason: reason);
  }

  /// 立刻重连。有 carrier 时走 `carrier.reconnect()`（它会清掉终止性失败，
  /// 否则重连会被上游直接拒绝），否则退回 `mux.reconnect()`。
  ///
  /// 必须先同步推进 `_generation` 再异步关闭旧代流，避免异步关闭窗口内新开流撞上已退役代际。
  Future<void> _recycleBeforeReconnect() async {
    final int old = _generation;
    _generation = old + 1;
    await _leaseLedger.recycleGeneration(old);
    _diagnostics.record(
      event: RemoteLogEvent.reconnect,
      result: 'ok',
      reason: 'generation_recycled',
    );
  }

  /// 仅供测试：直接驱动重连前代际回收，验证 `_generation` 在异步关旧流前即已递增。
  @visibleForTesting
  Future<void> recycleBeforeReconnectForTesting() => _recycleBeforeReconnect();

  void _reconnectNow(DshClient client, {required String reason}) {
    final RemoteTunnelCarrier? carrier = _tunnelCarrier(client);
    if (carrier != null) {
      carrier.reconnect();
    } else {
      client.mux.reconnect();
    }
    AppLogger.instance.i('远程 kick 触发重连 reason=$reason state=${_state.name}', tag: LogTag.ipc);
  }

  /// 取隧道载体。`DshClient.carrier` 是 `DshCarrier` 基类型，
  /// 只有 `RemoteTunnelCarrier` 带 probe/reconnect；换成别的载体时按「无载体」处理。
  RemoteTunnelCarrier? _tunnelCarrier(DshClient client) {
    final Object carrier = client.carrier;
    return carrier is RemoteTunnelCarrier ? carrier : null;
  }

  void _listenStates() {
    _stateSub ??= _account.connectionStates.listen((RemoteConnectionState state) => _onConnectionState(state));
  }

  void _onConnectionState(RemoteConnectionState state) {
    final RemoteFailure? failure = state.failure;
    if (failure != null && state.phase != RemoteConnectionPhase.connected) {
      _lastError = _hostLinkErrorOfFailure(failure);
    }
    final String? transport = state.phase == RemoteConnectionPhase.connected
        ? _reportedConnectedTransport(this, state)
        : state.transport;
    if (transport != null) {
      _diagnostics.setPath(transport);
      _backgroundWarmer.setTransportPath(transport);
    } else {
      _backgroundWarmer.setTransportPath('');
    }
    RemoteTrafficMeter.instance.setTransportPath(transport);
    RemoteBackgroundKeepalive.instance.onPhase(state.phase, hostId: state.hostId);
    switch (state.phase) {
      case RemoteConnectionPhase.connecting:
        _emit(HostLinkState.connecting);
      case RemoteConnectionPhase.connected:
        _lastError = null;
        // 链路恢复：下一次网络切换重新拿到一次重建资格，并确保新代事件槽已登记。
        _kickRebuildOpen = false;
        if (!_leaseLedger.hasEventLeaseOf(_generation)) {
          _leaseLedger.acquireEventStream(_generation);
        }
        _emit(HostLinkState.connected);
      case RemoteConnectionPhase.reconnecting:
        // 进入重连相位就落一条：断网与久离两种场景的「是否发生整链重建」
        // 都以这个计数为判据（07 §7.8.1 第二问）。
        // 同一个状态会被上游推两遍（mux.states 与 failures 两个源），
        // 去重交给 diagnostics，否则一次断网记成两次重连。
        _diagnostics.recordReconnect(
          result: state.failure?.code ?? 'ok',
          reason: state.failure?.message ?? 'link_lost',
          at: state.at,
        );
        _emit(HostLinkState.reconnecting);
      case RemoteConnectionPhase.failed:
        _emit(HostLinkState.failed);
      case RemoteConnectionPhase.closed:
        // 链路关闭：同样算这一轮结束（否则下一次断网永远拿不到重建）。
        _kickRebuildOpen = false;
        // 上游多一个 closed；契约的闭集里没有它，映射到 idle。
        _emit(HostLinkState.idle);
    }
  }

  Future<DshEvent> _persist(
    DshClient client,
    RemoteSessionCache cache,
    String sessionId,
    DshEvent event,
  ) async {
    if (event is SessionLogEvent) {
      await cache.put(sessionId, event.seq, RemoteSessionCache.eventPayload(event));
      return event;
    }
    if (event is SessionSnapshotEvent) {
      final bool mismatched = await _isSnapshotTimelineMismatched(client, cache, sessionId, event);
      if (mismatched) {
        repairTraffic.rollbacks++;
        await cache.clear(sessionId);
        await _persistAll(sessionId, event.events, cache: cache);
        return SessionSnapshotEvent(
          sessionId: event.sessionId,
          header: event.header,
          cursor: event.cursor,
          events: event.events,
          hasMore: event.hasMore,
          projections: event.projections,
          assistantRevision: event.assistantRevision,
          activeAttempt: event.activeAttempt,
          isResync: false,
          followEpoch: event.followEpoch,
        );
      }
      await _persistAll(sessionId, event.events, cache: cache);
    }
    return event;
  }

  /// 校验快照是否与本地游标锚点发生时间线回滚或同序号分叉（契约 07 §7.3.5）。
  Future<bool> _isSnapshotTimelineMismatched(
    DshClient client,
    RemoteSessionCache cache,
    String sessionId,
    SessionSnapshotEvent snapshot,
  ) async {
    final ({int seq, int timeMs, String type})? anchor =
        await RemoteSessionCache.readCursorAnchor(cache, sessionId);
    if (anchor == null) return false;
    if (snapshot.cursor < anchor.seq) return true;

    for (final SessionLogEvent e in snapshot.events) {
      if (e.seq == anchor.seq) {
        return e.type != anchor.type || e.time.millisecondsSinceEpoch != anchor.timeMs;
      }
    }

    if (snapshot.isResync &&
        snapshot.events.isNotEmpty &&
        snapshot.events.first.seq > anchor.seq &&
        snapshot.cursor >= anchor.seq) {
      try {
        final HistoryPage probe = await client
            .history(
              sessionId,
              throughSeq: snapshot.cursor,
              beforeSeq: anchor.seq + 1,
              maxMessages: 1,
            )
            .timeout(repairBudget.probeTimeout);
        for (final SessionLogEvent e in probe.events) {
          if (e.seq == anchor.seq) {
            return e.type != anchor.type || e.time.millisecondsSinceEpoch != anchor.timeMs;
          }
        }
      } on Object {
        // 单条锚点探针遇网络异常静默放行，不阻断正常快照。
      }
    }
    return false;
  }

  Future<void> _persistAll(String sessionId, List<SessionLogEvent> events, {RemoteSessionCache? cache}) async {
    final RemoteSessionCache? target = cache ?? _cache;
    if (target == null || events.isEmpty) return;
    final Map<int, Object> payloads = <int, Object>{
      for (final SessionLogEvent event in events) event.seq: RemoteSessionCache.eventPayload(event),
    };
    await target.putAll(sessionId, payloads);
  }

  HostLinkError _toHostLinkError(RemoteConnectException error) => _hostLinkErrorOfFailure(error.failure);

  HostLinkError _record(HostLinkError error) {
    _lastError = error;
    AppLogger.instance.w('远程链路错误 kind=${error.kind.name} code=${error.code ?? '-'}', tag: LogTag.ipc);
    return error;
  }

  void _emit(HostLinkState next) {
    if (_state == next) return;
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }
}

/// 会话记录的可持久化形态：`{seq, time, type, data}`（回读用 [SessionLogEvent.fromJson]）。
typedef RemoteEventPayload = Map<String, Object?>;

/// 一次成功开流的结果：对外的流、账本租约与底层订阅。
///
/// 端口把三者一起交出去，是为了让「谁持有租约、谁负责取消订阅」在同一处
/// 说清楚：调用方只消费 [stream]，取消 [stream] 时由端口释放 [lease]。
class _WatchStream {
  const _WatchStream(this.stream, this.lease, this.subscription);

  final Stream<DshEvent> stream;
  final StreamLease lease;
  final StreamSubscription<DshEvent> subscription;
}
