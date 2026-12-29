import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/databases.dart';

typedef OfficeSnapshot = Map<String, Object?>;

/// 电脑拥有工具和文件授权。手机持久保存每一页可读的对话与文件索引，
/// 不存可执行提问、授权、文件字节。只有完整取回同一版，才替换上一个版本。
final class OfficeLibrary {
  OfficeLibrary(this.db, this.pair);
  final PartnerDatabase db;
  final String pair;
  late final Future<void> _initialized = db.customStatement(
    'CREATE TABLE IF NOT EXISTS lp_office_history (pair TEXT NOT NULL, topic TEXT NOT NULL, '
    'cursor INTEGER NOT NULL, rev INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(pair,topic,cursor))',
  );
  String _topic(String root, String id, bool lead) =>
      jsonEncode([root, id, lead]);

  Future<OfficeSnapshot?> _load(String topic, int cursor) async {
    await _initialized;
    final row = await db
        .customSelect(
          'SELECT data FROM lp_office_history WHERE pair=? AND topic=? AND cursor=?',
          variables: [
            Variable.withString(pair),
            Variable.withString(topic),
            Variable.withInt(cursor),
          ],
        )
        .getSingleOrNull();
    return row == null
        ? null
        : jsonDecode(row.read<String>('data')) as OfficeSnapshot;
  }

  Future<void> _save(String topic, int cursor, int rev, OfficeSnapshot value) =>
      db.customStatement(
        'INSERT OR REPLACE INTO lp_office_history VALUES(?,?,?,?,?)',
        [pair, topic, cursor, rev, jsonEncode(value)],
      );

  Future<List<OfficeSnapshot>?> roots() async {
    final data = await _load('directory', 0);
    return (data?['roots'] as List?)?.cast<OfficeSnapshot>();
  }

  Future<OfficeSnapshot?> read(
    String root,
    String id, {
    required bool lead,
    int cursor = 0,
    int? revision,
  }) async {
    final data = await _load(_topic(root, id, lead), cursor);
    if (data == null ||
        data['id'] != id ||
        data['root'] != root ||
        revision != null && data['revision'] != revision) {
      return null;
    }
    return data;
  }

  OfficeSnapshot _line(OfficeSnapshot line) => {
    for (final key in const ['role', 'text'])
      if (line[key] is String) key: line[key],
    if (line['attachments'] case final List items)
      'attachments': [
        for (final item in items.whereType<OfficeSnapshot>())
          if (item['name'] is String && item['digest'] is String)
            {
              'name': item['name'],
              'digest': item['digest'],
              if (item['size'] is int) 'size': item['size'],
            },
      ],
  };

  Future<void> refresh(
    Future<OfficeSnapshot> Function(OfficeSnapshot) send,
    Future<void> Function() check,
  ) async {
    await _initialized;
    final reply = await send({'action': 'list'});
    final roots = (reply['roots'] as List).cast<OfficeSnapshot>();
    final topics =
        <
          ({String root, String id, bool lead, String? identity, int? revision})
        >[];
    for (final root in roots) {
      final id = root['rootId'] as String;
      final sessions = List<OfficeSnapshot>.of(
        (root['sessions'] as List).cast<OfficeSnapshot>(),
      );
      if (root['more'] == true) {
        while (true) {
          final extra = await send({
            'action': 'threads',
            'root': id,
            'cursor': sessions.length,
          });
          final rows = (extra['sessions'] as List).cast<OfficeSnapshot>();
          sessions.addAll(rows);
          if (rows.length < 40) break;
        }
      }
      root['sessions'] = sessions;
      root['more'] = false;
      for (final s in sessions) {
        topics.add((
          root: id,
          id: s['id'] as String,
          lead: false,
          identity: null,
          revision: s['revision'] as int?,
        ));
      }
      for (final l in ((root['leads'] as List?) ?? []).cast<OfficeSnapshot>()) {
        topics.add((
          root: id,
          id: l['id'] as String,
          lead: true,
          identity: root['identityDigest'] as String?,
          revision: null,
        ));
      }
    }
    await check();
    await _save('directory', 0, 0, {'roots': roots});
    bool incomplete = false;
    for (final topic in topics) {
      final key = _topic(topic.root, topic.id, topic.lead);
      final prior = await _load(key, 0);
      if (topic.revision != null && prior?['revision'] == topic.revision) {
        continue;
      }
      var cursor = 0;
      int? revision;
      final pages = <int, OfficeSnapshot>{};
      do {
        final page = await send({
          'action': topic.lead ? 'leadRead' : 'read',
          'id': topic.id,
          if (topic.lead) ...{'root': topic.root, 'identity': topic.identity},
          if (cursor != 0) 'cursor': cursor,
        });
        if (page['id'] != topic.id ||
            page['root'] != topic.root ||
            page['revision'] is! int ||
            revision != null && page['revision'] != revision ||
            page['lines'] is! List) {
          incomplete = true;
          pages.clear();
          break;
        }
        revision = page['revision'] as int;
        if (prior?['revision'] == revision) break;
        pages[cursor] = {
          for (final field in const [
            'id',
            'root',
            'title',
            'provider',
            'model',
            'revision',
            'before',
          ])
            if (page.containsKey(field)) field: page[field],
          'live': false,
          'canStop': false,
          'state': 'saved',
          'lines': [
            for (final line in (page['lines'] as List).cast<OfficeSnapshot>())
              _line(line),
          ],
        };
        final next = page['before'] as int? ?? 0;
        if (next < 0 || cursor > 0 && next >= cursor) {
          throw const FormatException('office cursor');
        }
        cursor = next;
      } while (cursor != 0);
      if (pages.isEmpty) continue;
      await check();
      await db.transaction(() async {
        await db.customStatement(
          'DELETE FROM lp_office_history WHERE pair=? AND topic=?',
          [pair, key],
        );
        for (final item in pages.entries) {
          await _save(key, item.key, revision!, item.value);
        }
      });
    }
    if (incomplete) throw const FormatException('office update in progress');
  }
}
