/// 应用数据同步的本地台账：工作、往来、回执、负责人资料、流式回答片段
/// 与撤回墓碑。
///
/// 全部表建在既有伙伴私有库里，不另建独立数据库，也不跨库写事务。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/databases.dart';
import 'sync_change_schema.dart';

final class AppDataRecord {
  const AppDataRecord({
    required this.workspace,
    required this.collection,
    required this.subject,
    required this.fields,
    required this.origins,
    required this.version,
    required this.status,
    required this.updatedAt,
    this.terminalChangeId,
  });

  final String workspace;
  final String collection;
  final String subject;
  final Map<String, Object?> fields;
  final Map<String, String> origins;
  final int version;
  final String status;
  final String? terminalChangeId;
  final DateTime updatedAt;

  bool get isTerminal => status == 'cancelled' || status == 'completed';
  bool get isRetracted => status == 'retracted' || status == 'deleted';

  Map<String, Object?> toJson() => <String, Object?>{
    'workspace': workspace,
    'collection': collection,
    'subject': subject,
    'fields': fields,
    'origins': origins,
    'version': version,
    'status': status,
    'terminalChangeId': terminalChangeId,
    'updatedAt': updatedAt.toIso8601String(),
  };
}

final class AppDataTombstone {
  const AppDataTombstone({
    required this.workspace,
    required this.collection,
    required this.subject,
    required this.changeId,
    required this.kind,
    this.reason,
  });

  final String workspace;
  final String collection;
  final String subject;
  final String changeId;
  final String kind;
  final String? reason;
}

final class AppDataReply {
  const AppDataReply({
    required this.replyId,
    required this.fragments,
    this.finalText,
    this.finalOffset,
    this.finalChangeId,
    this.finalSeq,
  });

  final String replyId;
  final Map<int, String> fragments;
  final String? finalText;
  final int? finalOffset;
  final String? finalChangeId;
  final int? finalSeq;

  bool get isFinal => finalText != null;

  /// 终稿优先；否则按偏移拼接片段（同一偏移被后到的更新覆盖）。
  String get text {
    if (finalText != null) return finalText!;
    final List<int> offsets = fragments.keys.toList()..sort();
    final StringBuffer buffer = StringBuffer();
    for (final int offset in offsets) {
      buffer.write(fragments[offset]);
    }
    return buffer.toString();
  }
}

final class AppDataMessage {
  const AppDataMessage({
    required this.dialogueId,
    required this.messageId,
    required this.text,
    required this.changeId,
  });

  final String dialogueId;
  final String messageId;
  final String text;
  final String changeId;
}

final class SyncAppDataStore {
  SyncAppDataStore(this._database, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase _database;
  final DateTime Function() _clock;

  Future<void> ensureSchema() => SyncChangeSchema.ensure(_database);

  Future<T> transaction<T>(Future<T> Function() action) =>
      _database.transaction<T>(action);

  Future<AppDataRecord?> readRecord({
    required String workspace,
    required String collection,
    required String subject,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.appRecordTable} '
          'WHERE workspace = ? AND collection = ? AND subject = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(collection),
            Variable<String>(subject),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _recordFromRow(row);
  }

  Future<List<AppDataRecord>> listRecords({
    required String workspace,
    String? collection,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.appRecordTable} '
          'WHERE workspace = ? '
          '${collection == null ? '' : 'AND collection = ? '}'
          'ORDER BY collection ASC, subject ASC',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            if (collection != null) Variable<String>(collection),
          ],
        )
        .get();
    return rows
        .map(_recordFromRow)
        .whereType<AppDataRecord>()
        .toList(growable: false);
  }

  AppDataRecord? _recordFromRow(QueryRow row) {
    final Object? workspace = row.data['workspace'];
    final Object? collection = row.data['collection'];
    final Object? subject = row.data['subject'];
    final Object? fieldsJson = row.data['fields_json'];
    final Object? originsJson = row.data['origins_json'];
    final Object? version = row.data['version'];
    final Object? status = row.data['status'];
    final Object? terminal = row.data['terminal_change_id'];
    final Object? updated = row.data['updated_at'];
    if (workspace is! String ||
        collection is! String ||
        subject is! String ||
        fieldsJson is! String ||
        originsJson is! String ||
        version is! int ||
        status is! String ||
        updated is! int) {
      return null;
    }
    final Object? rawFields;
    final Object? rawOrigins;
    try {
      rawFields = jsonDecode(fieldsJson);
      rawOrigins = jsonDecode(originsJson);
    } on FormatException {
      return null;
    }
    if (rawFields is! Map) return null;
    final Map<String, Object?> fields = <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in rawFields.entries)
        '${entry.key}': entry.value,
    };
    final Map<String, String> origins = <String, String>{};
    if (rawOrigins is Map) {
      for (final MapEntry<Object?, Object?> entry in rawOrigins.entries) {
        origins['${entry.key}'] = '${entry.value}';
      }
    }
    return AppDataRecord(
      workspace: workspace,
      collection: collection,
      subject: subject,
      fields: fields,
      origins: origins,
      version: version,
      status: status,
      terminalChangeId: terminal is String ? terminal : null,
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(updated, isUtc: true),
    );
  }

  Future<void> writeRecord(AppDataRecord record) async {
    await _database.customStatement(
      'INSERT OR REPLACE INTO ${SyncChangeSchema.appRecordTable} '
      '(workspace, collection, subject, fields_json, origins_json, version, '
      'status, terminal_change_id, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        record.workspace,
        record.collection,
        record.subject,
        jsonEncode(record.fields),
        jsonEncode(record.origins),
        record.version,
        record.status,
        record.terminalChangeId,
        record.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<AppDataTombstone?> readTombstone({
    required String workspace,
    required String collection,
    required String subject,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.appTombstoneTable} '
          'WHERE workspace = ? AND collection = ? AND subject = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(collection),
            Variable<String>(subject),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? changeId = row.data['change_id'];
    final Object? kind = row.data['kind'];
    final Object? reason = row.data['reason'];
    if (changeId is! String || kind is! String) return null;
    return AppDataTombstone(
      workspace: workspace,
      collection: collection,
      subject: subject,
      changeId: changeId,
      kind: kind,
      reason: reason is String ? reason : null,
    );
  }

  Future<void> writeTombstone({
    required String workspace,
    required String collection,
    required String subject,
    required String changeId,
    required String kind,
    String? reason,
  }) async {
    await _database.customStatement(
      'INSERT OR REPLACE INTO ${SyncChangeSchema.appTombstoneTable} '
      '(workspace, collection, subject, change_id, kind, reason, deleted_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        workspace,
        collection,
        subject,
        changeId,
        kind,
        reason,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<AppDataReply?> readReply({
    required String workspace,
    required String replyId,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${SyncChangeSchema.appReplyTable} '
          'WHERE workspace = ? AND reply_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(replyId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? fragmentsJson = row.data['fragments_json'];
    if (fragmentsJson is! String) return null;
    final Map<int, String> fragments = <int, String>{};
    try {
      final Object? decoded = jsonDecode(fragmentsJson);
      if (decoded is Map) {
        for (final MapEntry<Object?, Object?> entry in decoded.entries) {
          final int? offset = int.tryParse('${entry.key}');
          if (offset != null) fragments[offset] = '${entry.value}';
        }
      }
    } on FormatException {
      return null;
    }
    final Object? finalText = row.data['final_text'];
    final Object? finalOffset = row.data['final_offset'];
    final Object? finalChange = row.data['final_change_id'];
    final Object? finalSeq = row.data['final_seq'];
    return AppDataReply(
      replyId: replyId,
      fragments: fragments,
      finalText: finalText is String ? finalText : null,
      finalOffset: finalOffset is int ? finalOffset : null,
      finalChangeId: finalChange is String ? finalChange : null,
      finalSeq: finalSeq is int ? finalSeq : null,
    );
  }

  Future<void> writeReply({
    required String workspace,
    required String replyId,
    required Map<int, String> fragments,
    String? finalText,
    int? finalOffset,
    String? finalChangeId,
    int? finalSeq,
  }) async {
    await _database.customStatement(
      'INSERT OR REPLACE INTO ${SyncChangeSchema.appReplyTable} '
      '(workspace, reply_id, fragments_json, final_text, final_offset, '
      'final_change_id, final_seq, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        workspace,
        replyId,
        jsonEncode(<String, String>{
          for (final MapEntry<int, String> entry in fragments.entries)
            '${entry.key}': entry.value,
        }),
        finalText,
        finalOffset,
        finalChangeId,
        finalSeq,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<AppDataMessage?> readMessage({
    required String workspace,
    required String dialogueId,
    required String messageId,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT text, change_id FROM ${SyncChangeSchema.appMessageTable} '
          'WHERE workspace = ? AND dialogue_id = ? AND message_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(dialogueId),
            Variable<String>(messageId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? text = row.data['text'];
    final Object? change = row.data['change_id'];
    if (text is! String || change is! String) return null;
    return AppDataMessage(
      dialogueId: dialogueId,
      messageId: messageId,
      text: text,
      changeId: change,
    );
  }

  Future<List<AppDataMessage>> listMessages({
    required String workspace,
    required String dialogueId,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT message_id, text, change_id FROM '
          '${SyncChangeSchema.appMessageTable} '
          'WHERE workspace = ? AND dialogue_id = ? ORDER BY rowid ASC',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(dialogueId),
          ],
        )
        .get();
    final List<AppDataMessage> out = <AppDataMessage>[];
    for (final QueryRow row in rows) {
      final Object? id = row.data['message_id'];
      final Object? text = row.data['text'];
      final Object? change = row.data['change_id'];
      if (id is String && text is String && change is String) {
        out.add(
          AppDataMessage(
            dialogueId: dialogueId,
            messageId: id,
            text: text,
            changeId: change,
          ),
        );
      }
    }
    return out;
  }

  Future<bool> insertMessage({
    required String workspace,
    required String dialogueId,
    required String messageId,
    required String text,
    required String changeId,
  }) async {
    final AppDataMessage? existing = await readMessage(
      workspace: workspace,
      dialogueId: dialogueId,
      messageId: messageId,
    );
    if (existing != null) return existing.text == text;
    await _database.customStatement(
      'INSERT INTO ${SyncChangeSchema.appMessageTable} '
      '(workspace, dialogue_id, message_id, text, change_id, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      <Object?>[
        workspace,
        dialogueId,
        messageId,
        text,
        changeId,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
    return true;
  }

  Future<void> recordSupersede({
    required String workspace,
    required String supersededId,
    required String supersedingId,
  }) async {
    await _database.customStatement(
      'INSERT OR REPLACE INTO ${SyncChangeSchema.appSupersedeTable} '
      '(workspace, superseded_change_id, superseding_change_id, created_at) '
      'VALUES (?, ?, ?, ?)',
      <Object?>[
        workspace,
        supersededId,
        supersedingId,
        _clock().toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<bool> isSuperseded(String workspace, String changeId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${SyncChangeSchema.appSupersedeTable} '
          'WHERE workspace = ? AND superseded_change_id = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(workspace),
            Variable<String>(changeId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }
}
