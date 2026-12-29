/// 快照暂存台账：清单与分块先落暂存区，核对完整后才切换。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/databases.dart';
import 'sync_change_models.dart';
import 'sync_change_schema.dart';
import 'sync_snapshot_models.dart';

enum SnapshotStageOutcome { staged, applied, complete, invalid }

final class SnapshotAssembleResult {
  const SnapshotAssembleResult._(
    this.outcome, {
    this.reason,
    this.manifest,
    this.stream,
    this.entries = const <SyncOutboxEntry>[],
  });

  const SnapshotAssembleResult.invalid(String reason)
    : this._(SnapshotStageOutcome.invalid, reason: reason);

  const SnapshotAssembleResult.staged()
    : this._(SnapshotStageOutcome.staged);

  const SnapshotAssembleResult.applied()
    : this._(SnapshotStageOutcome.applied);

  const SnapshotAssembleResult.valid({
    required SyncSnapshotManifest? manifest,
    required SyncSnapshotStream? stream,
    required List<SyncOutboxEntry> entries,
  }) : this._(
         SnapshotStageOutcome.complete,
         manifest: manifest,
         stream: stream,
         entries: entries,
       );

  final SnapshotStageOutcome outcome;
  final String? reason;
  final SyncSnapshotManifest? manifest;
  final SyncSnapshotStream? stream;
  final List<SyncOutboxEntry> entries;

  bool get valid => outcome == SnapshotStageOutcome.complete;
}

final class SyncSnapshotLedger {
  SyncSnapshotLedger(this._database, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase _database;
  final DateTime Function() _clock;

  Future<bool> stageManifest({
    required String workspace,
    required String sourceDevice,
    required int generation,
    required SyncSnapshotManifest manifest,
  }) async {
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    final QueryRow? existing = await _database
        .customSelect(
          'SELECT manifest_digest, state FROM ${SyncChangeSchema.snapshotTable} '
          'WHERE snapshot_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(manifest.snapshotId),
          ],
        )
        .getSingleOrNull();
    if (existing != null) {
      final Object? digest = existing.data['manifest_digest'];
      final Object? state = existing.data['state'];
      if (digest == manifest.digest && state == 'applied') return true;
      if (digest == manifest.digest) return false;
      await _database.customStatement(
        'DELETE FROM ${SyncChangeSchema.snapshotChunkTable} '
        'WHERE snapshot_id = ?',
        <Object?>[manifest.snapshotId],
      );
      await _database.customStatement(
        'UPDATE ${SyncChangeSchema.snapshotTable} SET '
        'workspace = ?, source_device = ?, generation = ?, boundary_seq = ?, '
        'from_seq = ?, manifest_json = ?, manifest_digest = ?, '
        'total_chunks = ?, received_chunks = 0, state = ?, created_at = ? '
        'WHERE snapshot_id = ?',
        <Object?>[
          workspace,
          sourceDevice,
          generation,
          manifest.boundarySeq,
          manifest.streams.first.fromSeq,
          jsonEncode(manifest.toJson()),
          manifest.digest,
          manifest.streams.fold<int>(
            0,
            (int sum, SyncSnapshotStream stream) =>
                sum + stream.totalChunks,
          ),
          'staging',
          now,
          manifest.snapshotId,
        ],
      );
      return false;
    }
    await _database.customStatement(
      'INSERT INTO ${SyncChangeSchema.snapshotTable} '
      '(snapshot_id, workspace, source_device, generation, boundary_seq, '
      'from_seq, manifest_json, manifest_digest, total_chunks, '
      'received_chunks, state, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)',
      <Object?>[
        manifest.snapshotId,
        workspace,
        sourceDevice,
        generation,
        manifest.boundarySeq,
        manifest.streams.first.fromSeq,
        jsonEncode(manifest.toJson()),
        manifest.digest,
        manifest.streams.fold<int>(
          0,
          (int sum, SyncSnapshotStream stream) => sum + stream.totalChunks,
        ),
        'staging',
        now,
      ],
    );
    return false;
  }

  Future<String> manifestState(String snapshotId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT state FROM ${SyncChangeSchema.snapshotTable} '
          'WHERE snapshot_id = ?',
          variables: <Variable<Object>>[Variable<String>(snapshotId)],
        )
        .getSingleOrNull();
    final Object? state = row?.data['state'];
    return state is String ? state : '';
  }

  Future<SnapshotAssembleResult> stageChunk(SyncSnapshotChunk chunk) async {
    final QueryRow? manifestRow = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.snapshotTable} '
          'WHERE snapshot_id = ?',
          variables: <Variable<Object>>[Variable<String>(chunk.snapshotId)],
        )
        .getSingleOrNull();
    if (manifestRow == null) return const SnapshotAssembleResult.invalid('manifest');
    final Object? manifestJson = manifestRow.data['manifest_json'];
    final Object? total = manifestRow.data['total_chunks'];
    final Object? state = manifestRow.data['state'];
    if (manifestJson is! String || total is! int || state is! String) {
      return const SnapshotAssembleResult.invalid('manifest');
    }
    if (state == 'applied') {
      return const SnapshotAssembleResult.applied();
    }
    final SyncSnapshotManifest manifest;
    try {
      manifest =
          SyncSnapshotManifest.parse(
            (jsonDecode(manifestJson) as Map).map(
              (Object? key, Object? value) =>
                  MapEntry<Object?, Object?>('$key', value),
            ),
          );
    } on Object {
      return const SnapshotAssembleResult.invalid('manifest-json');
    }
    if (chunk.streamIndex >= manifest.streams.length) {
      return const SnapshotAssembleResult.invalid('stream');
    }
    final SyncSnapshotStream expected = manifest.streams[chunk.streamIndex];
    if (jsonEncode(expected.toJson()) != jsonEncode(chunk.stream.toJson())) {
      return const SnapshotAssembleResult.invalid('stream');
    }
    if (chunk.chunkIndex >= expected.totalChunks ||
        chunk.totalChunks != expected.totalChunks) {
      return const SnapshotAssembleResult.invalid('chunk-index');
    }
    final QueryRow? existing = await _database
        .customSelect(
          'SELECT digest, payload_json FROM '
          '${SyncChangeSchema.snapshotChunkTable} '
          'WHERE snapshot_id = ? AND stream_index = ? AND chunk_index = ?',
          variables: <Variable<Object>>[
            Variable<String>(chunk.snapshotId),
            Variable<int>(chunk.streamIndex),
            Variable<int>(chunk.chunkIndex),
          ],
        )
        .getSingleOrNull();
    if (existing != null) {
      final Object? digest = existing.data['digest'];
      final Object? payload = existing.data['payload_json'];
      final String encoded = jsonEncode(chunk.toJson());
      if (digest == chunk.digest && payload == encoded) {
        return _afterStage(chunk.snapshotId);
      }
      return const SnapshotAssembleResult.invalid('chunk-conflict');
    }
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    await _database.customStatement(
      'INSERT INTO ${SyncChangeSchema.snapshotChunkTable} '
      '(snapshot_id, stream_index, chunk_index, digest, payload_json, '
      'bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        chunk.snapshotId,
        chunk.streamIndex,
        chunk.chunkIndex,
        chunk.digest,
        jsonEncode(chunk.toJson()),
        chunk.bytes,
        now,
      ],
    );
    await _database.customStatement(
      'UPDATE ${SyncChangeSchema.snapshotTable} '
      'SET received_chunks = received_chunks + 1 WHERE snapshot_id = ?',
      <Object?>[chunk.snapshotId],
    );
    return _afterStage(chunk.snapshotId);
  }

  Future<SnapshotAssembleResult> _afterStage(String snapshotId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT received_chunks, total_chunks FROM '
          '${SyncChangeSchema.snapshotTable} WHERE snapshot_id = ?',
          variables: <Variable<Object>>[Variable<String>(snapshotId)],
        )
        .getSingleOrNull();
    final Object? received = row?.data['received_chunks'];
    final Object? total = row?.data['total_chunks'];
    if (received is! int || total is! int) {
      return const SnapshotAssembleResult.invalid('manifest');
    }
    if (received < total) {
      return const SnapshotAssembleResult.staged();
    }
    return assemble(snapshotId);
  }

  Future<SnapshotAssembleResult> assemble(String snapshotId) async {
    final QueryRow? manifestRow = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.snapshotTable} '
          'WHERE snapshot_id = ?',
          variables: <Variable<Object>>[Variable<String>(snapshotId)],
        )
        .getSingleOrNull();
    if (manifestRow == null) return const SnapshotAssembleResult.invalid('manifest');
    final Object? manifestJson = manifestRow.data['manifest_json'];
    final Object? state = manifestRow.data['state'];
    if (manifestJson is! String || state is! String) {
      return const SnapshotAssembleResult.invalid('manifest');
    }
    if (state == 'applied') {
      return const SnapshotAssembleResult.invalid('applied');
    }
    final SyncSnapshotManifest manifest;
    try {
      manifest =
          SyncSnapshotManifest.parse(
            (jsonDecode(manifestJson) as Map).map(
              (Object? key, Object? value) =>
                  MapEntry<Object?, Object?>('$key', value),
            ),
          );
    } on Object {
      return const SnapshotAssembleResult.invalid('manifest-json');
    }
    final List<SyncOutboxEntry> allEntries = <SyncOutboxEntry>[];
    for (int streamIndex = 0; streamIndex < manifest.streams.length; streamIndex++) {
      final SyncSnapshotStream stream = manifest.streams[streamIndex];
      final List<QueryRow> rows = await _database
          .customSelect(
            'SELECT chunk_index, payload_json FROM '
            '${SyncChangeSchema.snapshotChunkTable} '
            'WHERE snapshot_id = ? AND stream_index = ? '
            'ORDER BY chunk_index ASC',
            variables: <Variable<Object>>[
              Variable<String>(snapshotId),
              Variable<int>(streamIndex),
            ],
          )
          .get();
      if (rows.length != stream.totalChunks) {
        return const SnapshotAssembleResult.invalid('chunk-count');
      }
      final List<SyncOutboxEntry> streamEntries = <SyncOutboxEntry>[];
      for (int index = 0; index < rows.length; index++) {
        final Object? chunkIndex = rows[index].data['chunk_index'];
        final Object? payload = rows[index].data['payload_json'];
        if (chunkIndex != index || payload is! String) {
          return const SnapshotAssembleResult.invalid('chunk-order');
        }
        final SyncSnapshotChunk chunk;
        try {
          chunk = SyncSnapshotChunk.parse(
            (jsonDecode(payload) as Map).map(
              (Object? key, Object? value) =>
                  MapEntry<Object?, Object?>('$key', value),
            ),
          );
        } on Object {
          return const SnapshotAssembleResult.invalid('chunk-json');
        }
        if (chunk.snapshotId != snapshotId ||
            chunk.streamIndex != streamIndex ||
            chunk.chunkIndex != index ||
            chunk.totalChunks != stream.totalChunks ||
            jsonEncode(chunk.stream.toJson()) != jsonEncode(stream.toJson())) {
          return const SnapshotAssembleResult.invalid('chunk-stream');
        }
        streamEntries.addAll(chunk.entries);
      }
      if (stream.count != streamEntries.length) {
        return const SnapshotAssembleResult.invalid('count');
      }
      int sum = 0;
      for (int index = 0; index < streamEntries.length; index++) {
        final SyncOutboxEntry entry = streamEntries[index];
        if (entry.seq != stream.fromSeq + index) {
          return const SnapshotAssembleResult.invalid('sequence');
        }
        if (entry.workspace != stream.workspace ||
            entry.deviceId != stream.deviceId ||
            entry.generation != stream.generation) {
          return const SnapshotAssembleResult.invalid('origin');
        }
        sum += entry.bodyBytes;
      }
      if (sum != stream.bytes ||
          syncSnapshotDigest(streamEntries) != stream.digest) {
        return const SnapshotAssembleResult.invalid('digest');
      }
      allEntries.addAll(streamEntries);
    }
    if (allEntries.length > 1) {
      for (int index = 1; index < allEntries.length; index++) {
        if (allEntries[index].seq < allEntries[index - 1].seq) {
          return const SnapshotAssembleResult.invalid('stream-order');
        }
      }
    }
    return SnapshotAssembleResult.valid(
      manifest: manifest,
      stream: manifest.streams.length == 1 ? manifest.streams.first : null,
      entries: List<SyncOutboxEntry>.unmodifiable(allEntries),
    );
  }

  Future<void> markApplied(String snapshotId) async {
    await _database.customStatement(
      'UPDATE ${SyncChangeSchema.snapshotTable} SET state = ? '
      'WHERE snapshot_id = ?',
      <Object?>['applied', snapshotId],
    );
    await _database.customStatement(
      'DELETE FROM ${SyncChangeSchema.snapshotChunkTable} '
      'WHERE snapshot_id = ?',
      <Object?>[snapshotId],
    );
  }

  Future<int?> appliedBoundary(String snapshotId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT boundary_seq, state FROM ${SyncChangeSchema.snapshotTable} '
          'WHERE snapshot_id = ?',
          variables: <Variable<Object>>[Variable<String>(snapshotId)],
        )
        .getSingleOrNull();
    final Object? state = row?.data['state'];
    final Object? boundary = row?.data['boundary_seq'];
    if (state != 'applied' || boundary is! int) return null;
    return boundary;
  }
}
