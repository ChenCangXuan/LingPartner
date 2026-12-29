/// 入站台账：暂存、定论与流游标。
///
/// 纪律：
/// * 一切按流四元组（可见范围、来源设备、代次）隔离。同一变化编号出现在不同
///   范围或不同代次时各算一条流，互不影响；设备重装后代次变化，旧代次的记录
///   与游标不被新连接认领。
/// * 先到的高序号记录照样暂存，不因为缺口丢弃；缺口补齐后从已保存的记录继续，
///   不要求对端重发。
/// * 执行、定论、冲突留档与游标推进在同一个事务里，中途断电不会留下
///   「已执行没留档」或「已定论没留两份」的半截状态。
/// * 落库时重新读取授权，只配对读权限的对端不能改本端任何东西。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/databases.dart';
import 'sync_change_models.dart';
import 'sync_change_schema.dart';
import 'sync_change_stream.dart';
import 'sync_conflict_ledger.dart';
import 'sync_envelope.dart';
import 'sync_inbound_applier.dart';

/// 一轮入站推进的结果。
enum SyncSettleStatus {
  /// 本轮推进到连续前缀的末尾。
  drained,

  /// 授权已撤或会话失效。
  unauthorized,

  /// 该对端没有本范围或本变化类型的写入授权。
  forbidden,

  /// 缺口未补齐，或本端不认识这条变化：停在原地，不确认。
  blocked,
}

/// 单条流允许暂存但尚未定论的记录上限。
///
/// 连续下一条不占稀疏额度，这样即使暂存区已满，补上缺失的下一号仍可立即
/// 推进前缀并释放空间。冲突、已同步位置不计入这两个上限，也不会被清理。
const int kSyncMaxSparseHeldEntries = 256;
const int kSyncMaxSparseHeldBytes = 2 * 1024 * 1024;
const int kSyncMaxSparseSeqAhead = 4096;

/// 一条流上仍等待处理的入站记录。
final class SyncHeldStats {
  const SyncHeldStats({required this.entries, required this.bodyBytes});

  final int entries;
  final int bodyBytes;
}

/// 一轮入站推进的结论。
final class SyncSettleResult {
  const SyncSettleResult({
    required this.status,
    required this.ackedSeq,
    required this.settled,
    this.detail,
  });

  final SyncSettleStatus status;
  final int ackedSeq;
  final int settled;
  final String? detail;
}

final class SyncInboundLedger {
  SyncInboundLedger(
    this._database, {
    DateTime Function()? clock,
    SyncConflictRecorder? conflicts,
  }) : _clock = clock ?? DateTime.now,
       _conflicts = conflicts ?? SyncConflictLedger(_database, clock: clock);

  final PartnerDatabase _database;
  final DateTime Function() _clock;
  final SyncConflictRecorder _conflicts;

  /// 入站分流：同号同内容复用，同号异内容隔离。允许暂存缺口之后的高序号。
  Future<SyncStageOutcome> stage({
    required SyncStreamKey stream,
    required int seq,
    required String changeId,
    required String kind,
    required String subject,
    required String bodyDigest,
    required String payloadJson,
    required int bodyBytes,
  }) async {
    final SyncStreamKey? owner = syncStreamOf(
      workspace: stream.workspace,
      changeId: changeId,
    );
    if (owner == null || owner != stream) {
      // 编号里的设备与代次必须与帧表头一致，不采信自报。
      return SyncStageOutcome.isolated;
    }
    if (seq < 1 || bodyBytes < 1) return SyncStageOutcome.overflow;
    final int acked = await ackedSeq(stream);
    if (seq > acked + kSyncMaxSparseSeqAhead) {
      return SyncStageOutcome.overflow;
    }
    final SyncStageOutcome
    outcome = await _database.transaction<SyncStageOutcome>(() async {
      final List<QueryRow> existing = await _database
          .customSelect(
            'SELECT body_digest FROM ${SyncChangeSchema.inboxTable} '
            'WHERE workspace = ? AND source_device = ? AND generation = ? '
            'AND change_id = ?',
            variables: <Variable<Object>>[
              Variable<String>(stream.workspace),
              Variable<String>(stream.sourceDevice),
              Variable<int>(stream.generation),
              Variable<String>(changeId),
            ],
          )
          .get();
      final bool sameContent = existing.any(
        (QueryRow row) => row.data['body_digest'] == bodyDigest,
      );
      if (sameContent) return SyncStageOutcome.reused;
      final bool duplicateId = existing.isNotEmpty;
      final QueryRow? sameSeq = await _database
          .customSelect(
            'SELECT change_id, body_digest, state '
            'FROM ${SyncChangeSchema.inboxTable} '
            'WHERE workspace = ? AND source_device = ? AND generation = ? '
            'AND seq = ? LIMIT 1',
            variables: <Variable<Object>>[
              Variable<String>(stream.workspace),
              Variable<String>(stream.sourceDevice),
              Variable<int>(stream.generation),
              Variable<int>(seq),
            ],
          )
          .getSingleOrNull();
      final Object? sameSeqState = sameSeq?.data['state'];
      final bool duplicateSeq =
          sameSeq != null &&
          !duplicateId &&
          !SyncChangeSchema.decidedStates.contains(sameSeqState);
      final bool duplicate = duplicateId || duplicateSeq;
      if (seq <= acked) {
        if (duplicate) {
          await _conflicts.record(
            workspace: stream.workspace,
            subject: subject,
            kind: kind,
            changeId: changeId,
            origin: 'inbound',
            localJson: jsonEncode(<String, Object?>{
              'sourceDevice': stream.sourceDevice,
              'generation': stream.generation,
              'seq': seq,
            }),
            remoteJson: payloadJson,
            detail: duplicateId
                ? 'same-id-different-content'
                : 'same-seq-different-content',
          );
        }
        return SyncStageOutcome.isolated;
      }
      if (!duplicate &&
          seq != acked + 1 &&
          !await _hasSparseCapacity(
            stream: stream,
            seq: seq,
            bodyBytes: bodyBytes,
          )) {
        return SyncStageOutcome.overflow;
      }
      await _database.customStatement(
        'INSERT INTO ${SyncChangeSchema.inboxTable} '
        '(workspace, source_device, generation, seq, change_id, body_digest, '
        'kind, subject, payload_json, body_bytes, state, detail, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          stream.workspace,
          stream.sourceDevice,
          stream.generation,
          seq,
          changeId,
          bodyDigest,
          kind,
          subject,
          payloadJson,
          bodyBytes,
          duplicate
              ? SyncChangeSchema.stateQuarantined
              : SyncChangeSchema.stateHeld,
          duplicateId
              ? 'same-id-different-content'
              : duplicateSeq
              ? 'same-seq-different-content'
              : null,
          _clock().toUtc().microsecondsSinceEpoch,
        ],
      );
      if (duplicate) {
        await _conflicts.record(
          workspace: stream.workspace,
          subject: subject,
          kind: kind,
          changeId: changeId,
          origin: 'inbound',
          localJson: jsonEncode(<String, Object?>{
            'sourceDevice': stream.sourceDevice,
            'generation': stream.generation,
            'seq': seq,
          }),
          remoteJson: payloadJson,
          detail: duplicateId
              ? 'same-id-different-content'
              : 'same-seq-different-content',
        );
      }
      return duplicate ? SyncStageOutcome.isolated : SyncStageOutcome.staged;
    });
    if (outcome == SyncStageOutcome.reused) {
      await _writeStreamCursor(stream: stream, ackedSeq: acked);
    }
    return outcome;
  }

  Future<SyncHeldStats> heldStats(SyncStreamKey stream) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total, '
          'COALESCE(SUM(body_bytes), 0) AS body_bytes '
          'FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND source_device = ? AND generation = ? '
          'AND state = ?',
          variables: <Variable<Object>>[
            Variable<String>(stream.workspace),
            Variable<String>(stream.sourceDevice),
            Variable<int>(stream.generation),
            Variable<String>(SyncChangeSchema.stateHeld),
          ],
        )
        .getSingleOrNull();
    final Object? total = row?.data['total'];
    final Object? bodyBytes = row?.data['body_bytes'];
    return SyncHeldStats(
      entries: total is int ? total : 0,
      bodyBytes: bodyBytes is int ? bodyBytes : 0,
    );
  }

  Future<int> maxSeenSeq(SyncStreamKey stream) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT MAX(seq) AS max_seq FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND source_device = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(stream.workspace),
            Variable<String>(stream.sourceDevice),
            Variable<int>(stream.generation),
          ],
        )
        .getSingleOrNull();
    final Object? value = row?.data['max_seq'];
    return value is int ? value : 0;
  }

  /// 同范围、同来源设备是否已有别的代次流（重装或换代会话需要补快照）。
  Future<bool> hasOtherGeneration({
    required String workspace,
    required String sourceDevice,
    required int generation,
  }) async {
    final QueryRow? inbox = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND source_device = ? AND generation != ? '
          'LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(sourceDevice),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    if (inbox != null) return true;
    final QueryRow? cursor = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.streamTable} '
          'WHERE workspace = ? AND source_device = ? AND generation != ? '
          'LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(sourceDevice),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    return cursor != null;
  }

  /// 快照核对完整后的原子切换：整体替换该流暂存记录并安置起算游标。
  ///
  /// 调用方已核对清单的条数、字节数、摘要与边界连续性；这里只把整批记录
  /// 一次写入与游标重置放在同一个事务里，随后按正常有序推进落地。
  Future<int> installSnapshot({
    required SyncStreamKey stream,
    required List<SyncOutboxEntry> entries,
    required int boundarySeq,
  }) async {
    return _database.transaction<int>(() async {
      await _database.customStatement(
        'DELETE FROM ${SyncChangeSchema.inboxTable} '
        'WHERE workspace = ? AND source_device = ? AND generation = ?',
        <Object?>[stream.workspace, stream.sourceDevice, stream.generation],
      );
      final int now = _clock().toUtc().microsecondsSinceEpoch;
      for (final SyncOutboxEntry entry in entries) {
        await _database.customStatement(
          'INSERT INTO ${SyncChangeSchema.inboxTable} '
          '(workspace, source_device, generation, seq, change_id, '
          'body_digest, kind, subject, payload_json, body_bytes, state, '
          'detail, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            stream.workspace,
            stream.sourceDevice,
            stream.generation,
            entry.seq,
            entry.changeId,
            entry.bodyDigest,
            entry.kind,
            entry.subject,
            entry.payloadJson,
            entry.bodyBytes,
            SyncChangeSchema.stateHeld,
            null,
            now,
          ],
        );
      }
      final int base = entries.isEmpty
          ? boundarySeq
          : (entries.first.seq > 1 ? entries.first.seq - 1 : 0);
      await _writeStreamCursor(stream: stream, ackedSeq: base);
      return base;
    });
  }

  Future<bool> _hasSparseCapacity({
    required SyncStreamKey stream,
    required int seq,
    required int bodyBytes,
  }) async {
    final SyncHeldStats stats = await heldStats(stream);
    return stats.entries < kSyncMaxSparseHeldEntries &&
        stats.bodyBytes + bodyBytes <= kSyncMaxSparseHeldBytes;
  }

  Future<int> ackedSeq(SyncStreamKey stream) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT acked_seq FROM ${SyncChangeSchema.streamTable} '
          'WHERE workspace = ? AND source_device = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(stream.workspace),
            Variable<String>(stream.sourceDevice),
            Variable<int>(stream.generation),
          ],
        )
        .getSingleOrNull();
    final Object? acked = row?.data['acked_seq'];
    return acked is int ? acked : 0;
  }

  /// 从已保存的记录继续推进这条流。
  ///
  /// 每条记录的执行、定论、冲突留档与游标推进同处一个事务；事务里重新读取
  /// 授权，撤权或越权立即停止且不留半截状态。
  Future<SyncSettleResult> settle({
    required SyncStreamKey stream,
    required SyncInboundApplier applier,
    required SyncAuthorityPort authority,
    int maxSteps = 100,
  }) async {
    int settled = 0;
    int acked = await ackedSeq(stream);
    while (settled < maxSteps) {
      final SyncInboxEntry? next = await _readHeld(
        stream: stream,
        seq: acked + 1,
      );
      if (next == null) {
        if (await _hasHeldBeyond(stream: stream, afterSeq: acked)) {
          // 更高序号已暂存但前面有缺口：不确认，等缺口补齐后从这里继续。
          return SyncSettleResult(
            status: SyncSettleStatus.blocked,
            ackedSeq: acked,
            settled: settled,
            detail: 'gap',
          );
        }
        return SyncSettleResult(
          status: SyncSettleStatus.drained,
          ackedSeq: acked,
          settled: settled,
        );
      }
      if (!applier.supportedKinds.contains(next.kind)) {
        return SyncSettleResult(
          status: SyncSettleStatus.blocked,
          ackedSeq: acked,
          settled: settled,
          detail: 'unsupported-kind:${next.kind}',
        );
      }
      final List<String> needs = _needsOf(next.payloadJson);
      for (final String need in needs) {
        if (!await _hasKnownChange(stream.workspace, need)) {
          return SyncSettleResult(
            status: SyncSettleStatus.blocked,
            ackedSeq: acked,
            settled: settled,
            detail: 'missing-dependency:$need',
          );
        }
      }
      final SyncSettleStatus status = await _settleOne(
        stream: stream,
        entry: next,
        applier: applier,
        authority: authority,
      );
      if (status != SyncSettleStatus.drained) {
        return SyncSettleResult(
          status: status,
          ackedSeq: acked,
          settled: settled,
        );
      }
      settled++;
      acked = await ackedSeq(stream);
    }
    return SyncSettleResult(
      status: SyncSettleStatus.drained,
      ackedSeq: acked,
      settled: settled,
    );
  }

  Future<SyncSettleStatus> _settleOne({
    required SyncStreamKey stream,
    required SyncInboxEntry entry,
    required SyncInboundApplier applier,
    required SyncAuthorityPort authority,
  }) {
    return _database.transaction<SyncSettleStatus>(() async {
      final SyncAuthority? current = await authority.read();
      if (current == null || !current.isUsable) {
        return SyncSettleStatus.unauthorized;
      }
      final SyncPeerGrant? grant = current.grantFor(stream.sourceDevice);
      if (grant == null ||
          grant.generation != stream.generation ||
          !grant.canWrite(stream.workspace, entry.kind)) {
        return SyncSettleStatus.forbidden;
      }
      final SyncInboxEntry? fresh = await _readHeld(
        stream: stream,
        seq: entry.seq,
      );
      if (fresh == null || fresh.rowId != entry.rowId) {
        return SyncSettleStatus.blocked;
      }
      final SyncApplyResult result = await applier.apply(
        SyncApplyRequest(
          workspace: stream.workspace,
          sourceDevice: stream.sourceDevice,
          generation: stream.generation,
          seq: fresh.seq,
          changeId: fresh.changeId,
          kind: fresh.kind,
          subject: fresh.subject,
          envelopeJson: fresh.payloadJson,
          bodyDigest: fresh.bodyDigest,
        ),
        authority: current,
        grant: grant,
      );
      if (!syncOutcomeDecided(result.outcome)) {
        return SyncSettleStatus.blocked;
      }
      // 执行结果与定论同处一个事务：执行已提交而这里失败会整体回滚，
      // 不会留下「已执行但没定论」或「已定论但没留两份」的半截状态。
      await _database.customStatement(
        'UPDATE ${SyncChangeSchema.inboxTable} '
        'SET state = ?, detail = ? WHERE row_id = ?',
        <Object?>[_stateFor(result.outcome), result.outcome.name, fresh.rowId],
      );
      if (result.outcome == SyncApplyOutcome.conflict) {
        // 与定论同事务：断电也不会漏掉两份候选。
        await _conflicts.record(
          workspace: stream.workspace,
          subject: fresh.subject,
          kind: fresh.kind,
          changeId: fresh.changeId,
          origin: 'inbound',
          localJson: result.localJson ?? fresh.payloadJson,
          remoteJson: result.remoteJson ?? fresh.payloadJson,
          detail: result.detail ?? 'avatar-diverged',
        );
      }
      final int contiguous = await _contiguousAcked(stream);
      await _writeStreamCursor(stream: stream, ackedSeq: contiguous);
      return SyncSettleStatus.drained;
    });
  }

  /// 从当前游标起，只数连续已有定论的记录。
  Future<int> _contiguousAcked(SyncStreamKey stream) async {
    int acked = await ackedSeq(stream);
    final List<String> decided = SyncChangeSchema.decidedStates.toList(
      growable: false,
    );
    final String marks = List<String>.filled(decided.length, '?').join(', ');
    while (true) {
      final QueryRow? row = await _database
          .customSelect(
            'SELECT 1 AS found FROM ${SyncChangeSchema.inboxTable} '
            'WHERE workspace = ? AND source_device = ? AND generation = ? '
            'AND seq = ? AND state IN ($marks) LIMIT 1',
            variables: <Variable<Object>>[
              Variable<String>(stream.workspace),
              Variable<String>(stream.sourceDevice),
              Variable<int>(stream.generation),
              Variable<int>(acked + 1),
              for (final String state in decided) Variable<String>(state),
            ],
          )
          .getSingleOrNull();
      if (row == null) return acked;
      acked++;
    }
  }

  Future<void> _writeStreamCursor({
    required SyncStreamKey stream,
    required int ackedSeq,
  }) async {
    final int now = _clock().toUtc().microsecondsSinceEpoch;
    final bool existed = await SyncChangeSchema.hasStreamRow(
      _database,
      workspace: stream.workspace,
      sourceDevice: stream.sourceDevice,
      generation: stream.generation,
    );
    if (!existed) {
      await _database.customStatement(
        'INSERT INTO ${SyncChangeSchema.streamTable} '
        '(workspace, source_device, generation, acked_seq, updated_at) '
        'VALUES (?, ?, ?, ?, ?)',
        <Object?>[
          stream.workspace,
          stream.sourceDevice,
          stream.generation,
          ackedSeq,
          now,
        ],
      );
      return;
    }
    await _database.customStatement(
      'UPDATE ${SyncChangeSchema.streamTable} '
      'SET acked_seq = ?, updated_at = ? '
      'WHERE workspace = ? AND source_device = ? AND generation = ?',
      <Object?>[
        ackedSeq,
        now,
        stream.workspace,
        stream.sourceDevice,
        stream.generation,
      ],
    );
  }

  Future<SyncInboxEntry?> _readHeld({
    required SyncStreamKey stream,
    required int seq,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT row_id, seq, change_id, kind, subject, body_digest, '
          'payload_json, state, detail FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND source_device = ? AND generation = ? '
          "AND seq = ? AND state = '${SyncChangeSchema.stateHeld}' "
          'ORDER BY row_id ASC LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(stream.workspace),
            Variable<String>(stream.sourceDevice),
            Variable<int>(stream.generation),
            Variable<int>(seq),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? rowId = row.data['row_id'];
    final Object? rowSeq = row.data['seq'];
    final Object? changeId = row.data['change_id'];
    final Object? kind = row.data['kind'];
    final Object? subject = row.data['subject'];
    final Object? digest = row.data['body_digest'];
    final Object? payload = row.data['payload_json'];
    final Object? state = row.data['state'];
    final Object? detail = row.data['detail'];
    if (rowId is! int ||
        rowSeq is! int ||
        changeId is! String ||
        kind is! String ||
        subject is! String ||
        digest is! String ||
        payload is! String ||
        state is! String) {
      return null;
    }
    return SyncInboxEntry(
      rowId: rowId,
      seq: rowSeq,
      changeId: changeId,
      kind: kind,
      subject: subject,
      bodyDigest: digest,
      payloadJson: payload,
      state: state,
      detail: detail is String ? detail : null,
    );
  }

  /// 这条流上是否还有更高序号的暂存记录。
  Future<bool> _hasHeldBeyond({
    required SyncStreamKey stream,
    required int afterSeq,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND source_device = ? AND generation = ? '
          'AND seq > ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(stream.workspace),
            Variable<String>(stream.sourceDevice),
            Variable<int>(stream.generation),
            Variable<int>(afterSeq),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  static String _stateFor(SyncApplyOutcome outcome) {
    switch (outcome) {
      case SyncApplyOutcome.applied:
        return SyncChangeSchema.stateApplied;
      case SyncApplyOutcome.idempotent:
        return SyncChangeSchema.stateIdempotent;
      case SyncApplyOutcome.conflict:
        return SyncChangeSchema.stateConflict;
      case SyncApplyOutcome.rejected:
        return SyncChangeSchema.stateRejected;
      case SyncApplyOutcome.blocked:
        return SyncChangeSchema.stateHeld;
    }
  }

  List<String> _needsOf(String payloadJson) {
    try {
      return decodeSyncEnvelope(payloadJson).needs;
    } on Object {
      return const <String>[];
    }
  }

  Future<bool> _hasKnownChange(String workspace, String changeId) async {
    final QueryRow? inbox = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.inboxTable} '
          'WHERE workspace = ? AND change_id = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(changeId),
          ],
        )
        .getSingleOrNull();
    if (inbox != null) return true;
    final QueryRow? outbox = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.outboxTable} '
          'WHERE workspace = ? AND change_id = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(changeId),
          ],
        )
        .getSingleOrNull();
    return outbox != null;
  }
}
