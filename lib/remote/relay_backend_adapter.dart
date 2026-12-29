/// 真实的远程中继账号与配对后端：把远控工作台与连接页接到本工程的远程账号上。
///
/// 本仓的远程账号真源是 [RemoteSessionPort]，工作线、报告链与路径标签都读它持有的
/// 同一个 [DshClient]。因此本适配器两档取值：
///
/// 1. 端口在，且它连的服务器与本后端选中的服务器同 origin：登录、电脑列表、扫码配对
///    与建连全部转给端口——界面看到的账号就是工作线在用的账号；
/// 2. 端口不在（用户还没填服务器地址，或这里选的是另一台服务器）：按选中的服务器现造
///    一个只在界面里用的账号。凭据落同一个 Keystore 作用域（按 `sha256(origin)` 分区），
///    所以用户随后把服务器地址填成同一个 origin 时，端口读到的是同一份登录态。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:dsh_remote/dsh_remote.dart'
    show
        OAuthProvider,
        PairingException,
        PairingOffer,
        PairingScan,
        PairingState,
        RemoteAccount,
        RemoteConnectException,
        RemoteConnectionPhase,
        RemoteConnectionState,
        RemoteDshClient,
        RemoteFailure,
        RemoteHost,
        RemoteHostTrust,
        RemoteIceProtocol,
        RemoteIpVersion,
        RemoteLogin,
        RemoteNetworkDiagnostics,
        RemoteNetworkFallbackReason,
        RemotePairedHost,
        RemotePairing,
        RemoteTransportMode,
        RemoteTunnelCarrier,
        RemoteUser,
        formatPairingFingerprint,
        normalizeServerUrl,
        parsePairingScan;
import 'package:flutter/foundation.dart' show kIsWeb;

import '../app/runtime/app_runtime_container.dart';
import '../core/config/app_edition.dart';
import '../core/config/app_version.dart';
import '../core/config/keystore_secret_store.dart';
import 'host_link.dart' as port_link show HostLinkError, HostLinkErrorKind;
import 'host_ref.dart';
import 'relay_models.dart';
import 'remote_peer_connector.dart';
import 'remote_secret_store.dart';
import 'remote_session_port.dart' show RemoteSessionPort;

export 'relay_models.dart';

/// 社区版为空。个人版可从自己的发布配置提供初始地址。
const String kDefaultRelayServer = AppEdition.relay;

class RemoteRelayBackend {
  RemoteRelayBackend({
    required Object? serverUrl,
    String? clientVersion,
  }) : serverUrl = normalizeServerUrlOr(serverUrl ?? kDefaultRelayServer),
       clientVersion = clientVersion ?? AppVersion.versionName;

  /// 选中的服务器 origin：凭据作用域、登录页与配对都以它为准。
  final Uri serverUrl;
  final String clientVersion;

  /// 本工程恒关（D6：报告链依赖完整历史）。
  bool get compactHistory => false;

  RemoteAccount? _own;
  bool _closed = false;
  final Map<String, RemoteHost> _hosts = <String, RemoteHost>{};
  final Map<String, String> _approved = <String, String>{};
  StreamSubscription<RemoteConnectionState>? _states;
  RelayStateCallback? _stateSink;
  String? _stateHostName;

  /// 选中的服务器地址规范化到 origin；非法地址抛 [RelayLinkError]。
  static String normalizeServer(String input) {
    final Uri origin;
    try {
      origin = normalizeServerUrl(input);
    } catch (_) {
      throw const RelayLinkError(
        RelayLinkErrorKind.other,
        '服务器地址格式不对，请填写完整地址',
      );
    }
    if (!_isBareHost(origin.host)) {
      throw const RelayLinkError(
        RelayLinkErrorKind.other,
        '服务器地址格式不对，请填写完整地址',
      );
    }
    return origin.origin;
  }

  /// 域名、IPv4 或带方括号的 IPv6 字面量才算一个能连的主机。
  static bool _isBareHost(String host) {
    if (host.isEmpty || host.startsWith('.') || host.endsWith('.')) return false;
    if (host.startsWith('[') && host.endsWith(']')) {
      return RegExp(
        r'^[0-9a-fA-F:.]+$',
      ).hasMatch(host.substring(1, host.length - 1));
    }
    return RegExp(r'^[a-zA-Z0-9.-]+$').hasMatch(host);
  }

  static Uri normalizeServerUrlOr(Object input) {
    try {
      return Uri.parse(normalizeServer(input.toString()));
    } on RelayLinkError {
      return Uri();
    }
  }

  RemoteSessionPort? get _port {
    final RemoteSessionPort? port =
        AppRuntimeContainer.instance.remoteSessionPort;
    if (port == null || !available) return null;
    return port.settings.serverUrl.origin == serverUrl.origin ? port : null;
  }

  /// 端口在且服务器一致时用端口账号；否则现造一个只在界面里用的账号。
  RemoteAccount get _account {
    if (_closed || !available) {
      throw const RelayLinkError(RelayLinkErrorKind.unavailable,'请先填写自己的远控服务器地址');
    }
    final RemoteSessionPort? port = _port;
    if (port != null) return port.account;
    return _own ??= RemoteAccount(
      secrets: RouterSecretStoreAdapter(KeystoreSecretStore()),
      serverUrl: serverUrl,
      deviceName: 'DSHPartner',
      clientVersion: clientVersion,
      peerConnector: kIsWeb ? null : flutterPeerConnector,
      compactHistory: false,
    );
  }

  bool get available => serverUrl.host.isNotEmpty;

  String get serverLabel => serverUrl.host;

  Future<RelayUser?> currentUser() => _map(() async {
    final RemoteUser? user = await _account.currentUser();
    return user == null ? null : _user(user);
  });

  Future<List<RelayAuthProvider>> loginProviders() => _map(() async {
    final List<OAuthProvider> providers = await _account.loginProviders();
    return <RelayAuthProvider>[
      for (final OAuthProvider provider in providers)
        RelayAuthProvider(id: provider.id, displayName: provider.displayName),
    ];
  });

  Future<RelayLoginSession> login({String? providerId}) => _map(() async {
    final RemoteLogin login = await _account.startLogin(providerId: providerId);
    return RelayLoginSession(
      loginUrl: login.loginUrl,
      completed: _map(() async => _user(await login.result)),
      onCancel: login.cancel,
    );
  });

  Future<RelayUser> loginWithPassword(String email, String password) async {
    try {
      return _user(await _account.loginWithPassword(email, password));
    } on RemoteConnectException catch (error) {
      final String code = error.failure.code;
      if (code.contains('AUTH') ||
          code.contains('CREDENTIAL') ||
          code == 'UNAUTHORIZED') {
        throw RelayLinkError(
          RelayLinkErrorKind.authFailed,
          '邮箱或密码不对',
          detail: '$code: ${error.failure.message}',
        );
      }
      throw describe(error.failure);
    }
  }

  Future<void> logout() => _map(() => _account.logout());

  Future<List<RelayHost>> listHosts({bool refresh = false}) => _map(() async {
    final List<RemoteHost> hosts = await _account.listHosts();
    _hosts
      ..clear()
      ..addEntries(<MapEntry<String, RemoteHost>>[
        for (final RemoteHost host in hosts)
          MapEntry<String, RemoteHost>(host.id, host),
      ]);
    return <RelayHost>[for (final RemoteHost host in hosts) _host(host)];
  });

  void approveHost(RelayHost host) {
    final String? fingerprint = host.fingerprint;
    if (fingerprint != null) _approved[host.id] = fingerprint;
  }

  Future<void> forgetHost(RelayHost host) async {
    await _account.forgetHost(host.id);
    approveHost(host);
  }

  /// 首次建连只允许钉住「本人确认过的那把钥匙」。
  bool approves(String hostId, String? fingerprint) =>
      fingerprint != null && _approved[hostId] == fingerprint;

  Future<DshClient> connectHost(
    RelayHost host, {
    RelayStateCallback? onState,
  }) async {
    _stateHostName = host.name;
    _stateSink = onState;
    final RemoteSessionPort? port = _port;
    if (port != null) {
      try {
        return await port.connectHost(HostRef.relay(host.id, name: host.name));
      } on port_link.HostLinkError catch (error) {
        throw _portError(error);
      }
    }
    return _map(() async {
      RemoteHost? target = _hosts[host.id];
      if (target == null) {
        await listHosts();
        target = _hosts[host.id];
      }
      if (target == null) {
        throw const RelayLinkError(
          RelayLinkErrorKind.notLoggedIn,
          '这台电脑不在当前账号下，请先刷新或重新配对',
        );
      }
      _listenStates();
      final RemoteHost host0 = target;
      return _account.connectHost(
        host0,
        timeout: const Duration(seconds: 45),
        confirmNewHost: (RemoteHost candidate) async =>
            approves(candidate.id, candidate.fingerprint),
        onState: onState == null
            ? null
            : (RemoteConnectionState state) =>
                  onState(_state(state.phase), _stateError(state.failure)),
      );
    }, hostName: host.name);
  }

  void _listenStates() {
    _states ??= _account.connectionStates.listen((RemoteConnectionState state) {
      final RelayStateCallback? sink = _stateSink;
      if (sink == null) return;
      sink(_state(state.phase), _stateError(state.failure));
    });
  }

  RelayLinkError? _stateError(RemoteFailure? failure) =>
      failure == null ? null : describe(failure, _stateHostName);

  bool reconnect(DshClient client) {
    final RemoteTunnelCarrier? carrier = client.remoteCarrier;
    if (carrier == null || carrier.isClosed) return false;
    carrier.reconnect();
    return true;
  }

  Future<bool> probe(DshClient client) async {
    final RemoteTunnelCarrier? carrier = client.remoteCarrier;
    final session = carrier?.session;
    if (carrier == null || session == null || session.isClosed) return true;
    return carrier.probe();
  }

  RelayPath? pathOf(DshClient client) {
    final session = client.remoteCarrier?.session;
    if (session == null || session.isClosed) return null;
    if (session.networkDiagnostics
        case final RemoteNetworkDiagnostics snapshot) {
      return _network(snapshot).path;
    }
    return switch (session.transport) {
      'lan' => RelayPath.lan,
      'p2p' => RelayPath.p2p,
      'turn' => RelayPath.turn,
      'relay' => RelayPath.relay,
      _ => null,
    };
  }

  RemoteNetworkStatus? networkOf(DshClient client) {
    final session = client.remoteCarrier?.session;
    final RemoteNetworkDiagnostics? snapshot = session?.networkDiagnostics;
    if (session == null || session.isClosed || snapshot == null) return null;
    return _network(snapshot);
  }

  Future<RemoteNetworkStatus?> inspectNetwork(DshClient client) async {
    final RemoteTunnelCarrier? carrier = client.remoteCarrier;
    final session = carrier?.session;
    if (session == null || session.isClosed) return null;
    final Future<RemoteNetworkDiagnostics> Function()? inspect =
        session.inspectNetwork;
    final RemoteNetworkDiagnostics? snapshot = inspect == null
        ? session.networkDiagnostics
        : await inspect();
    if (carrier?.session != session || session.isClosed || snapshot == null) {
      return null;
    }
    return _network(snapshot);
  }

  static RemoteNetworkStatus _network(RemoteNetworkDiagnostics snapshot) =>
      RemoteNetworkStatus(
        path: switch (snapshot.transportMode) {
          RemoteTransportMode.lan => RelayPath.lan,
          RemoteTransportMode.p2p => RelayPath.p2p,
          RemoteTransportMode.turn => RelayPath.turn,
          RemoteTransportMode.relay => RelayPath.relay,
          null => null,
        },
        connectDuration: snapshot.connectionDuration,
        roundTripTime: snapshot.roundTripTime,
        fallbackReason: switch (snapshot.fallbackReason) {
          RemoteNetworkFallbackReason.webrtcUnavailable => 'webrtcUnavailable',
          RemoteNetworkFallbackReason.directFailed => 'directFailed',
          RemoteNetworkFallbackReason.directTimeout => 'directTimeout',
          RemoteNetworkFallbackReason.directRecentlyFailed =>
            'directRecentlyFailed',
          RemoteNetworkFallbackReason.turnUnavailable => 'turnUnavailable',
          RemoteNetworkFallbackReason.turnFailed => 'turnFailed',
          RemoteNetworkFallbackReason.turnTimeout => 'turnTimeout',
          RemoteNetworkFallbackReason.pathUnverified => 'pathUnverified',
          null => null,
        },
        observedAt: snapshot.observedAt,
        localIpVersion: switch (snapshot.peerNetwork?.localIpVersion) {
          RemoteIpVersion.ipv4 => NetworkIpVersion.ipv4,
          RemoteIpVersion.ipv6 => NetworkIpVersion.ipv6,
          null => null,
        },
        remoteIpVersion: switch (snapshot.peerNetwork?.remoteIpVersion) {
          RemoteIpVersion.ipv4 => NetworkIpVersion.ipv4,
          RemoteIpVersion.ipv6 => NetworkIpVersion.ipv6,
          null => null,
        },
        iceProtocol: switch (snapshot.peerNetwork?.protocol) {
          RemoteIceProtocol.udp => NetworkIceProtocol.udp,
          RemoteIceProtocol.tcp => NetworkIceProtocol.tcp,
          null => null,
        },
      );

  Future<void> close() async {
    _closed = true;
    await _states?.cancel();
    _states = null;
    await _own?.close();
    _own = null;
  }

  // ── 扫码配对（device-pairing-v1）─────────────────────────────────────────────

  Future<bool> supportsPairing() async {
    try {
      return await _account.supportsPairing();
    } on Object {
      return false;
    }
  }

  Future<RelayPairingOffer> resolvePairing(String scanned) =>
      _pairing(() async {
        final PairingScan scan = parsePairingScan(scanned);
        final PairingOffer offer = await _account.resolvePairing(scan);
        return RelayPairingOffer(
          server: offer.origin.toString(),
          hostName: offer.host.name,
          hostPlatform: offer.host.platform,
          fingerprint: offer.host.fingerprint,
          token: offer,
        );
      });

  Future<RelayPairingSession> claimPairing(
    RelayPairingOffer offer, {
    String? deepseekUserId,
  }) => _pairing(() async {
    final Object token = offer.token;
    if (token is! PairingOffer) throw ArgumentError.value(offer, 'offer');
    final RemotePairing pairing = await _account.claimPairing(
      token,
      deepseekUserId: deepseekUserId,
    );
    return RelayPairingSession(
      code: pairing.verificationCode,
      codeExpiresAt: pairing.codeExpiresAt,
      phases: pairing.states
          .where((PairingState state) => state == PairingState.approved)
          .map((_) => RelayPairingPhase.approved),
      completed: _pairing(() async {
        final RemotePairedHost paired = await pairing.result;
        // 新电脑已在服务端钉住身份；目录可能要过半秒才出现，短暂再看几次。
        for (int attempt = 0; attempt < 4; attempt++) {
          if (attempt > 0) {
            await Future<void>.delayed(Duration(milliseconds: 500 * attempt));
          }
          final List<RelayHost> hosts = await listHosts(
            refresh: true,
          ).catchError((Object _) => const <RelayHost>[]);
          for (final RelayHost listed in hosts) {
            if (listed.id == paired.host.deviceId) return listed;
          }
        }
        return RelayHost(
          id: paired.host.deviceId,
          name: paired.host.name,
          online: true,
          platform: paired.host.platform,
          fingerprint: formatPairingFingerprint(paired.host.fingerprint),
        );
      }),
      onPause: (bool paused) => pairing.paused = paused,
      onCancel: pairing.cancel,
    );
  });

  static Future<T> _pairing<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on PairingException catch (error) {
      throw describePairing(
        error.code,
        error.message,
        server: error.origin?.toString(),
      );
    } on RemoteConnectException catch (error) {
      throw describePairing(error.failure.code, error.failure.message);
    }
  }

  static Future<T> _map<T>(
    Future<T> Function() action, {
    String? hostName,
  }) async {
    try {
      return await action();
    } on RemoteConnectException catch (error) {
      throw describe(error.failure, hostName);
    }
  }

  static RelayUser _user(RemoteUser user) => RelayUser(
    id: user.deviceId,
    displayName: user.account,
    provider: user.provider,
  );

  static RelayHost _host(RemoteHost host) => RelayHost(
    id: host.id,
    name: host.name,
    online: host.online,
    platform: host.platform,
    harnessVersion: host.harnessVersion,
    fingerprint: host.fingerprint,
    trust: switch (host.trust) {
      RemoteHostTrust.pinned => RelayTrust.pinned,
      RemoteHostTrust.unpinned => RelayTrust.unpinned,
      RemoteHostTrust.keyChanged => RelayTrust.keyChanged,
      RemoteHostTrust.unknown => RelayTrust.unknown,
    },
  );

  static RelayConnectionState _state(RemoteConnectionPhase phase) =>
      switch (phase) {
        RemoteConnectionPhase.connecting => RelayConnectionState.connecting,
        RemoteConnectionPhase.connected => RelayConnectionState.connected,
        RemoteConnectionPhase.reconnecting => RelayConnectionState.reconnecting,
        RemoteConnectionPhase.failed => RelayConnectionState.failed,
        RemoteConnectionPhase.closed => RelayConnectionState.disconnected,
      };

  /// 本工程端口抛出的链路错误（lib/remote/host_link.dart）翻成界面侧错误模型。
  static RelayLinkError _portError(port_link.HostLinkError error) {
    final RelayLinkErrorKind kind = switch (error.kind) {
      port_link.HostLinkErrorKind.notConfigured => RelayLinkErrorKind.other,
      port_link.HostLinkErrorKind.unreachable => RelayLinkErrorKind.unreachable,
      port_link.HostLinkErrorKind.authRequired =>
        RelayLinkErrorKind.notLoggedIn,
      port_link.HostLinkErrorKind.hostOffline => RelayLinkErrorKind.hostOffline,
      port_link.HostLinkErrorKind.identityMismatch =>
        RelayLinkErrorKind.hostKeyMismatch,
      port_link.HostLinkErrorKind.incompatible => RelayLinkErrorKind.other,
      port_link.HostLinkErrorKind.other => RelayLinkErrorKind.other,
    };
    return RelayLinkError(
      kind,
      error.message,
      detail: error.detail,
      retryable: error.retryable,
    );
  }

  static RelayDiagnosticCode _diagnosticCode(String code) => switch (code) {
    'HOST_OFFLINE' => RelayDiagnosticCode.remoteHostOffline,
    'ACCOUNT_AUTH_REQUIRED' => RelayDiagnosticCode.remoteAccountAuthRequired,
    'DEVICE_REVOKED' => RelayDiagnosticCode.remoteDeviceRevoked,
    'TOKEN_EXPIRED' => RelayDiagnosticCode.remoteTokenExpired,
    'PEER_IDENTITY_MISMATCH' => RelayDiagnosticCode.remotePeerIdentityMismatch,
    'HOST_NOT_TRUSTED' => RelayDiagnosticCode.remoteHostNotTrusted,
    'CONNECTION_REPLACED' => RelayDiagnosticCode.remoteConnectionReplaced,
    'CONNECTION_REJECTED' => RelayDiagnosticCode.remoteConnectionRejected,
    'MEMBERSHIP_REQUIRED' => RelayDiagnosticCode.remoteMembershipRequired,
    'DEVICE_NOT_FOUND' => RelayDiagnosticCode.remoteDeviceNotFound,
    'HARNESS_VERSION_INCOMPATIBLE' =>
      RelayDiagnosticCode.remoteHarnessVersionIncompatible,
    'PROTOCOL_MISMATCH' => RelayDiagnosticCode.remoteProtocolMismatch,
    'UNSUPPORTED_VERSION' => RelayDiagnosticCode.remoteUnsupportedVersion,
    'CAPABILITY_NOT_SUPPORTED' =>
      RelayDiagnosticCode.remoteCapabilityNotSupported,
    'FRAME_TOO_LARGE' => RelayDiagnosticCode.remoteFrameTooLarge,
    'INVALID_MESSAGE' => RelayDiagnosticCode.remoteInvalidMessage,
    'SECURE_CHANNEL_FAILED' => RelayDiagnosticCode.remoteSecureChannelFailed,
    'RPC_TIMEOUT' => RelayDiagnosticCode.remoteRpcTimeout,
    'CONNECTION_FAILED' => RelayDiagnosticCode.remoteConnectionFailed,
    'RATE_LIMITED' => RelayDiagnosticCode.remoteRateLimited,
    'HISTORY_MODE_CHANGED' => RelayDiagnosticCode.remoteHistoryModeChanged,
    _ => RelayDiagnosticCode.unknown,
  };

  /// RemoteFailure.code 到自然中文文案。
  static RelayLinkError describe(RemoteFailure failure, [String? hostName]) {
    final String name = hostName == null || hostName.isEmpty
        ? '这台电脑'
        : '「$hostName」';
    final String detail = '${failure.code}: ${failure.message}';
    RelayLinkError e(
      RelayLinkErrorKind kind,
      String message, {
      bool? retryable,
    }) => RelayLinkError(
      kind,
      message,
      detail: detail,
      retryable: retryable ?? failure.retryable,
      diagnosticCode: _diagnosticCode(failure.code),
    );
    return switch (failure.code) {
      'HOST_OFFLINE' => e(
        RelayLinkErrorKind.hostOffline,
        '电脑当前不在线，请确认电脑端已经开启',
        retryable: true,
      ),
      'DEVICE_NOT_FOUND' => e(
        RelayLinkErrorKind.other,
        '$name 已从账号中移除，请重新配对',
      ),
      'ACCOUNT_AUTH_REQUIRED' ||
      'DEVICE_REVOKED' ||
      'TOKEN_EXPIRED' when !failure.retryable => e(
        RelayLinkErrorKind.notLoggedIn,
        '登录状态已失效，请重新登录',
      ),
      'PEER_IDENTITY_MISMATCH' => e(
        RelayLinkErrorKind.hostKeyMismatch,
        '电脑的身份密钥发生了变化，请重新核对指纹后再连接',
      ),
      'HOST_NOT_TRUSTED' => e(
        RelayLinkErrorKind.hostKeyUnverified,
        '尚未确认这台电脑的身份指纹',
      ),
      'CONNECTION_REPLACED' => e(
        RelayLinkErrorKind.other,
        '连接已被另一台设备接管',
      ),
      'HISTORY_MODE_CHANGED' => e(
        RelayLinkErrorKind.other,
        '历史同步模式已变更，请重新连接',
        retryable: false,
      ),
      'CONNECTION_REJECTED' => e(
        RelayLinkErrorKind.other,
        '电脑拒绝了本次连接请求',
      ),
      'MEMBERSHIP_REQUIRED' => e(
        RelayLinkErrorKind.other,
        '当前账号无权访问这台电脑',
      ),
      'HARNESS_VERSION_INCOMPATIBLE' => e(
        RelayLinkErrorKind.other,
        '电脑端程序版本不兼容，请升级电脑端后重试',
        retryable: false,
      ),
      'PROTOCOL_MISMATCH' ||
      'UNSUPPORTED_VERSION' ||
      'CAPABILITY_NOT_SUPPORTED' => e(
        RelayLinkErrorKind.other,
        '双方版本不匹配，请更新应用或电脑端',
        retryable: false,
      ),
      'FRAME_TOO_LARGE' when !failure.retryable => e(
        RelayLinkErrorKind.other,
        '消息体积超过限制，请更新应用或电脑端',
      ),
      'LOGIN_EXPIRED' => e(RelayLinkErrorKind.other, '登录已超时，请重试'),
      'LOGIN_CANCELLED' => e(RelayLinkErrorKind.other, '已取消登录'),
      'OAUTH_PROVIDER_UNAVAILABLE' => e(
        RelayLinkErrorKind.unavailable,
        '当前服务器暂不支持网页登录',
      ),
      'RATE_LIMITED' => e(
        RelayLinkErrorKind.unreachable,
        '请求过于频繁，请稍后再试',
        retryable: true,
      ),
      'SECRETS_UNREADABLE' => e(
        RelayLinkErrorKind.other,
        '无法读取本地安全凭据，请重新登录',
      ),
      _ when failure.retryable => e(
        RelayLinkErrorKind.unreachable,
        '暂时连不上电脑，请检查网络后重试',
      ),
      _ => e(RelayLinkErrorKind.other, '连接电脑失败，请稍后再试'),
    };
  }

  /// 配对失败的自然中文文案。
  static RelayPairingError describePairing(
    String code,
    String message, {
    String? server,
  }) {
    RelayPairingError e(RelayPairingErrorKind kind, String text) =>
        RelayPairingError(
          kind,
          text,
          server: server,
          detail: '$code: $message',
        );
    return switch (code) {
      'PAIRING_SCAN_INVALID' => e(
        RelayPairingErrorKind.invalidCode,
        '无法识别这个配对二维码或配对码',
      ),
      'PAIRING_SERVER_MISMATCH' => e(
        RelayPairingErrorKind.otherServer,
        '这个二维码来自另一台服务器，需要先切换服务器再配对',
      ),
      'PAIRING_UNSUPPORTED' ||
      'PAIRING_REQUIRED' => e(
        RelayPairingErrorKind.unsupported,
        '当前服务器不支持扫码配对',
      ),
      'PAIRING_NOT_FOUND' ||
      'PAIRING_EXPIRED' ||
      'PAIRING_CLOSED' => e(
        RelayPairingErrorKind.expired,
        '配对已过期，请在电脑端重新生成二维码',
      ),
      'PAIRING_CODE_REJECTED' ||
      'PAIRING_ATTEMPT_USED' => e(
        RelayPairingErrorKind.codeRejected,
        '电脑端验证码校验未通过，请重新发起配对',
      ),
      'PAIRING_CANCELLED' => e(
        RelayPairingErrorKind.cancelled,
        '配对已取消',
      ),
      'PAIRING_ACCOUNT_CONFLICT' => e(
        RelayPairingErrorKind.accountConflict,
        '这台电脑已绑定到其他账号',
      ),
      'PAIRING_IDENTITY_MISMATCH' ||
      'PAIRING_PROOF_INVALID' ||
      'PAIRING_SCAN_INVALID_PROOF' ||
      'PAIRING_DEVICE_CONFLICT' => e(
        RelayPairingErrorKind.identityMismatch,
        '电脑身份校验未通过，请重新生成二维码后再试',
      ),
      'HOST_DEVICE_LIMIT_REACHED' => e(
        RelayPairingErrorKind.other,
        '账号下已连接的电脑数量达到上限',
      ),
      'PAIRING_PIN_SAVE_FAILED' => e(
        RelayPairingErrorKind.other,
        '保存电脑身份信息失败，请重试',
      ),
      'RATE_LIMITED' ||
      'PAIRING_BUSY' => e(
        RelayPairingErrorKind.network,
        '请求过于频繁，请稍后再试',
      ),
      'CONNECTION_FAILED' ||
      'AUTHORIZATION_SYNC_PENDING' => e(
        RelayPairingErrorKind.network,
        '网络连接异常，请稍后重试',
      ),
      _ => e(RelayPairingErrorKind.other, '配对未成功，请稍后再试'),
    };
  }
}
