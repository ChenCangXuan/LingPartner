part of 'blob_transfer.dart';

int _negotiatedOrLocalFrameLimit(
  BlobTransferManager manager,
  int? maxFrameBytes,
) {
  if (maxFrameBytes == null) return manager._localMaxFrameBytes;
  return maxFrameBytes < manager._localMaxFrameBytes
      ? maxFrameBytes
      : manager._localMaxFrameBytes;
}

({int frames, int wireBytes}) _estimateFrames(
  BlobManifest manifest, {
  required int maxFrameBytes,
  required bool withOffer,
}) {
  Map<String, Object?> builder(String base64Data) => <String, Object?>{
    'v': kBlobTransferProtocolVersion,
    'type': BlobTransferFrameType.chunk,
    'device': 'device-estimate',
    'generation': 1,
    'session': 'session-estimate',
    'blobId': manifest.blobId,
    'scope': manifest.scope,
    'role': manifest.role.name,
    'chunk': 0,
    'offset': 0,
    'path': BlobLinkPath.relay.name,
    'data': base64Data,
  };
  int frames = 0;
  int wireBytes = 0;
  if (withOffer) {
    frames++;
    wireBytes += _estimateBaseFrameBytes('offer', <String, Object?>{
      'manifest': manifest.toJson(),
      'role': manifest.role.name,
      'automatic': true,
      'direct': false,
      'userSelected': false,
      'path': BlobLinkPath.relay.name,
    });
  }
  for (int index = 0; index < manifest.chunkCount; index++) {
    int remaining = manifest.chunkLength(index);
    while (remaining > 0) {
      final int slice = _fitBlobSliceLength(
        remaining: remaining,
        maxFrameBytes: maxFrameBytes,
        frameBuilder: builder,
      );
      if (slice <= 0) break;
      frames++;
      wireBytes += _frameWireBytes(builder('A' * _blobBase64Length(slice)));
      remaining -= slice;
      if (slice <= 0) break;
    }
  }
  if (withOffer) {
    frames++;
    wireBytes += _estimateBaseFrameBytes('complete', <String, Object?>{
      'blobId': manifest.blobId,
      'scope': manifest.scope,
      'role': manifest.role.name,
      'digest': manifest.digest,
    });
  }
  return (frames: frames, wireBytes: wireBytes);
}

int _estimateBaseFrameBytes(String type, Map<String, Object?> fields) =>
    _frameWireBytes(<String, Object?>{
      'v': kBlobTransferProtocolVersion,
      'type': 'blob.$type',
      'device': 'device-estimate',
      'generation': 1,
      'session': 'session-estimate',
      ...fields,
    });

Future<int> _drainBlobPriorityQueue(
  BlobTransferManager manager, {
  required DeviceSyncConnection connection,
  required BlobFrameSender sender,
  required BlobLinkPath actualPath,
}) async {
  final _LeaseCheck check = await _checkBlobLease(manager, connection);
  if (check.code != BlobTransferCode.ok) {
    manager._emitLog('priority_send', code: check.code);
    return 0;
  }
  final SyncAuthority authority = check.authority!;
  final int frameLimit = check.lease!.maxFrameBytes;
  int sent = 0;
  while (manager._priorityQueue.isNotEmpty) {
    final _QueuedPriorityFrame item = manager._priorityQueue.first;
    final Map<String, Object?> frame = _blobFrame(
      authority,
      BlobTransferFrameType.priority,
      <String, Object?>{'kind': item.kind.name, 'payload': item.payload},
    );
    final int wire = _frameWireBytes(frame);
    if (wire > frameLimit) {
      manager._emitLog(
        'priority_send',
        blobId: item.blobId,
        bytes: wire,
        code: BlobTransferCode.invalid,
      );
      throw StateError('blob priority frame exceeds negotiated limit');
    }
    manager.ledger.recordEgress(
      bytes: wire,
      path: actualPath,
      category: BlobTrafficCategory.small,
      at: manager._clock(),
      blobId: item.blobId,
    );
    await sender.sendBlobFrame(frame);
    manager._priorityQueue.removeAt(0);
    sent++;
    manager._emitLog(
      'priority_send',
      blobId: item.blobId,
      bytes: wire,
      code: BlobTransferCode.ok,
    );
  }
  return sent;
}

Future<BlobTransferResult> _sendBlobFrames(
  BlobTransferManager manager, {
  required DeviceSyncConnection connection,
  required BlobManifest manifest,
  File? source,
  List<int>? sourceBytes,
  required BlobFrameSender sender,
  required BlobLinkPath actualPath,
  bool automatic = true,
  bool manual = false,
  bool userConfirmedRelay = false,
  bool allowRestrictedOriginal = false,
  List<BlobRange>? peerReceivedRanges,
  bool usePeerAckRanges = false,
  int maxFrameAttempts = 1,
  void Function(Map<String, Object?> frame)? onFrameSent,
}) async {
  final String digestShort = manifest.digestShort();
  final bool preview = manifest.role == BlobRole.preview;
  final BlobTrafficCategory category = preview
      ? BlobTrafficCategory.small
      : BlobTrafficCategory.original;
  final _LeaseCheck check = await _checkBlobLease(manager, connection);
  if (check.code != BlobTransferCode.ok) {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: check.code,
    );
    return BlobTransferResult(
      code: check.code,
      blobId: manifest.blobId,
      message: '当前连接未握手或授权已失效。',
    );
  }
  final _BlobLease lease = check.lease!;
  final SyncAuthority authority = check.authority!;
  final int frameLimit = lease.maxFrameBytes;
  final String? validation = manifest.validate();
  if (validation != null) {
    return BlobTransferResult(
      code: BlobTransferCode.invalid,
      blobId: manifest.blobId,
      message: '附件清单不完整。',
    );
  }
  if (sourceBytes != null) {
    if (sourceBytes.length != manifest.length) {
      return BlobTransferResult(
        code: BlobTransferCode.invalid,
        blobId: manifest.blobId,
      );
    }
  } else if (source == null ||
      !await source.exists() ||
      await source.length() != manifest.length) {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.invalid,
    );
    return BlobTransferResult(
      code: BlobTransferCode.invalid,
      blobId: manifest.blobId,
    );
  }

  if (!preview &&
      manifest.isRestricted &&
      automatic &&
      !manual &&
      !actualPath.isDirect &&
      !allowRestrictedOriginal) {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.restrictedOriginal,
    );
    return BlobTransferResult(
      code: BlobTransferCode.restrictedOriginal,
      blobId: manifest.blobId,
      message: '受限资料默认只传预览与状态。',
    );
  }

  final BlobBudgetState budget = await manager.budgetState(
    now: manager._clock(),
  );
  final ({int frames, int wireBytes}) estimate = _estimateFrames(
    manifest,
    maxFrameBytes: frameLimit,
    withOffer: true,
  );
  final bool cloudOriginal =
      !preview &&
      category == BlobTrafficCategory.original &&
      actualPath.isCloud;
  if (cloudOriginal && automatic && budget.originalsPaused) {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.pausedByBudget,
    );
    return BlobTransferResult(
      code: BlobTransferCode.pausedByBudget,
      blobId: manifest.blobId,
      message: '自动原件额度已用完，源端保留，等待手动或下个账期。',
      estimatedBytes: estimate.wireBytes,
      warning: true,
    );
  }
  if (!preview &&
      manifest.length > manager.policy.relayLargeThresholdBytes &&
      actualPath.isRelay &&
      !userConfirmedRelay) {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.awaitingDirect,
    );
    return BlobTransferResult(
      code: BlobTransferCode.awaitingDirect,
      blobId: manifest.blobId,
      message: '超大附件优先等直连，本人确认后才走中转。',
      estimatedBytes: estimate.wireBytes,
      requiresConfirmation: true,
      warning: budget.warning,
    );
  }

  List<BlobRange> covered;
  if (peerReceivedRanges != null) {
    covered = normalizeBlobRanges(
      peerReceivedRanges,
      maxLength: manifest.length,
    );
  } else if (usePeerAckRanges) {
    covered =
        manager._peerRanges['${manifest.scope}|${manifest.blobId}'] ??
        const <BlobRange>[];
  } else {
    covered = normalizeBlobRanges(
      manifest.receivedRanges,
      maxLength: manifest.length,
    );
  }
  final List<BlobRange> missing = blobMissingRanges(manifest.length, covered);
  final bool warning = budget.warning;

  int framesSent = 0;
  int contentBytesSent = 0;
  int wireBytesAttempted = 0;
  RandomAccessFile? handle;
  try {
    await _drainBlobPriorityQueue(
      manager,
      connection: connection,
      sender: sender,
      actualPath: actualPath,
    );
    final Map<String, Object?> offer = _blobFrame(
      authority,
      BlobTransferFrameType.offer,
      <String, Object?>{
        'manifest': manifest.toJson(),
        'role': manifest.role.name,
        'automatic': automatic,
        'direct': actualPath.isDirect,
        'userSelected': manual || allowRestrictedOriginal || userConfirmedRelay,
        'path': actualPath.name,
      },
    );
    wireBytesAttempted += await _sendFrameAttempts(
      manager,
      sender: sender,
      frame: offer,
      attempts: maxFrameAttempts,
      path: actualPath,
      category: category,
      blobId: manifest.blobId,
    );
    framesSent++;
    onFrameSent?.call(offer);
    if (sourceBytes == null) {
      handle = await source!.open(mode: FileMode.read);
    }
    for (int index = 0; index < manifest.chunkCount; index++) {
      final int chunkStart = manifest.chunkStart(index);
      final int chunkEnd = manifest.chunkEnd(index);
      for (final BlobRange range in missing) {
        if (range.end <= chunkStart) continue;
        if (range.start >= chunkEnd) break;
        int cursor = range.start < chunkStart ? chunkStart : range.start;
        final int stop = range.end > chunkEnd ? chunkEnd : range.end;
        while (cursor < stop) {
          await _drainBlobPriorityQueue(
            manager,
            connection: connection,
            sender: sender,
            actualPath: actualPath,
          );
          final int remaining = stop - cursor;
          final int slice = _fitBlobSliceLength(
            remaining: remaining,
            maxFrameBytes: frameLimit,
            frameBuilder: (String dummy) => _blobFrame(
              authority,
              BlobTransferFrameType.chunk,
              <String, Object?>{
                'blobId': manifest.blobId,
                'scope': manifest.scope,
                'role': manifest.role.name,
                'chunk': index,
                'offset': cursor,
                'path': actualPath.name,
                'data': dummy,
              },
            ),
          );
          if (slice <= 0) {
            throw StateError('blob frame limit too small');
          }
          final Uint8List bytes;
          if (sourceBytes != null) {
            bytes = Uint8List.fromList(
              sourceBytes.sublist(cursor, cursor + slice),
            );
          } else {
            await handle!.setPosition(cursor);
            bytes = await handle.read(slice);
            if (bytes.length != slice) {
              throw StateError('blob source changed during send');
            }
          }
          final Map<String, Object?> frame = _blobFrame(
            authority,
            BlobTransferFrameType.chunk,
            <String, Object?>{
              'blobId': manifest.blobId,
              'scope': manifest.scope,
              'role': manifest.role.name,
              'chunk': index,
              'offset': cursor,
              'path': actualPath.name,
              'data': base64Encode(bytes),
            },
          );
          wireBytesAttempted += await _sendFrameAttempts(
            manager,
            sender: sender,
            frame: frame,
            attempts: maxFrameAttempts,
            path: actualPath,
            category: category,
            blobId: manifest.blobId,
          );
          framesSent++;
          contentBytesSent += slice;
          cursor += slice;
          onFrameSent?.call(frame);
        }
      }
    }
    await _drainBlobPriorityQueue(
      manager,
      connection: connection,
      sender: sender,
      actualPath: actualPath,
    );
    final Map<String, Object?> complete = _blobFrame(
      authority,
      BlobTransferFrameType.complete,
      <String, Object?>{
        'blobId': manifest.blobId,
        'scope': manifest.scope,
        'role': manifest.role.name,
        'digest': manifest.digest,
      },
    );
    wireBytesAttempted += await _sendFrameAttempts(
      manager,
      sender: sender,
      frame: complete,
      attempts: maxFrameAttempts,
      path: actualPath,
      category: category,
      blobId: manifest.blobId,
    );
    framesSent++;
    onFrameSent?.call(complete);
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: digestShort,
      code: BlobTransferCode.ok,
    );
    return BlobTransferResult(
      code: BlobTransferCode.ok,
      blobId: manifest.blobId,
      bytes: manifest.length,
      wireBytes: wireBytesAttempted,
      frames: framesSent,
      estimatedBytes: manual ? estimate.wireBytes : null,
      warning: warning,
    );
  } on Object {
    manager._emitLog(
      'send',
      blobId: manifest.blobId,
      bytes: contentBytesSent,
      digestShort: digestShort,
      code: BlobTransferCode.interrupted,
    );
    return BlobTransferResult(
      code: BlobTransferCode.interrupted,
      blobId: manifest.blobId,
      message: '传输中断，临时文件与断点进度保留，重连后可只补缺失区间。',
      bytes: contentBytesSent,
      wireBytes: wireBytesAttempted,
      frames: framesSent,
      estimatedBytes: manual ? estimate.wireBytes : null,
      warning: warning,
    );
  } finally {
    await handle?.close();
  }
}

Future<int> _sendFrameAttempts(
  BlobTransferManager manager, {
  required BlobFrameSender sender,
  required Map<String, Object?> frame,
  required int attempts,
  required BlobLinkPath path,
  required BlobTrafficCategory category,
  required String blobId,
}) async {
  final int wire = _frameWireBytes(frame);
  final int total = attempts < 1 ? 1 : attempts;
  int attemptedBytes = 0;
  for (int attempt = 1; attempt <= total; attempt++) {
    manager.ledger.recordEgress(
      bytes: wire,
      path: path,
      category: category,
      at: manager._clock(),
      retry: attempt > 1,
      blobId: blobId,
    );
    attemptedBytes += wire;
    try {
      await sender.sendBlobFrame(frame);
      return attemptedBytes;
    } on Object {
      if (attempt >= total) rethrow;
    }
  }
  return attemptedBytes;
}
