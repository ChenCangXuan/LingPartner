/// 远程账号、多电脑与扫码配对领域模型（脱离旧 vendor 层，独立承载远控工作台与设置页）。
library;

import 'package:flutter/foundation.dart' show VoidCallback, immutable;

/// 已登录远程账号摘要。
@immutable
class RelayUser {
  const RelayUser({
    required this.id,
    required this.displayName,
    this.provider,
  });

  final String id;
  final String displayName;
  final String? provider;
}

/// 远程服务器支持的 OAuth 登录提供方。
@immutable
class RelayAuthProvider {
  const RelayAuthProvider({required this.id, required this.displayName});

  final String id;
  final String displayName;
}

/// 一次浏览器 OAuth 登录会话。
class RelayLoginSession {
  const RelayLoginSession({
    required this.loginUrl,
    required this.completed,
    required this.onCancel,
  });

  final Uri loginUrl;
  final Future<RelayUser> completed;
  final VoidCallback onCancel;

  void cancel() => onCancel();
}

/// 远程电脑身份信任状态。
enum RelayTrust { pinned, unpinned, keyChanged, unknown }

/// 远程账号下的一台电脑。
@immutable
class RelayHost {
  const RelayHost({
    required this.id,
    required this.name,
    required this.online,
    this.platform,
    this.harnessVersion,
    this.fingerprint,
    this.trust = RelayTrust.unknown,
  });

  final String id;
  final String name;
  final bool online;
  final String? platform;
  final String? harnessVersion;
  final String? fingerprint;
  final RelayTrust trust;
}

/// 远程传输路径类型。
enum RelayPath { lan, p2p, turn, relay }

/// 对等网络 IP 版本。
enum NetworkIpVersion { ipv4, ipv6 }

/// 对等网络 ICE 传输协议。
enum NetworkIceProtocol { udp, tcp }

/// 远程连接实时网络诊断快照。
@immutable
class RemoteNetworkStatus {
  const RemoteNetworkStatus({
    this.path,
    this.connectDuration,
    this.roundTripTime,
    this.fallbackReason,
    this.observedAt,
    this.localIpVersion,
    this.remoteIpVersion,
    this.iceProtocol,
  });

  final RelayPath? path;
  final Duration? connectDuration;
  final Duration? roundTripTime;
  final String? fallbackReason;
  final DateTime? observedAt;
  final NetworkIpVersion? localIpVersion;
  final NetworkIpVersion? remoteIpVersion;
  final NetworkIceProtocol? iceProtocol;
}

/// 扫码/粘贴解析出的配对邀请信息。
@immutable
class RelayPairingOffer {
  const RelayPairingOffer({
    required this.server,
    required this.hostName,
    required this.token,
    this.hostPlatform,
    this.fingerprint,
  });

  final String server;
  final String hostName;
  final String? hostPlatform;
  final String? fingerprint;
  final Object token;
}

/// 配对确认阶段通知。
enum RelayPairingPhase { approved }

/// 一次进行中的电脑配对会话（展示 8 位验证码并等待电脑确认）。
class RelayPairingSession {
  const RelayPairingSession({
    required this.code,
    required this.codeExpiresAt,
    required this.phases,
    required this.completed,
    required this.onPause,
    required this.onCancel,
  });

  final String code;
  final DateTime codeExpiresAt;
  final Stream<RelayPairingPhase> phases;
  final Future<RelayHost> completed;
  final void Function(bool paused) onPause;
  final Future<void> Function() onCancel;

  Future<void> cancel() => onCancel();
}

/// 配对错误分类闭集。
enum RelayPairingErrorKind {
  invalidCode,
  otherServer,
  unsupported,
  expired,
  codeRejected,
  cancelled,
  accountConflict,
  identityMismatch,
  network,
  other,
}

/// 配对过程中的结构化错误。
@immutable
class RelayPairingError implements Exception {
  const RelayPairingError(
    this.kind,
    this.message, {
    this.server,
    this.detail,
  });

  final RelayPairingErrorKind kind;
  final String message;
  final String? server;
  final String? detail;

  @override
  String toString() => 'RelayPairingError($kind): $message';
}

/// 远控连接状态回调枚举。
enum RelayConnectionState {
  connecting,
  connected,
  reconnecting,
  failed,
  disconnected,
}

/// 远程连接错误分类闭集。
enum RelayLinkErrorKind {
  authFailed,
  notLoggedIn,
  hostOffline,
  hostKeyMismatch,
  hostKeyUnverified,
  unreachable,
  unavailable,
  other,
}

/// 远程连接诊断码闭集。
enum RelayDiagnosticCode {
  remoteHostOffline,
  remoteAccountAuthRequired,
  remoteDeviceRevoked,
  remoteTokenExpired,
  remotePeerIdentityMismatch,
  remoteHostNotTrusted,
  remoteConnectionReplaced,
  remoteConnectionRejected,
  remoteMembershipRequired,
  remoteDeviceNotFound,
  remoteHarnessVersionIncompatible,
  remoteProtocolMismatch,
  remoteUnsupportedVersion,
  remoteCapabilityNotSupported,
  remoteFrameTooLarge,
  remoteInvalidMessage,
  remoteSecureChannelFailed,
  remoteRpcTimeout,
  remoteConnectionFailed,
  remoteRateLimited,
  remoteHistoryModeChanged,
  unknown,
}

/// 远程账号与连接过程中的结构化错误。
@immutable
class RelayLinkError implements Exception {
  const RelayLinkError(
    this.kind,
    this.message, {
    this.detail,
    this.retryable = false,
    this.diagnosticCode = RelayDiagnosticCode.unknown,
  });

  final RelayLinkErrorKind kind;
  final String message;
  final String? detail;
  final bool retryable;
  final RelayDiagnosticCode diagnosticCode;

  @override
  String toString() => 'RelayLinkError($kind): $message';
}

/// 远程连接状态变化回调。
typedef RelayStateCallback =
    void Function(RelayConnectionState state, RelayLinkError? error);
