part of 'device_sync.dart';

/// 一条待送变化的调度优先级：停止、撤回、更正、原问题作答与排程变化优先。
int syncEntryPriority(SyncOutboxEntry entry) {
  try {
    final SyncEnvelope envelope = decodeSyncEnvelope(entry.payloadJson);
    final Object? supersedes = envelope.data['supersedes'];
    final bool hasSupersedes = supersedes is List && supersedes.isNotEmpty;
    final Object? action = envelope.data['action'];
    return syncKindPriority(
      entry.kind,
      supersedes: hasSupersedes,
      action: action is String ? action : null,
    );
  } on Object {
    return 9;
  }
}

extension DeviceSyncSessionSnapshotOps on DeviceSyncSession {
  /// 供真实帧泵发送的本端握手帧。没有可用授权时返回 null。
  Future<Map<String, Object?>?> localHello({
    required DeviceSyncConnection connection,
    required String workspace,
  }) async {
    final SyncAuthority? authority = await _authority.read();
    if (authority == null || !authority.isUsable || !connection.isLive) {
      return null;
    }
    final SyncPeerGrant? grant = authority.grantFor(connection.peerDeviceId);
    if (grant == null ||
        grant.generation != connection.peerGeneration ||
        !grant.canRead(workspace)) {
      return null;
    }
    return DeviceSyncFrameHeader(
      type: DeviceSyncFrameType.hello,
      deviceId: authority.deviceId,
      generation: authority.generation,
      sessionId: authority.sessionId,
      workspace: workspace,
    ).toJson()..addAll(<String, Object?>{
      'minVersion': kDeviceSyncVersion,
      'kinds': kDeviceSyncSupportedKinds,
    });
  }

  /// 断线清理该连接的握手租约与已送标记；重连必须重新握手。
  Future<void> releaseConnection(DeviceSyncConnection connection) async {
    connection.close();
    _leases.removeWhere(
      (String key, DeviceSyncHandshakeLease lease) =>
          lease.connectionId == connection.connectionId,
    );
    _forceSnapshot.removeWhere(
      (String key) => key.endsWith('\u0000${connection.connectionId}'),
    );
    await _store.clearDelivered(connection.connectionId);
  }

  Future<DeviceSyncResult> deliverSnapshot({
    required DeviceSyncBinding binding,
    required DeviceSyncOutboundBatch batch,
  }) async {
    if (batch.frame['type'] != DeviceSyncFrameType.snapshotManifest ||
        batch.snapshotBoundarySeq != batch.upToSeq) {
      return DeviceSyncResult.invalid;
    }
    try {
      final SyncSnapshotManifest manifest = SyncSnapshotManifest.parse(
        batch.frame,
      );
      if (manifest.boundarySeq != batch.snapshotBoundarySeq ||
          manifest.streams.length != 1) {
        return DeviceSyncResult.invalid;
      }
      final SyncSnapshotStream stream = manifest.streams.single;
      if (stream.workspace != binding.workspace ||
          stream.deviceId != binding.senderDeviceId ||
          stream.generation != binding.senderGeneration ||
          stream.totalChunks != batch.trailingFrames.length) {
        return DeviceSyncResult.invalid;
      }
    } on FormatException {
      return DeviceSyncResult.invalid;
    }
    await _store.markSent(
      peerDeviceId: binding.peerDeviceId,
      peerGeneration: binding.peerGeneration,
      workspace: binding.workspace,
      upToSeq: batch.snapshotBoundarySeq!,
    );
    return DeviceSyncResult.ok;
  }

  Future<DeviceSyncOutboundBatch> buildSnapshotBatch(
    DeviceSyncBinding binding,
  ) async {
    final List<SyncOutboxEntry> entries = await _store.allOutbox(
      workspace: binding.workspace,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
    );
    final int boundary = entries.isEmpty ? 0 : entries.last.seq;
    final String snapshotId =
        'snap-${binding.senderDeviceId}-${binding.senderGeneration}'
        '-$boundary-${binding.workspace}';
    final DeviceSyncSnapshotPlan plan = buildSnapshotPlan(
      binding: binding,
      entries: entries,
      snapshotId: snapshotId,
    );
    final SyncAuthority? fresh = await _authority.read();
    if (fresh == null || !binding.matches(fresh)) {
      return DeviceSyncOutboundBatch.empty();
    }
    return DeviceSyncOutboundBatch(
      binding: binding,
      frame: plan.manifestFrame,
      entries: const <SyncOutboxEntry>[],
      upToSeq: plan.boundarySeq,
      trailingFrames: plan.chunkFrames,
      snapshotBoundarySeq: plan.boundarySeq,
    );
  }

  Future<DeviceSyncReceipt> handleSnapshotManifest(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncFrameHeader header;
    final SyncSnapshotManifest manifest;
    try {
      header = DeviceSyncFrameHeader.fromJson(raw);
      if (header.type != DeviceSyncFrameType.snapshotManifest) {
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
      }
      manifest = SyncSnapshotManifest.parse(raw);
    } on DeviceSyncFrameUnsupported {
      return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    } on Object {
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: header.deviceId,
      peerGeneration: header.generation,
      workspace: header.workspace,
      sessionId: header.sessionId,
    );
    if (verified == null) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
    }
    switch (verified.gate) {
      case _Gate.ok:
        break;
      case _Gate.forbidden:
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      case _Gate.notHandshaken:
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    }
    for (final SyncSnapshotStream stream in manifest.streams) {
      if (stream.workspace != verified.binding.workspace ||
          stream.deviceId != connection.peerDeviceId ||
          stream.generation != connection.peerGeneration) {
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
      }
    }
    await _store.snapshots.stageManifest(
      workspace: verified.binding.workspace,
      sourceDevice: connection.peerDeviceId,
      generation: connection.peerGeneration,
      manifest: manifest,
    );
    return const DeviceSyncReceipt(result: DeviceSyncResult.ok);
  }

  Future<DeviceSyncReceipt> handleSnapshotChunk(
    DeviceSyncConnection connection,
    Map<Object?, Object?> raw,
  ) async {
    final DeviceSyncFrameHeader header;
    final SyncSnapshotChunk chunk;
    try {
      header = DeviceSyncFrameHeader.fromJson(raw);
      if (header.type != DeviceSyncFrameType.snapshotChunk) {
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
      }
      chunk = SyncSnapshotChunk.parse(raw);
    } on DeviceSyncFrameUnsupported {
      return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    } on SyncEnvelopeUnsupported {
      return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    } on Object {
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    final _Binding? verified = await _verifiedBinding(
      connection: connection,
      peerDeviceId: header.deviceId,
      peerGeneration: header.generation,
      workspace: header.workspace,
      sessionId: header.sessionId,
    );
    if (verified == null) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
    }
    switch (verified.gate) {
      case _Gate.ok:
        break;
      case _Gate.forbidden:
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      case _Gate.notHandshaken:
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    }
    if (chunk.stream.workspace != verified.binding.workspace ||
        chunk.stream.deviceId != connection.peerDeviceId ||
        chunk.stream.generation != connection.peerGeneration) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    final SnapshotAssembleResult staged = await _store.snapshots.stageChunk(
      chunk,
    );
    switch (staged.outcome) {
      case SnapshotStageOutcome.invalid:
        return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
      case SnapshotStageOutcome.staged:
        return const DeviceSyncReceipt(result: DeviceSyncResult.ok);
      case SnapshotStageOutcome.applied:
        final int? applied = await _store.snapshots.appliedBoundary(
          chunk.snapshotId,
        );
        if (applied == null) {
          return const DeviceSyncReceipt(result: DeviceSyncResult.ok);
        }
        return DeviceSyncReceipt(
          result: DeviceSyncResult.ok,
          frame: _ackFrameFor(
            verified.binding,
            upToSeq: applied,
            maxSeen: applied,
          ),
        );
      case SnapshotStageOutcome.complete:
        break;
    }
    final SyncSnapshotManifest manifest = staged.manifest!;
    final SyncSnapshotStream? stream = staged.stream;
    if (stream == null ||
        manifest.streams.length != 1 ||
        stream.workspace != verified.binding.workspace ||
        stream.deviceId != connection.peerDeviceId ||
        stream.generation != connection.peerGeneration ||
        manifest.boundarySeq != stream.toSeq) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.invalid);
    }
    final SyncStreamKey streamKey = SyncStreamKey(
      workspace: verified.binding.workspace,
      sourceDevice: connection.peerDeviceId,
      generation: connection.peerGeneration,
    );
    await _store.installSnapshot(
      stream: streamKey,
      entries: staged.entries,
      boundarySeq: manifest.boundarySeq,
    );
    final SyncSettleResult settled = await _store.settleInbound(
      stream: streamKey,
      applier: _applier,
      authority: _authority,
    );
    switch (settled.status) {
      case SyncSettleStatus.unauthorized:
        return const DeviceSyncReceipt(result: DeviceSyncResult.unauthorized);
      case SyncSettleStatus.forbidden:
        return const DeviceSyncReceipt(result: DeviceSyncResult.forbidden);
      case SyncSettleStatus.blocked:
        return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
      case SyncSettleStatus.drained:
        break;
    }
    final int acked = await _store.streamAckedSeq(streamKey);
    if (acked != manifest.boundarySeq) {
      return const DeviceSyncReceipt(result: DeviceSyncResult.blocked);
    }
    await _store.snapshots.markApplied(chunk.snapshotId);
    final int maxSeen = await _store.maxInboundSeq(streamKey);
    return DeviceSyncReceipt(
      result: DeviceSyncResult.ok,
      frame: _ackFrameFor(
        verified.binding,
        upToSeq: acked,
        maxSeen: maxSeen > acked ? maxSeen : acked,
      ),
    );
  }

  Map<String, Object?> _ackFrameFor(
    DeviceSyncBinding binding, {
    required int upToSeq,
    required int maxSeen,
  }) => DeviceSyncAck(
    header: DeviceSyncFrameHeader(
      type: DeviceSyncFrameType.changesAck,
      deviceId: binding.senderDeviceId,
      generation: binding.senderGeneration,
      sessionId: binding.sessionId,
      workspace: binding.workspace,
    ),
    upToSeq: upToSeq,
    maxSeen: maxSeen,
  ).toJson();
}
