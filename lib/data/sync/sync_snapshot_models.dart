/// 快照清单与分块的本地数据模型。
///
/// 清单标出每条流的边界序号、连续性水位、条数、字节数与内容摘要；分块沿用
/// `changes.push` 的条目外形，单块不超过 100 条或 256 KiB。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'sync_change_models.dart';
import 'sync_envelope.dart';

const int kSyncSnapshotMaxEntries = 100;
const int kSyncSnapshotMaxBytes = 256 * 1024;

/// 一条流在快照中的边界与摘要。
final class SyncSnapshotStream {
  const SyncSnapshotStream({
    required this.workspace,
    required this.deviceId,
    required this.generation,
    required this.fromSeq,
    required this.toSeq,
    required this.watermarkSeq,
    required this.count,
    required this.bytes,
    required this.digest,
    required this.totalChunks,
  });

  final String workspace;
  final String deviceId;
  final int generation;
  final int fromSeq;
  final int toSeq;
  final int watermarkSeq;
  final int count;
  final int bytes;
  final String digest;
  final int totalChunks;

  Map<String, Object?> toJson() => <String, Object?>{
    'workspace': workspace,
    'device': deviceId,
    'generation': generation,
    'fromSeq': fromSeq,
    'toSeq': toSeq,
    'watermarkSeq': watermarkSeq,
    'count': count,
    'bytes': bytes,
    'digest': digest,
    'totalChunks': totalChunks,
  };

  static SyncSnapshotStream parse(Map<Object?, Object?> raw) {
    final Object? workspace = raw['workspace'];
    final Object? device = raw['device'];
    final Object? generation = raw['generation'];
    final Object? fromSeq = raw['fromSeq'];
    final Object? toSeq = raw['toSeq'];
    final Object? watermark = raw['watermarkSeq'];
    final Object? count = raw['count'];
    final Object? bytes = raw['bytes'];
    final Object? digest = raw['digest'];
    final Object? totalChunks = raw['totalChunks'];
    if (workspace is! String ||
        workspace.isEmpty ||
        device is! String ||
        device.isEmpty ||
        generation is! int ||
        generation < 1 ||
        fromSeq is! int ||
        fromSeq < 0 ||
        toSeq is! int ||
        toSeq < fromSeq ||
        watermark is! int ||
        watermark < 0 ||
        count is! int ||
        count < 0 ||
        bytes is! int ||
        bytes < 0 ||
        digest is! String ||
        digest.isEmpty ||
        totalChunks is! int ||
        totalChunks < 0) {
      throw const FormatException('snapshot-stream');
    }
    if (count > 0 && (fromSeq < 1 || toSeq < fromSeq)) {
      throw const FormatException('snapshot-stream-range');
    }
    if (count == 0 && totalChunks != 0) {
      throw const FormatException('snapshot-stream-chunks');
    }
    return SyncSnapshotStream(
      workspace: workspace,
      deviceId: device,
      generation: generation,
      fromSeq: fromSeq,
      toSeq: toSeq,
      watermarkSeq: watermark,
      count: count,
      bytes: bytes,
      digest: digest,
      totalChunks: totalChunks,
    );
  }
}

/// 快照清单：整体边界与各流描述。
final class SyncSnapshotManifest {
  const SyncSnapshotManifest({
    required this.snapshotId,
    required this.boundarySeq,
    required this.totalBytes,
    required this.digest,
    required this.streams,
  });

  final String snapshotId;
  final int boundarySeq;
  final int totalBytes;
  final String digest;
  final List<SyncSnapshotStream> streams;

  Map<String, Object?> toJson() => <String, Object?>{
    'snapshotId': snapshotId,
    'boundarySeq': boundarySeq,
    'totalBytes': totalBytes,
    'digest': digest,
    'streams': <Object?>[
      for (final SyncSnapshotStream stream in streams) stream.toJson(),
    ],
  };

  static SyncSnapshotManifest parse(Map<Object?, Object?> raw) {
    final Object? id = raw['snapshotId'];
    final Object? boundary = raw['boundarySeq'];
    final Object? totalBytes = raw['totalBytes'];
    final Object? digest = raw['digest'];
    final Object? rawStreams = raw['streams'];
    if (id is! String ||
        id.isEmpty ||
        boundary is! int ||
        boundary < 0 ||
        totalBytes is! int ||
        totalBytes < 0 ||
        digest is! String ||
        digest.isEmpty ||
        rawStreams is! List ||
        rawStreams.isEmpty) {
      throw const FormatException('snapshot-manifest');
    }
    final List<SyncSnapshotStream> streams = <SyncSnapshotStream>[];
    for (final Object? item in rawStreams) {
      if (item is! Map) throw const FormatException('snapshot-stream');
      streams.add(
        SyncSnapshotStream.parse(
          item.map(
            (Object? key, Object? value) =>
                MapEntry<Object?, Object?>('$key', value),
          ),
        ),
      );
    }
    final int sum = streams.fold<int>(
      0,
      (int value, SyncSnapshotStream stream) => value + stream.bytes,
    );
    if (sum != totalBytes) {
      throw const FormatException('snapshot-manifest-bytes');
    }
    if (syncSnapshotManifestDigest(streams) != digest) {
      throw const FormatException('snapshot-manifest-digest');
    }
    return SyncSnapshotManifest(
      snapshotId: id,
      boundarySeq: boundary,
      totalBytes: totalBytes,
      digest: digest,
      streams: List<SyncSnapshotStream>.unmodifiable(streams),
    );
  }
}

/// 快照分块：携带一小段有序条目。
final class SyncSnapshotChunk {
  const SyncSnapshotChunk({
    required this.snapshotId,
    required this.streamIndex,
    required this.chunkIndex,
    required this.totalChunks,
    required this.stream,
    required this.entries,
    required this.bytes,
    required this.digest,
  });

  final String snapshotId;
  final int streamIndex;
  final int chunkIndex;
  final int totalChunks;
  final SyncSnapshotStream stream;
  final List<SyncOutboxEntry> entries;
  final int bytes;
  final String digest;

  Map<String, Object?> toJson() => <String, Object?>{
    'snapshotId': snapshotId,
    'streamIndex': streamIndex,
    'chunkIndex': chunkIndex,
    'totalChunks': totalChunks,
    'stream': stream.toJson(),
    'bytes': bytes,
    'digest': digest,
    'entries': <Object?>[
      for (final SyncOutboxEntry entry in entries)
        <String, Object?>{
          'seq': entry.seq,
          'id': entry.changeId,
          'digest': entry.bodyDigest,
          'bytes': entry.bodyBytes,
          'envelope': entry.payloadJson,
        },
    ],
  };

  static SyncSnapshotChunk parse(Map<Object?, Object?> raw) {
    final Object? snapshotId = raw['snapshotId'];
    final Object? streamIndex = raw['streamIndex'];
    final Object? chunkIndex = raw['chunkIndex'];
    final Object? totalChunks = raw['totalChunks'];
    final Object? rawStream = raw['stream'];
    final Object? rawEntries = raw['entries'];
    final Object? bytes = raw['bytes'];
    final Object? digest = raw['digest'];
    if (snapshotId is! String ||
        snapshotId.isEmpty ||
        streamIndex is! int ||
        streamIndex < 0 ||
        chunkIndex is! int ||
        chunkIndex < 0 ||
        totalChunks is! int ||
        totalChunks < 1 ||
        chunkIndex >= totalChunks ||
        rawStream is! Map ||
        rawEntries is! List ||
        bytes is! int ||
        bytes < 0 ||
        digest is! String ||
        digest.isEmpty) {
      throw const FormatException('snapshot-chunk');
    }
    final SyncSnapshotStream stream = SyncSnapshotStream.parse(
      rawStream.map(
        (Object? key, Object? value) =>
            MapEntry<Object?, Object?>('$key', value),
      ),
    );
    if (stream.totalChunks != totalChunks) {
      throw const FormatException('snapshot-chunk-total');
    }
    if (rawEntries.length > kSyncSnapshotMaxEntries) {
      throw const FormatException('snapshot-chunk-entries');
    }
    int sum = 0;
    final List<SyncOutboxEntry> entries = <SyncOutboxEntry>[];
    for (final Object? item in rawEntries) {
      if (item is! Map) throw const FormatException('snapshot-entry');
      final Object? seq = item['seq'];
      final Object? id = item['id'];
      final Object? itemDigest = item['digest'];
      final Object? itemBytes = item['bytes'];
      final Object? envelope = item['envelope'];
      if (seq is! int ||
          id is! String ||
          itemDigest is! String ||
          itemBytes is! int ||
          envelope is! String) {
        throw const FormatException('snapshot-entry-fields');
      }
      final SyncEnvelope decoded = decodeSyncEnvelope(envelope);
      if (decoded.id != id) {
        throw const FormatException('snapshot-entry-id');
      }
      if (syncEnvelopeBodyDigest(decoded) != itemDigest) {
        throw const FormatException('snapshot-entry-digest');
      }
      final int encodedBytes = utf8.encode(envelope).length;
      if (encodedBytes != itemBytes) {
        throw const FormatException('snapshot-entry-bytes');
      }
      final SyncChangeIdParts? parts = parseSyncChangeId(id);
      if (parts == null ||
          parts.deviceId != stream.deviceId ||
          parts.generation != stream.generation ||
          parts.seq != seq ||
          decoded.workspace != stream.workspace) {
        throw const FormatException('snapshot-entry-origin');
      }
      sum += itemBytes;
      final DateTime occurred =
          DateTime.tryParse(decoded.occurred)?.toUtc() ??
          DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true);
      final DateTime observed =
          DateTime.tryParse(decoded.observed)?.toUtc() ??
          DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true);
      entries.add(
        SyncOutboxEntry(
          seq: seq,
          changeId: id,
          deviceId: stream.deviceId,
          generation: stream.generation,
          workspace: stream.workspace,
          subject: decoded.subject,
          kind: decoded.kind,
          source: decoded.source,
          payloadJson: envelope,
          bodyDigest: itemDigest,
          bodyBytes: itemBytes,
          occurredAt: occurred,
          observedAt: observed,
        ),
      );
    }
    if (sum != bytes || sum > kSyncSnapshotMaxBytes) {
      throw const FormatException('snapshot-chunk-bytes');
    }
    for (int index = 1; index < entries.length; index++) {
      if (entries[index].seq != entries[index - 1].seq + 1) {
        throw const FormatException('snapshot-chunk-gap');
      }
    }
    if (syncSnapshotDigest(entries) != digest) {
      throw const FormatException('snapshot-chunk-digest');
    }
    return SyncSnapshotChunk(
      snapshotId: snapshotId,
      streamIndex: streamIndex,
      chunkIndex: chunkIndex,
      totalChunks: totalChunks,
      stream: stream,
      entries: List<SyncOutboxEntry>.unmodifiable(entries),
      bytes: bytes,
      digest: digest,
    );
  }
}

/// 条目集合的稳定摘要：按序号逐条拼接序号、编号、正文摘要与字节数。
String syncSnapshotDigest(Iterable<SyncOutboxEntry> entries) {
  final List<SyncOutboxEntry> ordered = entries.toList(growable: false)
    ..sort((SyncOutboxEntry left, SyncOutboxEntry right) {
      return left.seq.compareTo(right.seq);
    });
  final StringBuffer buffer = StringBuffer();
  for (final SyncOutboxEntry entry in ordered) {
    buffer
      ..write(entry.seq)
      ..write('|')
      ..write(entry.changeId)
      ..write('|')
      ..write(entry.bodyDigest)
      ..write('|')
      ..write(entry.bodyBytes)
      ..writeln();
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}

String syncSnapshotManifestDigest(List<SyncSnapshotStream> streams) {
  final StringBuffer buffer = StringBuffer();
  for (final SyncSnapshotStream stream in streams) {
    buffer
      ..write(stream.workspace)
      ..write('|')
      ..write(stream.deviceId)
      ..write('|')
      ..write(stream.generation)
      ..write('|')
      ..write(stream.fromSeq)
      ..write('|')
      ..write(stream.toSeq)
      ..write('|')
      ..write(stream.watermarkSeq)
      ..write('|')
      ..write(stream.count)
      ..write('|')
      ..write(stream.bytes)
      ..write('|')
      ..write(stream.digest)
      ..write('|')
      ..write(stream.totalChunks)
      ..writeln();
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}
