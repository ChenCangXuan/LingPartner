part of 'blob_transfer.dart';

List<({int start, Uint8List bytes})> _missingChunkSegments(
  int offset,
  Uint8List bytes,
  List<BlobRange> covered,
) {
  final int end = offset + bytes.length;
  final List<BlobRange> present = normalizeBlobRanges(covered, maxLength: end);
  final List<({int start, Uint8List bytes})> missing =
      <({int start, Uint8List bytes})>[];
  int cursor = offset;
  for (final BlobRange range in present) {
    if (range.end <= offset || range.start >= end) continue;
    if (range.start > cursor) {
      final int from = cursor;
      final int to = range.start < end ? range.start : end;
      if (to > from) {
        missing.add((
          start: from,
          bytes: Uint8List.sublistView(bytes, from - offset, to - offset),
        ));
      }
    }
    if (range.end > cursor) cursor = range.end;
    if (cursor >= end) break;
  }
  if (cursor < end) {
    missing.add((
      start: cursor,
      bytes: Uint8List.sublistView(bytes, cursor - offset),
    ));
  }
  return missing;
}

Future<Uint8List?> _readChunkBytes(
  _BlobStorage storage,
  String scope,
  String blobId,
  BlobManifest manifest,
  int index,
) async {
  final int start = manifest.chunkStart(index);
  final int end = manifest.chunkEnd(index);
  final Uint8List out = Uint8List(end - start);
  final List<bool> filled = List<bool>.filled(end - start, false);
  for (final ({int offset, File file}) block in await storage.blocks(
    scope,
    blobId,
  )) {
    final Uint8List bytes = await block.file.readAsBytes();
    final int blockEnd = block.offset + bytes.length;
    if (blockEnd <= start || block.offset >= end) continue;
    final int from = block.offset > start ? block.offset : start;
    final int to = blockEnd < end ? blockEnd : end;
    out.setRange(from - start, to - start, bytes, from - block.offset);
    for (int i = from - start; i < to - start; i++) {
      filled[i] = true;
    }
  }
  for (final bool item in filled) {
    if (!item) return null;
  }
  return out;
}

Future<int> _stagingBytesForBlob(
  _BlobStorage storage,
  String scope,
  String blobId,
) async {
  int total = 0;
  for (final ({int offset, File file}) block in await storage.blocks(
    scope,
    blobId,
  )) {
    try {
      total += await block.file.length();
    } on Object {
      // 读取变动中的临时块忽略。
    }
  }
  return total;
}

Future<BlobTransferCode> _finalizeBlobStaging(
  BlobTransferManager manager,
  String scope,
  _BlobProgress progress,
  _BlobLease lease,
) async {
  final _BlobStorage storage = manager._storage;
  final BlobManifest manifest = progress.manifest;
  final int nowMs = manager._clock().toUtc().millisecondsSinceEpoch;
  if (!manifest.isComplete) return BlobTransferCode.incomplete;
  if (progress.invalidChunks.isNotEmpty) {
    progress.status = 'failed';
    progress.code = BlobTransferCode.digestMismatch;
    progress.updatedAtMs = nowMs;
    await storage.writeProgress(scope, manifest.blobId, progress);
    return BlobTransferCode.digestMismatch;
  }
  final File? assembled = await storage.assemble(scope, manifest);
  if (assembled == null) {
    progress.code = BlobTransferCode.incomplete;
    progress.updatedAtMs = nowMs;
    await storage.writeProgress(scope, manifest.blobId, progress);
    return BlobTransferCode.incomplete;
  }
  final bool verified = await storage.verifyFile(assembled, manifest);
  if (!verified) {
    if (await assembled.exists()) await assembled.delete();
    progress.status = 'failed';
    progress.code = BlobTransferCode.digestMismatch;
    progress.updatedAtMs = nowMs;
    await storage.writeProgress(scope, manifest.blobId, progress);
    manager._emitLog(
      'digest_mismatch',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: manifest.digestShort(),
      code: BlobTransferCode.digestMismatch,
    );
    return BlobTransferCode.digestMismatch;
  }
  final BlobTransferCode published = await storage.publish(
    scope,
    manifest,
    assembled,
    nowMs: nowMs,
  );
  if (published == BlobTransferCode.ok) {
    await storage.deleteStaging(scope, manifest.blobId);
    manager._emitLog(
      'publish',
      blobId: manifest.blobId,
      bytes: manifest.length,
      digestShort: manifest.digestShort(),
      code: BlobTransferCode.ok,
    );
    return BlobTransferCode.ok;
  }
  if (await assembled.exists()) await assembled.delete();
  progress.status = 'failed';
  progress.code = published;
  progress.updatedAtMs = nowMs;
  await storage.writeProgress(scope, manifest.blobId, progress);
  manager._emitLog(
    'publish',
    blobId: manifest.blobId,
    bytes: manifest.length,
    digestShort: manifest.digestShort(),
    code: published,
  );
  return published;
}
