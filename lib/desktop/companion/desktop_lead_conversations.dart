import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';
import 'package:yaml/yaml.dart';

import '../../core/partner/persona_keys.dart';
import '../../partner/persona_prompt.dart';
import '../../router/model_client.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_agent_tools.dart';
import 'desktop_chat_service.dart';
import 'desktop_office_sessions.dart';

part 'desktop_lead_work.dart';
part 'desktop_lead_review.dart';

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
    this.sessions,
    Stream<String>? threadChanges,
    this.chatFor,
    this.accountScope,
    this.verifyTool,
    this.profileFor,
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
      CREATE TABLE IF NOT EXISTS lead_actions (
        seq INTEGER PRIMARY KEY, identity TEXT NOT NULL, intent TEXT NOT NULL,
        ticket TEXT NOT NULL UNIQUE, thread TEXT, accepted INTEGER, persona TEXT,
        report TEXT, message TEXT
      );
      CREATE UNIQUE INDEX IF NOT EXISTS lead_delegation ON lead_actions(thread)
        WHERE intent='delegate';
      CREATE UNIQUE INDEX IF NOT EXISTS lead_acceptance ON lead_actions(thread)
        WHERE accepted IS NOT NULL;
      CREATE TABLE IF NOT EXISTS lead_review (
        seq INTEGER PRIMARY KEY, scope TEXT NOT NULL, partner TEXT NOT NULL,
        reporting INTEGER NOT NULL, stage TEXT NOT NULL, instruction TEXT,
        opinion TEXT
      );
      UPDATE lead_review SET stage='accepted' WHERE stage='reviewing'
        AND seq IN (SELECT seq FROM lead_actions WHERE accepted IS NOT NULL);
      UPDATE lead_review SET stage='manual', opinion='上次验收中断，请人工核实，不会自动重试。'
        WHERE stage='reviewing';
      UPDATE lead_review SET opinion='电脑已重启，请刷新确认原主控和授权。'
        WHERE stage='waiting';
      UPDATE lead_dialogue SET state='unknown',revision=revision+1 WHERE state='running';
    """);
    _changes = threadChanges?.listen(
      _notifyReview,
      onError: (Object _) => _fallBack(),
      onDone: _fallBack,
    );
  }
  final _watches = <String, _ReviewWatch>{};
  StreamSubscription<String>? _changes;
  bool _fallback = false;
  final Database db;
  final DesktopOfficeSessions? sessions;
  final String Function()? accountScope;
  final Future<void> Function(String id, int revision)? verifyTool;
  final ({bool reportEnabled, String report}) Function(String mandate)?
  profileFor;
  final DesktopChatService? Function(String persona)? chatFor;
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
    for (final watch in _watches.values) {
      watch.timer?.cancel();
    }
    _watches.clear();
    for (final c in _running.values) {
      c.cancel();
    }
    await _changes?.cancel();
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
      final raw = request['request'];
      final cmd = raw == null ? null : _parseRequest(raw);
      if (cmd?['intent'] == 'reply') {
        return _readReply(cmd!, id, root, lead, verify, continued);
      }
      final cursor = request['cursor'] ?? 0;
      if (cursor is! int || cursor < 0) throw LocalRpcError.invalidParams;
      final page = cursor == 0
          ? rows
          : db.select(
              'SELECT * FROM lead_dialogue WHERE person=? AND project=? AND seq<? ORDER BY seq DESC LIMIT 16',
              [...key, cursor],
            );
      final state = last?['state'] ?? 'answered';
      final reviewer = _reviewRequest(cmd);
      final cards = await _cards(page, root);
      await verify();
      if (_closed ||
          await person(id, rootId) == null ||
          (await rootFor(rootId)).identityDigest != root.identityDigest) {
        throw LocalRpcError.denied;
      }
      if (reviewer != null && !paused() && state != 'running') {
        _scheduleReview(cards, reviewer, id, root, continued);
      }
      return {
        'id': id,
        'root': rootId,
        'title': lead['name'],
        'state': state,
        'revision': rev,
        'canStop': state == 'running' && !_hasAction(last?['seq']),
        'works': cards.values.toList(),
        'live': true,
        'before': page.length == 16 ? page.last['seq'] : 0,
        'lines': [
          for (final r in page.reversed) ...[
            {'role': 'user', 'text': r['question']},
            if (r['answer'] != null)
              {
                'role': r['state'] == 'answered' ? 'assistant' : 'notice',
                'text': r['answer'],
                if (cards[r['seq']] case final RpcValues card)
                  'workId': card['id'],
                'attachments': jsonDecode(r['attachments'] as String),
              },
            if (r['state'] == 'unknown')
              {
                'role': 'notice',
                'text': '电脑重新启动，上次结果待核实。没有自动重发。',
                if (cards[r['seq']] case final RpcValues card)
                  'workId': card['id'],
              },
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
          _hasAction(last['seq']) ||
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
    final command = _command(request);
    final scope = command == null ? null : _scope();
    final write = request['writable'] == true;
    final fingerprint = _fingerprint([
      ...key,
      root.identityDigest,
      text,
      request['revision'],
      write,
      if (command != null) ...[
        command,
        scope,
        request['provider'],
        request['model'],
        request['effort'],
        request['option'],
      ],
    ]);
    if (prior != null) {
      if (prior['fingerprint'] != fingerprint) throw LocalRpcError.conflict;
      return receipt;
    }
    if (request['revision'] != rev || last?['state'] == 'running' || paused()) {
      throw LocalRpcError.conflict;
    }
    final ticket = command == null ? null : const Uuid().v4();
    db.execute('BEGIN IMMEDIATE');
    final int seq;
    try {
      db.execute(
        "INSERT INTO lead_dialogue(person,project,operation,fingerprint,question,state,revision) VALUES(?,?,?,?,?,'running',?)",
        [...key, op, fingerprint, text, rev + 1],
      );
      seq = db.lastInsertRowId;
      if (command != null) {
        db.execute(
          'INSERT INTO lead_actions(seq,identity,intent,ticket,thread) VALUES(?,?,?,?,?)',
          [
            seq,
            root.identityDigest,
            command['intent'],
            ticket,
            command['workId'],
          ],
        );
        if (command['intent'] == 'delegate') {
          db.execute(
            'INSERT INTO lead_review(seq,scope,partner,reporting,stage) VALUES(?,?,?,?,?)',
            [
              seq,
              scope,
              command['personaId'],
              _profile(lead).reportEnabled ? 1 : 0,
              command['autoAccept'] == true ? 'waiting' : 'manual',
            ],
          );
        }
      }
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
    final stop = _running[seq] = ModelCancellation();
    Future<void> guard() async {
      if (_closed || stop.isCancelled || paused()) throw LocalRpcError.denied;
      await continued();
      final refreshed = await person(id, rootId);
      final folder = await rootFor(rootId);
      if (_closed ||
          stop.isCancelled ||
          paused() ||
          (scope != null && _scope() != scope) ||
          folder.identityDigest != root.identityDigest ||
          refreshed == null ||
          _fingerprint([refreshed]) != _fingerprint([lead])) {
        throw LocalRpcError.denied;
      }
    }

    late Future<void> task;
    task =
        (command == null
                ? _answer(seq, root, lead, rows, text, guard, stop, write)
                : _work(
                    seq,
                    root,
                    lead,
                    request,
                    command,
                    ticket!,
                    continued,
                    guard,
                    stop,
                  ))
            .whenComplete(() {
              if (identical(_running[seq], stop)) _running.remove(seq);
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
