/// 远程会话历史与续接游标的本地库（契约 07 §7.3.3、§7.3.5）。
///
/// 两条硬约束来自契约，不是实现口味：
/// 1. **内容写入与游标更新在同一事务**。分两步写的话，进程在两步之间被杀，
///    游标会指向一个本地并不存在的 seq，下次续接就从空洞后面开始，
///    中间的记录永久丢失。这是 [put] 里 `transaction` 存在的唯一理由。
/// 2. **游标只增不减**。翻页、重放、乱序到达都只会把游标往前推；
///    允许回退就等于允许把已经拿到的东西标成没拿到。
///
/// 表在伙伴库（`dshpartner_partner.db`）：跨库没有事务，而这两张表必须同事务。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import '../data/db/tables.dart';
import '../data/session_history_store.dart' show kMaxRetainedRemoteSessions;

/// 只写 `origin = 'remote'` 的行。
///
/// 同一张 `session_history` 表还承接伙伴侧对话条目（`origin = 'partner'`，
/// 由伙伴会话侧在跑完一轮后写）。本类不读也不写那些行：所有查询都带
/// `sessionId` 过滤，而两套 id 空间互不相交——`partner` 行用伙伴侧会话 id
/// （主对话固定 `partner-main`），`remote` 行用宿主引擎会话 id（契约
/// `04` §4.7.9）。
class RemoteSessionCache {
  const RemoteSessionCache(this._db) : _prefix = '';
  const RemoteSessionCache._scoped(this._db, this._prefix);
  final String _prefix;

  /// The scope is a digest of the server, account, device and host. Older rows
  /// have no reliable owner. Keep them for normal expiry without guessing.
  factory RemoteSessionCache.scoped(PartnerDatabase db, String scope) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(scope)) throw ArgumentError('Invalid scope');
    return RemoteSessionCache._scoped(db, 'remote-$scope:');
  }

  String _key(String session) => '$_prefix$session';

  /// 远程会话历史在伙伴库中的默认保留天数。
  static const int kSessionHistoryRetentionDays = 30;

  final PartnerDatabase _db;

  /// 判断一条序列化或反序列化后的远程事件载荷是否被 `smart_compact.v2` 截断。
  static bool isTruncatedPayload(Object? payload) {
    if (payload == null) return false;
    if (payload is String) {
      if (!payload.contains('_dshpTruncated')) return false;
      try {
        return isTruncatedPayload(jsonDecode(payload));
      } on FormatException {
        return false;
      }
    }
    if (payload is! Map) return false;
    if (payload['_dshpTruncated'] == true) return true;
    final Object? data = payload['data'];
    if (data is Map) {
      if (data['_dshpTruncated'] == true) return true;
      final Object? meta = data['meta'];
      if (meta is Map && meta['_dshpTruncated'] == true) return true;
    }
    return false;
  }

  /// 写一条记录并推进游标，**同一事务**。
  ///
  /// [payload] 是事件的可持久化形态：本工程统一传 [eventPayload] 的产物
  /// （`{seq, time, type, data}` 四元组），这样回读能直接用
  /// [SessionLogEvent.fromJson] 复原，不需要自造事件模型。
  ///
  /// 防降级保护（A4 §1.5）：若本机已存有同 `(sessionId, seq)` 的完整非截断记录，
  /// 拒绝被后续断线重连快照中的 `_dshpTruncated: true` 截断记录覆盖。
  Future<void> put(String sessionId, int seq, Object payload) async {
    sessionId = _key(sessionId);
    final String encoded = payload is String ? payload : jsonEncode(payload);
    final bool incomingTruncated = isTruncatedPayload(payload);
    final DateTime now = DateTime.now();
    await _db.transaction(() async {
      bool skipOverwrite = false;
      if (incomingTruncated) {
        final SessionHistoryRow? existing = await (_db.select(_db.sessionHistory)
              ..where((SessionHistory t) =>
                  t.sessionId.equals(sessionId) &
                  t.seq.equals(seq) &
                  t.origin.equals(SessionHistoryOrigin.remote)))
            .getSingleOrNull();
        if (existing != null && !isTruncatedPayload(existing.payload)) {
          skipOverwrite = true;
        }
      }
      if (!skipOverwrite) {
        await _db.into(_db.sessionHistory).insertOnConflictUpdate(
          SessionHistoryCompanion.insert(
            sessionId: sessionId,
            seq: seq,
            origin: SessionHistoryOrigin.remote,
            payload: encoded,
            updatedAt: now,
          ),
        );
      }
      await _advanceCursor(sessionId, seq);
    });
  }

  /// 单个写事务最多容纳的行数。
  ///
  /// 为什么分批：库只有一条连接（`createInBackground` 单 isolate 串行执行），
  /// 一个几百行的快照事务会把首屏读排在它后面。实测一次跟随快照落 663–862 行，
  /// 排在后面的 `cursorOf` 等 2–5 秒，首屏直接破 300ms。按块提交让读能插进来，
  /// 代价只是每块一次提交，语义仍是「内容与游标同事务」——只是事务粒度变小。
  static const int kWriteChunkRows = 100;

  /// 批量写。逐块一个事务，块内内容与游标同事务；块间让出事件循环。
  Future<void> putAll(String sessionId, Map<int, Object> payloads) async {
    sessionId = _key(sessionId);
    if (payloads.isEmpty) return;
    final DateTime now = DateTime.now();
    final List<int> seqs = payloads.keys.toList()..sort();
    for (int start = 0; start < seqs.length; start += kWriteChunkRows) {
      final int end = start + kWriteChunkRows < seqs.length
          ? start + kWriteChunkRows
          : seqs.length;
      final List<int> chunk = seqs.sublist(start, end);
      final int chunkMax = chunk.last;
      final List<int> truncatedSeqs = <int>[
        for (final int seq in chunk)
          if (isTruncatedPayload(payloads[seq])) seq,
      ];
      await _db.transaction(() async {
        Set<int> protectedSeqs = const <int>{};
        if (truncatedSeqs.isNotEmpty) {
          final List<SessionHistoryRow> existingRows =
              await (_db.select(_db.sessionHistory)
                    ..where((SessionHistory t) =>
                        t.sessionId.equals(sessionId) &
                        t.origin.equals(SessionHistoryOrigin.remote) &
                        t.seq.isIn(truncatedSeqs)))
                  .get();
          protectedSeqs = <int>{
            for (final SessionHistoryRow row in existingRows)
              if (!isTruncatedPayload(row.payload)) row.seq,
          };
        }
        final List<SessionHistoryCompanion> rows = <SessionHistoryCompanion>[
          for (final int seq in chunk)
            if (!protectedSeqs.contains(seq))
              SessionHistoryCompanion.insert(
                sessionId: sessionId,
                seq: seq,
                origin: SessionHistoryOrigin.remote,
                payload: payloads[seq] is String
                    ? payloads[seq]! as String
                    : jsonEncode(payloads[seq]),
                updatedAt: now,
              ),
        ];
        if (rows.isNotEmpty) {
          // 一批一条语句：逐条 insert 是逐条 isolate 往返，700 行会占住库 700ms，
          // 排在后面的首屏读全部超时。
          await _db.batch((Batch b) => b.insertAllOnConflictUpdate(_db.sessionHistory, rows));
        }
        await _advanceCursor(sessionId, chunkMax);
      });
      if (end < seqs.length) {
        // 让出一次事件循环，首屏读才有机会插到两个块之间。
        await Future<void>.delayed(Duration.zero);
      }
    }
  }

  /// 本地已持久化的最大 seq。没有记录返回 null（不是 -1：null 才分得开
  /// 「没缓存过」与「缓存过 seq 0」）。
  Future<int?> cursorOf(String sessionId) async {
    sessionId = _key(sessionId);
    final SessionCursorRow? row = await (_db.select(_db.sessionCursor)
          ..where((SessionCursor t) => t.sessionId.equals(sessionId)))
        .getSingleOrNull();
    return row?.lastSeq;
  }

  /// 读取指定会话当前游标处的 `(seq, timeMs, type)` 时间线锚点。
  ///
  /// 定义为静态方法并基于 [cursorOf] 与 [range] 组合读取，保持 [RemoteSessionCache]
  /// 实例接口不变，兼容所有测试桩实现。
  static Future<({int seq, int timeMs, String type})?> readCursorAnchor(
    RemoteSessionCache cache,
    String sessionId,
  ) async {
    final int? cursor = await cache.cursorOf(sessionId);
    if (cursor == null || cursor < 0) return null;
    final List<Object> rows = await cache.range(sessionId, from: cursor, to: cursor);
    for (final Object row in rows) {
      if (row is! Map) continue;
      final Object? rawSeq = row['seq'];
      final Object? rawTime = row['time'];
      final Object? rawType = row['type'];
      if (rawSeq == cursor &&
          rawTime is int &&
          rawType is String &&
          rawType.isNotEmpty) {
        return (seq: cursor, timeMs: rawTime, type: rawType);
      }
    }
    return null;
  }

  /// 显式推进游标。只增不减：传比现值小的 seq 不生效。
  Future<void> setCursor(String sessionId, int seq) => _advanceCursor(_key(sessionId), seq);

  /// 取 `[from, to]` 闭区间的记录，按 seq 升序。缺的 seq 就是缺，不补空行。
  Future<List<Object>> range(String sessionId, {required int from, required int to}) async {
    sessionId = _key(sessionId);
    if (to < from) return const <Object>[];
    final List<SessionHistoryRow> rows = await (_db.select(_db.sessionHistory)
          ..where((SessionHistory t) =>
              t.sessionId.equals(sessionId) & t.seq.isBetweenValues(from, to))
          ..orderBy(<OrderClauseGenerator<SessionHistory>>[(SessionHistory t) => OrderingTerm.asc(t.seq)]))
        .get();
    return rows.map(_decodeRow).toList(growable: false);
  }

  /// 该会话本地缓存的条数（诊断与「加载了 N 条」文案用）。
  Future<int> countOf(String sessionId) async {
    sessionId = _key(sessionId);
    final int? count = await _db.customSelect(
      'SELECT COUNT(*) AS c FROM session_history WHERE session_id = ?',
      variables: <Variable<Object>>[Variable<String>(sessionId)],
      readsFrom: <ResultSetImplementation<dynamic, dynamic>>{_db.sessionHistory},
    ).map((QueryRow row) => row.read<int>('c')).getSingleOrNull();
    return count ?? 0;
  }

  /// 删除过期及超出 LRU 配额的远程历史，并清掉已无历史的会话游标。
  ///
  /// 只碰 origin = remote；伙伴侧条目永远不在此方法的射程内。
  Future<int> pruneExpired({
    int retentionDays = kSessionHistoryRetentionDays,
    DateTime? now,
  }) async {
    final DateTime cutoff = (now ?? DateTime.now()).subtract(
      Duration(days: retentionDays),
    );
    const int quota = kMaxRetainedRemoteSessions;
    return _db.transaction(() async {
      int deletedRows = await (_db.delete(_db.sessionHistory)
            ..where((SessionHistory t) =>
                t.origin.equals(SessionHistoryOrigin.remote) &
                t.updatedAt.isSmallerThanValue(cutoff)))
          .go();

      final List<String> remoteSessions = await _db
          .customSelect(
            'SELECT session_id FROM session_history '
            'WHERE origin = ? '
            'GROUP BY session_id '
            'ORDER BY MAX(updated_at) DESC, session_id DESC',
            variables: <Variable<Object>>[
              Variable<String>(SessionHistoryOrigin.remote),
            ],
            readsFrom: <ResultSetImplementation<dynamic, dynamic>>{
              _db.sessionHistory,
            },
          )
          .map((QueryRow row) => row.read<String>('session_id'))
          .get();

      if (remoteSessions.length > quota) {
        final List<String> evictIds = remoteSessions.sublist(quota);
        const int batchSize = 200;
        for (int start = 0; start < evictIds.length; start += batchSize) {
          final int end = start + batchSize < evictIds.length
              ? start + batchSize
              : evictIds.length;
          final List<String> chunk = evictIds.sublist(start, end);
          deletedRows += await (_db.delete(_db.sessionHistory)
                ..where(
                  (SessionHistory t) =>
                      t.origin.equals(SessionHistoryOrigin.remote) &
                      t.sessionId.isIn(chunk),
                ))
              .go();
        }
      }

      final List<SessionHistoryRow> remaining = await _db.select(_db.sessionHistory).get();
      final Set<String> withHistory = remaining.map((SessionHistoryRow row) => row.sessionId).toSet();
      final List<SessionCursorRow> cursors = await _db.select(_db.sessionCursor).get();
      final List<String> emptySessions = cursors
          .map((SessionCursorRow row) => row.sessionId)
          .where((String sessionId) => !withHistory.contains(sessionId))
          .toList();
      for (final String sessionId in emptySessions) {
        await (_db.delete(_db.sessionCursor)
              ..where((SessionCursor t) => t.sessionId.equals(sessionId)))
            .go();
      }
      return deletedRows;
    });
  }

  /// 丢掉一个会话的远控缓存与游标（换宿主、会话被删除或时间线回滚分叉时用）。
  Future<void> clear(String sessionId) async {
    sessionId = _key(sessionId);
    await _db.transaction(() async {
      await (_db.delete(_db.sessionHistory)
            ..where(
              (SessionHistory t) =>
                  t.sessionId.equals(sessionId) &
                  t.origin.equals(SessionHistoryOrigin.remote),
            ))
          .go();
      await (_db.delete(_db.sessionCursor)
            ..where((SessionCursor t) => t.sessionId.equals(sessionId)))
          .go();
    });
  }

  Future<void> _advanceCursor(String sessionId, int seq) async {
    final SessionCursorRow? row = await (_db.select(_db.sessionCursor)
          ..where((SessionCursor t) => t.sessionId.equals(sessionId)))
        .getSingleOrNull();
    if (row == null) {
      await _db.into(_db.sessionCursor).insert(
        SessionCursorCompanion.insert(sessionId: sessionId, lastSeq: seq),
      );
      return;
    }
    if (row.lastSeq >= seq) return;
    await (_db.update(_db.sessionCursor)
          ..where((SessionCursor t) => t.sessionId.equals(sessionId)))
        .write(SessionCursorCompanion(lastSeq: Value<int>(seq)));
  }

  /// 按 `origin` 分派解码（契约 `04` §4.7.9：**不按形状嗅探**）。
  ///
  /// 为什么必须看列而不是看载荷：远程事件与伙伴条目都是 JSON 对象，
  /// 形状相近。猜错会让调用方把远程事件当对话条目（或反之），
  /// 而两类对象的字段语义完全不同。
  Object _decodeRow(SessionHistoryRow row) {
    if (row.origin == SessionHistoryOrigin.partner) {
      return _decodePartnerEntry(row.payload);
    }
    return _decodeRemoteEvent(row.payload);
  }

  /// 远程行：`SessionLogEvent` 四元组，回读后交给 `SessionLogEvent.fromJson`。
  Object _decodeRemoteEvent(String raw) => _decodeJsonObject(raw);

  /// 伙伴行：`SessionEntry` 的 JSON（`seq` / `role` / `text` / `kind` /
  /// `lineage` / `shadowedTokenCount`），原样交回给会话层。
  Object _decodePartnerEntry(String raw) => _decodeJsonObject(raw);

  Object _decodeJsonObject(String raw) {
    if (raw.isEmpty) return const <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(raw);
      return decoded ?? const <String, Object?>{};
    } on FormatException {
      // 坏行当空 map：宁可少一条记录，也不要让整个会话的历史打不开。
      return const <String, Object?>{};
    }
  }

  /// 把一条会话日志事件转成本库的 payload 形状（同步保留顶层微压缩替换元数据）。
  static Map<String, Object?> eventPayload(SessionLogEvent event) => <String, Object?>{
    'seq': event.seq,
    'time': event.time.millisecondsSinceEpoch,
    'type': event.type,
    'data': event.data,
    if (event.surfaceOp != null) 'surfaceOp': event.surfaceOp,
    if (event.sourceEventSeqs != null) 'sourceEventSeqs': event.sourceEventSeqs,
  };
}
