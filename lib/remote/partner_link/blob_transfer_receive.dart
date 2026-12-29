part of 'blob_transfer.dart';

Future<BlobTransferReceipt> _receiveBlobFrame(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
  Map<Object?, Object?> raw,
) async {
  final _BlobFrameHeader? header = _parseBlobFrame(raw);
  if (header == null) {
    manager._emitLog('frame_invalid', code: BlobTransferCode.invalid);
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  if (header.type == BlobTransferFrameType.hello) {
    final BlobHandshakeResult hello = await _handleBlobHello(
      manager,
      connection,
      raw,
    );
    return BlobTransferReceipt(
      code: hello.accepted
          ? BlobTransferCode.ok
          : switch (hello.reason) {
              'unauthorized' => BlobTransferCode.unauthorized,
              'forbidden' => BlobTransferCode.forbidden,
              'version' => BlobTransferCode.invalid,
              _ => BlobTransferCode.invalid,
            },
      frames: hello.frame == null
          ? const <Map<String, Object?>>[]
          : <Map<String, Object?>>[hello.frame!],
    );
  }
  final _LeaseCheck lease = await _checkBlobLease(manager, connection);
  if (lease.code != BlobTransferCode.ok) {
    manager._emitLog('frame_rejected', code: lease.code);
    return BlobTransferReceipt(code: lease.code);
  }
  final SyncAuthority authority = lease.authority!;
  if (header.deviceId != connection.peerDeviceId ||
      header.generation != connection.peerGeneration ||
      header.sessionId != authority.sessionId ||
      header.sessionId != lease.lease!.sessionId) {
    manager._emitLog('frame_identity', code: BlobTransferCode.unauthorized);
    return const BlobTransferReceipt(code: BlobTransferCode.unauthorized);
  }
  switch (header.type) {
    case BlobTransferFrameType.offer:
      return _receiveBlobOffer(manager, connection, authority, header, lease);
    case BlobTransferFrameType.chunk:
      return _receiveBlobChunk(manager, connection, authority, header, lease);
    case BlobTransferFrameType.ack:
      return _receiveBlobAck(manager, authority, header, lease);
    case BlobTransferFrameType.complete:
      return _receiveBlobComplete(
        manager,
        connection,
        authority,
        header,
        lease,
      );
    case BlobTransferFrameType.priority:
      return _receiveBlobPriority(manager, header);
    case BlobTransferFrameType.cancel:
      return _receiveBlobCancel(manager, header);
    default:
      return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
}

Future<BlobTransferReceipt> _receiveBlobOffer(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
  SyncAuthority authority,
  _BlobFrameHeader header,
  _LeaseCheck lease,
) async {
  final BlobManifest? parsed = BlobManifest.tryFromJson(
    header.body['manifest'],
  );
  if (parsed == null) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final BlobManifest manifest = parsed;
  final String? roleRaw = header.body['role'] is String
      ? header.body['role'] as String
      : null;
  if (roleRaw != null && roleRaw != manifest.role.name) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final bool direct = header.body['direct'] == true;
  final bool userSelected = header.body['userSelected'] == true;
  final bool automatic = header.body['automatic'] != false;
  final String digestShort = manifest.digestShort();
  final _BlobStorage storage = manager._storage;

  final File destination = storage.finalFile(manifest.scope, manifest);
  if (await destination.exists()) {
    final _BlobProgress? record = await storage.readRecord(
      manifest.scope,
      manifest.blobId,
    );
    if (record != null &&
        record.manifest.digest == manifest.digest &&
        record.manifest.length == manifest.length) {
      final List<BlobRange> full = manifest.length == 0
          ? const <BlobRange>[]
          : <BlobRange>[BlobRange(0, manifest.length)];
      manager._emitLog(
        'offer',
        blobId: manifest.blobId,
        bytes: manifest.length,
        digestShort: digestShort,
        code: BlobTransferCode.ok,
      );
      return BlobTransferReceipt(
        code: BlobTransferCode.ok,
        blobId: manifest.blobId,
        manifest: manifest.withReceivedRanges(full),
        duplicate: true,
        complete: true,
        receivedBytes: manifest.length,
        frames: <Map<String, Object?>>[
          _buildBlobAckFrame(authority, manifest, full, complete: true),
        ],
      );
    }
    manager._emitLog(
      'offer',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.digestMismatch,
    );
    return BlobTransferReceipt(
      code: BlobTransferCode.digestMismatch,
      blobId: manifest.blobId,
    );
  }
  if (manifest.role == BlobRole.original &&
      manifest.isRestricted &&
      automatic &&
      !direct &&
      !userSelected) {
    manager._emitLog(
      'offer_restricted',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.restrictedOriginal,
    );
    return BlobTransferReceipt(
      code: BlobTransferCode.restrictedOriginal,
      blobId: manifest.blobId,
    );
  }
  if (manifest.role == BlobRole.original) {
    final int existingBlocks = await _stagingBytesForBlob(
      storage,
      manifest.scope,
      manifest.blobId,
    );
    final int totalStaging = await storage.stagingBytes();
    final int incoming = totalStaging - existingBlocks + manifest.length;
    if (incoming > manager.policy.stagingCapBytes) {
      manager._emitLog(
        'offer_staging_full',
        blobId: manifest.blobId,
        bytes: manifest.length,
        digestShort: digestShort,
        code: BlobTransferCode.stagingFull,
      );
      return BlobTransferReceipt(
        code: BlobTransferCode.stagingFull,
        blobId: manifest.blobId,
      );
    }
    final Future<int?> Function()? probe = manager.freeDiskBytes;
    if (probe != null) {
      int? free;
      try {
        free = await probe();
      } on Object {
        free = null;
      }
      if (free != null && free < manager.policy.minFreeDiskBytes) {
        manager._emitLog(
          'offer_low_disk',
          blobId: manifest.blobId,
          bytes: manifest.length,
          digestShort: digestShort,
          code: BlobTransferCode.lowDisk,
        );
        return BlobTransferReceipt(
          code: BlobTransferCode.lowDisk,
          blobId: manifest.blobId,
        );
      }
    }
  }

  final int nowMs = manager._clock().toUtc().millisecondsSinceEpoch;
  _BlobProgress? progress = await storage.readProgress(
    manifest.scope,
    manifest.blobId,
  );
  final bool sameVersion =
      progress != null &&
      progress.manifest.digest == manifest.digest &&
      progress.manifest.length == manifest.length &&
      progress.manifest.chunkSize == manifest.chunkSize &&
      progress.manifest.chunkDigests.length == manifest.chunkDigests.length &&
      progress.manifest.role == manifest.role;
  if (progress != null &&
      (!sameVersion ||
          progress.isFailed ||
          progress.isCancelled ||
          progress.status == 'expired')) {
    await storage.deleteStaging(manifest.scope, manifest.blobId);
    progress = null;
  }
  if (progress == null) {
    progress = _BlobProgress(
      manifest: manifest,
      status: 'staging',
      code: BlobTransferCode.ok,
      createdAtMs: nowMs,
      updatedAtMs: nowMs,
      expiresAtMs:
          manifest.expiresAtMs ?? nowMs + manager.temporaryTtl.inMilliseconds,
    );
  } else {
    progress.manifest = manifest.withReceivedRanges(
      progress.manifest.receivedRanges,
    );
    if (progress.manifest.isComplete) {
      // 已收齐但尚未通过整件校验时重新给一次整件落盘机会。
    }
    progress.status = 'staging';
    progress.code = BlobTransferCode.ok;
    progress.updatedAtMs = nowMs;
  }
  await storage.writeProgress(manifest.scope, manifest.blobId, progress);
  final List<BlobRange> ranges = progress.manifest.receivedRanges;
  manager._peerRanges['${manifest.scope}|${manifest.blobId}'] = ranges;
  manager._emitLog(
    'offer',
    blobId: manifest.blobId,
    bytes: manifest.length,
    digestShort: digestShort,
    code: BlobTransferCode.ok,
  );
  if (manifest.length == 0) {
    final BlobTransferCode code = await _finalizeBlobStaging(
      manager,
      manifest.scope,
      progress,
      lease.lease!,
    );
    return BlobTransferReceipt(
      code: code,
      blobId: manifest.blobId,
      manifest: manifest,
      complete: code == BlobTransferCode.ok,
      frames: <Map<String, Object?>>[
        _buildBlobAckFrame(
          authority,
          manifest,
          ranges,
          complete: code == BlobTransferCode.ok,
          code: code,
        ),
      ],
    );
  }
  return BlobTransferReceipt(
    code: BlobTransferCode.ok,
    blobId: manifest.blobId,
    manifest: progress.manifest,
    receivedBytes: progress.manifest.receivedBytes,
    frames: <Map<String, Object?>>[
      _buildBlobAckFrame(authority, manifest, ranges),
    ],
  );
}

Future<BlobTransferReceipt> _receiveBlobChunk(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
  SyncAuthority authority,
  _BlobFrameHeader header,
  _LeaseCheck lease,
) async {
  final Object? blobIdRaw = header.body['blobId'];
  final Object? scopeRaw = header.body['scope'];
  final Object? offsetRaw = header.body['offset'];
  final Object? dataRaw = header.body['data'];
  if (blobIdRaw is! String ||
      scopeRaw is! String ||
      offsetRaw is! int ||
      offsetRaw < 0 ||
      dataRaw is! String) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final Uint8List bytes;
  try {
    bytes = base64Decode(dataRaw);
  } on Object {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  if (bytes.isEmpty) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final String blobId = blobIdRaw;
  final String scope = scopeRaw;
  final BlobLinkPath? linkPath = BlobLinkPath.tryParse(header.body['path']);
  if (linkPath != null && linkPath.isDirect) {
    manager.ledger.recordDirectReceived(bytes.length);
  }
  final _BlobStorage storage = manager._storage;
  final _BlobProgress? progress = await storage.readProgress(scope, blobId);
  if (progress == null) {
    final File finalFile = storage.originalFile(scope, blobId);
    if (await finalFile.exists()) {
      final _BlobProgress? record = await storage.readRecord(scope, blobId);
      if (record != null) {
        return BlobTransferReceipt(
          code: BlobTransferCode.ok,
          blobId: blobId,
          manifest: record.manifest,
          duplicate: true,
          complete: true,
        );
      }
    }
    return BlobTransferReceipt(code: BlobTransferCode.notFound, blobId: blobId);
  }
  final BlobManifest manifest = progress.manifest;
  final Object? roleRaw = header.body['role'];
  if (roleRaw is String && roleRaw != manifest.role.name) {
    return BlobTransferReceipt(code: BlobTransferCode.invalid, blobId: blobId);
  }
  final int end = offsetRaw + bytes.length;
  if (end > manifest.length) {
    return BlobTransferReceipt(code: BlobTransferCode.invalid, blobId: blobId);
  }
  final int firstChunk = offsetRaw ~/ manifest.chunkSize;
  final int lastChunk = (end - 1) ~/ manifest.chunkSize;
  bool touchesInvalid = false;
  for (int index = firstChunk; index <= lastChunk; index++) {
    if (progress.invalidChunks.contains(index)) {
      touchesInvalid = true;
      break;
    }
  }
  final bool covered = progress.manifest.receivedRanges.any(
    (BlobRange range) => range.covers(offsetRaw, end),
  );
  if (covered && !touchesInvalid) {
    manager._emitLog(
      'chunk',
      blobId: blobId,
      bytes: bytes.length,
      digestShort: manifest.digestShort(),
      code: BlobTransferCode.ok,
    );
    return BlobTransferReceipt(
      code: BlobTransferCode.ok,
      blobId: blobId,
      manifest: progress.manifest,
      duplicate: true,
      receivedBytes: progress.manifest.receivedBytes,
    );
  }
  final List<({int start, Uint8List bytes})> writes = touchesInvalid
      ? <({int start, Uint8List bytes})>[(start: offsetRaw, bytes: bytes)]
      : _missingChunkSegments(
          offsetRaw,
          bytes,
          progress.manifest.receivedRanges,
        );
  final List<BlobRange> ranges = <BlobRange>[
    ...progress.manifest.receivedRanges,
  ];
  for (final ({int start, Uint8List bytes}) piece in writes) {
    await storage.writeBlock(
      scope: scope,
      blobId: blobId,
      offset: piece.start,
      bytes: piece.bytes,
    );
    ranges.add(BlobRange(piece.start, piece.start + piece.bytes.length));
  }
  progress.manifest = progress.manifest.withReceivedRanges(ranges);
  final int nowMs = manager._clock().toUtc().millisecondsSinceEpoch;
  progress.updatedAtMs = nowMs;
  bool digestMismatch = false;
  for (int index = firstChunk; index <= lastChunk; index++) {
    if (!progress.manifest.isChunkCovered(index)) continue;
    final String? expected = manifest.chunkDigestFor(index);
    if (expected == null) continue;
    final Uint8List? chunkBytes = await _readChunkBytes(
      storage,
      scope,
      blobId,
      manifest,
      index,
    );
    if (chunkBytes == null) continue;
    if (blobSha256Hex(chunkBytes) != expected) {
      progress.invalidChunks.add(index);
      digestMismatch = true;
    } else {
      progress.invalidChunks.remove(index);
    }
  }
  if (digestMismatch) {
    progress.code = BlobTransferCode.digestMismatch;
    await storage.writeProgress(scope, blobId, progress);
    manager._emitLog(
      'chunk_digest',
      blobId: blobId,
      bytes: bytes.length,
      digestShort: manifest.digestShort(),
      code: BlobTransferCode.digestMismatch,
    );
    return BlobTransferReceipt(
      code: BlobTransferCode.digestMismatch,
      blobId: blobId,
      manifest: progress.manifest,
      receivedBytes: progress.manifest.receivedBytes,
    );
  }
  if (progress.manifest.isComplete && progress.invalidChunks.isEmpty) {
    final BlobTransferCode code = await _finalizeBlobStaging(
      manager,
      scope,
      progress,
      lease.lease!,
    );
    return BlobTransferReceipt(
      code: code,
      blobId: blobId,
      manifest: progress.manifest,
      receivedBytes: progress.manifest.receivedBytes,
      complete: code == BlobTransferCode.ok,
      frames: <Map<String, Object?>>[
        _buildBlobAckFrame(
          authority,
          manifest,
          progress.manifest.receivedRanges,
          complete: code == BlobTransferCode.ok,
          code: code,
        ),
      ],
    );
  }
  await storage.writeProgress(scope, blobId, progress);
  manager._emitLog(
    'chunk',
    blobId: blobId,
    bytes: bytes.length,
    digestShort: manifest.digestShort(),
    code: BlobTransferCode.ok,
  );
  return BlobTransferReceipt(
    code: BlobTransferCode.ok,
    blobId: blobId,
    manifest: progress.manifest,
    receivedBytes: progress.manifest.receivedBytes,
  );
}

Future<BlobTransferReceipt> _receiveBlobComplete(
  BlobTransferManager manager,
  DeviceSyncConnection connection,
  SyncAuthority authority,
  _BlobFrameHeader header,
  _LeaseCheck lease,
) async {
  final Object? blobIdRaw = header.body['blobId'];
  final Object? scopeRaw = header.body['scope'];
  if (blobIdRaw is! String || scopeRaw is! String) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final _BlobStorage storage = manager._storage;
  final _BlobProgress? progress = await storage.readProgress(
    scopeRaw,
    blobIdRaw,
  );
  if (progress == null) {
    final File finalFile = storage.originalFile(scopeRaw, blobIdRaw);
    final _BlobProgress? record = await storage.readRecord(scopeRaw, blobIdRaw);
    if (await finalFile.exists() && record != null) {
      return BlobTransferReceipt(
        code: BlobTransferCode.ok,
        blobId: blobIdRaw,
        manifest: record.manifest,
        duplicate: true,
        complete: true,
      );
    }
    return BlobTransferReceipt(
      code: BlobTransferCode.incomplete,
      blobId: blobIdRaw,
    );
  }
  if (!progress.manifest.isComplete) {
    return BlobTransferReceipt(
      code: BlobTransferCode.incomplete,
      blobId: blobIdRaw,
      manifest: progress.manifest,
      receivedBytes: progress.manifest.receivedBytes,
    );
  }
  final BlobTransferCode code = await _finalizeBlobStaging(
    manager,
    scopeRaw,
    progress,
    lease.lease!,
  );
  return BlobTransferReceipt(
    code: code,
    blobId: blobIdRaw,
    manifest: progress.manifest,
    complete: code == BlobTransferCode.ok,
    frames: <Map<String, Object?>>[
      _buildBlobAckFrame(
        authority,
        progress.manifest,
        progress.manifest.receivedRanges,
        complete: code == BlobTransferCode.ok,
        code: code,
      ),
    ],
  );
}

Future<BlobTransferReceipt> _receiveBlobAck(
  BlobTransferManager manager,
  SyncAuthority authority,
  _BlobFrameHeader header,
  _LeaseCheck lease,
) async {
  final Object? blobId = header.body['blobId'];
  final Object? scope = header.body['scope'];
  final Object? rawRanges = header.body['receivedRanges'];
  if (blobId is! String || scope is! String || rawRanges is! List) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  final List<BlobRange> ranges = <BlobRange>[];
  for (final Object? item in rawRanges) {
    final BlobRange? range = BlobRange.tryParse(item);
    if (range == null) {
      return const BlobTransferReceipt(code: BlobTransferCode.invalid);
    }
    ranges.add(range);
  }
  manager._peerRanges['$scope|$blobId'] = normalizeBlobRanges(ranges);
  return BlobTransferReceipt(code: BlobTransferCode.ok, blobId: blobId);
}

Future<BlobTransferReceipt> _receiveBlobPriority(
  BlobTransferManager manager,
  _BlobFrameHeader header,
) async {
  final Object? kindRaw = header.body['kind'];
  final Object? payloadRaw = header.body['payload'];
  BlobHighPriorityKind? kind;
  if (kindRaw is String) {
    for (final BlobHighPriorityKind item in BlobHighPriorityKind.values) {
      if (item.name == kindRaw) {
        kind = item;
        break;
      }
    }
  }
  if (kind == null || payloadRaw is! Map) {
    return const BlobTransferReceipt(code: BlobTransferCode.invalid);
  }
  manager._priorityInbox.add(
    BlobPriorityMessage(
      kind: kind,
      payload: _stringKeyedMap(payloadRaw),
      receivedAtMs: manager._clock().toUtc().millisecondsSinceEpoch,
    ),
  );
  manager._emitLog('priority', code: BlobTransferCode.ok);
  return const BlobTransferReceipt(code: BlobTransferCode.ok);
}

Future<BlobTransferReceipt> _receiveBlobCancel(
  BlobTransferManager manager,
  _BlobFrameHeader header,
) async {
  final Object? blobId = header.body['blobId'];
  final Object? scope = header.body['scope'];
  if (blobId is String && scope is String) {
    final _BlobProgress? progress = await manager._storage.readProgress(
      scope,
      blobId,
    );
    if (progress != null) {
      progress.status = 'cancelled';
      progress.code = BlobTransferCode.cancelled;
      progress.updatedAtMs = manager._clock().toUtc().millisecondsSinceEpoch;
      await manager._storage.writeProgress(scope, blobId, progress);
    }
  }
  return const BlobTransferReceipt(code: BlobTransferCode.ok);
}

Map<String, Object?> _buildBlobAckFrame(
  SyncAuthority authority,
  BlobManifest manifest,
  List<BlobRange> ranges, {
  bool complete = false,
  BlobTransferCode code = BlobTransferCode.ok,
}) => _blobFrame(authority, BlobTransferFrameType.ack, <String, Object?>{
  'blobId': manifest.blobId,
  'scope': manifest.scope,
  'role': manifest.role.name,
  'receivedRanges': <Object?>[
    for (final BlobRange range in ranges) range.toJson(),
  ],
  'receivedBytes': blobRangesCoveredBytes(ranges),
  'complete': complete,
  'code': code.name,
});
