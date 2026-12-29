/// 两端应用数据同步的本地变化台账（计划 22 第一条真实业务变更：负责人头像选色）。
///
/// 本文件只做组合：出站、入站与冲突三份台账各管一件事，按设备与可见范围
/// 分流。这里不联网、不存凭据、不做设备发现。
library;

import '../db/databases.dart';
import 'package:drift/drift.dart' show QueryRow, Variable;
import 'sync_change_models.dart';
import 'sync_change_schema.dart';
import 'sync_change_stream.dart';
import 'sync_conflict_ledger.dart';
import 'sync_inbound_applier.dart';
import 'sync_inbound_ledger.dart';
import 'sync_outbox_ledger.dart';
import 'sync_snapshot_ledger.dart';

/// 变化台账：出站待送、入站分流与有序游标、冲突保留。
final class SyncChangeStore {
  SyncChangeStore(
    this._database, {
    DateTime Function()? clock,
    SyncInboundLedger? inbound,
    SyncConflictRecorder? conflicts,
    SyncSnapshotLedger? snapshots,
  }) : _clock = clock ?? DateTime.now,
       outbox = SyncOutboxLedger(_database, clock: clock) {
    final SyncConflictRecorder resolved =
        conflicts ?? SyncConflictLedger(_database, clock: clock);
    this.conflicts = resolved;
    this.inbound =
        inbound ??
        SyncInboundLedger(_database, clock: clock, conflicts: resolved);
    this.snapshots =
        snapshots ?? SyncSnapshotLedger(_database, clock: clock);
  }

  final PartnerDatabase _database;
  final DateTime Function() _clock;

  final SyncOutboxLedger outbox;

  /// 入站与冲突共用同一份留档：出站隔离、入站定论都写在一处。
  late final SyncInboundLedger inbound;
  late final SyncConflictRecorder conflicts;
  late final SyncSnapshotLedger snapshots;
  Future<void>? _schemaReady;

  /// 建表。只允许在业务写事务之外调用。
  ///
  /// 登记待送变化时不再重复建表：调用方必须先在事务之外完成一次，
  /// 否则同一事务里夹着建表语句会把本地写入一起拖进不确定状态。
  Future<void> ensureSchema() {
    final Future<void>? existing = _schemaReady;
    if (existing != null) return existing;
    late final Future<void> pending;
    pending = SyncChangeSchema.ensure(_database).catchError((Object error) {
      if (identical(_schemaReady, pending)) _schemaReady = null;
      throw error;
    });
    _schemaReady = pending;
    return pending;
  }

  /// 登记一条待送变化。同一来源编号同内容复用，异内容隔离留档。
  Future<SyncRecordOutcome> appendOutbox({
    required SyncOutboxHeader header,
    required SyncPayloadEncoder encode,
  }) {
    return outbox.append(
      header: header,
      encode: encode,
      recordConflict: conflicts.record,
    );
  }

  Future<List<SyncOutboxEntry>> pendingOutbox({
    required String workspace,
    required String deviceId,
    required int generation,
    required int afterSeq,
    required int limit,
  }) {
    return outbox.pending(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
      afterSeq: afterSeq,
      limit: limit,
    );
  }

  Future<List<SyncOutboxEntry>> undeliveredOutbox({
    required String workspace,
    required String deviceId,
    required int generation,
    required int afterSeq,
    required int limit,
    required String peerDeviceId,
    required int peerGeneration,
    required String connectionId,
  }) {
    return outbox.undelivered(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
      afterSeq: afterSeq,
      limit: limit,
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      connectionId: connectionId,
    );
  }

  Future<void> markEntriesDelivered({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required String connectionId,
    required Iterable<int> seqs,
  }) {
    return outbox.markEntriesDelivered(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      connectionId: connectionId,
      seqs: seqs,
    );
  }

  Future<void> clearDelivered(String connectionId) =>
      outbox.clearDelivered(connectionId);

  Future<SyncPeerCursor?> readPeerCursor({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
  }) {
    return outbox.readPeerCursor(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
    );
  }

  Future<int> maxOutboxSeq({
    required String workspace,
    required String deviceId,
    required int generation,
  }) {
    return outbox.maxSeq(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
    );
  }

  Future<SyncOutboxEntry?> outboxBySource({
    required String workspace,
    required String deviceId,
    required int generation,
    required String source,
  }) {
    return outbox.bySource(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
      source: source,
    );
  }

  Future<List<SyncOutboxEntry>> allOutbox({
    required String workspace,
    required String deviceId,
    required int generation,
  }) {
    return outbox.all(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
    );
  }

  /// 发送端的保留水位：对端位置早于它或跨代重装时改发完整快照。
  Future<int> retentionFloor({
    required String workspace,
    required String deviceId,
    required int generation,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT floor_seq FROM ${SyncChangeSchema.retentionTable} '
          'WHERE workspace = ? AND device_id = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(deviceId),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    final Object? floor = row?.data['floor_seq'];
    return floor is int ? floor : 0;
  }

  Future<void> setRetentionFloor({
    required String workspace,
    required String deviceId,
    required int generation,
    required int floorSeq,
  }) async {
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    final int existing = await retentionFloor(
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
    );
    if (existing == 0) {
      await _database.customStatement(
        'INSERT INTO ${SyncChangeSchema.retentionTable} '
        '(workspace, device_id, generation, floor_seq, updated_at) '
        'VALUES (?, ?, ?, ?, ?)',
        <Object?>[workspace, deviceId, generation, floorSeq, now],
      );
      return;
    }
    await _database.customStatement(
      'UPDATE ${SyncChangeSchema.retentionTable} '
      'SET floor_seq = ?, updated_at = ? '
      'WHERE workspace = ? AND device_id = ? AND generation = ?',
      <Object?>[floorSeq, now, workspace, deviceId, generation],
    );
  }

  Future<void> markSent({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required int upToSeq,
  }) {
    return outbox.markSent(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      upToSeq: upToSeq,
    );
  }

  Future<SyncAckOutcome> acceptAck({
    required String peerDeviceId,
    required int peerGeneration,
    required String workspace,
    required String deviceId,
    required int generation,
    required int upToSeq,
  }) {
    return outbox.acceptAck(
      peerDeviceId: peerDeviceId,
      peerGeneration: peerGeneration,
      workspace: workspace,
      deviceId: deviceId,
      generation: generation,
      upToSeq: upToSeq,
    );
  }

  /// 入站分流。按流四元组隔离，允许暂存缺口之后的高序号。
  Future<SyncStageOutcome> stageInbound({
    required SyncStreamKey stream,
    required int seq,
    required String changeId,
    required String kind,
    required String subject,
    required String bodyDigest,
    required String payloadJson,
    required int bodyBytes,
  }) {
    return inbound.stage(
      stream: stream,
      seq: seq,
      changeId: changeId,
      kind: kind,
      subject: subject,
      bodyDigest: bodyDigest,
      payloadJson: payloadJson,
      bodyBytes: bodyBytes,
    );
  }

  Future<int> streamAckedSeq(SyncStreamKey stream) => inbound.ackedSeq(stream);

  Future<bool> hasOtherStreamGeneration({
    required String workspace,
    required String sourceDevice,
    required int generation,
  }) {
    return inbound.hasOtherGeneration(
      workspace: workspace,
      sourceDevice: sourceDevice,
      generation: generation,
    );
  }

  Future<int> installSnapshot({
    required SyncStreamKey stream,
    required List<SyncOutboxEntry> entries,
    required int boundarySeq,
  }) {
    return inbound.installSnapshot(
      stream: stream,
      entries: entries,
      boundarySeq: boundarySeq,
    );
  }

  Future<SyncHeldStats> heldInboundStats(SyncStreamKey stream) =>
      inbound.heldStats(stream);

  Future<int> maxInboundSeq(SyncStreamKey stream) => inbound.maxSeenSeq(stream);

  /// 从已保存的记录继续推进这条流。
  Future<SyncSettleResult> settleInbound({
    required SyncStreamKey stream,
    required SyncInboundApplier applier,
    required SyncAuthorityPort authority,
    int maxSteps = 100,
  }) {
    return inbound.settle(
      stream: stream,
      applier: applier,
      authority: authority,
      maxSteps: maxSteps,
    );
  }

  Future<List<SyncConflictEntry>> listConflicts({required String workspace}) =>
      conflicts.list(workspace: workspace);

  Future<int> countOutbox({required String workspace}) =>
      outbox.count(workspace: workspace);
}
