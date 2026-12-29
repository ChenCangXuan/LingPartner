part of 'device_sync.dart';

Future<_Binding?> _verifiedBindingFor(
  DeviceSyncSession session, {
  required DeviceSyncConnection connection,
  required String peerDeviceId,
  required int peerGeneration,
  required String workspace,
  required String? sessionId,
}) async {
  final SyncAuthority? authority = await session._authority.read();
  if (authority == null || !authority.isUsable || !connection.isLive) {
    return null;
  }
  if (sessionId != null && sessionId != authority.sessionId) return null;
  final SyncPeerGrant? grant = authority.grantFor(connection.peerDeviceId);
  if (peerDeviceId != connection.peerDeviceId ||
      peerGeneration != connection.peerGeneration ||
      grant == null ||
      grant.generation != peerGeneration) {
    // 授权端口记录的对端代次与帧里自报的不一致：旧机或冒名，一律拒。
    return null;
  }
  final DeviceSyncBinding binding = DeviceSyncBinding(
    senderDeviceId: authority.deviceId,
    senderGeneration: authority.generation,
    sessionId: authority.sessionId,
    peerDeviceId: peerDeviceId,
    peerGeneration: grant.generation,
    workspace: workspace,
  );
  if (!grant.canRead(workspace)) {
    return _Binding(binding, _Gate.forbidden, grant);
  }
  final DeviceSyncHandshakeLease? lease =
      session._leases[session._leaseKey(binding, connection.connectionId)];
  if (lease == null) {
    return _Binding(binding, _Gate.notHandshaken, grant);
  }
  if (lease.connectionId != connection.connectionId) {
    return _Binding(binding, _Gate.notHandshaken, grant);
  }
  if (lease.binding.senderDeviceId != binding.senderDeviceId ||
      lease.binding.senderGeneration != binding.senderGeneration ||
      lease.binding.sessionId != binding.sessionId) {
    return _Binding(binding, _Gate.notHandshaken, grant);
  }
  return _Binding(binding, _Gate.ok, grant);
}
