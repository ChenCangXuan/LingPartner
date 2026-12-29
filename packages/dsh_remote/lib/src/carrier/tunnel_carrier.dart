// SPDX-FileCopyrightText: 2026 DSH Remote contributors
// SPDX-License-Identifier: MIT
// See THIRD_PARTY_NOTICES.md.
// dsh_client carrier over an authenticated ds-harness-remote connection: maps
// DshRpc / DshMux onto the Typert Remote tunnel RPCs (`harness.remote.call`,
// `harness.remote.stream.open|close`, `harness.remote.transfer.*`) and events
// (`harness.remote.frame`, `harness.remote.stream.closed`).
//
// DSHPartner 改动: 保留本仓只读流量观测探针（TunnelTrafficSample / onTraffic /
// defaultOnTraffic）与开流错误可重试判定表（remoteStreamErrorRetryable）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:dsh_client/dsh_client.dart';

import '../channel/rpc_client.dart';
import '../protocol/control.dart'
    show
        binaryUploadCapability,
        binaryUploadChunkBytes,
        lanUploadCapability,
        scopedUploadCapability,
        terminalConnectCodes;
import '../state.dart';
import '../transport/transport.dart';
import '../util/bytes.dart';
import 'lan_upload_carrier.dart';

export 'lan_upload_carrier.dart'
    show
        LanUploadAuth,
        LanUploadCarrier,
        LanUploadOffer,
        LanUploadSocketConnector,
        createLanUploadPrologue,
        isLanUploadAddress,
        lanUploadMinBytes,
        validateLanUploadOffer;

// DSHPartner 改动: 终态拒绝覆盖服务端通用 retryable 标记（契约 07 §7.11.5）。
const Set<String> _terminalRemoteErrorCodes = <String>{
  ...terminalConnectCodes,
  'METHOD_NOT_ALLOWED',
  'AUTH_FAILED',
  'UNAUTHORIZED',
  'HOST_NOT_TRUSTED',
  'TOKEN_EXPIRED',
};

bool _isTerminalRemoteError(String? code) => code != null && _terminalRemoteErrorCodes.contains(code);

bool _retryableFromUpstream(String? code, bool upstream, {bool transport = false}) {
  if (_isTerminalRemoteError(code)) return false;
  if (code == 'RATE_LIMITED') return true;
  if (transport) return true;
  return upstream;
}

// DSHPartner 改动: 开流失败是否可重试判定表（契约 07 §7.11.5）。
bool remoteStreamErrorRetryable({String? code, bool upstream = false, bool transport = false}) =>
    _retryableFromUpstream(code, upstream, transport: transport);

RemoteFailure _normalizedRemoteFailure(RemoteFailure failure) {
  if (!failure.retryable || !_isTerminalRemoteError(failure.code)) return failure;
  return RemoteFailure(failure.code, failure.message, retryable: false);
}

Map<String, Object?> _normalizedRetryableDetails(
  String code,
  Map<String, Object?> raw, {
  required bool upstream,
  bool remote = false,
}) {
  final details = <String, Object?>{...raw};
  details.remove('retryable');
  if (remote) details['remote'] = true;
  if (_retryableFromUpstream(code, upstream || raw['retryable'] == true)) {
    details['retryable'] = true;
  }
  return details;
}

/// Endpoints this client can forward through the Host's fixed allow-list.
/// Older Host plugins may still refuse entries added by newer versions.
const Set<String> harnessRemoteAllowlist = {
  r'$events',
  r'$events/result',
  'agentPresets/list',
  'agentPresets/read',
  'agentPresets/select',
  'commands/execute',
  'commands/list',
  'credentials/describe',
  'credentials/set',
  'credentials/unset',
  'directoryPicker/list',
  DsBotRpcTransport.callEndpoint,
  DsBotRpcTransport.feedEndpoint,
  'fileReferences/list',
  'goals/clear',
  'goals/complete',
  'goals/create',
  'goals/edit',
  'goals/pause',
  'goals/resume',
  'job/list',
  'job/follow',
  'llm/discoverModels',
  'llm/listConfigurableProviders',
  'llm/listProviders',
  'messageFeedback/delete',
  'messageFeedback/list',
  'messageFeedback/put',
  'pluginInventory/list',
  'pluginManager/listBundles',
  'pluginManager/listPlugins',
  'pluginManager/setBundleEnabled',
  'pluginManager/setPluginEnabled',
  'permissionPresets/catalog',
  'schedule/list',
  'schedule/catalog',
  'schedule/history',
  'schedule/update',
  'schedule/delete',
  'session/attachment',
  'session/cancel',
  'session/canOpenWorkspacePath',
  'session/control',
  'session/create',
  'session/follow',
  'session/fork',
  'session/list',
  'session/modelCatalog',
  'session/page',
  'session/prompt',
  'remoteAccess/follow',
  'session/projections',
  'session/initializeDefaultModel',
  'session/workspacePathApplications',
  'session/rename',
  'session/search',
  'session/selectModel',
  'session/updateQueue',
  'sessionReferenceResolver/candidates',
  'settings/describe',
  'settings/mutate',
  'settings/replace',
  'settings/update',
  'skills/list',
  'subagents/interruptByParent',
  'subagents/list',
  'subagents/prompt',
  'userQuestions/answer',
  'userQuestions/attachWait',
  'claudeCodeMods/watchBand',
  'claudeCodeMods/pressBand',
  'workspaceFiles/list',
  'workspaceFiles/stat',
  'workspaceFiles/read',
  'workspaceFiles/readBytes',
  'workspaceFiles/readAll',
  'workspaceFiles/readRelated',
  'workspaceFiles/changes',
  'officeToPdf/render',
  'officeToPdf/generation',
  'workspace/archiveSession',
  'workspace/create',
  'workspace/delete',
  'workspace/follow',
  'workspace/insertBefore',
  'workspace/insertSessionBefore',
  'workspace/rename',
  'workspace/unarchiveSession',
  'workspace/initializeDefault',
  'workspace/pinSession',
  'workspace/unpinSession',
  // Terminal endpoints (Host-configurable, `TERMINAL_DISABLED` when off).
  'terminal/environment',
  'terminal/shells',
  'terminal/list',
  'terminal/create',
  'terminal/write',
  'terminal/resize',
  'terminal/rename',
  'terminal/close',
  'terminal/follow',
  'terminal/retain',
};

// DSHPartner 改动: HostKit 3.0 顶层 partner.* RPC 白名单（与宿主 PARTNER_TOP_LEVEL_METHODS 双向对齐）。
const Set<String> partnerTopLevelMethods = {
  'partner.archive.readEntry',
  'partner.attachments.list',
  'partner.attachments.remove',
  'partner.attachments.revoke',
  'partner.attachments.markSent',
  'partner.file.streamChunk',
  'partner.session.readRawEvent',
  'partner.sessions.delta',
  'partner.sync.pull',
  'partner.sync.subscribe',
};

/// Endpoints whose binary results arrive as a base64 `data` string over the
/// tunnel (locally they are multipart, which the HTTP carrier rejects).
const Set<String> base64ResultEndpoints = {'workspaceFiles/readBytes', 'officeToPdf/render'};

/// Requests above this go through `harness.remote.transfer.*`.
const int directRemoteCallBytes = 2 * 1024 * 1024;

/// Decoded bytes per transfer chunk.
const int remoteTransferChunkBytes = 512 * 1024;

/// Largest transferred request or response.
const int maxRemoteTransferBytes = 288 * 1024 * 1024;

/// One live, authenticated connection to a Host, after
/// `harness.transport.describe`.
class RemoteHostSession {
  RemoteHostSession({
    required this.rpc,
    required this.capabilities,
    this.partnerCapabilities = const <String, Object?>{},
    this.compactV2Enabled = false,
    this.supportsLeaseResume = false,
    this.workspaceTypes,
    this.harnessVersion,
    this.transport = 'relay',
    this.connectionId,
    this.lanUploadAuth,
    this.lanUploadSocketConnector,
    this.networkDiagnostics,
    this.inspectNetwork,
  });

  final RemoteRpcClient rpc;

  /// `harness.transport.describe` capabilities (`harness.remote.v3`,
  /// `harness.remote.transfer.v1`, `remote.history.compact.v1`,
  /// `harness.terminal.v1`, ...).
  final List<String> capabilities;

  /// DSHPartner 改动: HostKit 3.0 扩展能力表（如 `compact.v2`、`binaryUpload.v1`）。
  final Map<String, Object?> partnerCapabilities;

  /// DSHPartner 改动: 当前连接是否已通过 `remote.history.configure` 协商启用 `smart_compact.v2`。
  final bool compactV2Enabled;

  /// DSHPartner 改动: 当前连接底层控制面是否与服务端协商通过 A5 租约续命能力。
  final bool supportsLeaseResume;
  final Object? workspaceTypes;

  /// Fresh authorized descriptor for this connection, never a cached listing.
  final String? harnessVersion;
  final String transport;

  /// Connection identifier bound to the Noise session (used by LAN upload prologue).
  final String? connectionId;

  /// Verified Noise static keys for establishing a LAN upload side-channel.
  final LanUploadAuth? lanUploadAuth;

  /// Optional test hook overriding the LAN upload WebSocket connector.
  final LanUploadSocketConnector? lanUploadSocketConnector;

  /// Initial payload-free snapshot; [inspectNetwork] refreshes native stats
  /// on demand without sending a health probe or starting a polling timer.
  final RemoteNetworkDiagnostics? networkDiagnostics;
  final Future<RemoteNetworkDiagnostics> Function()? inspectNetwork;

  bool get supportsTransfer => capabilities.contains('harness.remote.transfer.v1');
  bool get supportsStreamTransfer => capabilities.contains('harness.remote.stream.transfer.v1');
  bool get supportsCompactV2 => partnerCapabilities['compact.v2'] == true;

  /// Advertised RFC1918 IPv4 addresses for LAN direct uploads, if any.
  List<String> get lanUploadAddresses {
    final raw = partnerCapabilities['lanUploadAddresses'];
    if (raw is! List) return const <String>[];
    return [
      for (final item in raw)
        if (item is String && isLanUploadAddress(item)) item,
    ];
  }

  /// Active transport mode derived from diagnostics or transport label.
  RemoteTransportMode? get effectiveTransportMode {
    final diag = networkDiagnostics?.transportMode;
    if (diag != null) return diag;
    return switch (transport) {
      'lan' => RemoteTransportMode.lan,
      'p2p' => RemoteTransportMode.p2p,
      'turn' => RemoteTransportMode.turn,
      'relay' => RemoteTransportMode.relay,
      _ => null,
    };
  }

  /// Resolved connection identifier from explicit field or live secure channel.
  String? get resolvedConnectionId {
    final explicit = connectionId;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    try {
      final id = rpc.channel.info.connectionId;
      return id.isEmpty ? null : id;
    } on Object {
      return null;
    }
  }

  bool get isClosed => rpc.isClosed;

  Future<void> close() => rpc.close();
}

/// Opens a [RemoteHostSession]; throws [RemoteConnectException].
/// [previous] is the failure of the last attempt (e.g. `TOKEN_EXPIRED`
/// asks the opener to refresh the access token first).
typedef RemoteSessionOpener = Future<RemoteHostSession> Function(RemoteFailure? previous);

// DSHPartner 改动: 业务载荷流量样本（只读观测，不参与任何业务判定）。
class TunnelTrafficSample {
  const TunnelTrafficSample({
    required this.method,
    required this.direction,
    required this.bytes,
    this.isStreamFrame = false,
  });

  /// 业务方法名（Gateway endpoint）；归因不到时为 `unknown`。
  final String method;

  /// `tx`（本端发出）或 `rx`（本端收到）。
  final String direction;

  /// 载荷字节数，恒为正数。
  final int bytes;

  /// 是否来自 mux 流帧：true 按帧计数，false 按调用计数。
  final bool isStreamFrame;
}

/// [DshCarrier] over ds-harness-remote. Unary calls become
/// `harness.remote.call`; each [DshMux] link is one secure connection whose
/// logical streams map to `harness.remote.stream.*`. A lost data plane or
/// refused recovery is reported as link loss, so [DshMux] reconnects (new
/// connection, new `$events` generation, streams reopened) with its backoff.
/// Lease-backed Control recovery keeps this link and its existing streams.
///
/// Differences from the local carrier that callers see:
/// * only [harnessRemoteAllowlist] endpoints (others: `METHOD_NOT_ALLOWED`;
///   receipt staging via `fileUploads/upload` remains unavailable);
/// * workspace files use the separate [WorkspaceUploadCarrier] protocol;
/// * no uplink items on streams ([supportsUplink] is false);
/// * requests above 2 MiB use chunked transfers (Host must declare
///   `harness.remote.transfer.v1`), single messages are capped at 4 MiB;
/// * Host / tunnel refusals (`METHOD_NOT_ALLOWED`, `RPC_TIMEOUT`,
///   `RATE_LIMITED`, ...) surface as `{ok: false}` [DshRemoteException]s.
class RemoteTunnelCarrier extends DshCarrier implements WorkspaceUploadCarrier, SessionAttachmentsCarrier {
  RemoteTunnelCarrier({
    required this.hostId,
    required RemoteSessionOpener open,
    this.callTimeout = const Duration(seconds: 65),
    this.streamControlTimeout = const Duration(seconds: 15),
    this.healthInterval = const Duration(seconds: 25),
    this.healthTimeout = const Duration(seconds: 10),
    DshTracer? tracer,
    this.onTraffic,
    this.lanUploadSocketConnector,
  }) : _open = open,
       _tracer = tracer;

  final String hostId;
  final RemoteSessionOpener _open;

  /// Unary deadline (the Host caps one call at 60 s).
  final Duration callTimeout;
  final Duration streamControlTimeout;

  /// `harness.transport.describe` health probe cadence and deadline. The
  /// periodic probe is skipped while the Host keeps sending: a busy channel is
  /// a live one, and a probe queued behind a large transfer on a slow link
  /// could time out and tear down a healthy connection.
  final Duration healthInterval;
  final Duration healthTimeout;
  final DshTracer? _tracer;

  // DSHPartner 改动: 只读流量观测探针与归因表。
  final void Function(TunnelTrafficSample sample)? onTraffic;
  static void Function(TunnelTrafficSample sample)? defaultOnTraffic;
  final LanUploadSocketConnector? lanUploadSocketConnector;
  final Map<String, String> _streamMethods = <String, String>{};
  final Map<String, String> _transferMethods = <String, String>{};

  RemoteHostSession? _session;
  Future<RemoteHostSession>? _opening;
  Timer? _health;
  Future<bool>? _probing;
  bool _closed = false;
  RemoteFailure? _lastFailure;
  final StreamController<RemoteFailure> _failures = StreamController.broadcast();
  final StreamController<RemoteHostSession> _sessions = StreamController.broadcast();

  @override
  String get kind => 'remote-relay';

  @override
  String? get hostVersion => _session?.isClosed == false ? _session?.harnessVersion : null;

  @override
  DshTracer? get tracer => _tracer;

  @override
  bool get supportsUplink => false;

  @override
  bool allowsEndpoint(String endpoint) => harnessRemoteAllowlist.contains(endpoint);

  @override
  bool get supportsWorkspaceUpload =>
      !_closed && _session?.isClosed == false && _session!.capabilities.contains('workspace.upload.v1');

  @override
  bool get supportsScopedUpload =>
      supportsWorkspaceUpload && _session!.capabilities.contains(scopedUploadCapability);

  bool get supportsBinaryUpload =>
      supportsWorkspaceUpload && _session!.capabilities.contains(binaryUploadCapability);

  bool get supportsLanUpload =>
      supportsWorkspaceUpload && _session!.capabilities.contains(lanUploadCapability);

  List<String> get lanUploadAddresses =>
      _session?.isClosed == false ? _session!.lanUploadAddresses : const <String>[];

  @override
  bool get supportsAttachmentsList =>
      !_closed && _session?.isClosed == false && _session!.partnerCapabilities['attachmentsList'] == true;

  @override
  bool get supportsAttachmentsRemove =>
      !_closed && _session?.isClosed == false && _session!.partnerCapabilities['attachmentsRemove'] == true;

  // Absolute protocol bound only. The Host authoritatively checks its current
  // path and supported limit; do not infer either from a claimed P2P session.
  @override
  int get maxWorkspaceUploadBytes => 1024 * 1024 * 1024;

  /// The live connection, if any.
  RemoteHostSession? get session => _session;

  /// Capabilities of the live (or last) Host connection.
  List<String> get capabilities => _lastCapabilities;

  @override
  Set<String>? get peerCapabilities => _lastCapabilities.isEmpty ? null : _lastCapabilities.toSet();
  List<String> _lastCapabilities = const [];

  // DSHPartner 改动: 最近一次握手拿到的 HostKit 3.0 扩展能力与 compact.v2 / 租约续命状态。
  Map<String, Object?> _lastPartnerCapabilities = const <String, Object?>{};
  bool _compactV2Enabled = false;
  bool _supportsLeaseResume = false;

  Map<String, Object?> get partnerCapabilities => _lastPartnerCapabilities;
  bool get supportsCompactV2 => _lastPartnerCapabilities['compact.v2'] == true;
  bool get compactV2Enabled => _compactV2Enabled;
  bool get supportsLeaseResume => _supportsLeaseResume;

  RemoteFailure? get lastFailure => _lastFailure;

  /// Every failed attempt or dropped connection.
  Stream<RemoteFailure> get failures => _failures.stream;

  /// Every newly established connection.
  Stream<RemoteHostSession> get sessions => _sessions.stream;

  bool get isClosed => _closed;

  // ---------------------------------------------------------------------------
  // Connection state (derived from the attached mux + carrier failures)

  final StreamController<RemoteConnectionState> _states = StreamController.broadcast();
  RemoteConnectionState? _state;
  StreamSubscription<DshConnectionState>? _muxStates;
  StreamSubscription<RemoteFailure>? _failureStates;

  /// connecting / connected / reconnecting / failed / closed, with the
  /// failure behind each non-connected state. Requires [attachMux].
  Stream<RemoteConnectionState> get states => _states.stream;

  RemoteConnectionState? get state => _state;

  DshMux? _mux;

  /// Derives [states] from [mux] (the [DshClient.mux] using this carrier).
  void attachMux(DshMux mux) {
    _mux = mux;
    _muxStates?.cancel();
    _failureStates?.cancel();
    void update([Object? _]) => _deriveState(mux);
    _muxStates = mux.states.listen(update);
    _failureStates = failures.listen(update);
    update();
  }

  void _deriveState(DshMux mux) {
    final phase = switch (mux.state) {
      DshConnectionState.idle => null,
      DshConnectionState.connecting => RemoteConnectionPhase.connecting,
      DshConnectionState.connected => RemoteConnectionPhase.connected,
      DshConnectionState.reconnecting => RemoteConnectionPhase.reconnecting,
      DshConnectionState.unauthorized => RemoteConnectionPhase.failed,
      DshConnectionState.closed => RemoteConnectionPhase.closed,
    };
    if (phase == null) return;
    RemoteFailure? failure;
    if (phase != RemoteConnectionPhase.connected && phase != RemoteConnectionPhase.closed) {
      failure = _lastFailure ?? _failureFromError(mux.lastError);
    }
    final previous = _state;
    if (previous != null && previous.phase == phase && previous.failure?.code == failure?.code) {
      return;
    }
    final next = RemoteConnectionState(
      phase,
      hostId: hostId,
      failure: failure,
      transport: phase == RemoteConnectionPhase.connected ? (_session?.transport ?? 'relay') : null,
      at: DateTime.now(),
    );
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  static RemoteFailure? _failureFromError(Object? error) {
    final failure = switch (error) {
      null => null,
      DshCarrierRefusedException(:final code, :final message) => RemoteFailure(code, message, retryable: false),
      DshTransportException(:final cause) when cause is RemoteFailure => cause,
      DshException(:final message) => RemoteFailure('CONNECTION_FAILED', message, retryable: true),
      _ => RemoteFailure('CONNECTION_FAILED', '$error', retryable: true),
    };
    return failure == null ? null : _normalizedRemoteFailure(failure);
  }

  // ---------------------------------------------------------------------------
  // Session management

  Future<RemoteHostSession> _ensureSession() {
    if (_closed) return Future.error(const DshClosedException('remote carrier closed'));
    final current = _session;
    if (current != null && !current.isClosed) return Future.value(current);
    return _opening ??= _openSession().whenComplete(() => _opening = null);
  }

  Future<RemoteHostSession> _openSession() async {
    // A terminal failure (identity mismatch, replaced by another client,
    // signed out, ...) sticks until [reconnect]: never fight over the
    // connection or retry into a refused identity.
    final sticky = _lastFailure;
    if (sticky != null && !sticky.retryable) throw _toDshException(sticky);
    final RemoteHostSession session;
    try {
      session = await _open(_lastFailure);
    } on RemoteConnectException catch (error) {
      final normalized = _normalizedRemoteFailure(error.failure);
      _recordFailure(normalized);
      throw _toDshException(normalized);
    }
    if (_closed) {
      unawaited(session.close());
      throw const DshClosedException('remote carrier closed');
    }
    _session = session;
    _lastFailure = null;
    _lastCapabilities = session.capabilities;
    _lastPartnerCapabilities = session.partnerCapabilities;
    _compactV2Enabled = session.compactV2Enabled;
    _supportsLeaseResume = session.supportsLeaseResume;
    unawaited(
      session.rpc.done.then((reason) {
        if (_session == session) {
          _session = null;
          _health?.cancel();
          if (reason.code != 'CLIENT_CLOSED') {
            _recordFailure(RemoteFailure(reason.code, reason.message, retryable: reason.retryable));
          }
        }
      }),
    );
    _startHealth(session);
    if (!_sessions.isClosed) _sessions.add(session);
    return session;
  }

  void _recordFailure(RemoteFailure failure) {
    final normalized = _normalizedRemoteFailure(failure);
    _lastFailure = normalized;
    if (!_failures.isClosed) _failures.add(normalized);
  }

  void _startHealth(RemoteHostSession session) {
    _health?.cancel();
    _health = Timer.periodic(healthInterval, (_) {
      if (_session == session && !session.isClosed && session.rpc.sinceInbound >= healthInterval) unawaited(probe());
    });
  }

  /// Checks an established tunnel now; simultaneous checks share one RPC.
  Future<bool> probe({Duration? timeout}) {
    final session = _session;
    if (session == null) return Future.value(true);
    session.rpc.channel.checkControlHealth();
    return _probing ??= _check(session, timeout ?? healthTimeout).whenComplete(() => _probing = null);
  }

  Future<bool> _check(RemoteHostSession session, Duration timeout) async {
    try {
      await session.rpc.call('harness.transport.describe', const <String, Object?>{}, timeout: timeout);
    } on RemoteRpcException catch (error) {
      if (!error.isLocal || _session != session) return true; // a Host answer is a healthy channel
      if (error.code == 'RATE_LIMITED') return true; // No RPC slot was available to send the probe.
      _recordFailure(RemoteFailure('CONNECTION_FAILED', 'Health check failed: ${error.message}', retryable: true));
      await session.close();
      return false;
    }
    return true;
  }

  /// Clears a terminal failure and reconnects now (after the user fixed
  /// the cause: signed in again, re-trusted the Host, or wants this device
  /// to take the connection back).
  void reconnect() {
    _lastFailure = null;
    final mux = _mux;
    if (mux != null) {
      mux.reconnect();
    } else {
      final session = _session;
      if (session != null) unawaited(_closeSession(session));
    }
  }

  Future<void> _closeSession(RemoteHostSession session) async {
    if (_session == session) {
      _session = null;
      _health?.cancel();
    }
    await session.close();
  }

  static DshException _toDshException(RemoteFailure failure) => failure.retryable
      ? DshTransportException('${failure.code}: ${failure.message}', failure)
      : DshCarrierRefusedException(failure.code, failure.message);

  // ---------------------------------------------------------------------------
  // DSHPartner 改动: 只读流量观测（五个派发点共用同一出口）

  void _emitTraffic(String method, String direction, int bytes, {bool isStreamFrame = false}) {
    if (bytes <= 0) return;
    final void Function(TunnelTrafficSample sample)? sink = onTraffic ?? defaultOnTraffic;
    if (sink == null) return;
    try {
      sink(
        TunnelTrafficSample(
          method: method,
          direction: direction,
          bytes: bytes,
          isStreamFrame: isStreamFrame,
        ),
      );
    } on Object {
      /* 观测失败不影响业务。 */
    }
  }

  static int _payloadBytes(Object? value) {
    if (value == null) return 0;
    if (value is String) return utf8.encode(value).length;
    try {
      return utf8.encode(jsonEncode(value)).length;
    } on Object {
      return 0;
    }
  }

  String _resolveStreamMethod(String streamId) => _streamMethods[streamId] ?? 'unknown';

  // ---------------------------------------------------------------------------
  // Unary calls

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (!allowsEndpoint(endpoint)) {
      return RpcError(
        DshRemoteException('METHOD_NOT_ALLOWED', 'The endpoint $endpoint is not available over ds-harness-remote.', {
          'endpoint': endpoint,
        }),
      );
    }
    final session = await _ensureSession();
    final request = <String, Object?>{
      'endpoint': endpoint,
      'payload': {'args': args},
    };
    _tracer?.call(DshTraceEntry('out', 'rpc', {'endpoint': endpoint, 'args': args}));
    final encoded = utf8.encode(jsonEncode(request));
    final isDsBotCall = endpoint == DsBotRpcTransport.callEndpoint;
    Object? response;
    try {
      // The team snapshot can be large, but reading it can also bootstrap a Bot.
      // Transfer it from the start rather than re-dispatching it on overflow.
      if (encoded.length > directRemoteCallBytes ||
          (isDsBotCall && args['endpoint'] == 'state' && session.supportsTransfer)) {
        response = await _callTransferred(session, endpoint, encoded, timeout);
      } else {
        // DSHPartner 改动: 记录直发请求的载荷字节数；走分块传输只在分片处派发避免重复计数。
        _emitTraffic(endpoint, 'tx', encoded.length);
        try {
          response = await session.rpc.call('harness.remote.call', request, timeout: timeout ?? callTimeout);
        } on RemoteRpcException catch (error) {
          // The Host checks response size after executing the request. A
          // transfer retry would execute it again, not retrieve its result.
          if (error.isLocal ||
              error.code != 'RESPONSE_TOO_LARGE' ||
              endpoint == 'commands/execute' ||
              endpoint == 'settings/mutate' ||
              endpoint == 'settings/update' ||
              endpoint == 'settings/replace' ||
              isDsBotCall) {
            rethrow;
          }
          // DSHPartner 改动: 回执过大改走分块时请求体已按整份记过一次，分片不再重复记。
          response = await _callTransferred(session, endpoint, encoded, timeout, countChunks: false);
        }
      }
    } on RemoteRpcException catch (error) {
      final result = _foldRpcFailure(endpoint, error);
      _tracer?.call(DshTraceEntry('in', 'rpc', {'endpoint': endpoint, 'error': error.code}));
      return result;
    }
    // DSHPartner 改动: 记录直发或内联响应载荷字节数。
    _emitTraffic(endpoint, 'rx', _payloadBytes(response));
    final result = _parseResult(endpoint, response);
    _tracer?.call(DshTraceEntry('in', 'rpc', {'endpoint': endpoint, 'body': response}));
    return result;
  }

  /// Host refusals become `{ok: false}`; local deadline/loss become
  /// [DshTransportException] (the call's outcome is unknown: do not blindly
  /// retry mutations).
  RpcResult _foldRpcFailure(String endpoint, RemoteRpcException error) {
    if (error.isLocal &&
        !_isTerminalRemoteError(error.code) &&
        error.code != 'FRAME_TOO_LARGE' &&
        error.code != 'RATE_LIMITED') {
      throw DshTransportException(
        error.code == 'RPC_TIMEOUT'
            ? '$endpoint timed out over the remote tunnel'
            : 'remote connection lost during $endpoint: ${error.message}',
        error,
      );
    }
    return RpcError(
      DshRemoteException(error.code, error.message, {
        ..._normalizedRetryableDetails(
          error.code,
          asMapOrEmpty(error.details),
          upstream: error.retryable,
          remote: true,
        ),
      }),
    );
  }

  RpcResult _parseResult(String endpoint, Object? response) {
    final map = asMap(response);
    if (map == null) throw DshProtocolException('$endpoint: invalid remote Gateway result');
    if (map['ok'] == true) return RpcOk(map['value']);
    final error = asMap(map['error']);
    if (map['ok'] == false && error != null && error['code'] is String && error['message'] is String) {
      final parsed = DshRemoteException.fromJson(error);
      return RpcError(
        DshRemoteException(
          parsed.code,
          parsed.message,
          _normalizedRetryableDetails(parsed.code, asMapOrEmpty(parsed.details), upstream: false),
        ),
      );
    }
    throw DshProtocolException('$endpoint: invalid remote Gateway failure');
  }

  Future<Object?> _callTransferred(
    RemoteHostSession session,
    String endpoint,
    Uint8List encoded,
    Duration? timeout, {
    bool countChunks = true,
  }) async {
    if (!session.supportsTransfer) {
      throw RemoteRpcException(
        'FRAME_TOO_LARGE',
        '$endpoint needs a chunked transfer, which this Host does not support.',
        isLocal: true,
      );
    }
    if (encoded.length > maxRemoteTransferBytes) {
      throw const RemoteRpcException(
        'FRAME_TOO_LARGE',
        'The request exceeds the 288 MiB transfer limit.',
        isLocal: true,
      );
    }
    final rpc = session.rpc;
    final perCall = timeout ?? callTimeout;
    final transferId = uuidV7();
    final totalChunks = (encoded.length + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes;
    // DSHPartner 改动: 写入 transfer 归因表。
    _transferMethods[transferId] = endpoint;
    try {
      await rpc.call('harness.remote.transfer.open', {
        'transferId': transferId,
        'totalBytes': encoded.length,
        'totalChunks': totalChunks,
      }, timeout: perCall);
      for (var index = 0; index < totalChunks; index++) {
        final start = index * remoteTransferChunkBytes;
        final end = start + remoteTransferChunkBytes < encoded.length
            ? start + remoteTransferChunkBytes
            : encoded.length;
        await rpc.call('harness.remote.transfer.chunk', {
          'transferId': transferId,
          'index': index,
          'data': base64Encode(Uint8List.sublistView(encoded, start, end)),
        }, timeout: perCall);
        // DSHPartner 改动: 记录原始分片字节数（不含 base64 膨胀）。
        if (countChunks) _emitTraffic(_transferMethods[transferId] ?? 'unknown', 'tx', end - start);
      }
      final committed = asMapOrEmpty(
        await rpc.call('harness.remote.transfer.commit', {'transferId': transferId}, timeout: perCall),
      );
      if (committed['kind'] == 'inline') return committed['response'];
      final totalBytes = asInt(committed['totalBytes']);
      final responseChunks = asInt(committed['totalChunks']);
      if (committed['kind'] != 'chunked' ||
          committed['transferId'] != transferId ||
          totalBytes == null ||
          totalBytes <= 0 ||
          totalBytes > maxRemoteTransferBytes ||
          responseChunks != (totalBytes + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes) {
        throw DshProtocolException('$endpoint: invalid remote transfer descriptor');
      }
      final out = BytesBuilder(copy: false);
      for (var index = 0; index < responseChunks!; index++) {
        final chunk = asMapOrEmpty(
          await rpc.call('harness.remote.transfer.read', {'transferId': transferId, 'index': index}, timeout: perCall),
        );
        final data = asString(chunk['data']);
        if (chunk['transferId'] != transferId || chunk['index'] != index || data == null) {
          throw DshProtocolException('$endpoint: out-of-order remote transfer chunk');
        }
        final Uint8List bytes;
        try {
          bytes = base64Decode(data);
        } on FormatException {
          throw DshProtocolException('$endpoint: malformed remote transfer chunk');
        }
        final remaining = totalBytes - index * remoteTransferChunkBytes;
        final expected = remaining < remoteTransferChunkBytes ? remaining : remoteTransferChunkBytes;
        if (bytes.length != expected || base64Encode(bytes) != data) {
          throw DshProtocolException('$endpoint: non-canonical remote transfer chunk');
        }
        out.add(bytes);
        // DSHPartner 改动: 记录分块响应原始字节数。
        _emitTraffic(endpoint, 'rx', bytes.length);
      }
      final bytes = out.takeBytes();
      final decoded = bytes.length > _decodeTransferInBackgroundBytes
          ? await _decodeLargeTransfer(bytes, tryDecodeJson)
          : tryDecodeJson(utf8.decode(bytes));
      if (decoded == null) throw DshProtocolException('$endpoint: remote transfer is not JSON');
      return decoded;
    } finally {
      _transferMethods.remove(transferId);
      // An open timeout can follow allocation on the Host. Closing a missing
      // UUID is harmless; keep cleanup on this request's original connection.
      unawaited(
        rpc
            .call('harness.remote.transfer.close', {'transferId': transferId}, timeout: const Duration(seconds: 5))
            .then((_) {}, onError: (Object _) {}),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Workspace files (independent top-level RPCs, not Gateway endpoints).
  // Wire contract: plugin 0.6.2, ds-harness-remote commit 479b943.

  @override
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(
    String sessionId,
    List<int> bytes, {
    required String name,
    String? placement,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final session = _session;
    if (!supportsWorkspaceUpload || session == null) {
      throw const DshRemoteException(
        'WORKSPACE_UPLOAD_UNSUPPORTED',
        'The live Host connection does not support workspace uploads.',
      );
    }
    if (sessionId.isEmpty || sessionId.length > 512) {
      throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload session.');
    }
    if (!isSafeWorkspaceUploadName(name)) {
      throw const DshRemoteException('UPLOAD_INVALID_NAME', 'Invalid workspace upload file name.');
    }
    final totalBytes = bytes.length;
    if (totalBytes > maxWorkspaceUploadBytes) {
      throw const DshRemoteException(
        'WORKSPACE_UPLOAD_TOO_LARGE',
        'Workspace uploads exceed the 1 GiB protocol limit.',
      );
    }

    final useScoped = placement == 'scoped' && supportsScopedUpload;
    if (useScoped) {
      return _uploadScopedWorkspaceFile(
        session,
        sessionId,
        bytes,
        name: name,
        ownerId: ownerId,
        onProgress: onProgress,
      );
    }

    final uploadId = uuidV7();
    final scope = <String, Object?>{'sessionId': sessionId, 'uploadId': uploadId};
    var committed = false;
    try {
      final opened = asMap(
        await _workspaceUploadCall(session, 'workspace.upload.open', {
          ...scope,
          'name': name,
          'totalBytes': totalBytes,
        }),
      );
      final chunkBytes = opened?['chunkBytes'];
      if (opened?['uploadId'] != uploadId || chunkBytes is! int || chunkBytes < 1 || chunkBytes > 64 * 1024) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      for (var offset = 0; offset < totalBytes;) {
        final end = offset + chunkBytes < totalBytes ? offset + chunkBytes : totalBytes;
        final chunk = bytes.sublist(offset, end);
        if (chunk.any((byte) => byte < 0 || byte > 255)) {
          throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload bytes.');
        }
        final ack = asMap(
          await _workspaceUploadCall(session, 'workspace.upload.chunk', {
            ...scope,
            'offset': offset,
            'data': base64Encode(chunk),
          }),
        );
        if (ack?['uploadId'] != uploadId || ack?['receivedBytes'] != end || ack?['receivedBytes'] is! int) {
          throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload chunk acknowledgement.');
        }
        offset = end;
        onProgress?.call(offset, totalBytes);
      }
      final result = asMap(await _workspaceUploadCall(session, 'workspace.upload.commit', scope));
      final finalName = result?['name'];
      if (finalName is! String ||
          // The Host may append the longest collision suffix, ' (9999)'.
          !isSafeWorkspaceUploadName(finalName, maxBytes: 227) ||
          result?['path'] != './$finalName' ||
          result?['bytes'] != totalBytes ||
          result?['bytes'] is! int) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload commit result.');
      }
      committed = true;
      onProgress?.call(totalBytes, totalBytes);
      return WorkspaceUploadedFile(name: finalName, path: './$finalName', bytes: totalBytes);
    } finally {
      if (!committed) {
        // Even an open timeout can leave an allocation. Never reconnect or
        // replay a mutation; abort only this UUID on its original connection.
        unawaited(
          session.rpc
              .call('workspace.upload.abort', scope, timeout: const Duration(seconds: 5))
              .then((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  Future<WorkspaceUploadedFile> _uploadScopedWorkspaceFile(
    RemoteHostSession session,
    String sessionId,
    List<int> bytes, {
    required String name,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final totalBytes = bytes.length;
    final Uint8List rawBytes;
    if (bytes is Uint8List) {
      rawBytes = bytes;
    } else {
      for (final byte in bytes) {
        if (byte < 0 || byte > 255) {
          throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload bytes.');
        }
      }
      rawBytes = Uint8List.fromList(bytes);
    }

    final fileSha256 = totalBytes > _hashUploadInBackgroundBytes
        ? await _hashLargeUpload(rawBytes)
        : _computeSha256Hex(rawBytes);

    if (_closed || _session != session || session.isClosed) {
      throw const DshTransportException('remote connection lost during workspace.upload', null);
    }

    // Attempt direct authenticated LAN side-channel for large files on LAN.
    final addresses = session.lanUploadAddresses;
    final auth = session.lanUploadAuth;
    final connectionId = session.resolvedConnectionId;
    if (session.effectiveTransportMode == RemoteTransportMode.lan &&
        supportsLanUpload &&
        totalBytes > lanUploadMinBytes &&
        addresses.isNotEmpty &&
        auth != null &&
        connectionId != null) {
      final lanCarrier = LanUploadCarrier(
        openOffer: (params) => _workspaceUploadCall(session, 'workspace.upload.lan.open', params),
        connectionId: connectionId,
        auth: auth,
        addresses: addresses,
        socketConnector: session.lanUploadSocketConnector ?? lanUploadSocketConnector,
        callTimeout: callTimeout,
      );
      final lanResult = await lanCarrier.tryUpload(
        sessionId: sessionId,
        bytes: rawBytes,
        name: name,
        placement: 'scoped',
        sha256: fileSha256,
        ownerId: ownerId,
        onProgress: onProgress,
      );
      if (lanResult != null) {
        return lanResult;
      }
      if (_closed || _session != session || session.isClosed) {
        throw const DshTransportException('remote connection lost during workspace.upload', null);
      }
    }

    // Main tunnel scoped upload (always allocates a fresh uploadId).
    final uploadId = uuidV7();
    final scope = <String, Object?>{'sessionId': sessionId, 'uploadId': uploadId};
    final useBinary = supportsBinaryUpload;
    var committed = false;
    var preserveStaging = false;
    try {
      final openParams = <String, Object?>{
        ...scope,
        'name': name,
        'totalBytes': totalBytes,
        'placement': 'scoped',
        'sha256': fileSha256,
        if (ownerId != null && ownerId.isNotEmpty) 'ownerId': ownerId,
        if (useBinary) 'encoding': 'binary-v1',
        if (useBinary) 'windowMax': 5,
      };
      final opened = asMap(await _workspaceUploadCall(session, 'workspace.upload.open', openParams));
      if (opened == null || opened['uploadId'] != uploadId) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      if (opened['instant'] == true) {
        final uploaded = parseWorkspaceUploadResult(
          opened['result'],
          expectedBytes: totalBytes,
          scoped: true,
          instant: true,
          ownerId: ownerId,
          sha256: fileSha256,
        );
        committed = true;
        onProgress?.call(totalBytes, totalBytes);
        return uploaded;
      }

      final encoding = opened['encoding'];
      if (encoding != null && encoding != 'binary-v1') {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      final activeBinary = useBinary && (encoding == null || encoding == 'binary-v1');
      final maxChunk = activeBinary ? binaryUploadChunkBytes : 64 * 1024;
      final chunkBytes = opened['chunkBytes'];
      if (chunkBytes is! int || chunkBytes < 1 || chunkBytes > maxChunk) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      final rawResume = opened['resumeOffset'];
      if (rawResume != null && (rawResume is! int || rawResume < 0 || rawResume > totalBytes)) {
        throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload open acknowledgement.');
      }
      final startOffset = (rawResume as int?) ?? 0;
      if (startOffset > 0) {
        onProgress?.call(startOffset, totalBytes);
      }

      if (activeBinary) {
        await uploadChunksWithWindow(
          bytes: rawBytes,
          uploadId: uploadId,
          startOffset: startOffset,
          chunkBytes: chunkBytes,
          windowSize: tunnelBinaryUploadWindowSize,
          sendChunk: (offset, chunk) => _workspaceUploadCall(session, 'workspace.upload.chunk.binary', {
            ...scope,
            'offset': offset,
            'data': chunk,
          }),
          onProgress: onProgress,
        );
      } else {
        for (var offset = startOffset; offset < totalBytes;) {
          final end = offset + chunkBytes < totalBytes ? offset + chunkBytes : totalBytes;
          final chunk = Uint8List.sublistView(rawBytes, offset, end);
          final ack = asMap(
            await _workspaceUploadCall(session, 'workspace.upload.chunk', {
              ...scope,
              'offset': offset,
              'data': base64Encode(chunk),
            }),
          );
          if (ack?['uploadId'] != uploadId || ack?['receivedBytes'] != end || ack?['receivedBytes'] is! int) {
            throw const DshRemoteException('INVALID_MESSAGE', 'Invalid workspace upload chunk acknowledgement.');
          }
          offset = end;
          onProgress?.call(offset, totalBytes);
        }
      }

      final result = await _workspaceUploadCall(session, 'workspace.upload.commit', scope);
      final uploaded = parseWorkspaceUploadResult(
        result,
        expectedBytes: totalBytes,
        scoped: true,
        instant: false,
        ownerId: ownerId,
        sha256: fileSha256,
      );
      committed = true;
      onProgress?.call(totalBytes, totalBytes);
      return uploaded;
    } on DshTransportException {
      // 网络断开/超时保留 .part 供 30 分钟续传，避免并发重试时 abort 误删新上传。
      preserveStaging = true;
      rethrow;
    } on DshClosedException {
      preserveStaging = true;
      rethrow;
    } on TimeoutException {
      preserveStaging = true;
      rethrow;
    } on DshRemoteException catch (error) {
      if (error.details['retryable'] == true) {
        preserveStaging = true;
      }
      rethrow;
    } finally {
      if (!committed && !preserveStaging) {
        unawaited(
          session.rpc
              .call('workspace.upload.abort', scope, timeout: const Duration(seconds: 5))
              .then((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  @override
  Future<SessionAttachmentsResult> listSessionAttachments(String sessionId) async {
    final session = _session;
    if (!supportsAttachmentsList || session == null) {
      throw const DshRemoteException(
        'ATTACHMENTS_LIST_UNSUPPORTED',
        'The live Host connection does not support listing session attachments.',
      );
    }
    if (sessionId.isEmpty || sessionId.length > 512) {
      throw const DshRemoteException('INVALID_MESSAGE', 'Invalid session id.');
    }
    final response = await callPartnerRpc('partner.attachments.list', {'sessionId': sessionId});
    return SessionAttachmentsResult.fromJson(response, fallbackSessionId: sessionId);
  }

  @override
  Future<bool> removeSessionAttachment(String sessionId, String path) async {
    final session = _session;
    if (!supportsAttachmentsRemove || session == null) {
      throw const DshRemoteException(
        'ATTACHMENTS_REMOVE_UNSUPPORTED',
        'The live Host connection does not support removing individual session attachments.',
      );
    }
    if (sessionId.isEmpty || sessionId.length > 512 || path.isEmpty || path.length > 1024) {
      throw const DshRemoteException('INVALID_MESSAGE', 'Invalid session id or attachment path.');
    }
    final response = await callPartnerRpc('partner.attachments.remove', {
      'sessionId': sessionId,
      'path': path,
    });
    return asMap(response)?['removed'] == true;
  }

  @override
  bool get supportsAttachmentsRevoke =>
      _lastPartnerCapabilities['attachmentsRevoke'] == true;

  @override
  Future<AttachmentRevokeOutcome> revokeDraftAttachment({
    required String sessionId,
    required String path,
    required String ownerId,
    required String sha256,
  }) async {
    final session = _session;
    if (!supportsAttachmentsRevoke || session == null) {
      return const AttachmentRevokeOutcome(
        removed: false,
        reason: 'unsupported',
      );
    }
    if (sessionId.isEmpty ||
        sessionId.length > 512 ||
        path.isEmpty ||
        path.length > 1024) {
      return const AttachmentRevokeOutcome(removed: false, reason: 'invalid');
    }
    final response = await callPartnerRpc('partner.attachments.revoke', {
      'sessionId': sessionId,
      'path': path,
      'ownerId': ownerId,
      'sha256': sha256,
    });
    return AttachmentRevokeOutcome.fromJson(response);
  }

  @override
  Future<int> markAttachmentsSent({
    required String sessionId,
    required List<String> paths,
  }) async {
    final session = _session;
    if (!supportsAttachmentsRevoke || session == null || paths.isEmpty) {
      return 0;
    }
    final response = await callPartnerRpc('partner.attachments.markSent', {
      'sessionId': sessionId,
      'paths': paths,
    });
    final marked = asMap(response)?['marked'];
    return marked is int ? marked : 0;
  }

  Future<Object?> _workspaceUploadCall(RemoteHostSession session, String method, Map<String, Object?> params) async {
    void checkConnection() {
      if (_closed || _session != session || session.isClosed) {
        throw const RemoteRpcException('TRANSPORT_CLOSED', 'The workspace upload connection ended.', isLocal: true);
      }
    }

    try {
      checkConnection();
      final result = await session.rpc.call(method, params, timeout: callTimeout);
      checkConnection();
      return result;
    } on RemoteRpcException catch (error) {
      throw (_foldRpcFailure(method, error) as RpcError).error;
    }
  }

  // ---------------------------------------------------------------------------
  // DSHPartner 改动: HostKit 3.0 顶层 partner.* RPC 直呼入口（独立于 Gateway allowlist）

  Future<Object?> callPartnerRpc(
    String method,
    Map<String, Object?> params, {
    Duration? timeout,
  }) async {
    if (!partnerTopLevelMethods.contains(method)) {
      throw DshRemoteException(
        'METHOD_NOT_ALLOWED',
        'The partner RPC method $method is not available over ds-harness-remote.',
        {'method': method},
      );
    }
    final session = await _ensureSession();
    _emitTraffic(method, 'tx', _payloadBytes(params));
    try {
      final response = await session.rpc.call(
        method,
        params,
        timeout: timeout ?? callTimeout,
      );
      _emitTraffic(method, 'rx', _payloadBytes(response));
      return response;
    } on RemoteRpcException catch (error) {
      throw (_foldRpcFailure(method, error) as RpcError).error;
    }
  }

  // ---------------------------------------------------------------------------
  // Links

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async {
    final session = await _ensureSession();
    // DSHPartner 改动: 传入流归因闭包。
    return _TunnelLink(this, session, (String streamId) => _resolveStreamMethod(streamId));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _health?.cancel();
    // DSHPartner 改动: 随载体关闭清理归因表，防止重连复用同 id 错配旧方法名。
    _streamMethods.clear();
    _transferMethods.clear();
    final session = _session;
    _session = null;
    await session?.close();
    // Let the mux's final `closed` state through before detaching.
    await Future<void>.delayed(Duration.zero);
    await _muxStates?.cancel();
    await _failureStates?.cancel();
    if (_state?.phase != RemoteConnectionPhase.closed && !_states.isClosed) {
      _state = RemoteConnectionState(RemoteConnectionPhase.closed, hostId: hostId, at: DateTime.now());
      _states.add(_state!);
    }
    // Stop publishing now; paused observers own delivery of their final events.
    // Waiting for their done notification would hold up logout and Host changes.
    unawaited(_failures.close());
    unawaited(_sessions.close());
    unawaited(_states.close());
  }
}

/// Remote-specific views of a [DshClient] built by `RemoteAccount.connectHost`.
extension RemoteDshClient on DshClient {
  /// The tunnel carrier, or `null` for a local client.
  RemoteTunnelCarrier? get remoteCarrier => switch (carrier) {
    final RemoteTunnelCarrier remote => remote,
    _ => null,
  };

  bool get isRemote => carrier is RemoteTunnelCarrier;

  /// Connection states of a remote client (`null` for a local one).
  Stream<RemoteConnectionState>? get remoteStates => remoteCarrier?.states;
}

/// One secure connection seen as a mux link.
class _TunnelLink implements DshMuxLink {
  _TunnelLink(this._carrier, this._session, this._resolveStreamMethod);

  final RemoteTunnelCarrier _carrier;
  final RemoteHostSession _session;
  final String Function(String streamId) _resolveStreamMethod;
  final Set<String> _streams = {};
  final Map<String, Future<void>> _pendingFrames = {};
  StreamSubscription<RemoteEvent>? _events;
  DshMuxFrameHandler? _onFrame;
  DshMuxLossHandler? _onLost;
  bool _closed = false;

  RemoteRpcClient get _rpc => _session.rpc;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    _onFrame = onFrame;
    _onLost = onLost;
    _events = _rpc.events.listen(_queueEvent);
    unawaited(
      _rpc.done.then((reason) {
        _lose(
          DshCarrierLostException('remote connection closed (${reason.code}): ${reason.message}'),
          reason.code == 'CLIENT_CLOSED' ? null : DshTransportException('${reason.code}: ${reason.message}', reason),
        );
      }),
    );
  }

  void _lose(DshCarrierLostException failure, Object? cause) {
    if (_closed) return;
    _closed = true;
    // DSHPartner 改动: 链路断开时清理归因表。
    _carrier._streamMethods.clear();
    _carrier._transferMethods.clear();
    unawaited(_events?.cancel());
    _onLost?.call(failure, cause);
  }

  void _emit(Map<String, Object?> frame) {
    if (_closed) return;
    _carrier.tracer?.call(DshTraceEntry('in', 'mux', frame));
    _onFrame?.call(frame);
  }

  void _queueEvent(RemoteEvent event) {
    final streamId = asString(asMap(event.data)?['streamId']);
    if (_closed || streamId == null || !_streams.contains(streamId)) return;
    // Preserve frame/close ordering within one stream without blocking other
    // streams while a large history item is downloaded.
    final pending = (_pendingFrames[streamId] ?? Future<void>.value()).then((_) => _onEvent(event)).catchError((
      Object error,
    ) {
      if (_closed || !_streams.remove(streamId)) return;
      _closeRemote(streamId);
      // DSHPartner 改动: 传输类失败可重试标志落在 details['retryable']。
      final retryable = remoteStreamErrorRetryable(
        code: error is RemoteRpcException ? error.code : null,
        upstream: error is RemoteRpcException && (error.retryable || asMapOrEmpty(error.details)['retryable'] == true),
        transport: error is! RemoteRpcException,
      );
      final details = <String, Object?>{
        ...(error is RemoteRpcException ? asMapOrEmpty(error.details) : const <String, Object?>{}),
      };
      details.remove('retryable');
      if (retryable) details['retryable'] = true;
      _emit({
        'type': 'error',
        'streamId': streamId,
        'error': {
          'code': error is RemoteRpcException ? error.code : 'INVALID_MESSAGE',
          'message': 'Remote stream transfer failed: $error',
          'details': details,
        },
      });
    });
    _pendingFrames[streamId] = pending;
    unawaited(
      pending.then((_) {
        if (identical(_pendingFrames[streamId], pending)) _pendingFrames.remove(streamId);
      }),
    );
  }

  Future<Map<String, Object?>> _readFrame(String streamId, Map<String, Object?> data) async {
    final descriptor = asMap(data['transfer']);
    final id = asString(descriptor?['transferId']);
    if (!_session.supportsStreamTransfer ||
        data.containsKey('value') ||
        descriptor == null ||
        id == null ||
        !RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$').hasMatch(id)) {
      throw const DshProtocolException('Unnegotiated or ambiguous remote stream transfer');
    }
    try {
      final bytes = asInt(descriptor['totalBytes']);
      final chunks = asInt(descriptor['totalChunks']);
      if (descriptor['kind'] != 'chunked' ||
          bytes == null ||
          bytes <= 0 ||
          bytes > maxRemoteTransferBytes ||
          chunks != (bytes + remoteTransferChunkBytes - 1) ~/ remoteTransferChunkBytes) {
        throw const DshProtocolException('Invalid remote stream transfer descriptor');
      }
      final watch = Stopwatch()..start();
      final out = BytesBuilder(copy: false);
      for (var index = 0; index < chunks!; index++) {
        if (_closed || !_streams.contains(streamId)) throw const DshClosedException('Stream cancelled');
        final remainingTime = _carrier.callTimeout - watch.elapsed;
        if (remainingTime <= Duration.zero) throw const DshProtocolException('Remote stream transfer timed out');
        final chunk = asMapOrEmpty(
          await _rpc.call('harness.remote.transfer.read', {'transferId': id, 'index': index}, timeout: remainingTime),
        );
        final text = asString(chunk['data']);
        if (chunk['transferId'] != id || chunk['index'] != index || text == null) {
          throw const DshProtocolException('Out-of-order remote stream transfer');
        }
        final decoded = base64Decode(text);
        final remaining = bytes - index * remoteTransferChunkBytes;
        final expected = remaining < remoteTransferChunkBytes ? remaining : remoteTransferChunkBytes;
        if (decoded.length != expected || base64Encode(decoded) != text) {
          throw const DshProtocolException('Invalid remote stream transfer chunk');
        }
        out.add(decoded);
      }
      final payload = out.takeBytes();
      final frame = asMap(
        payload.length > _decodeTransferInBackgroundBytes
            ? await _decodeLargeTransfer(payload, jsonDecode)
            : jsonDecode(utf8.decode(payload)),
      );
      if (frame == null ||
          frame['streamId'] != streamId ||
          frame['hasValue'] != true ||
          frame.containsKey('transfer')) {
        throw const DshProtocolException('Invalid transferred remote stream frame');
      }
      return frame;
    } finally {
      // Releases Host backpressure even on malformed data or cancellation.
      try {
        await _rpc.call('harness.remote.transfer.close', {'transferId': id}, timeout: const Duration(seconds: 5));
      } on Object {
        /* The connection may already have gone away. */
      }
    }
  }

  Future<void> _onEvent(RemoteEvent event) async {
    if (_closed) return;
    final data = asMap(event.data);
    final streamId = asString(data?['streamId']);
    if (streamId == null || !_streams.contains(streamId)) return;
    switch (event.event) {
      case 'harness.remote.frame':
        if (data!['hasValue'] != true) return;
        final frame = data.containsKey('transfer') ? await _readFrame(streamId, data) : data;
        if (_closed || !_streams.contains(streamId)) return;
        // DSHPartner 改动: 记录解码后的流帧字节数。
        _carrier._emitTraffic(
          _resolveStreamMethod(streamId),
          'rx',
          RemoteTunnelCarrier._payloadBytes(frame),
          isStreamFrame: true,
        );
        _emit({'type': 'item', 'streamId': streamId, 'value': frame['value']});
      case 'harness.remote.stream.closed':
        _streams.remove(streamId);
        _carrier._streamMethods.remove(streamId);
        switch (data!['reason']) {
          case 'failed':
            final failure = asMapOrEmpty(data['failure']);
            final failureCode = asString(failure['code']) ?? 'internal';
            final failureDetails = asMapOrEmpty(failure['details']);
            // DSHPartner 改动: 统一经判定表把 retryable 写入 details。
            final retryable = remoteStreamErrorRetryable(
              code: failureCode,
              upstream: failure['retryable'] == true || failureDetails['retryable'] == true,
            );
            final details = <String, Object?>{...failureDetails};
            details.remove('retryable');
            if (retryable) details['retryable'] = true;
            _emit({
              'type': 'error',
              'streamId': streamId,
              'error': {
                'code': failureCode,
                'message': asString(failure['message']) ?? 'The remote Harness stream failed.',
                'details': details,
              },
            });
          case 'peer-disconnected':
            // The Host tore down this connection's streams: treat as loss.
            _lose(const DshCarrierLostException('remote Host disconnected the stream'), null);
            unawaited(_carrier._closeSession(_session));
          default: // completed, cancelled
            _emit({'type': 'end', 'streamId': streamId});
        }
    }
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    if (_closed) return;
    if (!_carrier.allowsEndpoint(endpoint)) {
      scheduleMicrotask(
        () => _emit({
          'type': 'error',
          'streamId': streamId,
          'error': {
            'code': 'METHOD_NOT_ALLOWED',
            'message': 'The stream $endpoint is not available over ds-harness-remote.',
            // DSHPartner 改动: 端点被拒显式标不可重试。
            'details': {'endpoint': endpoint, 'retryable': false},
          },
        }),
      );
      return;
    }
    // DSHPartner 改动: 记录流端点归因与开流载荷字节数。
    _carrier._streamMethods[streamId] = endpoint;
    _streams.add(streamId);
    _carrier._emitTraffic(endpoint, 'tx', RemoteTunnelCarrier._payloadBytes(payload));
    _rpc
        .call('harness.remote.stream.open', {
          'streamId': streamId,
          'endpoint': endpoint,
          'payload': payload,
          if (_session.supportsStreamTransfer) 'transferFrames': true,
        }, timeout: _carrier.streamControlTimeout)
        .then(
          (_) {},
          onError: (Object error) {
            if (!_streams.remove(streamId)) return;
            if (error is RemoteRpcException && error.isTransportClosed) {
              return; // link loss reports it
            }
            // The Host registers the stream before answering: release the slot.
            _closeRemote(streamId);
            final code = error is RemoteRpcException ? error.code : 'internal';
            final message = error is RemoteRpcException ? error.message : '$error';
            // DSHPartner 改动: 统一经判定表把 retryable 写入 details。
            final retryable = remoteStreamErrorRetryable(
              code: error is RemoteRpcException ? error.code : null,
              upstream:
                  error is RemoteRpcException && (error.retryable || asMapOrEmpty(error.details)['retryable'] == true),
              transport: error is! RemoteRpcException,
            );
            final details = <String, Object?>{
              ...(error is RemoteRpcException ? asMapOrEmpty(error.details) : const <String, Object?>{}),
            };
            details.remove('retryable');
            if (retryable) details['retryable'] = true;
            _emit({
              'type': 'error',
              'streamId': streamId,
              'error': {
                'code': code,
                'message': message,
                'details': details,
              },
            });
          },
        );
  }

  void _closeRemote(String streamId) {
    _carrier._streamMethods.remove(streamId);
    if (_rpc.isClosed) return;
    _rpc
        .call('harness.remote.stream.close', {'streamId': streamId}, timeout: _carrier.streamControlTimeout)
        .then((_) {}, onError: (Object _) {});
  }

  @override
  void cancel(String streamId) {
    if (!_streams.remove(streamId)) return;
    _closeRemote(streamId);
  }

  @override
  void sendItem(String streamId, Object? value) => throw UnsupportedError('ds-harness-remote streams have no uplink');

  @override
  void endUplink(String streamId) => throw UnsupportedError('ds-harness-remote streams have no uplink');

  @override
  Future<void> close(int code, String reason) async {
    if (_closed) return;
    _closed = true;
    // A link the mux abandons (ready timeout, $events closed, reconnect(),
    // client close) takes its connection with it; the next link is fresh.
    // Detach the session before the first await so an immediate reconnect
    // cannot pick up this closing one.
    final closing = _carrier._closeSession(_session);
    await _events?.cancel();
    await closing;
  }
}

const _decodeTransferInBackgroundBytes = 256 * 1024;
const _hashUploadInBackgroundBytes = 512 * 1024;

String _computeSha256Hex(Uint8List bytes) => hashes.sha256.convert(bytes).toString();

Future<String> _hashLargeUpload(Uint8List bytes) =>
    Isolate.run(() => _computeSha256Hex(bytes), debugName: 'dsh-upload-sha256');

Future<T> _decodeLargeTransfer<T>(Uint8List bytes, T Function(String) decode) =>
    Isolate.run(() => decode(utf8.decode(bytes)), debugName: 'dsh-transfer-json');
