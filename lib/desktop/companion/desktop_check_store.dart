part of 'desktop_checks.dart';

/// 一条原话对应一次领取。双端共用同一份记录，断线重放只读结果。
final class _CheckStore {
  _CheckStore(this.db, this.scope, this.device);
  final PartnerDatabase db;
  final WorkScope scope;
  final String device;
  static const _table = 'desktop_check_turns';
  late final String owner = _hash([scope.account, scope.persona, device]);

  Future<void> prepare() => db.customStatement('''
CREATE TABLE IF NOT EXISTS $_table (
 owner TEXT NOT NULL, source TEXT NOT NULL, work_id TEXT NOT NULL,
 turn INTEGER NOT NULL, operation TEXT NOT NULL, fingerprint TEXT NOT NULL,
 spec TEXT NOT NULL, question TEXT NOT NULL, phase TEXT NOT NULL,
 session TEXT, verified INTEGER NOT NULL DEFAULT 0, reply TEXT, created INTEGER NOT NULL,
 PRIMARY KEY(owner,work_id,turn), UNIQUE(owner,operation)
)''');

  Future<RpcValues?> _find(String sql, String arg) async {
    final row = await db
        .customSelect(
          'SELECT * FROM $_table WHERE owner=? AND $sql=? ORDER BY turn DESC LIMIT 1',
          variables: [Variable<String>(owner), Variable<String>(arg)],
        )
        .getSingleOrNull();
    return row?.data;
  }

  Future<RpcValues?> latest(String workId) => _find('work_id', workId);
  Future<RpcValues?> receipt(String op) => _find('operation', op);

  Future<RpcValues?> earlier(String id, int before) async =>
      (await db
              .customSelect(
                'SELECT * FROM $_table WHERE owner=? AND work_id=? AND turn=?',
                variables: [
                  Variable<String>(owner),
                  Variable<String>(id),
                  Variable<int>(before - 1),
                ],
              )
              .getSingleOrNull())
          ?.data;

  Future<List<RpcValues>> recent(String source, String? before) async {
    final rows = await db
        .customSelect(
          'SELECT a.* FROM $_table f JOIN $_table a USING(owner,work_id) '
          'WHERE f.owner=? AND f.source=? AND f.turn=1 AND a.turn='
          '(SELECT MAX(turn) FROM $_table b WHERE b.owner=f.owner AND b.work_id=f.work_id) '
          'AND (? IS NULL OR f.rowid < (SELECT rowid FROM $_table WHERE owner=f.owner AND work_id=? AND source=f.source AND turn=1)) '
          'ORDER BY f.rowid DESC LIMIT 40',
          variables: [
            Variable<String>(owner),
            Variable<String>(source),
            Variable<String>(before),
            Variable<String>(before),
          ],
        )
        .get();
    return [for (final row in rows) row.data];
  }

  // 手机需要另行同意本件使用约定。仅接受本配对、本人、同一目录授权下
  // 由明确操作写下的约定。项目名相同或文件夹同名均不能成为授权依据。
  Future<bool> applicable(String practice, RpcValues row) async {
    final spec = _spec(row);
    if (spec['shareRules'] != true) return false;
    final refs = await db
        .customSelect(
          'SELECT c.spec FROM ${LeadDomainSchema.practiceEvidence} e '
          'JOIN $_table c ON c.work_id=e.matter_ref AND c.turn=1 '
          'WHERE e.account_key=? AND e.persona_key=? AND e.practice_id=? '
          'AND e.invalidated_at IS NULL AND e.source_ref IN (?,?) AND c.owner=? AND c.source=? LIMIT 4',
          variables: [
            for (final key in [
              scope.account,
              scope.persona,
              practice,
              DesktopPracticeAccess.manual,
              DesktopPracticeAccess.adopted,
              owner,
              row['source'] as String,
            ])
              Variable<String>(key),
          ],
        )
        .get();
    return refs.any((record) {
      final origin = _spec(record.data);
      return [
        'workspace',
        'leadId',
        'rootId',
        'service',
      ].every((k) => origin[k] == spec[k]);
    });
  }

  Future<void> accept(
    String source,
    String op,
    String fingerprint,
    RpcValues spec,
    int turn,
    String question,
  ) => db.customStatement(
    'INSERT INTO $_table(owner,source,work_id,turn,operation,fingerprint,spec,question,phase,created) '
    'VALUES(?,?,?,?,?,?,?,?,?,?)',
    [
      owner,
      source,
      spec['workId'],
      turn,
      op,
      fingerprint,
      jsonEncode(spec),
      question,
      'running',
      TestableClock.now().millisecondsSinceEpoch,
    ],
  );

  Future<void> bind(
    RpcValues row,
    String session,
    RpcValues spec,
  ) => db.transaction(() async {
    final key = (scope: scope, workId: row['work_id'] as String);
    final src = (
      account: scope.account,
      provider: 'codex',
      device: device,
      service: spec['service'] as String,
    );
    final links = WorkLinks(db, scope);
    final bound = await links.forSession(src, session);
    if (bound.any((existing) => existing != key)) throw LocalRpcError.conflict;
    if (bound.isEmpty) {
      await links.attach([
        WorkLink(key, src, session, 'desktop/check/${_link(key.workId)}'),
      ]);
    }
    await db.customStatement(
      'UPDATE $_table SET session=?, spec=? WHERE owner=? AND operation=? AND phase=?',
      [session, jsonEncode(spec), owner, row['operation'], 'running'],
    );
  });

  Future<void> settle(
    RpcValues row,
    String phase,
    String reply,
  ) => db.customStatement(
    'UPDATE $_table SET phase=?, reply=?, verified=? WHERE owner=? AND operation=? AND phase=?',
    [
      phase,
      reply,
      phase == 'answered' ? 1 : 0,
      owner,
      row['operation'],
      'running',
    ],
  );

  Future<RpcValues> chunk(
    String workId,
    String? source,
    Object? turn,
    Object? offset,
  ) async {
    if (turn is! int || turn < 1 || offset is! int || offset < 0) {
      throw LocalRpcError.invalidParams;
    }
    final data = await db
        .customSelect(
          'SELECT source,reply FROM $_table WHERE owner=? AND work_id=? AND turn=? AND phase=?',
          variables: [
            Variable<String>(owner),
            Variable<String>(workId),
            Variable<int>(turn),
            Variable<String>('answered'),
          ],
        )
        .getSingleOrNull();
    if (data == null ||
        (source != null && data.read<String>('source') != source)) {
      throw LocalRpcError.denied;
    }
    final reply = data.read<String>('reply');
    if (offset >= reply.length ||
        (reply.codeUnitAt(offset) & 0xfc00) == 0xdc00) {
      throw LocalRpcError.invalidParams;
    }
    var end = (offset + 8000).clamp(0, reply.length);
    if ((reply.codeUnitAt(end - 1) & 0xfc00) == 0xd800) end--;
    return {
      'workId': workId,
      'turn': turn,
      'offset': offset,
      'text': reply.substring(offset, end),
      'length': reply.length,
    };
  }

  Future<List<RpcValues>> lines(
    String workId, {
    int? before,
    bool answeredOnly = false,
  }) async {
    final filter = answeredOnly ? "AND phase='answered'" : "";
    final rows = await db
        .customSelect(
          'SELECT turn,question,phase,reply FROM $_table WHERE owner=? AND work_id=? '
          'AND turn<? $filter ORDER BY turn DESC LIMIT 5',
          variables: [
            Variable<String>(owner),
            Variable<String>(workId),
            Variable<int>(before ?? 2147483647),
          ],
        )
        .get();
    final lines = <RpcValues>[];
    var bytes = 0;
    for (final item in rows) {
      final row = item.data;
      final reply = row['reply'] as String?;
      final more =
          reply != null &&
          row['phase'] == 'answered' &&
          utf8.encode(jsonEncode(reply)).length > 26500;
      final pair = <RpcValues>[
        {'role': 'user', 'text': row['question']},
        if (row['reply'] != null)
          {
            'role': row['phase'] == 'answered' ? 'assistant' : 'notice',
            'text': more ? String.fromCharCodes(reply.runes.take(3800)) : reply,
            if (more) ...{'length': reply.length, 'turn': row['turn']},
          },
      ];
      bytes += utf8.encode(jsonEncode(pair)).length;
      if (bytes > 46000 && lines.isNotEmpty) break;
      lines.insertAll(0, pair);
    }
    return lines;
  }
}

RpcValues _spec(RpcValues row) =>
    jsonDecode(row['spec'] as String) as RpcValues;
String _hash(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
String _link(String id) => 'check_${_hash(id)}';
