/// 同步台账的私有业务附表。
///
/// 沿用本仓负责人名册的建表方式：在伙伴域库里 `CREATE TABLE IF NOT EXISTS`，
/// 不改四库 schemaVersion，不进生成物，不动共享协议。
library;

import 'package:drift/drift.dart';

import '../db/databases.dart';

abstract final class SyncChangeSchema {
  static const String outboxTable = 'partner_sync_outbox';
  static const String peerTable = 'partner_sync_peer_cursors';
  static const String inboxTable = 'partner_sync_inbox';
  static const String streamTable = 'partner_sync_stream_cursors';
  static const String conflictTable = 'partner_sync_conflicts';
  static const String appRecordTable = 'partner_sync_app_records';
  static const String appTombstoneTable = 'partner_sync_app_tombstones';
  static const String appMessageTable = 'partner_sync_app_messages';
  static const String appReplyTable = 'partner_sync_app_replies';
  static const String appSupersedeTable = 'partner_sync_app_supersedes';
  static const String retentionTable = 'partner_sync_retention';
  static const String snapshotTable = 'partner_sync_snapshots';
  static const String snapshotChunkTable = 'partner_sync_snapshot_chunks';
  static const String deliveredTable = 'partner_sync_delivered';

  /// 入站记录状态。
  static const String stateHeld = 'held';
  static const String stateApplied = 'applied';
  static const String stateIdempotent = 'idempotent';
  static const String stateConflict = 'conflict';
  static const String stateRejected = 'rejected';
  static const String stateQuarantined = 'quarantined';

  static const Set<String> decidedStates = <String>{
    stateApplied,
    stateIdempotent,
    stateConflict,
    stateRejected,
  };

  static Future<void> ensure(PartnerDatabase database) async {
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $outboxTable ('
      'device_id TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'workspace TEXT NOT NULL, '
      'seq INTEGER NOT NULL, '
      'change_id TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'source TEXT NOT NULL, '
      'payload_json TEXT NOT NULL, '
      'body_digest TEXT NOT NULL, '
      'body_bytes INTEGER NOT NULL, '
      'occurred_at INTEGER NOT NULL, '
      'observed_at INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (device_id, generation, workspace, seq), '
      'UNIQUE (workspace, device_id, generation, source)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $peerTable ('
      'peer_device_id TEXT NOT NULL, '
      'peer_generation INTEGER NOT NULL, '
      'workspace TEXT NOT NULL, '
      'sent_seq INTEGER NOT NULL, '
      'acked_seq INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (peer_device_id, peer_generation, workspace)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $inboxTable ('
      'row_id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'workspace TEXT NOT NULL, '
      'source_device TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'seq INTEGER NOT NULL, '
      'change_id TEXT NOT NULL, '
      'body_digest TEXT NOT NULL, '
      "kind TEXT NOT NULL DEFAULT '', "
      "subject TEXT NOT NULL DEFAULT '', "
      'payload_json TEXT NOT NULL, '
      'body_bytes INTEGER NOT NULL DEFAULT 0, '
      'state TEXT NOT NULL, '
      'detail TEXT, '
      'created_at INTEGER NOT NULL, '
      'UNIQUE (workspace, source_device, generation, change_id, body_digest)'
      ')',
    );
    final List<QueryRow> inboxColumns = await database
        .customSelect('PRAGMA table_info($inboxTable)')
        .get();
    if (!inboxColumns.any((QueryRow row) => row.data['name'] == 'body_bytes')) {
      await database.customStatement(
        'ALTER TABLE $inboxTable '
        'ADD COLUMN body_bytes INTEGER NOT NULL DEFAULT 0',
      );
    }
    await database.customStatement(
      'UPDATE $inboxTable SET body_bytes = '
      'length(CAST(payload_json AS BLOB)) WHERE body_bytes <= 0',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_partner_sync_inbox_stream '
      'ON $inboxTable (workspace, source_device, generation, seq, state)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $streamTable ('
      'workspace TEXT NOT NULL, '
      'source_device TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'acked_seq INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, source_device, generation)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $conflictTable ('
      'row_id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'workspace TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'change_id TEXT NOT NULL, '
      'origin TEXT NOT NULL, '
      'local_json TEXT NOT NULL, '
      'remote_json TEXT NOT NULL, '
      'detail TEXT, '
      'created_at INTEGER NOT NULL'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $appRecordTable ('
      'workspace TEXT NOT NULL, '
      'collection TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'fields_json TEXT NOT NULL, '
      'origins_json TEXT NOT NULL, '
      'version INTEGER NOT NULL DEFAULT 1, '
      'status TEXT NOT NULL DEFAULT \'active\', '
      'terminal_change_id TEXT, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, collection, subject)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $appTombstoneTable ('
      'workspace TEXT NOT NULL, '
      'collection TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'change_id TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'reason TEXT, '
      'deleted_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, collection, subject)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $appMessageTable ('
      'workspace TEXT NOT NULL, '
      'dialogue_id TEXT NOT NULL, '
      'message_id TEXT NOT NULL, '
      'text TEXT NOT NULL, '
      'change_id TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, dialogue_id, message_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $appReplyTable ('
      'workspace TEXT NOT NULL, '
      'reply_id TEXT NOT NULL, '
      'fragments_json TEXT NOT NULL, '
      'final_text TEXT, '
      'final_offset INTEGER, '
      'final_change_id TEXT, '
      'final_seq INTEGER, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, reply_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $appSupersedeTable ('
      'workspace TEXT NOT NULL, '
      'superseded_change_id TEXT NOT NULL, '
      'superseding_change_id TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, superseded_change_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $retentionTable ('
      'workspace TEXT NOT NULL, '
      'device_id TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'floor_seq INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (workspace, device_id, generation)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $snapshotTable ('
      'snapshot_id TEXT PRIMARY KEY, '
      'workspace TEXT NOT NULL, '
      'source_device TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'boundary_seq INTEGER NOT NULL, '
      'from_seq INTEGER NOT NULL, '
      'manifest_json TEXT NOT NULL, '
      'manifest_digest TEXT NOT NULL, '
      'total_chunks INTEGER NOT NULL, '
      'received_chunks INTEGER NOT NULL DEFAULT 0, '
      'state TEXT NOT NULL, '
      'created_at INTEGER NOT NULL'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $snapshotChunkTable ('
      'snapshot_id TEXT NOT NULL, '
      'stream_index INTEGER NOT NULL, '
      'chunk_index INTEGER NOT NULL, '
      'digest TEXT NOT NULL, '
      'payload_json TEXT NOT NULL, '
      'bytes INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (snapshot_id, stream_index, chunk_index)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $deliveredTable ('
      'peer_device_id TEXT NOT NULL, '
      'peer_generation INTEGER NOT NULL, '
      'workspace TEXT NOT NULL, '
      'seq INTEGER NOT NULL, '
      'connection_id TEXT NOT NULL, '
      'delivered_at INTEGER NOT NULL, '
      'PRIMARY KEY (peer_device_id, peer_generation, workspace, seq, '
      'connection_id)'
      ')',
    );
  }

  /// 某条流上是否已有游标行。
  static Future<bool> hasStreamRow(
    PartnerDatabase database, {
    required String workspace,
    required String sourceDevice,
    required int generation,
  }) async {
    final QueryRow? row = await database
        .customSelect(
          'SELECT 1 AS found FROM $streamTable '
          'WHERE workspace = ? AND source_device = ? AND generation = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(sourceDevice),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }
}
