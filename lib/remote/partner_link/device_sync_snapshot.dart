/// 快照清单与分块帧的组装。
library;

import '../../data/sync/sync_change_models.dart';
import '../../data/sync/sync_snapshot_models.dart';
import 'device_sync_batch.dart';
import 'device_sync_frames.dart';

final class DeviceSyncSnapshotPlan {
  const DeviceSyncSnapshotPlan({
    required this.manifest,
    required this.stream,
    required this.boundarySeq,
    required this.manifestFrame,
    required this.chunkFrames,
  });

  final SyncSnapshotManifest manifest;
  final SyncSnapshotStream stream;
  final int boundarySeq;
  final Map<String, Object?> manifestFrame;
  final List<Map<String, Object?>> chunkFrames;
}

List<List<SyncOutboxEntry>> splitSnapshotEntries(
  List<SyncOutboxEntry> entries,
) {
  final List<List<SyncOutboxEntry>> chunks = <List<SyncOutboxEntry>>[];
  List<SyncOutboxEntry> current = <SyncOutboxEntry>[];
  int bytes = 0;
  for (final SyncOutboxEntry entry in entries) {
    if (current.isNotEmpty &&
        (current.length >= kSyncSnapshotMaxEntries ||
            bytes + entry.bodyBytes > kSyncSnapshotMaxBytes)) {
      chunks.add(current);
      current = <SyncOutboxEntry>[];
      bytes = 0;
    }
    current.add(entry);
    bytes += entry.bodyBytes;
  }
  if (current.isNotEmpty) chunks.add(current);
  return chunks;
}

DeviceSyncSnapshotPlan buildSnapshotPlan({
  required DeviceSyncBinding binding,
  required List<SyncOutboxEntry> entries,
  required String snapshotId,
}) {
  final List<SyncOutboxEntry> ordered = List<SyncOutboxEntry>.of(entries)
    ..sort((SyncOutboxEntry left, SyncOutboxEntry right) {
      return left.seq.compareTo(right.seq);
    });
  final List<List<SyncOutboxEntry>> chunks = splitSnapshotEntries(ordered);
  final int boundary = ordered.isEmpty ? 0 : ordered.last.seq;
  final int fromSeq = ordered.isEmpty ? 0 : ordered.first.seq;
  final int bytes = ordered.fold<int>(
    0,
    (int sum, SyncOutboxEntry entry) => sum + entry.bodyBytes,
  );
  final String digest = syncSnapshotDigest(ordered);
  final SyncSnapshotStream stream = SyncSnapshotStream(
    workspace: binding.workspace,
    deviceId: binding.senderDeviceId,
    generation: binding.senderGeneration,
    fromSeq: fromSeq,
    toSeq: boundary,
    watermarkSeq: boundary,
    count: ordered.length,
    bytes: bytes,
    digest: digest,
    totalChunks: chunks.length,
  );
  final SyncSnapshotManifest manifest = SyncSnapshotManifest(
    snapshotId: snapshotId,
    boundarySeq: boundary,
    totalBytes: bytes,
    digest: syncSnapshotManifestDigest(<SyncSnapshotStream>[stream]),
    streams: <SyncSnapshotStream>[stream],
  );
  final DeviceSyncFrameHeader header = DeviceSyncFrameHeader(
    type: DeviceSyncFrameType.snapshotManifest,
    deviceId: binding.senderDeviceId,
    generation: binding.senderGeneration,
    sessionId: binding.sessionId,
    workspace: binding.workspace,
  );
  final Map<String, Object?> manifestFrame = <String, Object?>{
    ...header.toJson(),
    ...manifest.toJson(),
  };
  final List<Map<String, Object?>> chunkFrames = <Map<String, Object?>>[];
  for (int index = 0; index < chunks.length; index++) {
    final List<SyncOutboxEntry> chunkEntries = chunks[index];
    final int chunkBytes = chunkEntries.fold<int>(
      0,
      (int sum, SyncOutboxEntry entry) => sum + entry.bodyBytes,
    );
    final SyncSnapshotChunk chunk = SyncSnapshotChunk(
      snapshotId: snapshotId,
      streamIndex: 0,
      chunkIndex: index,
      totalChunks: chunks.length,
      stream: stream,
      entries: List<SyncOutboxEntry>.unmodifiable(chunkEntries),
      bytes: chunkBytes,
      digest: syncSnapshotDigest(chunkEntries),
    );
    chunkFrames.add(<String, Object?>{
      ...header.toJson(),
      'type': DeviceSyncFrameType.snapshotChunk,
      ...chunk.toJson(),
    });
  }
  return DeviceSyncSnapshotPlan(
    manifest: manifest,
    stream: stream,
    boundarySeq: boundary,
    manifestFrame: manifestFrame,
    chunkFrames: List<Map<String, Object?>>.unmodifiable(chunkFrames),
  );
}
