/// 出站待送台账与对端送达、确认位置。
///
/// 出站记录按本端设备、代次与可见范围编号；每台对端、每个范围分别记
/// 「已送达」与「已确认」位置，确认只接受已送达、不回退、不跨缺口的连续前缀。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/databases.dart';
import 'sync_change_models.dart';
import 'sync_change_schema.dart';
import 'sync_payload_guard.dart';

final class SyncOutboxLedger {
  SyncOutboxLedger(this._database, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase _database;
  final DateTime Function() _clock;

  /// 登记一条待送变化。同一来源编号同内容复用，异内容隔离留档。
  Future<SyncRecordOutcome> append({
    required SyncOutboxHeader header,
    required SyncPayloadEncoder encode,
    required Future<int> Function({
      required String workspace,
      required String subject,
      required String kind,
      required String changeId,
      required String origin,
      required String localJson,
      required String remoteJson,
      String? detail,
    })
    recordConflict,
  }) async {
    final QueryRow? prior = await _database
        .customSelect(
          'SELECT seq, body_digest FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ? '
          'AND source = ?',
          variables: <Variable<Object>>[
            Variable<String>(header.workspace),
            Variable<String>(header.deviceId),
            Variable<int>(header.generation),
            Variable<String>(header.source),
          ],
        )
        .getSingleOrNull();
    if (prior != null) {
      final Object? priorSeq = prior.data['seq'];
      final Object? priorDigest = prior.data['body_digest'];
      if (priorSeq is! int || priorDigest is! String) {
        return SyncRecordOutcome.isolated;
      }
      final String priorId = syncChangeId(
        header.deviceId,
        header.generation,
        priorSeq,
      );
      final SyncPayload payload = encode(priorId);
      if (priorDigest == payload.bodyDigest) return SyncRecordOutcome.reused;
      await recordConflict(
        workspace: header.workspace,
        subject: header.subject,
        kind: header.kind,
        changeId: priorId,
        origin: 'outbound',
        localJson: jsonEncode(<String, Object?>{'source': header.source}),
        remoteJson: payload.json,
        detail: 'same-source-different-content',
      );
      return SyncRecordOutcome.isolated;
    }
    final QueryRow? last = await _database
        .customSelect(
          'SELECT MAX(seq) AS last_seq FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(header.workspace),
            Variable<String>(header.deviceId),
            Variable<int>(header.generation),
          ],
        )
        .getSingleOrNull();
    final Object? lastSeq = last?.data['last_seq'];
    final int seq = (lastSeq is int ? lastSeq : 0) + 1;
    final String changeId = syncChangeId(
      header.deviceId,
      header.generation,
      seq,
    );
    final SyncPayload payload = encode(changeId);
    if (payload.bodyBytes > kSyncMaxChangeBytes) {
      throw const SyncPayloadRejected('body-too-large');
    }
    if (containsForbiddenSyncContent(payload.json)) {
      throw const SyncPayloadRejected('sensitive-content');
    }
    await _database.customStatement(
      'INSERT INTO ${SyncChangeSchema.outboxTable} '
      '(device_id, generation, workspace, seq, change_id, subject, kind, '
      'source, payload_json, body_digest, body_bytes, occurred_at, '
      'observed_at, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        header.deviceId,
        header.generation,
        header.workspace,
        seq,
        changeId,
        header.subject,
        header.kind,
        header.source,
        payload.json,
        payload.bodyDigest,
        payload.bodyBytes,
        header.occurredAt.toUtc().microsecondsSinceEpoch,
        header.observedAt.toUtc().microsecondsSinceEpoch,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
    return SyncRecordOutcome.recorded;
  }

  /// 读取某范围里尚未被该对端确认的待送变化，按序号升序。
  Future<List<SyncOutboxEntry>> pending({
    required String workspace,
    required String deviceId,
    required int generation,
    required int afterSeq,
    required int limit,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ? '
          'AND seq > ? ORDER BY seq ASC LIMIT ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
            Variable<int>(afterSeq),
            Variable<int>(limit),
          ],
        )
        .get();
    return rows
        .map(SyncOutboxEntry.fromRow)
        .whereType<SyncOutboxEntry>()
        .toList(growable: false);
  }

  /// 本连接尚未送过的待送记录（按序号升序）。
  Future<List<SyncOutboxEntry>> undelivered({
    required String workspace,
    required String deviceId,
    required int generation,
    required int afterSeq,
    required int limit,
    required String peerDeviceId,
    required int peerGeneration,
    required String connectionId,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT o.* FROM ${SyncChangeSchema.outboxTable} o '
          'WHERE o.workspace = ? AND o.device_id = ? '
          'AND o.generation = ? AND o.seq > ? '
          'AND NOT EXISTS ('
          'SELECT 1 FROM ${SyncChangeSchema.deliveredTable} d '
          'WHERE d.peer_device_id = ? AND d.peer_generation = ? '
          'AND d.workspace = ? AND d.seq = o.seq '
          'AND d.connection_id = ?'
          ') ORDER BY o.seq ASC LIMIT ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
            Variable<int>(afterSeq),
            Variable<String>(peerDeviceId),
            Variable<int>(peerGeneration),
            Variable<String>(workspace),
            Variable<String>(connectionId),
            Variable<int>(limit),
          ],
        )
        .get();
    return rows
        .map(SyncOutboxEntry.fromRow)
        .whereType<SyncOutboxEntry>()
        .toList(growable: false);
  }

  Future<void> markEntriesDelivered({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required String connectionId,
    required Iterable<int> seqs,
  }) async {
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    for (final int seq in seqs) {
      await _database.customStatement(
        'INSERT OR IGNORE INTO ${SyncChangeSchema.deliveredTable} '
        '(peer_device_id, peer_generation, workspace, seq, connection_id, '
        'delivered_at) VALUES (?, ?, ?, ?, ?, ?)',
        <Object?>[
          peerDeviceId,
          peerGeneration,
          workspace,
          seq,
          connectionId,
          now,
        ],
      );
    }
  }

  Future<void> clearDelivered(String connectionId) async {
    await _database.customStatement(
      'DELETE FROM ${SyncChangeSchema.deliveredTable} '
      'WHERE connection_id = ?',
      <Object?>[connectionId],
    );
  }

  Future<SyncPeerCursor?> readPeerCursor({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT sent_seq, acked_seq FROM ${SyncChangeSchema.peerTable} '
          'WHERE peer_device_id = ? AND peer_generation = ? AND workspace = ?',
          variables: <Variable<Object>>[
            Variable<String>(peerDeviceId),
            Variable<int>(peerGeneration),
            Variable<String>(workspace),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? sent = row.data['sent_seq'];
    final Object? acked = row.data['acked_seq'];
    if (sent is! int || acked is! int) return null;
    return SyncPeerCursor(sentSeq: sent, ackedSeq: acked);
  }

  /// 按来源编号取回已登记待送记录，供本地记录绑定字段来源。
  Future<SyncOutboxEntry?> bySource({
    required String workspace,
    required String deviceId,
    required int generation,
    required String source,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ? '
          'AND source = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
            Variable<String>(source),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : SyncOutboxEntry.fromRow(row);
  }

  /// 取一条流上的全部待送记录（快照打包用）。
  Future<List<SyncOutboxEntry>> all({
    required String workspace,
    required String deviceId,
    required int generation,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ? '
          'ORDER BY seq ASC',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
          ],
        )
        .get();
    return rows
        .map(SyncOutboxEntry.fromRow)
        .whereType<SyncOutboxEntry>()
        .toList(growable: false);
  }

  Future<int> maxSeq({
    required String workspace,
    required String deviceId,
    required int generation,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT MAX(seq) AS max_seq FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    final Object? value = row?.data['max_seq'];
    return value is int ? value : 0;
  }

  /// 记录已向该对端送达到的位置。只前进，不回退。
  Future<void> markSent({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required int upToSeq,
  }) async {
    final SyncPeerCursor? cursor = await readPeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
    );
    final int sent = cursor == null
        ? upToSeq
        : (upToSeq > cursor.sentSeq ? upToSeq : cursor.sentSeq);
    await _writePeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      sentSeq: sent,
      ackedSeq: cursor?.ackedSeq ?? 0,
    );
  }

  /// 处理对端确认。只接受已送达、不回退、不跨缺口的连续前缀。
  Future<SyncAckOutcome> acceptAck({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required String deviceId,
    required int generation,
    required int upToSeq,
  }) async {
    final SyncPeerCursor? cursor = await readPeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
    );
    if (cursor == null) return SyncAckOutcome.refusedUnknownStream;
    if (upToSeq < cursor.ackedSeq) return SyncAckOutcome.refusedRegress;
    if (upToSeq > cursor.sentSeq) return SyncAckOutcome.refusedUnsent;
    final QueryRow? counted = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ? '
          'AND seq <= ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
            Variable<int>(upToSeq),
          ],
        )
        .getSingleOrNull();
    final Object? total = counted?.data['total'];
    if (total is! int || total != upToSeq) return SyncAckOutcome.refusedGap;
    await _writePeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      sentSeq: cursor.sentSeq,
      ackedSeq: upToSeq,
    );
    return SyncAckOutcome.accepted;
  }

  Future<void> _writePeerCursor({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required int sentSeq,
    required int ackedSeq,
  }) async {
    final SyncPeerCursor? cursor = await readPeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
    );
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    if (cursor == null) {
      await _database.customStatement(
        'INSERT INTO ${SyncChangeSchema.peerTable} '
        '(peer_device_id, peer_generation, workspace, sent_seq, acked_seq, '
        'updated_at) VALUES (?, ?, ?, ?, ?, ?)',
        <Object?>[
          peerDeviceId,
          peerGeneration,
          workspace,
          sentSeq,
          ackedSeq,
          now,
        ],
      );
      return;
    }
    await _database.customStatement(
      'UPDATE ${SyncChangeSchema.peerTable} '
      'SET sent_seq = ?, acked_seq = ?, updated_at = ? '
      'WHERE peer_device_id = ? AND peer_generation = ? AND workspace = ?',
      <Object?>[
        sentSeq,
        ackedSeq,
        now,
        peerDeviceId,
        peerGeneration,
        workspace,
      ],
    );
  }

  Future<int> count({required String workspace}) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ?',
          variables: <Variable<Object>>[Variable<String>(workspace)],
        )
        .getSingleOrNull();
    final Object? total = row?.data['total'];
    return total is int ? total : 0;
  }
}
