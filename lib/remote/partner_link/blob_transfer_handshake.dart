part of 'blob_transfer.dart';

String _leaseKey(DeviceSyncConnection connection, String sessionId) =>
    '${connection.connectionId}|${connection.peerDeviceId}|'
    '${connection.peerGeneration}|$sessionId';

final class _LeaseCheck {
  const _LeaseCheck(this.code, [this.lease, this.authority]);

  final BlobTransferCode code;
  final _BlobLease? lease;
  final SyncAuthority? authority;
}

Future<_LeaseCheck> _checkBlobLease(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
) async {
  if (manager.isClosed) {
    return const _LeaseCheck(BlobTransferCode.unavailable);
  }
  final SyncAuthority? authority = await manager.authority.read();
  if (authority == null || !authority.isUsable || !connection.isLive) {
    return const _LeaseCheck(BlobTransferCode.unauthorized);
  }
  final SyncPeerGrant? grant = authority.grantFor(connection.peerDeviceId);
  if (grant == null || grant.generation != connection.peerGeneration) {
    return const _LeaseCheck(BlobTransferCode.forbidden);
  }
  final _BlobLease? lease =
      manager._leases[_leaseKey(connection, authority.sessionId)];
  if (lease == null) {
    return const _LeaseCheck(BlobTransferCode.notHandshaken);
  }
  if (lease.connectionId != connection.connectionId ||
      lease.authorityDeviceId != authority.deviceId ||
      lease.authorityGeneration != authority.generation ||
      lease.sessionId != authority.sessionId ||
      lease.peerDeviceId != connection.peerDeviceId ||
      lease.peerGeneration != connection.peerGeneration) {
    return const _LeaseCheck(BlobTransferCode.unauthorized);
  }
  return _LeaseCheck(BlobTransferCode.ok, lease, authority);
}

Future<BlobHandshakeResult> _handleBlobHello(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
  Map<Object?, Object?> raw,
) async {
  const int localVersion = kBlobTransferProtocolVersion;
  final Map<String, Object?> map = _stringKeyedMap(raw);
  final Object? version = map['v'];
  if (version is! int) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'invalid',
    );
  }
  if (version != localVersion) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'version',
    );
  }
  if (map['type'] != BlobTransferFrameType.hello) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'invalid',
    );
  }
  final Object? device = map['device'];
  final Object? generation = map['generation'];
  final Object? session = map['session'];
  final Object? minVersion = map['minVersion'];
  final Object? peerMax = map['maxFrameBytes'];
  if (device is! String ||
      device.isEmpty ||
      generation is! int ||
      generation < 1 ||
      session is! String ||
      session.isEmpty ||
      minVersion is! int ||
      minVersion < 1 ||
      peerMax is! int ||
      peerMax < kBlobMinFrameBytes) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'invalid',
    );
  }
  if (minVersion > localVersion) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'version',
    );
  }
  final SyncAuthority? authority = await manager.authority.read();
  if (authority == null || !authority.isUsable || !connection.isLive) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'unauthorized',
    );
  }
  if (session != authority.sessionId) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'session',
    );
  }
  final SyncPeerGrant? grant = authority.grantFor(connection.peerDeviceId);
  if (grant == null ||
      grant.generation != connection.peerGeneration ||
      !connection.authenticates(device, generation)) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'forbidden',
    );
  }
  final int negotiated = peerMax < manager._localMaxFrameBytes
      ? peerMax
      : manager._localMaxFrameBytes;
  if (negotiated < kBlobMinFrameBytes) {
    return const BlobHandshakeResult(
      accepted: false,
      version: localVersion,
      maxFrameBytes: 0,
      reason: 'frame',
    );
  }
  manager._leases[_leaseKey(connection, authority.sessionId)] = _BlobLease(
    connectionId: connection.connectionId,
    authorityDeviceId: authority.deviceId,
    authorityGeneration: authority.generation,
    sessionId: authority.sessionId,
    peerDeviceId: connection.peerDeviceId,
    peerGeneration: connection.peerGeneration,
    maxFrameBytes: negotiated,
  );
  manager._emitLog('handshake', code: BlobTransferCode.ok);
  return BlobHandshakeResult(
    accepted: true,
    version: localVersion,
    maxFrameBytes: negotiated,
    frame: _blobHelloFrame(authority, maxFrameBytes: negotiated),
  );
}
