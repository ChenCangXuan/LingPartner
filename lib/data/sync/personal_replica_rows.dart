part of 'personal_replica.dart';

/// 一次写入只接受本机数据库登记的字段，远端永远不能提供 SQL、表名或文件位置。
extension _ReplicaRows on _Store {
  Future<void> apply(
    ReplicaData page, {
    required Future<void> Function() check,
    String? session,
    int? sent,
    void Function(String, int)? onHistory,
  }) async {
    final end = page['end'];
    final body = page['body'];
    if (end is! int ||
        end < 0 ||
        body is! String ||
        page['more'] is! bool ||
        body.length > 360000) {
      throw const FormatException();
    }
    final changes = <ReplicaData>[];
    Uint8List? piece;
    void append(ReplicaData item, [int depth = 0]) {
      if (depth > 128 || changes.length > 2048) {
        throw const FormatException('invalid dependencies');
      }
      if (item['parents'] case final List parents) {
        for (final parent in parents.cast<ReplicaData>()) {
          append(parent, depth + 1);
        }
      }
      changes.add(item);
    }

    if (body.isNotEmpty) {
      final out = _LimitedBytes();
      zlib.decoder.startChunkedConversion(out)
        ..add(base64Decode(body))
        ..close();
      final bytes = out.bytes.takeBytes();
      if (page.containsKey('piece')) {
        piece = bytes;
      } else {
        final parsed = jsonDecode(utf8.decode(bytes));
        if (parsed is! List || parsed.length > PersonalReplica._pageSize) {
          throw const FormatException();
        }
        for (final item in parsed.cast<ReplicaData>()) {
          append(item);
        }
      }
    }
    if (changes.isEmpty && piece == null && session == null) return;
    final history = <String, int>{};
    await check();
    await db.transaction(() async {
      if (piece != null) {
        final entry = await _piece(page, piece);
        if (entry != null) append(entry);
      }
      if (changes.isNotEmpty) {
        await db.customStatement('UPDATE lp_sync_local SET importing=1');
        final changed = <TableInfo>{};
        for (final entry in changes) {
          final k = byName[entry['kind']];
          if (k == null) throw const FormatException('unknown data kind');
          if (await _merge(k, entry, history, fromPhone: session == null)) {
            if (k.table case final table?) {
              changed.add(table);
            } else if (entry['data'] case final ReplicaData doc) {
              await db.customStatement(
                'INSERT OR IGNORE INTO lp_doc_pending(name) VALUES(?)',
                [doc['name']],
              );
            }
          }
        }
        await check();
        await db.customStatement('UPDATE lp_sync_local SET importing=0');
        for (final table in changed) {
          db.markTablesUpdated({table});
        }
      }
      if (session != null) {
        await db.customStatement(
          '''INSERT INTO lp_sync_cursor(pair,sent,received) VALUES(?,?,?)
          ON CONFLICT(pair) DO UPDATE SET sent=max(sent,excluded.sent),received=max(received,excluded.received)''',
          [session, sent!, end],
        );
      }
    });
    if (onHistory != null) history.forEach(onHistory);
  }

  Future<int> _next(_Kind k, {String? conversation}) async {
    final column = k.sequence ? 'seq' : 'id';
    final query = await db
        .customSelect(
          'SELECT coalesce(max("$column"),0)+1 AS next FROM "${k.name}"'
          '${conversation == null ? '' : ' WHERE session_id=?'}',
          variables: [
            if (conversation != null) Variable.withString(conversation),
          ],
        )
        .getSingle();
    return query.read<int>('next');
  }

  Future<bool> _merge(
    _Kind k,
    ReplicaData change,
    Map<String, int> history, {
    required bool fromPhone,
  }) async {
    final uid = change['uid'];
    final who = change['writer'];
    final version = change['version'];
    final removed = change['removed'];
    final values = change['data'];
    final refs = change['refs'];
    if (uid is! String ||
        uid.isEmpty ||
        uid.length > 2048 ||
        who is! String ||
        who.length != 36 ||
        version is! int ||
        version < 1 ||
        version >= 0x1fffffffffffff ||
        removed is! bool ||
        refs is! ReplicaData ||
        (removed ? values != null : values is! ReplicaData)) {
      throw const FormatException('invalid change');
    }
    final prior = await _state(k.name, 'uid', uid);
    final doc = k.table == null && values is ReplicaData ? values : null;
    final continuation = doc != null && doc['part'] != 0;
    if (continuation) {
      // 整份文件只由首片决出胜负。不可用各片不同的编辑次数拼出混合版本。
      final head = await _get(k, [doc['name'], 0]);
      if (head == null ||
          head['hash'] != doc['hash'] ||
          head['chunks'] != doc['chunks']) {
        return false;
      }
    }
    if (prior != null) {
      final previous = prior.read<int>('version');
      final storedWriter = prior.read<String>('writer');
      if (previous == version && storedWriter == who) return false;
      if (!continuation) {
        final simultaneous = previous == version && who != storedWriter;
        // 新电脑的初始配置不能覆盖手机已有的伙伴设定。
        final usePhone = doc != null && simultaneous && version == 1;
        if (previous > version ||
            simultaneous &&
                (usePhone ? !fromPhone : storedWriter.compareTo(who) > 0)) {
          return false;
        }
        if (doc != null && simultaneous && doc['name'] is String) {
          final original = await _get(k, [doc['name'], 0]);
          if (original != null && original['hash'] != doc['hash']) {
            await PersonalDocuments.preserve(db, doc['name'] as String);
          }
        }
      }
    }
    final storedKey = prior?.read<String>('local_key');
    final original = storedKey == null ? null : jsonDecode(storedKey) as List;
    late final String localKey;
    if (removed) {
      if (original == null || k.sequence) return false;
      localKey = storedKey!;
      final where = k.keys.map((c) => '"$c"=?').join(' AND ');
      await db.customStatement(
        'DELETE FROM "${k.name}" WHERE $where',
        original,
      );
    } else {
      final row = Map<String, Object?>.of(values as ReplicaData);
      if (row.length != k.columns.length ||
          !row.keys.every(k.columns.contains) ||
          row.values.any((v) => v != null && v is! String && v is! num) ||
          k.keys.any((c) => row[c] == null)) {
        throw const FormatException('wrong columns');
      }
      if (!k.numbered && !k.sequence && k.links.isEmpty && uid != k.key(row)) {
        throw const FormatException('wrong natural identity');
      }
      await _preserveLocal(k, row);
      for (final item in k.links.entries) {
        if (row[item.key] == null) continue;
        final ref = refs[item.key];
        if (ref is! String) {
          if (k.keys.contains(item.key)) return false;
          throw const FormatException('missing reference');
        }
        final target = await _state(item.value, 'uid', ref);
        if (target == null) throw const FormatException('unknown reference');
        row[item.key] =
            (jsonDecode(target.read<String>('local_key')) as List).single;
      }
      if (k.sequence) {
        final id = row['session_id'];
        final seq = row['seq'];
        if (id is! String ||
            id.isEmpty ||
            id.length > 512 ||
            row['origin'] != 'partner' ||
            seq is! int ||
            seq < 1 ||
            (original != null && original.first != id)) {
          throw const FormatException();
        }
        Object? payload;
        try {
          payload = jsonDecode(row['payload'] as String);
        } on FormatException {
          return false;
        }
        if (payload is! ReplicaData ||
            payload['seq'] != null && payload['seq'] != seq) {
          return false;
        }
        final localSeq =
            original?.last as int? ?? await _next(k, conversation: id);
        row['seq'] = localSeq;
        // seq 只在本机有意义。手机保存电脑原号，实时卡片回来时在原位接管同一气泡。
        payload.remove('pairedDesktopSeq');
        if (!fromPhone) payload['pairedDesktopSeq'] = seq;
        payload['seq'] = localSeq;
        row['payload'] = jsonEncode(payload);
        if (localSeq > (history[id] ?? 0)) history[id] = localSeq;
      } else if (k.numbered) {
        if (row['id'] is! int) throw const FormatException();
        if (original != null) {
          row['id'] = original.single;
        } else if (await _state(k.name, 'local_key', k.key(row)) != null) {
          var next = await _next(k);
          while (await _state(k.name, 'local_key', jsonEncode([next])) !=
              null) {
            next++;
          }
          row['id'] = next;
        }
      }
      localKey = k.key(row);
      if (original != null && localKey != storedKey) {
        throw const FormatException('key mismatch');
      }
      final columns = k.columns.map((c) => '"$c"').join(',');
      final parameters = k.columns.map((_) => '?').join(',');
      final fields = k.columns
          .where((c) => !k.keys.contains(c))
          .map((c) => '"$c"=excluded."$c"')
          .join(',');
      final action = fields.isEmpty ? 'NOTHING' : 'UPDATE SET $fields';
      await db.customStatement(
        '''INSERT INTO "${k.name}"($columns) VALUES($parameters)
        ON CONFLICT(${k.keys.join(',')}) DO $action''',
        [for (final c in k.columns) row[c]],
      );
      if (change['sample'] == true &&
          prior == null &&
          const {'task_lists', 'task_list_groups'}.contains(k.name)) {
        await TaskSampleOrigins.mark(
          db as TaskDatabase,
          k.name,
          row['id'] as int,
        );
      }
    }
    await db.customStatement(
      '''INSERT INTO lp_sync_rows(kind,local_key,uid,version,writer,removed,source_pair)
      VALUES(?,?,?,?,?,?,?) ON CONFLICT(kind,local_key) DO UPDATE SET
      pos=excluded.pos,source_pair=excluded.source_pair,uid=excluded.uid,version=excluded.version,writer=excluded.writer,removed=excluded.removed''',
      [k.name, localKey, uid, version, who, removed ? 1 : 0, pair],
    );
    return true;
  }
}

final class _LimitedBytes extends ByteConversionSink {
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> chunk) {
    if (bytes.length + chunk.length > PersonalReplica._rawLimit + 1024) {
      throw const FormatException('change page too large');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}
