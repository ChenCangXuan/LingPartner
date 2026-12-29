part of 'remote_session_port.dart';

/// Current verified transport path; null when no diagnostic snapshot or when
/// the selected pair was not measured. Never substitutes the provisional wire.
String? _sessionTransportPath(RemoteHostSession? session) {
  if (session == null || session.isClosed) return null;
  final RemoteNetworkDiagnostics? diagnostics = session.networkDiagnostics;
  if (diagnostics == null) return null;
  return diagnostics.transportMode?.name;
}

/// Verified path of the installed client. While a selection is still opening
/// (`_client == null`) it returns null instead of the provisional state path.
String? _reportedConnectedTransport(
  RemoteSessionPort port,
  RemoteConnectionState state,
) {
  final DshClient? client = port._client;
  if (client == null) return null;
  final RemoteTunnelCarrier? carrier = client.remoteCarrier;
  if (carrier == null) return state.transport;
  return _sessionTransportPath(carrier.session);
}

/// Records the verified path after a client is installed and keeps the
/// warmer and traffic meter from using an unverified wire selection.
void _applyInstalledTransport(
  RemoteSessionPort port,
  DshClient client,
  String? reported,
) {
  final RemoteTunnelCarrier? carrier = client.remoteCarrier;
  final String? transport = carrier == null
      ? reported
      : _sessionTransportPath(carrier.session);
  if (transport != null) {
    port._diagnostics.setPath(transport);
    port._backgroundWarmer.setTransportPath(transport);
  } else {
    port._backgroundWarmer.setTransportPath('');
  }
  RemoteTrafficMeter.instance.setTransportPath(transport);
}

HostLinkError _hostLinkErrorOfFailure(RemoteFailure failure) {
  final HostLinkErrorKind kind = hostLinkErrorKindOf(failure.code);
  return HostLinkError(
    kind,
    switch (kind) {
      HostLinkErrorKind.notConfigured => '远程电脑未配置',
      HostLinkErrorKind.unreachable => '远程电脑不可达',
      HostLinkErrorKind.authRequired => '需要重新登录',
      HostLinkErrorKind.hostOffline => '远程电脑离线',
      HostLinkErrorKind.identityMismatch => '电脑身份与固定值不一致',
      HostLinkErrorKind.incompatible => '电脑端版本不兼容',
      HostLinkErrorKind.other => '远程连接失败',
    },
    code: failure.code,
    retryable: failure.retryable,
  );
}
