part of 'desktop_lead_conversations.dart';

// Only durable authorization survives dispatch. Never retain the caller's
// short-lived RPC verifier, dialogue page, or a snapshot of the tool transcript.
final class _ReviewWatch {
  _ReviewWatch(
    this.seq,
    this.id,
    this.owner,
    this.root,
    this.persona,
    this.continued,
  );
  final int seq;
  final String id, owner, persona;
  final DesktopWorkspaceGrantRecord root;
  final DesktopToolGuard continued;
  Timer? timer;
  bool probing = false, dirty = false;
  int polls = 0;
}

extension _LeadReview on DesktopLeadConversations {
  RpcValues _parseRequest(Object? raw) {
    if (raw is! String || raw.length > 512) throw LocalRpcError.invalidParams;
    try {
      final cmd = jsonDecode(raw);
      if (cmd is! RpcValues ||
          !PartnerPersonaKeys.productionPersonas.contains(cmd['personaId'])) {
        throw LocalRpcError.invalidParams;
      }
      return cmd;
    } on FormatException {
      throw LocalRpcError.invalidParams;
    }
  }

  String? _reviewRequest(RpcValues? cmd) {
    if (cmd == null) return null;
    if (cmd.length != 2 || cmd['intent'] != 'review') {
      throw LocalRpcError.invalidParams;
    }
    return cmd['personaId'] as String;
  }

  String _scope() {
    final value = accountScope?.call();
    if (value == null || value.trim().isEmpty) throw LocalRpcError.denied;
    return _fingerprint([value]);
  }

  ({bool reportEnabled, String report}) _profile(RpcValues lead) {
    final mandate = lead['mandate'];
    if (mandate is! String || profileFor == null) {
      throw LocalRpcError.unavailable;
    }
    return profileFor!(mandate);
  }

  Future<String> _guidance(String operation) async {
    final doc = loadYaml(
      await assets('assets/prompts_src/business/desktop_lead_$operation.yaml'),
    );
    if (doc is! YamlMap ||
        doc['content'] is! String ||
        doc['module'] != 'business/desktop_lead_$operation' ||
        (doc['content'] as String).trim().isEmpty) {
      throw LocalRpcError.unavailable;
    }
    return doc['content'] as String;
  }

  Row _binding(int seq) =>
      db.select('SELECT * FROM lead_review WHERE seq=?', [seq]).single;

  void _manual(int seq, String note) {
    db.execute("UPDATE lead_review SET stage='manual',opinion=? WHERE seq=?", [
      note,
      seq,
    ]);
  }

  void _unwatch(String id) {
    _watches.remove(id)?.timer?.cancel();
  }

  void _fallBack() {
    _fallback = true;
    if (_closed) return;
    for (final watch in _watches.values) {
      _poll(watch);
    }
  }

  void _poll(_ReviewWatch watch) {
    watch.timer ??= Timer.periodic(const Duration(seconds: 5), (timer) {
      if (++watch.polls > 360) {
        // Leave the unclaimed review available to a new authorized refresh.
        _unwatch(watch.id);
        return;
      }
      _notifyReview(watch.id);
    });
  }

  void _observe(
    int seq,
    String id,
    String owner,
    DesktopWorkspaceGrantRecord root,
    String persona,
    DesktopToolGuard continued,
  ) {
    if (_closed ||
        _binding(seq)['stage'] != 'waiting' ||
        _accepted(id) != null) {
      return;
    }
    final watch = _watches.putIfAbsent(
      id,
      () => _ReviewWatch(seq, id, owner, root, persona, continued),
    );
    if (_changes == null || _fallback) _poll(watch);
    // Covers tools which emitted a terminal snapshot before act returned.
    _notifyReview(id);
  }

  void _notifyReview(String id) {
    final watch = _watches[id];
    if (_closed || watch == null) return;
    if (watch.probing) {
      watch.dirty = true;
      return;
    }
    watch.probing = true;
    late Future<void> probe;
    probe = _probe(watch).whenComplete(() {
      _pending.remove(probe);
      watch.probing = false;
      if (watch.dirty && identical(_watches[id], watch)) {
        watch.dirty = false;
        _notifyReview(id);
      }
    });
    _pending.add(probe);
  }

  Future<void> _probe(_ReviewWatch watch) async {
    final id = watch.id, seq = watch.seq;
    bool current() => !_closed && identical(_watches[id], watch);
    try {
      final binding = _binding(seq);
      if (binding['stage'] != 'waiting' || _accepted(id) != null) {
        _unwatch(id);
        return;
      }
      if (binding['scope'] != _scope() ||
          binding['partner'] != watch.persona ||
          paused()) {
        throw LocalRpcError.denied;
      }
      final item = await sessions!.read(id);
      if (!current()) return;
      if (item['live'] != true ||
          item['identity'] != watch.root.identityDigest ||
          item['root'] != watch.root.rootId ||
          item['id'] != id) {
        throw LocalRpcError.denied;
      }
      if (const {
        'running',
        'waiting',
        'starting',
        'submitted',
        'sending',
      }.contains(item['state'])) {
        return;
      }
      if (item['state'] != 'answered' || item['revision'] is! int) {
        throw LocalRpcError.conflict;
      }
      final lead = await person(watch.owner, watch.root.rootId);
      if (!current()) return;
      if (lead == null) throw LocalRpcError.denied;
      db.execute(
        "UPDATE lead_review SET stage='reviewing',opinion=NULL WHERE seq=? AND stage='waiting' AND NOT EXISTS (SELECT 1 FROM lead_actions WHERE thread=? AND accepted IS NOT NULL)",
        [seq, id],
      );
      _unwatch(id);
      if (db.updatedRows == 0) return;
      final stop = _running[seq] = ModelCancellation();
      try {
        await _review(
          seq,
          watch.owner,
          watch.root,
          lead,
          id,
          item['revision'] as int,
          watch.continued,
          stop,
        );
      } finally {
        _running.remove(seq);
      }
    } on Object {
      if (current()) {
        _unwatch(id);
        _manual(seq, '主控结果或授权无法确认，请核实原会话。');
      }
    }
  }

  void _scheduleReview(
    Map<int, RpcValues> cards,
    String persona,
    String owner,
    DesktopWorkspaceGrantRecord root,
    DesktopToolGuard continued,
  ) {
    for (final entry in cards.entries) {
      final card = entry.value;
      if (card['reviewState'] == 'waiting' && card['personaId'] == persona) {
        _observe(
          entry.key,
          card['id'] as String,
          owner,
          root,
          persona,
          continued,
        );
      }
    }
  }

  Future<void> _review(
    int seq,
    String owner,
    DesktopWorkspaceGrantRecord root,
    RpcValues lead,
    String id,
    int revision,
    DesktopToolGuard continued,
    ModelCancellation stop,
  ) async {
    var accepted = false;
    try {
      final binding = _binding(seq);
      final original = db.select(
        'SELECT d.*,a.ticket FROM lead_dialogue d JOIN lead_actions a ON d.seq=a.seq WHERE d.seq=? AND a.thread=? AND d.person=? AND d.project=? AND a.identity=?',
        [seq, id, owner, root.rootId, root.identityDigest],
      ).single;
      if (original['state'] != 'answered') throw LocalRpcError.conflict;
      final receipt = sessions!.receipt(original['ticket'] as String);
      if (receipt['id'] != id ||
          receipt['state'] != 'accepted' ||
          receipt['external'] is! String ||
          (receipt['external'] as String).isEmpty) {
        throw LocalRpcError.conflict;
      }
      Future<void> guard() async {
        void check() {
          if (_closed ||
              paused() ||
              stop.isCancelled ||
              _scope() != binding['scope'] ||
              _binding(seq)['stage'] != 'reviewing') {
            throw LocalRpcError.denied;
          }
        }

        check();
        await continued();
        await verifyTool!(id, revision);
        final personNow = await person(owner, root.rootId);
        final folder = await rootFor(root.rootId);
        if (personNow == null ||
            _fingerprint([personNow]) != _fingerprint([lead]) ||
            folder.identityDigest != root.identityDigest) {
          throw LocalRpcError.denied;
        }
        final item = await sessions!.read(id);
        if (item['id'] != id ||
            item['external'] != receipt['external'] ||
            item['revision'] != revision ||
            item['root'] != root.rootId ||
            item['identity'] != root.identityDigest ||
            item['live'] != true ||
            item['state'] != 'answered') {
          throw LocalRpcError.conflict;
        }
        if (_profile(personNow).reportEnabled != _profile(lead).reportEnabled) {
          throw LocalRpcError.denied;
        }
        check();
      }

      await guard();
      final item = await sessions!.read(id);
      final lines = (item['lines'] as List).cast<RpcValues>();
      final users = lines.where((line) => line['role'] == 'user');
      final last = lines.lastOrNull;
      if (item['before'] != 0 ||
          users.length != 1 ||
          users.single['text'] != binding['instruction'] ||
          last == null ||
          last['role'] != 'assistant' ||
          last['text'] is! String) {
        throw LocalRpcError.conflict;
      }
      final answer = (last['text'] as String).trim();
      if (answer.length < 12 || answer.length > 20000) {
        throw LocalRpcError.conflict;
      }
      final profile = _profile(lead);
      final model = await client();
      if (model == null) throw LocalRpcError.unavailable;
      final guidance = await _guidance('review');
      await guard();
      final reply = await model.complete(
        ModelRequest(
          messages: [
            ModelMessage.system(guidance),
            ModelMessage.user(
              jsonEncode({
                '负责人': lead['name'],
                '职责': lead['mandate'],
                '不负责': lead['exclusions'],
                '本件要求': original['question'],
                '允许修改': item['writable'],
                '主控最终答复': answer,
              }),
            ),
          ],
          beforeDispatch: guard,
          cancellation: stop,
        ),
      );
      if (reply.interrupted ||
          reply.wantsTools ||
          !const {'stop', 'end_turn'}.contains(reply.finishReason)) {
        throw LocalRpcError.conflict;
      }
      final result = jsonDecode(reply.content);
      if (result is! RpcValues ||
          result.length != 5 ||
          result['decision'] != 'pass' ||
          result['needsUser'] != false ||
          result['gaps'] is! List ||
          (result['gaps'] as List).isNotEmpty ||
          result['summary'] is! String ||
          result['evidence'] is! String) {
        throw LocalRpcError.conflict;
      }
      final summary = (result['summary'] as String).trim();
      final evidence = (result['evidence'] as String).trim();
      if (summary.isEmpty ||
          summary.length > 600 ||
          evidence.length < 12 ||
          !answer.contains(evidence)) {
        throw LocalRpcError.conflict;
      }
      await guard();
      final reporting = binding['reporting'] == 1 && profile.reportEnabled;
      final report = jsonEncode({
        '负责人': lead['name'],
        '交办': original['question'],
        '验收意见': summary,
        '交付依据': evidence,
        '汇报偏好': profile.report,
      });
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          'UPDATE lead_actions SET accepted=?,persona=?,report=? WHERE seq=?',
          [revision, binding['partner'], reporting ? report : null, seq],
        );
        db.execute('UPDATE lead_review SET opinion=? WHERE seq=?', [
          summary,
          seq,
        ]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      accepted = true;
      if (reporting) await _deliver(id, guard, stop);
    } on Object {
      if (!accepted) _manual(seq, '无法确认交付符合全部要求，请查看主控工作并人工验收。');
    } finally {
      if (accepted) {
        db.execute("UPDATE lead_review SET stage='accepted' WHERE seq=?", [
          seq,
        ]);
      }
    }
  }
}
