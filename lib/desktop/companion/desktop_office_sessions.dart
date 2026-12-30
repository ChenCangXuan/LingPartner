import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../executors/work_tool_port.dart';
import '../executors/codex_work_port.dart';
import 'desktop_tool_policy.dart';
import '../local_rpc_types.dart';
import '../workspaces/workspace_root_registry.dart';

part 'desktop_office_originals.dart';

typedef OpenOfficeTool = Future<WorkToolPort> Function(
  DesktopWorkspaceGrantRecord root,
  RpcValues settings,
  bool Function() current,
);

/// Owned by the open desktop store. Each mutation is reserved before any
/// external effect. A pending receipt survives restarts without being retried.
final class DesktopOfficeSessions {
  DesktopOfficeSessions(
    this.db, {
    required this.open,
    required this.rootFor,
    this.capture,
    this.checkSource,
    this.paused,
  }) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS office_threads(
        id TEXT PRIMARY KEY, root TEXT NOT NULL, revision INTEGER NOT NULL,
        updated INTEGER NOT NULL, item TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS office_recent ON office_threads(root,updated);
      CREATE TABLE IF NOT EXISTS office_originals(
        thread TEXT NOT NULL, line INTEGER NOT NULL, message TEXT NOT NULL,
        name TEXT NOT NULL, digest TEXT NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY(thread,line,message,name));
      CREATE TABLE IF NOT EXISTS office_operations(
        id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, thread TEXT NOT NULL,
        result TEXT);
    ''');
    for (final r in db.select('SELECT item FROM office_threads')) {
      final item = _decode(r['item']);
      if (const {
        'starting',
        'running',
        'submitted',
        'waiting',
        'sending',
        'stopping',
      }.contains(item['state'])) {
        _save({...item, 'state': 'unknown', 'notice': '电脑已重新启动，请先核实原工具的结果。'});
      }
    }
  }
  final Database db;
  late final policy = DesktopToolPolicy(db);
  final bool Function()? paused;
  final Future<String> Function(
    DesktopWorkspaceGrantRecord root,
    DesktopProvider key,
  )?
  checkSource;

  int active(DesktopProvider key, String? root) => _ports.entries.where((
    entry,
  ) {
    final port = entry.value;
    if (!port.running &&
        port.requests.isEmpty &&
        !_inFlight.contains(entry.key)) {
      return false;
    }
    final row = _row(entry.key);
    return row['provider'] == key.name && (root == null || row['root'] == root);
  }).length;

  void _require(RpcValues row) {
    if (_closed) throw LocalRpcError.unavailable;
    if (paused?.call() == true) throw const WorkToolFailure('电脑已暂停接收新工作。');
    policy.require(
      row['provider'] as String,
      row['root'] as String,
      writable: row['writable'] == true,
    );
  }

  Future<void> _check(
    DesktopWorkspaceGrantRecord root,
    RpcValues row,
    WorkToolPort? tool,
  ) async {
    _require(row);
    if (checkSource != null) {
      final revision = await checkSource!(
        root,
        DesktopProvider.parse(row['provider']),
      );
      if (row['programRevision'] != null &&
          revision != row['programRevision']) {
        throw const WorkToolFailure('原工具或工作区对应关系已变化，请重新核实。');
      }
      row['programRevision'] = revision;
    }
    if (tool is CodexWorkPort) {
      final account = await tool.accountBinding();
      if (account == null ||
          (row['account'] != null && row['account'] != account)) {
        throw const WorkToolFailure('无法核对原 Codex 账号，请在电脑上检查登录状态。');
      }
      row['account'] = account;
    }
    _require(row);
  }

  /// Recheck the exact submitted version before approving a delivery.
  Future<void> verifyLeadWork(String id, int revision) async {
    final row = _row(_id(id));
    final port = _ports[id];
    if (port == null ||
        !port.connected ||
        row['external'] != port.sessionId ||
        row['revision'] != revision ||
        _inFlight.contains(id)) {
      throw LocalRpcError.conflict;
    }
    final root = await _verify(row);
    await _check(root, row, port);
    await _verify(row);
    _require(row);
    if (!identical(_ports[id], port) ||
        !port.connected ||
        port.running ||
        port.requests.isNotEmpty ||
        _row(id)['revision'] != revision ||
        _inFlight.contains(id)) {
      throw LocalRpcError.conflict;
    }
  }

  final OpenOfficeTool open;
  final Future<List<RpcValues>> Function(
    DesktopWorkspaceGrantRecord root,
    Set<String> paths,
  )?
  capture;
  final _capturing = <String, Future<void>>{};
  final Future<DesktopWorkspaceGrantRecord> Function(String id) rootFor;
  final _changes = StreamController<String>.broadcast();
  Stream<String> get threadChanges => _changes.stream;
  final _ports = <String, WorkToolPort>{};
  final _subscriptions = <String, StreamSubscription<void>>{};
  final _inFlight = <String>{};
  bool _closed = false;
  bool get busy =>
      _capturing.isNotEmpty ||
      _inFlight.isNotEmpty ||
      _ports.values.any((p) => p.running);

  static RpcValues _decode(Object? data) =>
      jsonDecode(data as String) as RpcValues;
  static String _hash(RpcValues data) {
    final keys = data.keys.toList()..sort();
    return sha256
        .convert(utf8.encode(jsonEncode({for (final k in keys) k: data[k]})))
        .toString();
  }

  static String _id(Object? v) {
    if (v is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(v)) {
      throw LocalRpcError.invalidParams;
    }
    return v;
  }

  RpcValues _save(RpcValues item) {
    final revision = (item['revision'] as int? ?? 0) + 1;
    final updated = DateTime.now().millisecondsSinceEpoch;
    final row = {...item, 'revision': revision, 'updated': updated};
    db.execute('INSERT OR REPLACE INTO office_threads VALUES(?,?,?,?,?)', [
      row['id'],
      row['root'],
      revision,
      updated,
      jsonEncode(row),
    ]);
    _changes.add(row['id'] as String);
    return row;
  }

  RpcValues _row(String id) {
    final rows = db.select('SELECT item FROM office_threads WHERE id=?', [id]);
    if (rows.isEmpty) {
      throw LocalRpcError.unavailable;
    }
    return _decode(rows.single['item']);
  }

  RpcValues _summary(RpcValues row) => {
    for (final key in const [
      'id',
      'root',
      'title',
      'provider',
      'model',
      'effort',
      'writable',
      'revision',
      'updated',
      'state',
      'external',
      'notice',
    ])
      if (row.containsKey(key)) key: row[key],
  };

  List<RpcValues> list(String root, {int offset = 0}) {
    if (offset < 0) {
      throw LocalRpcError.invalidParams;
    }
    return [
      for (final row in db.select(
        'SELECT item FROM office_threads WHERE root=? ORDER BY updated DESC,id LIMIT 40 OFFSET ?',
        [root, offset],
      ))
        _summary(_decode(row['item'])),
    ];
  }

  bool _accepted(String id) {
    if (db
        .select(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='lead_actions'",
        )
        .isEmpty){
      return false;
    }
    return db.select(
      'SELECT 1 FROM lead_actions WHERE thread=? AND accepted IS NOT NULL LIMIT 1',
      [id],
    ).isNotEmpty;
  }

  void _requireMutable(String id) {
    if (_accepted(id)) {
      throw const WorkToolFailure('此版本已验收，请另开会话继续工作。');
    }
  }

  bool _missingCodexIdentity(RpcValues row) =>
      checkSource != null &&
      row['provider'] == 'codex' &&
      (row['account'] is! String || (row['account'] as String).isEmpty);

  Future<RpcValues> read(String id, {int before = 0}) async {
    await _capturing[id];
    final row = _row(_id(id));
    await _verify(row);
    final lines = (row['lines'] as List?) ?? const [];
    final end = before == 0 ? lines.length : before;
    if (end < 0 || end > lines.length) {
      throw LocalRpcError.invalidParams;
    }
    int begin = end, bytes = 0;
    while (begin > 0 && end - begin < 60) {
      bytes += utf8.encode(jsonEncode(lines[begin - 1])).length;
      if (bytes > 140000 && begin < end) {
        break;
      }
      begin--;
    }
    return {
      ...(Map<String, Object?>.of(row)..remove('account')),
      if (_accepted(id)) 'accepted': true,
      if (_missingCodexIdentity(row)) 'resumeBlocked': '旧会话缺少原账号记录，请在原工具中继续。',
      'lines': [
        for (int i = begin; i < end; i++)
          _withOriginals(id, i, lines[i] as RpcValues),
      ],
      'before': begin,
      'live': _ports[id]?.connected == true,
    };
  }

  Future<RpcValues> original(
    String id,
    String name,
    String digest,
    String root,
  ) async {
    final row = _row(_id(id));
    if (row['root'] != root) {
      throw LocalRpcError.denied;
    }
    await _verify(row);
    final result = db.select(
      'SELECT payload FROM office_originals WHERE thread=? AND name=? AND digest=? LIMIT 1',
      [id, name, digest],
    );
    if (result.isEmpty) {
      throw const WorkToolFailure('没有找到这次回复对应的原件。');
    }
    return {'name': name, 'digest': digest, 'data': result.single['payload']};
  }

  Future<DesktopWorkspaceGrantRecord> _verify(RpcValues row) async {
    final root = await rootFor(row['root'] as String);
    if (root.rootId != row['root'] || root.identityDigest != row['identity']) {
      throw const WorkToolFailure('目录已变化，请重新选择。');
    }
    return root;
  }

  RpcValues receipt(String operation) {
    final r = db.select(
      'SELECT thread,result FROM office_operations WHERE id=?',
      [_id(operation)],
    );
    if (r.isEmpty) {
      return {'state': 'absent'};
    }
    final result = r.single['result'];
    return result == null
        ? {
            'state': _inFlight.contains(r.single['thread'])
                ? 'pending'
                : 'unknown',
            'id': r.single['thread'],
            'operation': operation,
            if (_inFlight.contains(r.single['thread']))
              'notice': '电脑仍在处理原请求，请稍后查询。',
          }
        : _decode(result);
  }

  void _snapshot(
    String id,
    WorkToolPort tool, {
    bool freshTurn = true,
    bool acceptedPrompt = false,
  }) {
    if (_closed || !identical(_ports[id], tool)) {
      return;
    }
    final row = _row(id);
    final lines = [
      for (final line in tool.lines)
        {'role': line.speaker.name, 'text': line.text},
    ];
    final last = tool.lines.lastOrNull?.speaker;
    final state = !tool.connected
        ? 'unknown'
        : tool.requests.isNotEmpty
        ? 'waiting'
        : tool.running
        ? 'running'
        : last == WorkToolSpeaker.failure
        ? 'failed'
        : last == WorkToolSpeaker.assistant
        ? 'answered'
        : row['provider'] == 'dsh' &&
              (acceptedPrompt || row['state'] == 'submitted') &&
              (last == null || last == WorkToolSpeaker.user)
        ? 'submitted'
        : 'unknown';
    final questions = [
      for (final ask in tool.requests)
        {
          'id': ask.id,
          'title': ask.title,
          'kind': ask.kind.name,
          'description': ask.description,
          'options': [
            for (final option in ask.options)
              {'id': option.id, 'label': option.label},
          ],
          'acceptsText': ask.acceptsText,
        },
    ];
    if (row['state'] == state &&
        jsonEncode(row['lines']) == jsonEncode(lines) &&
        jsonEncode(row['questions']) == jsonEncode(questions)) {
      return;
    }
    _save({
      ...row,
      'state': state,
      'lines': lines,
      'questions': questions,
      'canStop': tool.canInterrupt,
      'notice': null,
    });
    if (freshTurn &&
        capture != null &&
        state == 'answered' &&
        row['writable'] == true &&
        lines.isNotEmpty &&
        tool is WorkToolOutputs) {
      final paths = (tool as WorkToolOutputs).changedFiles;
      if (paths.isEmpty) {
        return;
      }
      final pending = _collect(
        id,
        row,
        lines.length - 1,
        lines.last,
        Set.of(paths),
      );
      _capturing[id] = pending;
      unawaited(
        pending.whenComplete(() {
          if (identical(_capturing[id], pending)) {
            _capturing.remove(id);
          }
        }),
      );
    }
  }

  Future<RpcValues> act(
    RpcValues input,
    Future<void> Function() recheck,
  ) async {
    final operation = _id(input['operation']);
    final hash = _hash(input);
    final known = db.select(
      'SELECT fingerprint FROM office_operations WHERE id=?',
      [operation],
    );
    if (known.isNotEmpty) {
      if (known.single['fingerprint'] != hash) {
        throw const WorkToolFailure('操作内容已变化，请核实原请求。');
      }
      await recheck();
      return receipt(operation);
    }
    final action = input['action'];
    final starting = action == 'start';
    final resuming = action == 'resume';
    final id = starting ? const Uuid().v4() : _id(input['id']);
    await _capturing[id];
    if (!starting && action != 'stop') _requireMutable(id);
    final text = input['text'];
    if ((starting || action == 'send') &&
        (text is! String || text.trim().isEmpty || text.length > 32000)) {
      throw LocalRpcError.invalidParams;
    }
    final RpcValues row;
    if (starting) {
      final key = DesktopProvider.parse(input['provider']);
      final agy = key == DesktopProvider.agy;
      if (key == DesktopProvider.dsh &&
          (checkSource == null ||
              input['writable'] != true ||
              input['option'] is! String ||
              input['model'] != null ||
              input['effort'] != null)) {
        throw const WorkToolFailure('请核对 DSH 主机、工作区和控制授权。');
      }
      if (agy &&
          (input['model'] != null ||
              input['effort'] != null ||
              input['writable'] != true ||
              input['option'] is! String ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(input['option'] as String))) {
        throw const WorkToolFailure('请确认使用电脑上已安装的 Antigravity 和本机账号权限。');
      }
      if (input['writable'] is! bool ||
          (input['model'] == null) != (input['effort'] == null) ||
          input['model'] != null &&
              (input['model'] is! String ||
                  input['effort'] is! String ||
                  input['writable'] == true)) {
        throw const WorkToolFailure('这组工具、模型和写入范围无法一起使用。');
      }
      row = {
        'id': id,
        'root': _id(input['root']),
        'identity': input['identity'],
        'title': String.fromCharCodes((text as String).trim().runes.take(72)),
        'provider': input['provider'],
        if (input['option'] != null) 'programRevision': input['option'],
        'model': input['model'],
        'effort': input['effort'],
        'writable': input['writable'],
        'revision': 0,
        'state': 'starting',
        'lines': <Object?>[],
      };
    } else {
      row = _row(id);
      for (final key in [
        'provider',
        'identity',
        'root',
        'writable',
        'model',
        'effort',
      ]) {
        if (input.containsKey(key) && input[key] != row[key]) {
          throw const WorkToolFailure('不能修改原会话的工具、目录或授权。');
        }
      }
      if ((action == 'send' || action == 'answer') &&
          const {
            'unknown',
            'starting',
            'sending',
            'submitted',
            'stopping',
          }.contains(row['state'])) {
        throw const WorkToolFailure('上一项操作结果尚未确认，请先核实原会话。');
      }
      if (input['revision'] != row['revision'] ||
          input['external'] != row['external']) {
        throw const WorkToolFailure('会话已有更新，请查看最新一轮。');
      }
      if (!const {'send', 'stop', 'answer', 'resume'}.contains(action)) {
        throw LocalRpcError.invalidParams;
      }
    }
    if (resuming) {
      if (_missingCodexIdentity(row)) {
        throw const WorkToolFailure('旧会话没有可核对的 Codex 账号记录，请在原工具中继续。');
      }
      if (_ports[id]?.connected == true ||
          row['external'] is! String ||
          (row['external'] as String).isEmpty) {
        throw const WorkToolFailure('请刷新并核实原工具的连接状态。');
      }
      if (row['model'] != null || row['effort'] != null) {
        throw const WorkToolFailure('原会话指定了模型和思考强度，请在原工具中继续。');
      }
    }
    final root = await _verify(row);
    if (action != 'stop') {
      await _check(root, row, resuming ? null : _ports[id]);
      await _verify(row);
    }
    await recheck();
    if (action != 'stop') _require(row);
    if (_closed) {
      throw LocalRpcError.unavailable;
    }
    final raced = db.select(
      'SELECT fingerprint FROM office_operations WHERE id=?',
      [operation],
    );
    if (raced.isNotEmpty) {
      if (raced.single['fingerprint'] != hash) {
        throw LocalRpcError.invalidParams;
      }
      return receipt(operation);
    }
    if (!starting && _row(id)['revision'] != row['revision']) {
      throw const WorkToolFailure('请先刷新会话。');
    }
    if (!starting && action != 'stop') _requireMutable(id);
    if (!_inFlight.add(id)) {
      throw const WorkToolFailure('正在处理上一项操作，请稍后核实。');
    }
    var reserved = false;
    var attempted = false;
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          'INSERT INTO office_operations(id,fingerprint,thread) VALUES(?,?,?)',
          [operation, hash, id],
        );
        if (starting) {
          _save(row);
        }
        db.execute('COMMIT');
        reserved = true;
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      WorkToolPort? tool = _ports[id];
      if (starting || resuming) {
        attempted = starting;
        if (resuming) {
          await _subscriptions.remove(id)?.cancel();
          await _ports.remove(id)?.close();
          await recheck();
          await _verify(row);
        }
        _require(row);
        final port = await open(root, row, () => !_closed);
        try {
          if (!port.connected || port.sessionId.isEmpty || _closed) {
            throw const WorkToolFailure('未收到工具的会话确认。');
          }
          if (resuming) {
            if (port.sessionId != row['external'] ||
                port.running ||
                port.requests.isNotEmpty) {
              throw const WorkToolFailure('原工具仍在工作或身份有变化，请在电脑上核实。');
            }
            final old = (row['lines'] as List)
                .cast<RpcValues>()
                .where((e) => e['role'] == 'user')
                .toList();
            final users = port.lines
                .where((l) => l.speaker == WorkToolSpeaker.user)
                .toList();
            if (users.isEmpty ||
                users.length < old.length ||
                old.indexed.any(
                  (entry) => users[entry.$1].text != entry.$2['text'],
                )) {
              throw const WorkToolFailure('工具记录与本机会话不一致，保留原记录。');
            }
          }
          await _check(root, row, port);
          await _verify(row);
          await recheck();
          _require(row);
          if (_closed) throw LocalRpcError.unavailable;
        } catch (_) {
          await port.close();
          rethrow;
        }
        _save({
          ..._row(id),
          'account': ?row['account'],
          'programRevision': ?row['programRevision'],
          'external': port.sessionId,
          'state': 'sending',
        });
        tool = _ports[id] = port;
        _subscriptions[id] = port.changes.listen(
          (_) => _snapshot(id, port),
          onError: (Object _) {
            if (!_closed) {
              _save({..._row(id), 'state': 'unknown'});
            }
          },
          onDone: () {
            if (!_closed) {
              _snapshot(id, port);
            }
          },
        );
      }
      if (tool == null || !tool.connected) {
        throw const WorkToolFailure('原工具已断开，请先核实原会话。');
      }
      if (resuming) {
        // Rebind the verified thread only. Even an unknown last turn must
        // never be resubmitted or captured again as a new delivery.
        _snapshot(id, tool, freshTurn: false);
        return _complete(operation, {
          'operation': operation,
          'state': 'accepted',
          'id': id,
          'external': tool.sessionId,
        });
      }
      if (action != 'stop') {
        _require(row);
        _requireMutable(id);
      }
      if (starting || action == 'send') {
        if (tool.running || tool.requests.isNotEmpty) {
          throw const WorkToolFailure('这一轮还在进行，消息没有发送。');
        }
        attempted = true;
        await tool.send(text as String, operationId: operation);
      } else if (action == 'stop') {
        if (!tool.canInterrupt) {
          throw const WorkToolFailure('当前工具无法停止这一轮。');
        }
        attempted = true;
        await tool.interrupt();
      } else {
        final request = input['request'];
        final ask = tool.requests.where((q) => q.id == request).singleOrNull;
        if (ask == null || ask.kind.name != input['kind']) {
          throw const WorkToolFailure('原问题已变化。');
        }
        final option = input['option'];
        if ((option == null) == (text == null) ||
            (option != null && !ask.options.any((e) => e.id == option)) ||
            (text != null &&
                (!ask.acceptsText || text is! String || text.trim().isEmpty))) {
          throw LocalRpcError.invalidParams;
        }
        attempted = true;
        await tool.answer(
          ask.id,
          optionId: option as String?,
          text: text as String?,
        );
      }
      _snapshot(id, tool, acceptedPrompt: starting || action == 'send');
      return _complete(operation, {
        'operation': operation,
        'id': id,
        'external': tool.sessionId,
        'state': 'accepted',
      });
    } catch (error) {
      if (!reserved) {
        rethrow;
      }
      final notice = error is WorkToolFailure
          ? error.message
          : '没有收到工具确认，请先查原会话。';
      final state = attempted ? 'unknown' : 'rejected';
      if (attempted) {
        _save({..._row(id), 'state': state, 'notice': notice});
      }
      return _complete(operation, {
        'operation': operation,
        'state': state,
        'id': id,
        'notice': notice,
      });
    } finally {
      _inFlight.remove(id);
    }
  }

  RpcValues _complete(String operation, RpcValues result) {
    db.execute('UPDATE office_operations SET result=? WHERE id=?', [
      jsonEncode(result),
      operation,
    ]);
    return result;
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await Future.wait(_capturing.values.toList());
    for (final s in _subscriptions.values) {
      await s.cancel();
    }
    for (final p in _ports.values) {
      await p.close();
    }
    _ports.clear();
    await _changes.close();
    db.dispose();
  }
}
