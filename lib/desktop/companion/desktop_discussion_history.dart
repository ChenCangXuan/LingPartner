part of 'desktop_discussion_service.dart';

String _digest(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();

/// 私聊沿用负责人自己的往来地址。群内定向只在收件人的讨论地址留引用。
/// 正文只保存一次。按工作和可见范围分开存储，序号供本机发起人按时间合看。
class _DiscussionHistory {
  _DiscussionHistory(this._db, this._scope)
    : _history = PartnerSessionHistoryStore(_db),
      _dialogue = LeadDialogueService(_db, _scope);

  final PartnerDatabase _db;
  final LeadScope _scope;
  final PartnerSessionHistoryStore _history;
  final LeadDialogueService _dialogue;

  String _prefix(String work) =>
      'discussion-${_digest([_scope.account, _scope.persona, work])}-';

  String _address(String work, _Mode mode, Iterable<String> recipients) =>
      '${_prefix(work)}${mode.name}-${_digest(recipients.toList()..sort())}';

  String _session(_Question q) => _address(q.workId, q.mode, q.recipientIds);

  Future<int> _tail(String work) async {
    // 主键也覆盖其他来源。为已占用的位置留号，避免 upsert 覆盖它们。
    final row = await _db
        .customSelect(
          'SELECT MAX(seq) AS tail FROM session_history WHERE session_id GLOB ?',
          variables: [Variable<String>('${_prefix(work)}*')],
        )
        .getSingle();
    return (row.data['tail'] as int?) ?? 0;
  }

  Future<RpcValues> _original(_Turn turn, int seq) async {
    final rows = await _history.payloadsInRange(
      _session(turn.question),
      startSeq: seq,
      endSeq: seq,
    );
    if (rows.length != 1) throw LocalRpcError.conflict;
    final payload = rows.single.payload;
    final meta = metadataOfPayload(payload);
    if (meta?['operationId'] != turn.operation ||
        meta?['fingerprint'] != turn.fingerprint ||
        payload['role'] != 'user' ||
        payload['text'] != turn.question.text) {
      throw LocalRpcError.conflict;
    }
    return payload;
  }

  // 同号重试跨工作、跨人、改材料也不能当成另一次新提问。
  Future<bool> duplicate(_Turn turn) async {
    final rows = await _db
        .customSelect(
          'SELECT body_ref FROM ${LeadDomainSchema.dialogueMessages} '
          'WHERE account_key=? AND persona_key=? AND client_message_id=? LIMIT 2',
          variables: [
            Variable<String>(_scope.account),
            Variable<String>(_scope.persona),
            Variable<String>('discussion-user-${turn.operation}'),
          ],
        )
        .get();
    if (rows.isEmpty) return false;
    final ref = rows.first.read<String>('body_ref');
    final prefix = 'session:${_session(turn.question)}@';
    if (rows.length != 1 || !ref.startsWith(prefix)) {
      throw LocalRpcError.conflict;
    }
    final seq = int.tryParse(ref.substring(prefix.length));
    if (seq == null || seq < 1) throw LocalRpcError.conflict;
    await _original(turn, seq);
    return true;
  }

  Future<void> _reference(
    _Turn turn,
    int seq,
    Lead speaker, {
    required bool mine,
  }) async {
    final q = turn.question;
    final direct = q.mode == _Mode.private;
    final recipients = q.recipientIds.toList()..sort();
    final group = direct ? null : _digest([q.workId, q.mode.name, recipients]);
    if (group != null) {
      await _dialogue.ensureGroupDialogue(group, participants: recipients);
    }
    final sent = await _dialogue.postMessage(
      leadId: direct ? speaker.id : null,
      groupRef: group,
      clientMessageId:
          'discussion-${mine ? "user" : "reply"}-${turn.operation}'
          '${!mine && turn.replyIds != null ? "-${turn.replyIds!.indexOf(speaker.id)}" : ""}',
      origin: mine ? 'user' : speaker.id,
      workRef: q.workId,
      bodyRef: 'session:${_session(q)}@$seq',
    );
    if (sent.conflict || sent.duplicate) throw LocalRpcError.conflict;
  }

  RpcValues _entry(_Turn turn, int seq, Lead speaker, {String? answer}) {
    final q = turn.question;
    final mine = answer == null;
    final role = mine ? SessionEntryKind.user : SessionEntryKind.assistant;
    return encodeSessionEntryWithMetadata(
      SessionEntry(seq: seq, role: role, kind: role, text: answer ?? q.text),
      metadata: {
        if (turn.topicId != null) ...{
          'topicId': turn.topicId,
          'replyIds': turn.replyIds,
          'purpose': turn.purpose,
        },
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'workId': q.workId,
        'mode': q.mode.name,
        'peerId': turn.peer,
        'author': mine ? '我' : speaker.name,
        'speakerId': speaker.id,
        'operationId': turn.operation,
        'recipientIds': q.recipientIds,
        if (mine) ...{
          'fingerprint': turn.fingerprint,
          'topic': q.topic,
          'pending': true,
        },
      },
    );
  }

  Future<void> handover(
    String work,
    String old,
    String next,
    String operation,
    String text,
  ) async {
    for (final peer in [old, next]) {
      final session = _address(work, _Mode.private, [peer]);
      final seq = await _tail(work) + 1;
      final key = 'transfer-${_digest([operation, peer])}';
      final record = await _dialogue.postMessage(
        leadId: peer,
        clientMessageId: key,
        origin: 'user',
        workRef: work,
        bodyRef: 'session:$session@$seq',
      );
      if (record.conflict || record.duplicate) throw LocalRpcError.conflict;
      await _history.putAll(session, {
        seq: encodeSessionEntryWithMetadata(
          SessionEntry(
            seq: seq,
            role: SessionEntryKind.user,
            kind: SessionEntryKind.user,
            text: text,
          ),
          metadata: {
            'createdAt': DateTime.now().toUtc().toIso8601String(),
            'workId': work,
            'mode': 'private',
            'peerId': peer,
            'speakerId': peer,
            'recipientIds': [peer],
            'operationId': key,
            'author': '移交记录',
          },
        ),
      });
    }
  }

  Future<int> accept(_Turn turn, Lead speaker) async {
    final q = turn.question;
    final seq = await _tail(q.workId) + 1;
    await _reference(turn, seq, speaker, mine: true);
    await _history.putAll(_session(q), {seq: _entry(turn, seq, speaker)});
    return seq;
  }

  Future<void> settle(
    _Turn turn,
    int seq,
    Lead speaker,
    String? answer,
    String? error, {
    bool last = true,
  }) async {
    final user = await _original(turn, seq);
    final meta = metadataOfPayload(user)!;
    if (meta['pending'] != true ||
        (turn.replyIds == null
            ? meta['speakerId'] != speaker.id
            : !turn.replyIds!.contains(speaker.id))) {
      throw LocalRpcError.conflict;
    }
    final next = await _tail(turn.question.workId) + 1;
    if (answer != null) await _reference(turn, next, speaker, mine: false);
    await _history.putAll(_session(turn.question), {
      seq: {
        ...user,
        'metadata': {
          ...meta,
          'pending': !last,
          if (turn.handedOff) 'handedOff': true,
          'error': error ?? meta['error'],
        },
      },
      if (answer != null) next: _entry(turn, next, speaker, answer: answer),
    });
  }

  RpcValues? _project(
    String work,
    String session,
    PartnerHistoryRowSnapshot row,
    Set<String> active,
  ) {
    final entry = decodeSessionEntry(row.payload);
    final meta = metadataOfPayload(row.payload);
    final mode = switch (meta?['mode']) {
      'group' => _Mode.group,
      'directed' => _Mode.directed,
      'private' => _Mode.private,
      _ => null,
    };
    if (entry == null ||
        entry.seq != row.seq ||
        entry.text.trim().isEmpty ||
        entry.kind != entry.role ||
        (entry.role != 'user' && entry.role != 'assistant') ||
        meta == null ||
        meta['workId'] != work ||
        mode == null ||
        meta['author'] is! String ||
        meta['operationId'] is! String) {
      return null;
    }
    final peer = meta['peerId'];
    final recipients = meta['recipientIds'];
    if (recipients is! List ||
        recipients.any((id) => id is! String) ||
        !recipients.contains(meta['speakerId']) ||
        _address(work, mode, recipients.cast<String>()) != session ||
        (mode == _Mode.group
            ? peer != null
            : peer is! String ||
                  recipients.length != 1 ||
                  recipients.single != peer)) {
      return null;
    }
    final waiting = meta['pending'] == true;
    final interrupted = waiting && !active.contains(meta['operationId']);
    return {
      'workId': work,
      'mode': mode.name,
      'peerId': peer,
      'author': meta['author'],
      'topicId': meta['topicId'],
      'purpose': meta['purpose'],
      if (meta['handedOff'] == true) 'handedOff': true,
      'replyIds': meta['replyIds'],
      'createdAt': meta['createdAt'],
      'speakerId': meta['speakerId'],
      'recipientIds': recipients,
      'text': entry.text,
      'mine': entry.role == 'user',
      'operationId': meta['operationId'],
      'seq': row.seq,
      'pending': waiting && !interrupted,
      if (interrupted)
        'error': '上次答复中断了，请核对后再问。'
      else if (meta['error'] is String)
        'error': meta['error'],
    };
  }

  /// 只有本机发起人的窗口可读取。模型问答永不使用此历史接口。
  Future<RpcValues> read(
    String work,
    int version,
    RpcValues p,
    Set<String> active, {
    String? topicId,
    bool publicOnly = false,
  }) async {
    final limit = p['limit'] ?? 50;
    final cursor = p['cursor'] ?? 0;
    if (!const {'workId', 'limit', 'cursor'}.containsAll(p.keys) ||
        limit is! int ||
        limit < 1 ||
        limit > 200 ||
        cursor is! int ||
        cursor < 0) {
      throw LocalRpcError.invalidParams;
    }
    final tail = await _tail(work);
    var end = cursor > 0 && cursor <= tail ? cursor - 1 : tail;
    final items = <RpcValues>[];
    var remaining = WindowsNamedPipe.maxBytes - 1024;
    int? more;
    // 下页以最早一条的序号为开区间上界。按转义后的字节数限制整帧。
    while (end > 0) {
      // 只查坐标，按实际存在的地址读正文，避免跨越大段空号时反复查空页。
      final keys = await _db
          .customSelect(
            'SELECT session_id, seq FROM session_history WHERE session_id GLOB ? '
            "AND origin='partner' AND seq BETWEEN 1 AND ? ORDER BY seq DESC LIMIT 32",
            variables: [
              Variable<String>('${_prefix(work)}*'),
              Variable<int>(end),
            ],
          )
          .get();
      if (keys.isEmpty) break;
      final start = keys.last.read<int>('seq');
      final batch = <RpcValues>[];
      for (final session
          in keys.map((k) => k.read<String>('session_id')).toSet()) {
        final rows = await _history.payloadsInRange(
          session,
          startSeq: start,
          endSeq: end,
        );
        for (final row in rows) {
          final item = _project(work, session, row, active);
          if (item == null || publicOnly && item['mode'] != 'group') continue;
          if (topicId != null &&
              (item['mode'] == 'private' ||
                  // 无话题标识的定向消息只能在原事项的定向对话读取。
                  (item['mode'] == 'directed' && item['topicId'] != topicId) ||
                  (item['topicId'] != null && item['topicId'] != topicId))) {
            continue;
          }
          batch.add(item);
        }
      }
      batch.sort((a, b) => (b['seq'] as int).compareTo(a['seq'] as int));
      for (final item in batch) {
        remaining -= utf8.encode(jsonEncode(item)).length + 1;
        if (items.length == limit || remaining < 0) {
          if (items.isEmpty) throw LocalRpcError.tooLarge;
          more = items.last['seq'] as int;
          break;
        }
        items.add(item);
      }
      if (more != null) break;
      end = start - 1;
    }
    return {
      'workId': work,
      'version': version,
      'items': items.reversed.toList(growable: false),
      'pending': active.isNotEmpty,
      'cursor': ?more,
    };
  }
}
