part of 'blob_transfer.dart';

Future<List<BlobRange>> _blobReceivedRanges(
  BlobTransferManager manager,
  String scope,
  String blobId,
) async {
  final _BlobProgress? progress = await manager._storage.readProgress(
    scope,
    blobId,
  );
  if (progress != null) return progress.manifest.receivedRanges;
  final File file = manager._storage.originalFile(scope, blobId);
  if (!await file.exists()) return const <BlobRange>[];
  final _BlobProgress? record = await manager._storage.readRecord(
    scope,
    blobId,
  );
  final int length = record?.manifest.length ?? await file.length();
  if (length == 0) return const <BlobRange>[];
  return <BlobRange>[BlobRange(0, length)];
}

Future<BlobTransferStatus> _blobStatus(
  BlobTransferManager manager,
  String scope,
  String blobId,
) async {
  final _BlobStorage storage = manager._storage;
  final File preview = storage.previewFile(scope, blobPreviewIdOf(blobId));
  final bool previewReady = await preview.exists();
  final File original = storage.originalFile(scope, blobId);
  final bool originalExists = await original.exists();
  final _BlobProgress? record = await storage.readRecord(scope, blobId);
  final _BlobProgress? progress = await storage.readProgress(scope, blobId);
  final BlobManifest? manifest = record?.manifest ?? progress?.manifest;
  final int totalBytes = manifest?.length ?? 0;
  final int chunkCount = manifest?.chunkCount ?? 0;
  BlobOriginalState originalState;
  int receivedBytes = 0;
  int receivedChunks = 0;
  BlobTransferCode? lastCode;
  if (originalExists) {
    originalState = BlobOriginalState.ready;
    receivedBytes = totalBytes > 0 ? totalBytes : await original.length();
    receivedChunks = chunkCount;
  } else if (progress != null) {
    receivedBytes = progress.manifest.receivedBytes;
    receivedChunks = progress.manifest.receivedChunkCount;
    lastCode = progress.code;
    if (progress.status == 'failed' ||
        progress.code == BlobTransferCode.digestMismatch) {
      originalState = BlobOriginalState.failed;
    } else if (progress.status == 'expired') {
      originalState = BlobOriginalState.expired;
    } else if (progress.status == 'cancelled') {
      originalState = BlobOriginalState.failed;
    } else {
      originalState = BlobOriginalState.transferring;
    }
  } else if (previewReady) {
    originalState = BlobOriginalState.previewOnly;
  } else {
    originalState = BlobOriginalState.absent;
  }
  return BlobTransferStatus(
    blobId: blobId,
    scope: scope,
    previewState: previewReady
        ? BlobPreviewState.ready
        : BlobPreviewState.absent,
    originalState: originalState,
    receivedBytes: receivedBytes,
    totalBytes: totalBytes,
    receivedChunks: receivedChunks,
    chunkCount: chunkCount,
    digestVerified: originalExists && record != null,
    lastCode: lastCode,
  );
}

Future<void> _ensureBlobReferences(BlobTransferManager manager) async {
  if (manager._referencesLoaded) return;
  final List<BlobReference> loaded = await manager._storage.loadReferences();
  manager._references
    ..clear()
    ..addAll(loaded);
  manager._referencesLoaded = true;
}

Future<void> _persistBlobReferences(BlobTransferManager manager) =>
    manager._storage.saveReferences(manager._references);

Future<void> _retainBlobReference(
  BlobTransferManager manager, {
  required String scope,
  required String blobId,
  required BlobReferenceKind kind,
  required String refId,
}) async {
  await _ensureBlobReferences(manager);
  final bool exists = manager._references.any(
    (BlobReference item) =>
        item.scope == scope &&
        item.blobId == blobId &&
        item.kind == kind &&
        item.refId == refId,
  );
  if (exists) return;
  manager._references.add(
    BlobReference(scope: scope, blobId: blobId, kind: kind, refId: refId),
  );
  await _persistBlobReferences(manager);
}

Future<bool> _releaseBlobReference(
  BlobTransferManager manager, {
  required String scope,
  required String blobId,
  required BlobReferenceKind kind,
  required String refId,
}) async {
  await _ensureBlobReferences(manager);
  final int before = manager._references.length;
  manager._references.removeWhere(
    (BlobReference item) =>
        item.scope == scope &&
        item.blobId == blobId &&
        item.kind == kind &&
        item.refId == refId,
  );
  if (manager._references.length == before) return false;
  await _persistBlobReferences(manager);
  return true;
}

Future<List<BlobReference>> _blobReferencesFor(
  BlobTransferManager manager,
  String scope,
  String blobId,
) async {
  await _ensureBlobReferences(manager);
  return manager._references
      .where(
        (BlobReference item) => item.scope == scope && item.blobId == blobId,
      )
      .toList(growable: false);
}

Future<BlobCleanupReport> _cleanupBlobStorage(
  BlobTransferManager manager, {
  DateTime? now,
}) async {
  await _ensureBlobReferences(manager);
  final _BlobStorage storage = manager._storage;
  final int nowMs = (now ?? manager._clock()).toUtc().millisecondsSinceEpoch;
  int deletedBlobs = 0;
  int deletedBytes = 0;
  int skippedReferenced = 0;
  int skippedForeign = 0;
  for (final File progressFile in await storage.stagingProgressFiles()) {
    if (!storage.isManagedStaging(progressFile)) {
      skippedForeign++;
      continue;
    }
    _BlobProgress? progress;
    try {
      progress = _BlobProgress.tryParse(
        jsonDecode(await progressFile.readAsString()),
      );
    } on Object {
      progress = null;
    }
    if (progress == null) {
      skippedForeign++;
      continue;
    }
    final String scope = progress.manifest.scope;
    final String blobId = progress.manifest.blobId;
    final Directory expectedDir = storage.stagingDir(scope, blobId);
    if (!p.equals(
      p.normalize(p.absolute(progressFile.parent.path)),
      p.normalize(p.absolute(expectedDir.path)),
    )) {
      skippedForeign++;
      continue;
    }
    if (progress.isComplete) continue;
    final bool referenced = manager._references.any(
      (BlobReference item) => item.scope == scope && item.blobId == blobId,
    );
    if (referenced) {
      skippedReferenced++;
      continue;
    }
    final bool expired =
        progress.expiresAtMs != null && nowMs > progress.expiresAtMs!;
    final bool staleStaging =
        progress.status == 'staging' &&
        nowMs - progress.updatedAtMs > manager.temporaryTtl.inMilliseconds;
    final bool eligible =
        progress.status == 'failed' ||
        progress.status == 'cancelled' ||
        progress.status == 'expired' ||
        expired ||
        staleStaging;
    if (!eligible) continue;
    final List<BlobReference> latest = await storage.loadReferences();
    if (latest.any(
      (BlobReference item) => item.scope == scope && item.blobId == blobId,
    )) {
      skippedReferenced++;
      continue;
    }
    final List<({int offset, File file})> blocks = await storage.blocks(
      scope,
      blobId,
    );
    int bytes = 0;
    bool foreign = false;
    for (final ({int offset, File file}) block in blocks) {
      if (!p.isWithin(
        p.normalize(p.absolute(expectedDir.path)),
        p.normalize(p.absolute(block.file.path)),
      )) {
        foreign = true;
        break;
      }
      try {
        bytes += await block.file.length();
      } on Object {
        // 临时块消失按 0 计。
      }
    }
    if (foreign) {
      skippedForeign++;
      continue;
    }
    try {
      if (await expectedDir.exists()) {
        await expectedDir.delete(recursive: true);
      }
      deletedBlobs++;
      deletedBytes += bytes;
      manager._emitLog(
        'cleanup_temp',
        blobId: blobId,
        bytes: bytes,
        digestShort: progress.manifest.digestShort(),
        code: BlobTransferCode.ok,
      );
    } on Object {
      skippedForeign++;
    }
  }
  return BlobCleanupReport(
    deletedTempBlobs: deletedBlobs,
    deletedTempBytes: deletedBytes,
    skippedReferenced: skippedReferenced,
    skippedForeign: skippedForeign,
  );
}

Future<BlobTransferResult> _deleteBlobVersion(
  BlobTransferManager manager,
  String scope,
  String blobId, {
  required bool force,
}) async {
  await _ensureBlobReferences(manager);
  final bool protectedRef = manager._references.any(
    (BlobReference item) =>
        item.scope == scope &&
        item.blobId == blobId &&
        item.kind.protectsVersion,
  );
  if (protectedRef) {
    manager._emitLog(
      'delete_version',
      blobId: blobId,
      code: BlobTransferCode.referenced,
    );
    return BlobTransferResult(
      code: BlobTransferCode.referenced,
      blobId: blobId,
      message: '仍被历史、证据、争议或未送达任务引用，不能删除。',
    );
  }
  final _BlobStorage storage = manager._storage;
  final bool previewTarget = isBlobPreviewId(blobId);
  final File finalFile = previewTarget
      ? storage.previewFile(scope, blobId)
      : storage.originalFile(scope, blobId);
  final bool finalExists = await finalFile.exists();
  final _BlobProgress? progress = await storage.readProgress(scope, blobId);
  if (!finalExists && progress == null) {
    manager._emitLog(
      'delete_version',
      blobId: blobId,
      code: BlobTransferCode.notFound,
    );
    return BlobTransferResult(code: BlobTransferCode.notFound, blobId: blobId);
  }
  if (!force) {
    manager._emitLog(
      'delete_version',
      blobId: blobId,
      code: BlobTransferCode.referenced,
    );
    return BlobTransferResult(
      code: BlobTransferCode.referenced,
      blobId: blobId,
      message: '工作原稿默认保留，需明确指定删除当前版本。',
    );
  }
  final Directory rootDir = Directory(
    p.join(storage.root.path, previewTarget ? 'previews' : 'originals'),
  );
  int deletedBytes = 0;
  if (finalExists) {
    try {
      deletedBytes = await finalFile.length();
    } on Object {
      deletedBytes = 0;
    }
    await storage.deleteManagedFile(finalFile, rootDir: rootDir);
  }
  final File record = storage.recordFile(scope, blobId);
  if (await record.exists()) {
    await storage.deleteManagedFile(
      record,
      rootDir: Directory(p.join(storage.root.path, 'records')),
    );
  }
  await storage.deleteStaging(scope, blobId);
  manager._emitLog(
    'delete_version',
    blobId: blobId,
    bytes: deletedBytes,
    code: BlobTransferCode.ok,
  );
  return BlobTransferResult(code: BlobTransferCode.ok, blobId: blobId);
}
