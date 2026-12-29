import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../db/databases.dart';
import '../db/task_sample_origins.dart';
import 'personal_documents.dart';

part 'personal_replica_rows.dart';
part 'personal_replica_pages.dart';

typedef ReplicaData = Map<String, Object?>;

/// 每个业务库独立记提交位置。只登记业务原件；凭据、设备权限、执行队列和
/// 机器路径不构成同步指令。两端均通过本地 schema 选择列和表。
final class PersonalReplica {
  PersonalReplica({
    required PartnerDatabase partner,
    required TaskDatabase tasks,
    required RecordsDatabase records,
    required this.device,
    required this.session,
    this.onHistory,
    this.documents,
  }) : _stores = [
         _Store(session, 'chat', partner, [
           _Kind(partner.partnerSessions, ['id']),
           _Kind(partner.personRelations, ['id']),
           _Kind(partner.routines, ['id']),
           _Kind(partner.speakPromises, ['id']),
           if (documents != null) _Kind.documents(),
           _Kind(partner.sessionHistory, ['session_id', 'seq'], sequence: true),
         ]),
         _Store(session, 'tasks', tasks, [
           _Kind(tasks.taskLists, ['id'], numbered: true),
           _Kind(
             tasks.taskListGroups,
             ['id'],
             numbered: true,
             links: const {'list_id': 'task_lists'},
           ),
           _Kind(
             tasks.tasks,
             ['id'],
             numbered: true,
             links: const {
               'list_id': 'task_lists',
               'list_group_id': 'task_list_groups',
               'parent_task_id': 'tasks',
             },
           ),
           _Kind(
             tasks.taskReminderOverrides,
             ['task_id'],
             links: const {'task_id': 'tasks'},
           ),
         ]),
         _Store(session, 'notes', records, [
           _Kind(records.recordTypesV2, ['type_key']),
           _Kind(records.recordsV2, ['id']),
           _Kind(records.fileLibraryEntriesV2, ['id']),
           _Kind(records.attachments, ['id']),
           _Kind(records.attachmentRefs, ['record_id', 'attachment_id']),
         ]),
       ];

  final String device, session;
  final PersonalDocuments? documents;
  final List<_Store> _stores;
  final void Function(String, int)? onHistory;
  static const _protocol = 1;
  static const _pageSize = 96;
  // 三库同帧，即使压缩比为 1 加上 Base64 仍留在传输层单帧范围内。
  static const _rawLimit = 112 * 1024;

  Future<void>? _ready;

  Future<void> prepare() => _ready ??= _prepare().catchError((Object error) {
    _ready = null;
    throw error;
  });

  Future<void> _prepare() async {
    if (device.isEmpty || session.isEmpty) throw const FormatException();
    await documents?.prepare();
    await TaskSampleOrigins.prepare(
      _stores.singleWhere((s) => s.name == 'tasks').db as TaskDatabase,
    );
    for (final store in _stores) {
      await store.prepare();
    }
  }

  /// 手机负责发起交换。一次各发一页，只有收到并持久化后才推进读写位置。
  /// 两个方向独立推进，丢回应重送同一个版本不会重做任何业务操作。
  Future<bool> exchange(
    Future<ReplicaData> Function(ReplicaData) send, {
    required Future<void> Function() check,
  }) async {
    await check();
    await prepare();
    await documents?.scan();
    final outgoing = <String, Object?>{};
    for (final store in _stores) {
      final cursors = await store.cursors(session);
      final batch = await store.page(cursors.sent);
      outgoing[store.name] = {'after': cursors.received, 'page': batch};
    }
    await check();
    final response = await send({
      'action': 'syncData',
      'protocol': _protocol,
      'changes': outgoing,
    });
    await check();
    final pages = _validate(response);
    bool more = false;
    for (final store in _stores) {
      final page = pages[store.name] as ReplicaData;
      final pushed =
          (outgoing[store.name] as ReplicaData)['page'] as ReplicaData;
      await store.apply(
        page,
        check: check,
        session: session,
        sent: pushed['end'] as int,
        onHistory: onHistory,
      );
      more = more || page['more'] == true || pushed['more'] == true;
    }
    await documents?.materialize(check);
    return more;
  }

  ReplicaData _validate(ReplicaData request) {
    final data = request['changes'];
    if (request['protocol'] != _protocol ||
        data is! ReplicaData ||
        data.length != _stores.length ||
        _stores.any((s) => data[s.name] is! ReplicaData)) {
      throw const FormatException('replica protocol');
    }
    return data;
  }

  Future<ReplicaData> respond(
    ReplicaData request,
    Future<void> Function() check,
  ) async {
    final changes = _validate(request);
    await check();
    await prepare();
    await documents?.scan();
    final reply = <String, Object?>{};
    for (final store in _stores) {
      final part = changes[store.name] as ReplicaData;
      final after = part['after'];
      if (after is! int || after < 0 || part['page'] is! ReplicaData) {
        throw const FormatException();
      }
      await store.apply(
        part['page'] as ReplicaData,
        check: check,
        onHistory: onHistory,
      );
      reply[store.name] = await store.page(after);
    }
    await check();
    await documents?.materialize(check);
    return {'protocol': _protocol, 'changes': reply};
  }
}

class _Kind {
  _Kind(
    this.table,
    this.keys, {
    this.sequence = false,
    this.numbered = false,
    this.links = const {},
  });
  _Kind.documents() : this(null, const ['name', 'part']);
  final TableInfo? table;
  final List<String> keys;
  final bool sequence, numbered;
  final Map<String, String> links;
  String get name => table?.actualTableName ?? 'lp_documents';
  late final columns =
      table?.$columns.map((c) => c.$name).toList(growable: false) ??
      const ['name', 'part', 'hash', 'chunks', 'payload'];
  String keySql(String prefix) =>
      'json_array(${keys.map((c) => '$prefix"$c"').join(',')})';
  String key(ReplicaData row) => jsonEncode(keys.map((k) => row[k]).toList());
}

final class _Store {
  _Store(this.pair, this.name, this.db, this.kinds);
  final String pair;
  final String name;
  final GeneratedDatabase db;
  final List<_Kind> kinds;
  late final Map<String, _Kind> byName = {for (final k in kinds) k.name: k};
  Future<void> prepare() => db.transaction(() async {
    await db.customStatement(
      '''CREATE TABLE IF NOT EXISTS lp_sync_local(
      singleton INTEGER PRIMARY KEY, writer TEXT NOT NULL, importing INTEGER NOT NULL DEFAULT 0)''',
    );
    await db.customStatement(
      'INSERT OR IGNORE INTO lp_sync_local(singleton,writer) VALUES(1,?)',
      [const Uuid().v4()],
    );
    await db.customStatement(
      '''CREATE TABLE IF NOT EXISTS lp_sync_cursor(
      pair TEXT PRIMARY KEY, sent INTEGER NOT NULL, received INTEGER NOT NULL)''',
    );
    await db.customStatement('''CREATE TABLE IF NOT EXISTS lp_sync_rows(
      pos INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, local_key TEXT NOT NULL, source_pair TEXT,
      uid TEXT NOT NULL, version INTEGER NOT NULL, writer TEXT NOT NULL, removed INTEGER NOT NULL,
      UNIQUE(kind,local_key), UNIQUE(kind,uid))''');
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS lp_sync_partial(pair TEXT NOT NULL, cursor INTEGER NOT NULL, piece INTEGER NOT NULL, body BLOB NOT NULL, PRIMARY KEY(pair,piece))',
    );
    for (final k in kinds) {
      final n = k.name;
      final filter = k.sequence ? "WHERE origin='partner' AND seq>0" : '';
      // 已有库先做一次按主键排序的基线，后续只追踪真实事务的改动。
      final seen = await db
          .customSelect(
            "SELECT 1 FROM lp_sync_rows WHERE kind=? LIMIT 1",
            variables: [Variable.withString(n)],
          )
          .getSingleOrNull();
      if (seen == null) {
        final order = k.keys.join(',');
        final key = k.keySql('');
        final uid = k.numbered || k.sequence || k.links.isNotEmpty
            ? 'lower(hex(randomblob(16)))'
            : key;
        await db.customStatement(
          '''INSERT OR IGNORE INTO lp_sync_rows(kind,local_key,uid,version,writer,removed)
          SELECT '$n',$key,$uid,1,(SELECT writer FROM lp_sync_local),0
          FROM "$n" $filter ORDER BY $order''',
        );
      }
      for (final operation in ['INSERT', 'UPDATE', 'DELETE']) {
        final isDelete = operation == 'DELETE';
        final ref = isDelete ? 'OLD.' : 'NEW.';
        final key = k.keySql(ref);
        final uid = k.numbered || k.sequence || k.links.isNotEmpty
            ? 'lower(hex(randomblob(16)))'
            : key;
        final when = k.sequence
            ? "AND ${ref}origin='partner' AND ${ref}seq>0"
            : '';
        await db.customStatement(
          '''CREATE TRIGGER IF NOT EXISTS lp_sync_${n}_$operation
         AFTER $operation ON "$n" WHEN (SELECT importing FROM lp_sync_local)=0 $when
         BEGIN
           INSERT INTO lp_sync_rows(kind,local_key,uid,version,writer,removed)
           VALUES('$n',$key,$uid,1,(SELECT writer FROM lp_sync_local),${isDelete ? 1 : 0})
           ON CONFLICT(kind,local_key) DO UPDATE SET pos=excluded.pos,version=version+1,
              writer=excluded.writer,removed=excluded.removed,source_pair=NULL;
         END''',
        );
      }
    }
  });

  Future<({int sent, int received})> cursors(String session) async {
    final r = await db
        .customSelect(
          'SELECT sent, received FROM lp_sync_cursor WHERE pair=?',
          variables: [Variable.withString(session)],
        )
        .getSingleOrNull();
    return (
      sent: r?.read<int>('sent') ?? 0,
      received: r?.read<int>('received') ?? 0,
    );
  }

  Future<QueryRow?> _state(String kind, String column, String value) => db
      .customSelect(
        'SELECT * FROM lp_sync_rows WHERE kind=? AND $column=?',
        variables: [Variable.withString(kind), Variable.withString(value)],
      )
      .getSingleOrNull();

  Future<ReplicaData?> _get(_Kind k, List<dynamic> values) async {
    if (values.length != k.keys.length) throw const FormatException();
    final where = k.keys.map((c) => '"$c"=?').join(' AND ');
    final row = await db
        .customSelect(
          'SELECT * FROM "${k.name}" WHERE $where',
          variables: [for (final v in values) Variable(v as Object)],
        )
        .getSingleOrNull();
    return row?.data;
  }
}
