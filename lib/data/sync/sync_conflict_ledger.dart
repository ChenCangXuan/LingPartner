/// 冲突留档：两端各有不同结果时保留两份，等待本人处理。
///
/// 台账不按设备时钟在两份之间挑选，也不替本人合并。同一流上的冲突按
/// 可见范围、来源设备与代次留档，不同流互不影响。
library;

import 'package:drift/drift.dart';

import '../db/databases.dart';
import 'sync_change_models.dart';
import 'sync_change_schema.dart';

/// 可被替换的冲突留档端口：生产用 [SyncConflictLedger]，单测可注入故障。
abstract interface class SyncConflictRecorder {
  Future<int> record({
    required String workspace,
    required String subject,
    required String kind,
    required String changeId,
    required String origin,
    required String localJson,
    required String remoteJson,
    String? detail,
  });

  Future<List<SyncConflictEntry>> list({required String workspace});
}

class SyncConflictLedger implements SyncConflictRecorder {
  SyncConflictLedger(this._database, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase _database;
  final DateTime Function() _clock;

  /// 追加一条冲突。调用方负责保证与定论写在同一个事务里。
  @override
  Future<int> record({
    required String workspace,
    required String subject,
    required String kind,
    required String changeId,
    required String origin,
    required String localJson,
    required String remoteJson,
    String? detail,
  }) async {
    final QueryRow? existing = await _database
        .customSelect(
          'SELECT row_id FROM ${SyncChangeSchema.conflictTable} '
          'WHERE workspace = ? AND subject = ? AND kind = ? '
          'AND change_id = ? AND origin = ? AND local_json = ? '
          "AND remote_json = ? AND COALESCE(detail, '') = ? LIMIT 1",
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(subject),
            Variable<String>(kind),
            Variable<String>(changeId),
            Variable<String>(origin),
            Variable<String>(localJson),
            Variable<String>(remoteJson),
            Variable<String>(detail ?? ''),
          ],
        )
        .getSingleOrNull();
    final Object? existingId = existing?.data['row_id'];
    if (existingId is int) return existingId;
    await _database.customStatement(
      'INSERT INTO ${SyncChangeSchema.conflictTable} '
      '(workspace, subject, kind, change_id, origin, local_json, remote_json, '
      'detail, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        workspace,
        subject,
        kind,
        changeId,
        origin,
        localJson,
        remoteJson,
        detail,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
    final QueryRow? row = await _database
        .customSelect('SELECT last_insert_rowid() AS row_id')
        .getSingleOrNull();
    final Object? rowId = row?.data['row_id'];
    return rowId is int ? rowId : 0;
  }

  @override
  Future<List<SyncConflictEntry>> list({required String workspace}) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.conflictTable} '
          'WHERE workspace = ? ORDER BY row_id ASC',
          variables: <Variable<Object>>[Variable<String>(workspace)],
        )
        .get();
    return rows
        .map(SyncConflictEntry.fromRow)
        .whereType<SyncConflictEntry>()
        .toList(growable: false);
  }
}
