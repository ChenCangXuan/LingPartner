part of 'desktop_reply.dart';

String _digestOf(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

final class _Exchange {
  const _Exchange(this.workId, this.question, this.binding, this.answer);
  final String workId, binding;
  final PartnerQuestion question;
  final String? answer;

  bool current(WorkState state) =>
      state.key.workId == workId &&
      state.version == question.version &&
      state.current.rev == question.rev &&
      state.stage == WorkStage.open &&
      !state.progress.frozen;

  RpcValues local(WorkState state) => {
    ...question.toJson(),
    'stale': !current(state),
    'answer': ?answer,
  };
}

/// 和 DesktopToolLinks 一样，以 WorkLinks 确定原事项，在专属的本地会话
/// 保存两条独立记录。手机只能给已邀请的问题补第二条，不写工作、提案或主对话。
final class _ReplyStore {
  _ReplyStore(this.db, this.scope, this.preview, this.pair)
    : links = WorkLinks(db, scope),
      history = PartnerSessionHistoryStore(db),
      index = WorkIndex(db, scope);

  final PartnerDatabase db;
  final WorkScope scope;
  final PartnerWorkPreview preview;
  final String pair;
  final WorkLinks links;
  final PartnerSessionHistoryStore history;
  final WorkIndex index;

  SourceKey get source => (
    provider: 'partner-reply',
    account: scope.account,
    device: pair,
    service: 'desktop-reply-v1',
  );

  String _origin(String id) =>
      'desktop/reply/${_digestOf([scope.account, scope.persona, pair, id])}';

  // 对齐 DesktopWorkShare._project。原工作号不进入问答帧。
  String reference(String workId) {
    final c = preview.credential;
    return _digestOf([
      'lingpartner.work',
      c.channel,
      c.sessionId,
      'work',
      workId,
    ]).substring(0, 32);
  }

  Future<WorkState> work(String workId) async {
    final state = await index.read((scope: scope, workId: workId));
    if (state == null || state.ownerId != DesktopWork.ownerId) {
      throw LocalRpcError.denied;
    }
    return state;
  }

  Future<List<_Exchange>> recent(String workId, {required int limit}) async {
    final rows =
        await (db.select(db.workSessionLinks)
              ..where(
                (r) =>
                    r.accountKey.equals(scope.account) &
                    r.personaKey.equals(scope.persona) &
                    r.workId.equals(workId) &
                    r.provider.equals(source.provider) &
                    r.sourceAccount.equals(source.account) &
                    r.device.equals(source.device) &
                    r.service.equals(source.service),
              )
              ..orderBy([(r) => OrderingTerm.desc(r.rowId)])
              ..limit(limit))
            .get();
    return [for (final row in rows) await _load(row)];
  }

  Future<_Exchange?> find(String id) async {
    final targets = await links.forSession(source, id);
    if (targets.isEmpty) return null;
    if (targets.length != 1) throw LocalRpcError.conflict;
    final rows =
        await (db.select(db.workSessionLinks)
              ..where(
                (r) =>
                    r.accountKey.equals(scope.account) &
                    r.personaKey.equals(scope.persona) &
                    r.nativeSession.equals(id) &
                    r.provider.equals(source.provider) &
                    r.sourceAccount.equals(source.account) &
                    r.device.equals(source.device) &
                    r.service.equals(source.service),
              )
              ..limit(2))
            .get();
    if (rows.length != 1 || rows.single.workId != targets.single.workId) {
      throw LocalRpcError.conflict;
    }
    return _load(rows.single);
  }

  Future<List<SessionHistoryRow>> _records(String origin) =>
      (db.select(db.sessionHistory)
            ..where((r) => r.sessionId.equals(origin))
            ..orderBy([(r) => OrderingTerm.asc(r.seq)])
            ..limit(3))
          .get();

  Future<_Exchange> _load(WorkSessionLinkRow link) async {
    final id = link.nativeSession;
    final origin = _origin(id);
    if (link.originRef != origin ||
        link.firstTurn != 0 ||
        link.endTurn != null) {
      throw LocalRpcError.invalidResult;
    }
    // 连同损坏、外来或多余的行一起核对，不能把读不到的答复当作可以覆盖的空位。
    final rows = await _records(origin);
    if (rows.isEmpty ||
        rows.length > 2 ||
        rows.indexed.any(
          (e) =>
              e.$2.seq != e.$1 + 1 ||
              e.$2.origin != SessionHistoryOrigin.partner,
        )) {
      throw LocalRpcError.invalidResult;
    }
    final first = partnerLinkObject(
      decodePartnerLinkJson(rows.first.payload),
      const {'question', 'binding', 'ticket'},
    );
    final binding = first['binding'];
    final question = PartnerQuestion.parse(pair, first['question']);
    if (question.id != id ||
        question.workId != reference(link.workId) ||
        question.answeredAt != null ||
        first['ticket'] != question.ticket ||
        binding is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(binding)) {
      throw LocalRpcError.invalidResult;
    }
    if (rows.length == 1) {
      return _Exchange(link.workId, question, binding, null);
    }
    final second = partnerLinkObject(
      decodePartnerLinkJson(rows.last.payload),
      const {'ticket', 'answer', 'at'},
    );
    if (second['ticket'] != question.ticket) throw LocalRpcError.invalidResult;
    return _Exchange(
      link.workId,
      PartnerQuestion.parse(pair, {
        ...question.toJson(),
        'answeredAt': second['at'],
      }),
      binding,
      PartnerQuestion.content(second['answer'], question: false),
    );
  }

  Future<void> invite(
    WorkState state,
    String id,
    String text,
    String binding,
  ) async {
    final question = PartnerQuestion.parse(pair, {
      'id': id,
      'workId': reference(state.key.workId),
      'version': state.version,
      'rev': state.current.rev,
      'text': text,
      'askedAt': DateTime.now().millisecondsSinceEpoch,
    });
    final origin = _origin(id);
    if ((await _records(origin)).isNotEmpty ||
        await links.attach([WorkLink(state.key, source, id, origin)]) != 1) {
      throw LocalRpcError.conflict;
    }
    await history.putAll(origin, {
      1: {
        'question': question.toJson(),
        'binding': binding,
        'ticket': question.ticket,
      },
    });
    if ((await find(id))?.question.ticket != question.ticket) {
      throw LocalRpcError.invalidResult;
    }
  }

  Future<int> receive(_Exchange item, String text) async {
    final question = item.question;
    if (item.answer != null) {
      if (item.answer != text) throw PartnerReplyFailure.conflict;
      return question.answeredAt!;
    }
    final at = DateTime.now().millisecondsSinceEpoch;
    if (at < question.askedAt) throw LocalRpcError.unavailable;
    await history.putAll(_origin(question.id), {
      2: {'ticket': question.ticket, 'answer': text, 'at': at},
    });
    final saved = await find(question.id);
    if (saved == null ||
        saved.answer != text ||
        saved.question.answeredAt != at ||
        saved.question.ticket != question.ticket) {
      throw LocalRpcError.invalidResult;
    }
    return at;
  }
}
