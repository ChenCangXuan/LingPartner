part of 'desktop_lead_conversations.dart';

extension _LeadWork on DesktopLeadConversations {
  RpcValues? _command(RpcValues request) {
    final raw = request['request'];
    if (raw == null) {
      if (request.containsKey('provider') ||
          request.containsKey('kind') ||
          request.containsKey('intent')) {
        throw LocalRpcError.invalidParams;
      }
      return null;
    }
    if (raw is! String || raw.length > 512) throw LocalRpcError.invalidParams;
    final cmd = _parseRequest(raw);
    final intent = cmd['intent'];
    if (intent == 'delegate') {
      if (cmd.keys.any(
            (k) => !const {'intent', 'personaId', 'autoAccept'}.contains(k),
          ) ||
          (cmd.containsKey('autoAccept') && cmd['autoAccept'] is! bool) ||
          request['provider'] is! String ||
          request['writable'] is! bool) {
        throw LocalRpcError.invalidParams;
      }
    } else if (!const {'accept', 'rework', 'report'}.contains(intent) ||
        cmd.length != 4 ||
        cmd['workId'] is! String ||
        cmd['workRevision'] is! int ||
        request.containsKey('provider')) {
      throw LocalRpcError.invalidParams;
    }
    if (profileFor == null ||
        (intent != 'report' && (sessions == null || verifyTool == null))) {
      throw LocalRpcError.unavailable;
    }
    return cmd;
  }

  bool _hasAction(Object? seq) =>
      db.select('SELECT 1 FROM lead_actions WHERE seq=?', [seq]).isNotEmpty;

  // Reconcile an interrupted handoff by receipt only. Never replay start.
  String? _thread(Row action) {
    final saved = action['thread'];
    if (saved is String) return saved;
    final id = sessions?.receipt(action['ticket'] as String)['id'];
    if (id is! String) return null;
    db.execute('UPDATE lead_actions SET thread=? WHERE seq=?', [
      id,
      action['seq'],
    ]);
    return id;
  }

  Row? _accepted(String id) => db.select(
    'SELECT a.*,d.person AS acceptedBy,d.project AS acceptedRoot,coalesce(r.opinion,d.question) AS opinion FROM lead_actions a JOIN lead_dialogue d ON a.seq=d.seq LEFT JOIN lead_review r ON r.seq=a.seq WHERE a.thread=? AND a.accepted IS NOT NULL',
    [id],
  ).firstOrNull;

  /// An authenticated historical read. Never resume the tool, trigger a
  /// review or synthesize a missing message from the acceptance summary.
  Future<RpcValues> _readReply(
    RpcValues cmd,
    String owner,
    DesktopWorkspaceGrantRecord root,
    RpcValues lead,
    DesktopToolGuard verify,
    DesktopToolGuard continued,
  ) async {
    final id = cmd['workId'], message = cmd['messageId'];
    final persona = cmd['personaId'] as String;
    if (cmd.length != 4 || id is! String || message is! String) {
      throw LocalRpcError.invalidParams;
    }
    final chat = chatFor?.call(persona);
    if (chat == null) throw LocalRpcError.unavailable;
    final scope = _scope();
    String ticket() {
      final row = db.select(
        "SELECT a.ticket FROM lead_actions a JOIN lead_actions origin ON origin.thread=a.thread AND origin.intent='delegate' "
        "JOIN lead_review r ON r.seq=origin.seq JOIN lead_dialogue d ON d.seq=origin.seq "
        "WHERE a.thread=? AND a.accepted IS NOT NULL AND a.message=? AND a.persona=? AND a.report IS NOT NULL "
        "AND r.scope=? AND r.partner=? AND r.reporting=1 AND d.person=? AND d.project=? AND origin.identity=? AND a.identity=?",
        [
          id,
          message,
          persona,
          scope,
          persona,
          owner,
          root.rootId,
          root.identityDigest,
          root.identityDigest,
        ],
      ).firstOrNull;
      if (row == null) throw LocalRpcError.denied;
      return row['ticket'] as String;
    }

    final key = ticket();
    Future<void> check() async {
      if (_closed) throw LocalRpcError.unavailable;
      await continued();
      final current = await person(owner, root.rootId);
      final folder = await rootFor(root.rootId);
      await verify();
      if (_closed ||
          current == null ||
          _scope() != scope ||
          _fingerprint([current]) != _fingerprint([lead]) ||
          folder.identityDigest != root.identityDigest ||
          !identical(chatFor?.call(persona), chat) ||
          ticket() != key) {
        throw LocalRpcError.denied;
      }
    }

    final text = await chat.readLeadReply(persona, key, message, check);
    final snippet = String.fromCharCodes(text.runes.take(1200));
    return {
      'id': owner,
      'root': root.rootId,
      'workId': id,
      'personaId': persona,
      'messageId': message,
      'replyText': snippet,
      'truncated': snippet.length < text.length,
    };
  }

  Future<Map<int, RpcValues>> _cards(
    ResultSet page,
    DesktopWorkspaceGrantRecord root,
  ) async {
    final cards = <int, RpcValues>{};
    for (final row in page) {
      final action = db.select(
        "SELECT * FROM lead_actions WHERE seq=? AND identity=? AND intent='delegate'",
        [row['seq'], root.identityDigest],
      ).firstOrNull;
      if (action == null) continue;
      final id = _thread(action);
      if (id == null) continue;
      final binding = _binding(action['seq'] as int);
      if (binding['scope'] != _scope()) continue;
      final accepted = _accepted(id);
      final card = <String, Object?>{
        'id': id,
        'title': String.fromCharCodes(
          (row['question'] as String).trim().runes.take(72),
        ),
        'state': accepted == null ? 'unknown' : 'accepted',
        'live': false,
        'accepted': accepted != null,
        'personaId': binding['partner'],
        'reviewState': accepted != null ? 'accepted' : binding['stage'],
        if (accepted == null && binding['opinion'] != null)
          'reviewNote': binding['opinion'],
        if (accepted != null) ...{
          'reportText': String.fromCharCodes(
            (accepted['opinion'] as String).runes.take(300),
          ),
          'messageId': accepted['message'],
          'reportState': accepted['report'] == null
              ? 'disabled'
              : accepted['message'] == null
              ? 'pending'
              : 'delivered',
          'revision': accepted['accepted'],
        },
      };
      cards[row['seq'] as int] = card;
      try {
        final item = await sessions?.read(id);
        if (item == null ||
            item['root'] != root.rootId ||
            item['identity'] != root.identityDigest) {
          continue;
        }
        card.addAll({
          'provider': item['provider'],
          'writable': item['writable'],
          'live': item['live'],
          'state': accepted != null
              ? 'accepted'
              : item['live'] == true
              ? item['state']
              : 'unknown',
          'revision': accepted?['accepted'] ?? item['revision'],
        });
      } on LocalRpcError {
        continue;
      } on WorkToolFailure {
        continue;
      }
    }
    return cards;
  }

  Future<void> _work(
    int seq,
    DesktopWorkspaceGrantRecord root,
    RpcValues lead,
    RpcValues request,
    RpcValues cmd,
    String ticket,
    DesktopToolGuard continued,
    DesktopToolGuard guard,
    ModelCancellation stop,
  ) async {
    final intent = cmd['intent'];
    final text = request['text'] as String;
    var accepted = false;
    try {
      await guard();
      if (intent == 'delegate') {
        final instruction = '$text\n\n${await _guidance("delegate")}';
        await guard();
        db.execute('UPDATE lead_review SET instruction=? WHERE seq=?', [
          instruction,
          seq,
        ]);
        final result = await sessions!.act({
          'action': 'start',
          'operation': ticket,
          'root': root.rootId,
          'identity': root.identityDigest,
          'text': instruction,
          for (final k in ['provider', 'writable', 'model', 'effort', 'option'])
            if (request.containsKey(k)) k: request[k],
        }, guard);
        db.execute('UPDATE lead_actions SET thread=? WHERE seq=?', [
          result['id'],
          seq,
        ]);
        await guard();
        final auto = cmd['autoAccept'] == true;
        _confirm(
          seq,
          result,
          auto
              ? '已交给 ${request['provider']} 主控，交付后我会核对结果。'
              : '已交给 ${request['provider']} 主控，等它交付后可以在这里验收。',
        );
        if (auto && result['state'] == 'accepted' && result['id'] is String) {
          _observe(
            seq,
            result['id'] as String,
            request['id'] as String,
            root,
            cmd['personaId'] as String,
            continued,
          );
        }
        return;
      }
      final id = cmd['workId'] as String;
      final original = db.select(
        "SELECT d.question,a.seq FROM lead_actions a JOIN lead_dialogue d ON a.seq=d.seq WHERE a.intent='delegate' AND a.thread=? AND a.identity=? AND d.person=? AND d.project=?",
        [id, root.identityDigest, request['id'], root.rootId],
      ).firstOrNull;
      if (original == null) throw LocalRpcError.denied;
      final origin = original['seq'] as int;
      final binding = _binding(origin);
      if (binding['partner'] != cmd['personaId'] ||
          binding['scope'] != _scope()) {
        throw LocalRpcError.denied;
      }
      if (binding['stage'] == 'reviewing') throw LocalRpcError.conflict;
      final profile = _profile(lead);
      final reporting = profile.reportEnabled && binding['reporting'] == 1;
      final prior = _accepted(id);
      if (intent == 'report') {
        if (!reporting ||
            prior == null ||
            prior['report'] is! String ||
            prior['identity'] != root.identityDigest ||
            prior['acceptedBy'] != request['id'] ||
            prior['acceptedRoot'] != root.rootId ||
            prior['persona'] != cmd['personaId'] ||
            prior['accepted'] != cmd['workRevision']) {
          throw LocalRpcError.conflict;
        }
        // Retry only the frozen report. Disconnecting the executor changes
        // its live revision, not the version the lead already accepted.
        accepted = true;
        Future<void> checkReport() async {
          await guard();
          final current = _accepted(id);
          final owner = _binding(origin);
          final preference = _profile(lead);
          if (owner['scope'] != _scope() ||
              owner['partner'] != prior['persona'] ||
              owner['reporting'] != 1 ||
              !preference.reportEnabled ||
              preference.report != profile.report ||
              current == null ||
              current['ticket'] != prior['ticket'] ||
              current['identity'] != prior['identity'] ||
              current['accepted'] != prior['accepted'] ||
              current['persona'] != prior['persona'] ||
              current['report'] != prior['report']) {
            throw LocalRpcError.denied;
          }
        }

        await _deliver(id, checkReport, stop, preference: profile.report);
        _finish(seq, 'answered', '已验收，伙伴已在日常对话里回复。');
        return;
      } else {
        final tool = sessions!;
        if (prior != null) throw LocalRpcError.conflict;
        await guard();
        await verifyTool!(id, cmd['workRevision'] as int);
        await guard();
        final item = await tool.read(id);
        if (item['root'] != root.rootId ||
            item['identity'] != root.identityDigest ||
            item['revision'] != cmd['workRevision']) {
          throw LocalRpcError.conflict;
        }
        if (item['live'] != true || item['state'] != 'answered') {
          throw const WorkToolFailure('主控尚未交付或连接已断开，请先查看原会话。');
        }
        // A background review may have claimed the card while we awaited the tool.
        if (_binding(origin)['stage'] == 'reviewing' || _accepted(id) != null) {
          throw LocalRpcError.conflict;
        }
        if (intent == 'rework') {
          if (item['writable'] != (request['writable'] == true)) {
            throw const WorkToolFailure('返工须沿用原会话的文件权限，请核对后重试。');
          }
          _unwatch(id);
          _manual(origin, '返工后请核实新一轮交付。');
          final result = await tool.act({
            'action': 'send',
            'operation': ticket,
            'id': id,
            'text': text,
            'revision': item['revision'],
            'external': item['external'],
          }, guard);
          await guard();
          _confirm(seq, result, '返工要求已交给原主控。');
          return;
        }
        final last = (item['lines'] as List).lastOrNull;
        if (last is! RpcValues ||
            last['role'] != 'assistant' ||
            last['text'] is! String ||
            (last['text'] as String).trim().isEmpty) {
          throw const WorkToolFailure('没有收到主控的完整交付，请先核实原会话。');
        }
        final report = jsonEncode({
          '负责人': lead['name'],
          '交办': original['question'],
          '验收意见': text,
          '汇报偏好': profile.report,
          '主控最终答复': last['text'],
        });
        if (report.length > 32000) {
          throw const WorkToolFailure('交付内容过长，请先让原主控精简结论。');
        }
        db.execute(
          'UPDATE lead_actions SET accepted=?,persona=?,report=? WHERE seq=?',
          [item['revision'], cmd['personaId'], reporting ? report : null, seq],
        );
        _unwatch(id);
      }
      if (!reporting) {
        _finish(seq, 'answered', '已验收，按负责人设置不向伙伴汇报。');
        return;
      }
      accepted = true;
      Future<void> confirm() async {
        await guard();
        await verifyTool!(id, cmd['workRevision'] as int);
        await guard();
      }

      await _deliver(id, confirm, stop);
      _finish(seq, 'answered', '已验收，伙伴已在日常对话里回复。');
    } on Object catch (e) {
      _finish(
        seq,
        'failed',
        accepted
            ? '已验收，暂未确认伙伴回复。可单独补发汇报。'
            : e is WorkToolFailure
            ? e.message
            : e == LocalRpcError.conflict
            ? '事项已更新，请刷新后核对。'
            : e == LocalRpcError.denied
            ? '负责人或工作区授权已变化，请核实原会话。'
            : '未确认这次操作的结果，请先查看原会话。',
      );
    }
  }

  void _confirm(int seq, RpcValues receipt, String answer) {
    if (receipt['state'] == 'accepted') {
      _finish(seq, 'answered', answer);
    } else {
      _finish(
        seq,
        'failed',
        receipt['notice'] as String? ?? '主控未确认收到，请先核实原会话。',
      );
    }
  }

  Future<void> _deliver(
    String id,
    DesktopToolGuard guard,
    ModelCancellation stop, {
    String? preference,
  }) async {
    final row = _accepted(id)!;
    if (row['message'] != null) return;
    final persona = row['persona'] as String;
    final chat = chatFor?.call(persona);
    if (chat == null) throw LocalRpcError.unavailable;
    final key = row['ticket'] as String;
    Future<void> checkRecipient() async {
      await guard();
      if (!identical(chatFor?.call(persona), chat)) {
        throw LocalRpcError.denied;
      }
    }

    await checkRecipient();
    var message = await chat.leadReportMessage(key);
    if (message == null) {
      final model = await client();
      if (model == null) throw LocalRpcError.unavailable;
      final personality = await PersonaPromptParser.parse(
        personaKey: persona,
        readAsset: assets,
      );
      final doc = loadYaml(
        await assets('assets/prompts_src/business/desktop_lead_report.yaml'),
      );
      if (!personality.ok || doc is! YamlMap || doc['content'] is! String) {
        throw LocalRpcError.unavailable;
      }
      final report = row['report'] as String;
      final payload = preference == null
          ? report
          : jsonEncode({
              ...jsonDecode(report) as RpcValues,
              '汇报偏好': preference,
            });
      await checkRecipient();
      final reply = await model.complete(
        ModelRequest(
          messages: [
            ModelMessage.system(personality.prompt!.content),
            ModelMessage.system(doc['content'] as String),
            ModelMessage.user(payload),
          ],
          beforeDispatch: checkRecipient,
          cancellation: stop,
        ),
      );
      if (reply.interrupted ||
          reply.wantsTools ||
          !const {null, 'stop', 'end_turn'}.contains(reply.finishReason)) {
        throw LocalRpcError.unavailable;
      }
      message = await chat.publishLeadReply(
        key,
        reply.content.trim(),
        checkRecipient,
      );
    }
    db.execute('UPDATE lead_actions SET message=? WHERE seq=?', [
      message,
      row['seq'],
    ]);
  }
}
