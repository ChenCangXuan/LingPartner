/// 伙伴会话条目在 session_history 的写读入口（契约 04 §4.7.9）。
///
/// remote 行由 RemoteSessionCache 写，本类的 putAll / payloadsOf 只碰 partner 行：
/// 所有写入都声明 origin = 'partner'，所有查询都同时过滤 sessionId 与 origin。
/// 两类行共用一张表但身份空间不同，混读会把远程宿主事件误当成伙伴对话的本地副本。
/// 保留策略（2.0 起）：pruneExpired 仅滚动清理过期的 origin = 'remote' 镜像缓存行，
/// origin = 'partner' 的伙伴对话原文在本地 SQLite 与备份包内永久留存、永不被删。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import 'db/databases.dart';
import 'db/tables.dart';

/// 远程会话镜像（`origin = 'remote'`）在 session_history 的滚动保留期（天）。
///
/// 伙伴对话原文（`origin = 'partner'`）本地永久保留，不受此保留期裁剪（契约 `04` §4.7.9）。
const int kSessionHistoryRetentionDays = 30;

/// 远程会话镜像（`origin = 'remote'`）LRU 配额上限（最多保留最近活跃的会话数）。
///
/// 超出配额的更旧远程会话镜像在 [PartnerSessionHistoryStore.pruneExpired] 中按最新写入时刻
/// 淘汰，防止本地缓存无限膨胀；`origin = 'partner'` 行永远不受此配额影响。
const int kMaxRetainedRemoteSessions = 20;

/// 一条 partner 载荷 + 它的写入时刻（**只读快照**）。
///
/// 数据层不解析 `payload`：本类型把「原样载荷」与「updated_at」一起交出去，
/// 由调用方（`lib/present/speak_deadline_watch.dart`）自己决定怎么用。
/// 这样「上次开口时刻」的口径留在表现层，数据层不必认识
/// `SessionEntryKind.assistant` 这类路由层概念。
class PartnerHistoryRowSnapshot {
  const PartnerHistoryRowSnapshot({
    required this.payload,
    required this.updatedAt,
    this.seq = 0,
  });

  /// 解码后的载荷（与 [PartnerSessionHistoryStore.payloadsOf] 同形状）。
  final Map<String, Object?> payload;

  /// 该行的 `updated_at`（写入时刻）。
  final DateTime updatedAt;

  /// 会话内的单调序号（`session:<id>@<seq>` 坐标真源）。
  final int seq;
}

/// 伙伴侧写库/读库的唯一入口。
///
/// 本类不认识 SessionEntry：条目编码由调用方完成，数据层不反向依赖路由层。
class PartnerSessionHistoryStore {
  const PartnerSessionHistoryStore(this._db);

  final PartnerDatabase _db;

  /// 把本轮新增条目按 seq 写进同一事务。
  ///
  /// 同 seq 用 insertOnConflictUpdate 覆盖，不新增行；空入参直接返回。
  Future<void> putAll(
    String sessionId,
    Map<int, Map<String, Object?>> payloads, {
    DateTime? at,
  }) async {
    if (payloads.isEmpty) return;
    final DateTime fallbackNow = at ?? DateTime.now();
    await _db.transaction(() async {
      for (final MapEntry<int, Map<String, Object?>> item
          in payloads.entries) {
        final DateTime entryTime =
            _parseCreatedAtFromPayload(item.value) ?? fallbackNow;
        await _db.into(_db.sessionHistory).insertOnConflictUpdate(
          SessionHistoryCompanion.insert(
            sessionId: sessionId,
            seq: item.key,
            origin: SessionHistoryOrigin.partner,
            payload: jsonEncode(item.value),
            updatedAt: entryTime,
          ),
        );
      }
    });
  }

  static DateTime? _parseCreatedAtFromPayload(Map<String, Object?> payload) {
    final Object? metadata = payload['metadata'];
    if (metadata is Map) {
      final Object? raw = metadata['createdAt'];
      if (raw is String && raw.trim().isNotEmpty) {
        final DateTime? parsed = DateTime.tryParse(raw.trim());
        if (parsed != null) return parsed;
      }
    }
    final Object? topRaw = payload['createdAt'];
    if (topRaw is String && topRaw.trim().isNotEmpty) {
      return DateTime.tryParse(topRaw.trim());
    }
    return null;
  }

  /// 读该会话的全部 partner 载荷，按 seq 升序。
  ///
  /// 坏 JSON 行跳过，不让一条损坏的历史行掀翻整段回读。
  Future<List<Map<String, Object?>>> payloadsOf(String sessionId) async {
    final List<SessionHistoryRow> rows =
        await (_db.select(_db.sessionHistory)
              ..where((SessionHistory t) =>
                  t.sessionId.equals(sessionId) &
                  t.origin.equals(SessionHistoryOrigin.partner))
              ..orderBy(<OrderClauseGenerator<SessionHistory>>[
                (SessionHistory t) => OrderingTerm.asc(t.seq),
              ]))
            .get();
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final SessionHistoryRow row in rows) {
      try {
        final Object? decoded = jsonDecode(row.payload);
        if (decoded is Map) {
          out.add(Map<String, Object?>.from(decoded));
        }
      } catch (_) {
        // 坏 JSON 行按契约跳过。
      }
    }
    return out;
  }

  /// 按 updatedAt 滚动删除过期及超出 LRU 配额的远程会话镜像历史（仅 `origin = 'remote'`），
  /// 返回总删除行数。
  ///
  /// 契约 `04` §4.7.9 & W4A 存储治理：
  /// 1. 30 天滚动删除仅针对可从桌面宿主重拉的 `origin = 'remote'` 行（严格小于 cutoff 才删）；
  /// 2. 剩余 `origin = 'remote'` 会话按每会话最大 `updated_at` 倒序仅保留最近活跃的
  ///    [kMaxRetainedRemoteSessions]（20）个会话，
  ///    超额会话行在事务内批量清除并顺带清理其孤立 `session_cursor` 行；
  /// 3. `origin = 'partner'` 的伙伴对话原文 100% 永久留存，绝不被过期或配额清理删除。
  Future<int> pruneExpired({DateTime? now}) async {
    final DateTime cutoff = (now ?? DateTime.now())
        .subtract(const Duration(days: kSessionHistoryRetentionDays));
    const int quota = kMaxRetainedRemoteSessions;
    return _db.transaction(() async {
      final int expiredDeleted = await (_db.delete(_db.sessionHistory)
            ..where(
              (SessionHistory t) =>
                  t.origin.equals(SessionHistoryOrigin.remote) &
                  t.updatedAt.isSmallerThanValue(cutoff),
            ))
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

      int quotaDeleted = 0;
      if (remoteSessions.length > quota) {
        final List<String> evictIds = remoteSessions.sublist(quota);
        const int batchSize = 200;
        for (int start = 0; start < evictIds.length; start += batchSize) {
          final int end = start + batchSize < evictIds.length
              ? start + batchSize
              : evictIds.length;
          final List<String> chunk = evictIds.sublist(start, end);
          quotaDeleted += await (_db.delete(_db.sessionHistory)
                ..where(
                  (SessionHistory t) =>
                      t.origin.equals(SessionHistoryOrigin.remote) &
                      t.sessionId.isIn(chunk),
                ))
              .go();
          await (_db.delete(_db.sessionCursor)
                ..where((SessionCursor t) => t.sessionId.isIn(chunk)))
              .go();
        }
      }
      return expiredDeleted + quotaDeleted;
    });
  }
}
/// 带写入时刻的回读能力（**扩展方法，不是抽象成员**）。
///
/// 为什么不做成 [PartnerSessionHistoryStore] 的抽象成员：那会让 test/ 下
/// 五个 `implements PartnerSessionHistoryStore` 的假 store 一起编译不过，
/// 而这五个假 store 只是录写入批次，与「上次开口时刻」毫无关系。扩展方法
/// 只在实际用到它的调用点（表现层的沉默兜底）解析，接口形状不动。
extension PartnerHistoryTimestamps on PartnerSessionHistoryStore {
  /// 读该会话全部 partner 载荷，并带上每行的 `updated_at`（按 seq 升序）。
  ///
  /// 与 [payloadsOf] 的唯一差别是多带回写入时刻，供「上次开口时刻」这类
  /// **按时间**而不是按 seq 的问题使用。坏 JSON 行照旧跳过。
  Future<List<PartnerHistoryRowSnapshot>> payloadsWithUpdatedAtOf(
    String sessionId,
  ) async {
    final List<SessionHistoryRow> rows =
        await (_db.select(_db.sessionHistory)
              ..where((SessionHistory t) =>
                  t.sessionId.equals(sessionId) &
                  t.origin.equals(SessionHistoryOrigin.partner))
              ..orderBy(<OrderClauseGenerator<SessionHistory>>[
                (SessionHistory t) => OrderingTerm.asc(t.seq),
              ]))
            .get();
    final List<PartnerHistoryRowSnapshot> out = <PartnerHistoryRowSnapshot>[];
    for (final SessionHistoryRow row in rows) {
      try {
        final Object? decoded = jsonDecode(row.payload);
        if (decoded is Map) {
          out.add(
            PartnerHistoryRowSnapshot(
              payload: Map<String, Object?>.from(decoded),
              updatedAt: row.updatedAt,
              seq: row.seq,
            ),
          );
        }
      } catch (_) {
        // 坏 JSON 行按契约跳过。
      }
    }
    return out;
  }

  /// 读取某会话最近一条真实用户消息的发生时刻（冷启恢复 `PartnerActivityClock` 基线用）。
  ///
  /// 优先读取载荷 `metadata['createdAt']`，缺省回落行级 `updated_at`；
  /// 跳过非 `user` 角色、坏 JSON 与系统感知回执（`role != 'user'`）。
  Future<DateTime?> latestUserMessageAt(String sessionId) async {
    try {
      final List<SessionHistoryRow> rows =
          await (_db.select(_db.sessionHistory)
                ..where(
                  (SessionHistory t) =>
                      t.sessionId.equals(sessionId) &
                      t.origin.equals(SessionHistoryOrigin.partner) &
                      t.seq.isBiggerThanValue(0),
                )
                ..orderBy(<OrderClauseGenerator<SessionHistory>>[
                  (SessionHistory t) => OrderingTerm.desc(t.seq),
                ])
                ..limit(60))
              .get();
      for (final SessionHistoryRow row in rows) {
        try {
          final Object? decoded = jsonDecode(row.payload);
          if (decoded is! Map) continue;
          if (decoded['role'] != 'user') continue;
          final Object? meta = decoded['metadata'];
          if (meta is Map && meta['createdAt'] is String) {
            final DateTime? parsed = DateTime.tryParse(
              meta['createdAt'] as String,
            );
            if (parsed != null) return parsed.toLocal();
          }
          return row.updatedAt.toLocal();
        } catch (_) {
          // 坏 JSON 行跳过。
        }
      }
      return null;
    } on Object {
      return null;
    }
  }
}

/// 按区间或全量回读原始历史条目的扩展查询（供 `acp-kernel` 解压 / 检索与线索抽取使用）。
extension PartnerHistoryRangeQuery on PartnerSessionHistoryStore {
  /// 按 `[startSeq, endSeq]` 闭区间读回会话条目快照（默认过滤掉负键 digest）。
  Future<List<PartnerHistoryRowSnapshot>> payloadsInRange(
    String sessionId, {
    int? startSeq,
    int? endSeq,
    bool includeDigests = false,
  }) async {
    try {
      final List<SessionHistoryRow> rows =
          await (_db.select(_db.sessionHistory)
                ..where((SessionHistory t) {
                  Expression<bool> cond =
                      t.sessionId.equals(sessionId) &
                      t.origin.equals(SessionHistoryOrigin.partner);
                  if (!includeDigests) {
                    cond = cond & t.seq.isBiggerThanValue(0);
                  }
                  if (startSeq != null) {
                    cond = cond & t.seq.isBiggerOrEqualValue(startSeq);
                  }
                  if (endSeq != null) {
                    cond = cond & t.seq.isSmallerOrEqualValue(endSeq);
                  }
                  return cond;
                })
                ..orderBy(<OrderClauseGenerator<SessionHistory>>[
                  (SessionHistory t) => OrderingTerm.asc(t.seq),
                ]))
              .get();
      final List<PartnerHistoryRowSnapshot> out =
          <PartnerHistoryRowSnapshot>[];
      for (final SessionHistoryRow row in rows) {
        try {
          final Object? decoded = jsonDecode(row.payload);
          if (decoded is Map) {
            out.add(
              PartnerHistoryRowSnapshot(
                payload: Map<String, Object?>.from(decoded),
                updatedAt: row.updatedAt,
                seq: row.seq,
              ),
            );
          }
        } catch (_) {}
      }
      return out;
    } on NoSuchMethodError {
      final List<Map<String, Object?>> all = await payloadsOf(sessionId);
      final List<PartnerHistoryRowSnapshot> filtered =
          <PartnerHistoryRowSnapshot>[];
      for (final Map<String, Object?> payload in all) {
        final Object? rawSeq = payload['seq'];
        if (rawSeq is! int) continue;
        if (!includeDigests && rawSeq <= 0) continue;
        if (startSeq != null && rawSeq < startSeq) continue;
        if (endSeq != null && rawSeq > endSeq) continue;
        filtered.add(
          PartnerHistoryRowSnapshot(
            payload: payload,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            seq: rawSeq,
          ),
        );
      }
      filtered.sort(
        (PartnerHistoryRowSnapshot a, PartnerHistoryRowSnapshot b) =>
            a.seq.compareTo(b.seq),
      );
      return filtered;
    }
  }

  /// 读该会话全部原始条目（`seq > 0`），按 `seq` 升序；可选起止序列边界。
  Future<List<PartnerHistoryRowSnapshot>> allOriginalEntriesOf(
    String sessionId, {
    int? minSeq,
    int? maxSeq,
  }) => payloadsInRange(
    sessionId,
    startSeq: minSeq,
    endSeq: maxSeq,
    includeDigests: false,
  );

  /// 清空该会话在 session_history 中的全部 partner 历史行，返回删除行数。
  Future<int> clearSession(String sessionId) {
    return (_db.delete(_db.sessionHistory)
          ..where((SessionHistory t) =>
              t.sessionId.equals(sessionId) &
              t.origin.equals(SessionHistoryOrigin.partner)))
        .go();
  }
}
