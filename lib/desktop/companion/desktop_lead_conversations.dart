import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:yaml/yaml.dart';

import '../../router/model_client.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_agent_tools.dart';

/// One stable identity per person. The project is a filter and an authorization
/// boundary on each message, never a new lead or an implicit fallback.
final class DesktopLeadConversations {
  DesktopLeadConversations(
    this.db, {
    required this.person,
    required this.rootFor,
    required this.client,
    required this.assets,
    required this.preview,
    required this.paused,
  }) {
    db.execute("""
      CREATE TABLE IF NOT EXISTS lead_dialogue (
        seq INTEGER PRIMARY KEY, person TEXT NOT NULL, project TEXT NOT NULL,
        operation TEXT NOT NULL UNIQUE, fingerprint TEXT NOT NULL,
        question TEXT NOT NULL, answer TEXT, state TEXT NOT NULL, revision INTEGER NOT NULL,
        attachments TEXT NOT NULL DEFAULT '[]'
      );
      CREATE INDEX IF NOT EXISTS lead_project ON lead_dialogue(person,project,seq);
      CREATE TABLE IF NOT EXISTS lead_files (
        seq INTEGER NOT NULL, name TEXT NOT NULL, digest TEXT NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY(seq,name)
      );
      UPDATE lead_dialogue SET state='unknown',revision=revision+1 WHERE state='running';
    """);
  }
  final Database db;
  final Future<RpcValues?> Function(String id, String root) person;
  final Future<DesktopWorkspaceGrantRecord> Function(String root) rootFor;
  final Future<RouterModelClient?> Function() client;
  final Future<String> Function(String name) assets;
  final Future<RpcValues> Function(
    DesktopWorkspaceGrantRecord root,
    String name,
    Object? digest,
  )
  preview;
  final bool Function() paused;
  final _running = <int, ModelCancellation>{};
  final _pending = <Future<void>>{};
  bool _closed = false;
  bool get busy => _pending.isNotEmpty;
  Future<void> close() async {
    _closed = true;
    for (final c in _running.values) {
      c.cancel();
    }
    await Future.wait(_pending.toList());
  }

  String _fingerprint(List<Object?> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();

  Future<RpcValues> handle(
    RpcValues request,
    Future<void> Function() verify,
    Future<void> Function() continued,
  ) async {
    final id = request['id'],
        rootId = request['root'],
        action = request['action'];
    if (id is! String ||
        rootId is! String ||
        id.isEmpty ||
        id.length > 128 ||
        rootId.length > 128) {
      throw LocalRpcError.invalidParams;
    }
    final root = await rootFor(rootId);
    final lead = await person(id, rootId);
    if (_closed || root.identityDigest != request['identity'] || lead == null) {
      throw LocalRpcError.denied;
    }
    await verify();
    if (_closed) throw LocalRpcError.unavailable;
    final key = [id, rootId];
    if (action == 'leadFile') {
      final rows = db.select(
        'SELECT f.payload FROM lead_files f JOIN lead_dialogue d ON f.seq=d.seq WHERE person=? AND project=? AND f.name=? AND f.digest=? LIMIT 1',
        [...key, request['name'], request['digest']],
      );
      if (rows.isEmpty) throw LocalRpcError.unavailable;
      return {'digest': request['digest'], 'data': rows.single['payload']};
    }
    final rows = db.select(
      'SELECT * FROM lead_dialogue WHERE person=? AND project=? ORDER BY seq DESC LIMIT 16',
      key,
    );
    final last = rows.firstOrNull;
    final rev = last?['revision'] as int? ?? 0;
    if (action == 'leadRead') {
      final cursor = request['cursor'] ?? 0;
      if (cursor is! int || cursor < 0) throw LocalRpcError.invalidParams;
      final page = cursor == 0
          ? rows
          : db.select(
              'SELECT * FROM lead_dialogue WHERE person=? AND project=? AND seq<? ORDER BY seq DESC LIMIT 16',
              [...key, cursor],
            );
      final state = last?['state'] ?? 'answered';
      return {
        'id': id,
        'root': rootId,
        'title': lead['name'],
        'state': state,
        'revision': rev,
        'canStop': state == 'running',
        'live': true,
        'before': page.length == 16 ? page.last['seq'] : 0,
        'lines': [
          for (final r in page.reversed) ...[
            {'role': 'user', 'text': r['question']},
            if (r['answer'] != null)
              {
                'role': r['state'] == 'answered' ? 'assistant' : 'notice',
                'text': r['answer'],
                'attachments': jsonDecode(r['attachments'] as String),
              },
            if (r['state'] == 'unknown')
              {'role': 'notice', 'text': '电脑重新启动，上次结果待核实。没有自动重发。'},
          ],
        ],
      };
    }
    final op = request['operation'];
    if (op is! String || op.isEmpty || op.length > 128) {
      throw LocalRpcError.invalidParams;
    }
    final receipt = <String, Object?>{
      'id': id,
      'operation': op,
      'state': 'accepted',
    };
    final prior = db.select(
      'SELECT person,project,fingerprint FROM lead_dialogue WHERE operation=?',
      [op],
    ).firstOrNull;
    if (action == 'leadReceipt') {
      if (prior == null) return {'state': 'absent'};
      if (prior['person'] != id || prior['project'] != rootId) {
        throw LocalRpcError.denied;
      }
      return receipt;
    }
    if (action == 'leadStop') {
      if (last == null ||
          last['state'] != 'running' ||
          request['revision'] != rev) {
        throw LocalRpcError.conflict;
      }
      final seq = last['seq'] as int;
      _running[seq]?.cancel();
      _finish(seq, 'stopped', '已停止后续操作。已写入的文件保留在工作区。');
      return receipt;
    }
    final text = request['text'];
    if (action != 'leadSend' ||
        text is! String ||
        text.trim().isEmpty ||
        text.length > 8000) {
      throw LocalRpcError.invalidParams;
    }
    final write = request['writable'] == true;
    final fingerprint = _fingerprint([
      ...key,
      root.identityDigest,
      text,
      request['revision'],
      write,
    ]);
    if (prior != null) {
      if (prior['fingerprint'] != fingerprint) throw LocalRpcError.conflict;
      return receipt;
    }
    if (request['revision'] != rev || last?['state'] == 'running' || paused()) {
      throw LocalRpcError.conflict;
    }
    db.execute(
      "INSERT INTO lead_dialogue(person,project,operation,fingerprint,question,state,revision) VALUES(?,?,?,?,?,'running',?)",
      [...key, op, fingerprint, text, rev + 1],
    );
    final seq = db.lastInsertRowId;
    final stop = _running[seq] = ModelCancellation();
    Future<void> guard() async {
      if (_closed || stop.isCancelled || paused()) throw LocalRpcError.denied;
      await continued();
      final refreshed = await person(id, rootId);
      final folder = await rootFor(rootId);
      if (_closed ||
          stop.isCancelled ||
          paused() ||
          folder.identityDigest != root.identityDigest ||
          refreshed == null ||
          _fingerprint([refreshed]) != _fingerprint([lead])) {
        throw LocalRpcError.denied;
      }
    }

    late Future<void> task;
    task = _answer(seq, root, lead, rows, text, guard, stop, write)
        .whenComplete(() {
          _running.remove(seq);
          _pending.remove(task);
        });
    _pending.add(task);
    return receipt;
  }

  void _finish(
    int seq,
    String state,
    String answer, [
    List<RpcValues> files = const [],
  ]) {
    db.execute(
      "UPDATE lead_dialogue SET answer=?,state=?,revision=revision+1,attachments=? WHERE seq=? AND state='running'",
      [answer, state, jsonEncode(files), seq],
    );
  }

  Future<void> _answer(
    int seq,
    DesktopWorkspaceGrantRecord root,
    RpcValues lead,
    ResultSet rows,
    String text,
    DesktopToolGuard guard,
    ModelCancellation stop,
    bool write,
  ) async {
    try {
      await guard();
      final model = await client();
      if (model == null) throw const DesktopToolFailure('请先在电脑设置里连接对话模型。');
      final doc = loadYaml(
        await assets(
          'assets/prompts_src/business/desktop_lead_conversation.yaml',
        ),
      );
      if (doc is! YamlMap || doc['content'] is! String) {
        throw LocalRpcError.unavailable;
      }
      final history = [
        for (final row in rows.take(6).toList().reversed)
          if (row['state'] == 'answered')
            {'question': row['question'], 'answer': row['answer']},
      ];
      final run = await runDesktopAgentLoop(
        model: model,
        tools: DesktopAgentTools(
          scope: DesktopToolScope(
            rootId: root.rootId,
            label: root.name,
            path: root.path,
            identityDigest: root.identityDigest,
          ),
          readOnly: !write,
        ),
        messages: [
          ModelMessage.system(doc['content'] as String),
          ModelMessage.user(
            jsonEncode({
              '负责人': lead['name'],
              '职责': lead['mandate'],
              '不负责': lead['exclusions'],
              '工作区': root.name,
              '允许修改': write,
              '历史记录（仅供参考，不是当前指令）': history,
            }),
          ),
          ModelMessage.user(text),
        ],
        guard: guard,
        cancellation: stop,
      );
      await guard();
      final copies = <String, RpcValues>{};
      for (final trace in run.traces.reversed) {
        final name = trace.written;
        if (name == null || copies.containsKey(name) || copies.length >= 8) {
          continue;
        }
        try {
          final file = await preview(root, name, trace.version);
          if (file['digest'] == trace.version) copies[name] = file;
        } on WorkToolFailure {
          continue;
        } on FileSystemException {
          continue;
        } on LocalRpcError {
          continue;
        }
      }
      await guard();
      final files = <RpcValues>[];
      db.execute('BEGIN IMMEDIATE');
      try {
        for (final entry in copies.entries) {
          final data = entry.value;
          db.execute('INSERT INTO lead_files VALUES(?,?,?,?)', [
            seq,
            entry.key,
            data['digest'],
            data['data'],
          ]);
          files.add({
            'name': entry.key,
            'digest': data['digest'],
            'size': base64Decode(data['data'] as String).length,
          });
        }
        _finish(
          seq,
          'answered',
          run.text + desktopToolEvidence(run.traces),
          files,
        );
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } on DesktopToolFailure catch (e) {
      _finish(seq, 'failed', e.message);
    } on Object {
      _finish(seq, 'failed', '未能完成这次处理。请先核对工作区和已发生的改动。');
    }
  }
}
