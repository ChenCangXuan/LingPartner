part of 'desktop_discussion_service.dart';

String _label(Object? value, [int max = 80]) {
  if (value is! String || value.trim().isEmpty || value.length > max) {
    throw LocalRpcError.invalidParams;
  }
  return value.trim();
}

// 一件事只能归属一个话题。正文和答复仍由原讨论历史按实际收件人保存。
extension _GroupService on DesktopDiscussionService {
  Future<RpcValues> _groups(
    LocalRpcIdentity caller,
    RpcValues p,
    Future<void> Function()? guard,
    void Function(void Function()) afterCommit,
  ) async {
    final db = _leads.database;
    final scope = _digest([_leads.scope.account, _leads.scope.persona]);
    await db.customStatement(
      'CREATE TABLE IF NOT EXISTS desktop_discussion_topics (scope TEXT NOT NULL,id TEXT NOT NULL,room TEXT NOT NULL,work TEXT,body TEXT NOT NULL,touched INTEGER NOT NULL,PRIMARY KEY(scope,id),UNIQUE(scope,work))',
    );
    final rows = await db
        .customSelect(
          'SELECT body FROM desktop_discussion_topics WHERE scope=? ORDER BY touched DESC,rowid DESC',
          variables: [Variable<String>(scope)],
        )
        .get();
    final topics = [
      for (final r in rows) jsonDecode(r.read<String>('body')) as RpcValues,
    ];
    final roster = {
      for (final lead in await _roster.listLeads(_leads.scope)) lead.id: lead,
    };
    bool active(String id) => roster[id]?.status == LeadStatus.active;
    final action = p['action'];
    const allowed = {
      'list': <String>{},
      'choices': <String>{},
      'create': {'operation', 'name', 'title', 'members', 'reply', 'workId'},
      'topic': {
        'id',
        'operation',
        'name',
        'title',
        'members',
        'reply',
        'workId',
      },
      'read': {'id', 'cursor'},
      'controllers': {'id', 'version'},
      'files': {'id'},
      'send': {
        'id',
        'operation',
        'version',
        'purpose',
        'controllerId',
        'directed',
        'reply',
        'target',
        'text',
        'files',
      },
      'assign': {'id', 'operation', 'version', 'target', 'text'},
      'transfer': {'id', 'operation', 'version', 'target', 'consent', 'text'},
    };
    if (allowed[action]?.containsAll(p.keys.where((k) => k != 'action')) !=
        true) {
      throw LocalRpcError.invalidParams;
    }
    final board = work;
    Future<void> save(RpcValues topic) async {
      await db.customStatement(
        'INSERT INTO desktop_discussion_topics(scope,id,room,work,body,touched) VALUES(?,?,?,?,?,?) ON CONFLICT(scope,id) DO UPDATE SET body=excluded.body,touched=excluded.touched',
        [
          scope,
          topic['id'],
          topic['room'],
          topic['workId'],
          jsonEncode(topic),
          DateTime.now().microsecondsSinceEpoch,
        ],
      );
    }

    if (action == 'list' || action == 'choices') {
      final works = <RpcValues>[];
      if (board != null) {
        final sessions =
            (await db
                    .customSelect(
                      "SELECT DISTINCT session_id FROM session_history WHERE origin='partner' AND session_id GLOB 'discussion-*'",
                    )
                    .get())
                .map((r) => r.read<String>('session_id'))
                .where((s) => s.contains('-group-'))
                .map((s) => '${s.split('-group-').first}-')
                .toSet();
        var offset = 0;
        while (true) {
          final page = await board.handle(caller, 'work.read', {
            'cursor': offset,
            'limit': 100,
          });
          final items = (page['items'] as List).cast<RpcValues>();
          for (final item in items) {
            final id = _id(item['workId']);
            if (topics.any((t) => t['workId'] == id)) continue;
            if (sessions.contains(_history._prefix(id))) {
              final history = await _history.read(
                id,
                item['version'] as int,
                {'workId': id},
                const {},
                publicOnly: true,
              );
              final recent = (history['items'] as List)
                  .cast<RpcValues>()
                  .where((m) => m['mode'] == 'group')
                  .lastOrNull;
              if (recent != null) {
                final key = 'legacy_${_digest([scope, id])}';
                final topic = <String, Object?>{
                  'id': key,
                  'room': key,
                  'name': item['title'],
                  'title': item['title'],
                  'members': recent['recipientIds'],
                  'workId': id,
                  'reply': 'mention',
                };
                await save(topic);
                topics.add(topic);
                continue;
              }
            }
            if (action == 'choices') {
              works.add({'id': id, 'title': item['title']});
            }
          }
          offset += items.length;
          if (items.isEmpty || offset >= (page['total'] as int)) break;
        }
      }
      return {
        'topics': topics,
        'works': works,
        if (action == 'choices')
          'people': [
            for (final lead in roster.values)
              if (active(lead.id)) _person(lead),
          ],
      };
    }
    final source = p['id'] == null
        ? null
        : topics.where((t) => t['id'] == p['id']).firstOrNull;
    if (action == 'create' || action == 'topic') {
      if (action == 'topic' && source == null) throw LocalRpcError.denied;
      final id = _id(p['operation']);
      if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id) ||
          id.startsWith('legacy_') ||
          id.startsWith('related_')) {
        throw LocalRpcError.invalidParams;
      }
      final members = _ids(source?['members'] ?? p['members']);
      if (members.isEmpty || !members.every(active)) throw LocalRpcError.denied;
      final link = p['workId'] == null ? null : _id(p['workId']);
      if (link != null) {
        await _work(link);
        if (topics.any((t) => t['workId'] == link)) {
          throw LocalRpcError.conflict;
        }
      }
      if (topics.any((t) => t['id'] == id)) throw LocalRpcError.conflict;
      final reply = p['reply'];
      if (!{'mention', 'first', 'all'}.contains(reply)) {
        throw LocalRpcError.invalidParams;
      }
      final topic = <String, Object?>{
        'room': source?['room'] ?? id,
        'name': source?['name'] ?? _label(p['name']),
        'id': id,
        'title': _label(p['title']),
        'members': members,
        'reply': reply,
        'workId': ?link,
      };
      await save(topic);
      return topic;
    }
    if (source == null) throw LocalRpcError.denied;
    final id = _id(source['id']);
    final members = _ids(source['members']);
    final linked = source['workId'] as String?;
    final state = linked == null ? null : await _work(linked);
    final address = linked ?? 'room:$id';
    final version = state?.version ?? 0;
    if (action == 'read') {
      final consent = source['consent'];
      if (consent is RpcValues &&
          (consent['version'] != version ||
              roster[consent['target']]?.mandateRev != consent['rev'] ||
              roster[consent['target']]?.status != LeadStatus.active)) {
        source.remove('consent');
      }
      if (p['cursor'] == null) await save(source);
      final history = await _history.read(
        address,
        version,
        {'workId': address, 'cursor': ?p['cursor']},
        {
          for (final job in _jobs.entries)
            if (job.value.work == address) job.key,
        },
        topicId: id,
      );
      return {
        ...history,
        'topics': topics.where((t) => t['room'] == source['room']).toList(),
        'people': [
          for (final member in members)
            if (roster[member] != null) _person(roster[member]!),
        ],
        if (state != null) ...{
          'owner': state.leadId,
          'stage': state.stage.name,
          'operations': state.progress.operations.length,
          'questions': state.progress.questions.length,
          'materials': state.current.materials.length,
          'pendingLead': state.pendingTransfer?.toLeadId,
          'phase': state.progress.phase.name,
        },
      };
    }
    if (action == 'files') {
      if (linked == null) throw LocalRpcError.denied;
      final files = await DesktopResultFile.list(
        linked,
        DesktopResultReader(_delivery).handle,
      );
      return {
        'files': [
          for (final file in files)
            if (file.previewable) {'id': file.id, 'name': file.name},
        ],
      };
    }
    if (p['version'] != version) throw LocalRpcError.conflict;
    if (action == 'controllers') {
      if (state == null ||
          !members.contains(state.leadId) ||
          !members.every(active)) {
        throw LocalRpcError.denied;
      }
      return {
        'items': [
          for (final c in await _authorizedControllers(state, guard))
            {'id': c.id, 'label': c.label, 'original': c.original},
        ],
      };
    }
    final op = _id(p['operation']);
    final target = p['target'] == null ? null : _id(p['target']);
    if (target != null && (!members.contains(target) || !active(target))) {
      throw LocalRpcError.denied;
    }
    if (action == 'assign' || action == 'transfer') {
      if (board == null ||
          target == null ||
          state == null ||
          linked == null ||
          (state.stage != WorkStage.open &&
              !(action == 'assign' && state.stage == WorkStage.done)) ||
          state.progress.frozen ||
          (state.pendingTransfer != null &&
              (action != 'transfer' ||
                  state.pendingTransfer!.toLeadId != target)) ||
          state.itemLeadIds[linked] != state.leadId ||
          await _owners.fenceFor(linked, state.ownerGeneration) == true) {
        throw LocalRpcError.denied;
      }
      await guard?.call();
      if (action == 'assign') {
        if (state.leadId != null && state.acceptedRev != state.current.rev) {
          throw LocalRpcError.denied;
        }
        final text = _label(p['text'], 4000);
        final child = 'related_${_digest([scope, id, op])}';
        final result = await board.handle(caller, 'work.intent', {
          'workId': child,
          'expectedVersion': 0,
          'operationId': 'new_${_digest([op])}',
          'action': 'create',
          'text': text,
        });
        if (result['outcome'] != 'applied') throw LocalRpcError.conflict;
        final receipt = await _assignment.assign(caller, {
          'workId': child,
          'leadId': target,
          'expectedVersion': result['version'],
          'operationId': 'bind_${_digest([op])}',
        });
        if (receipt['leadId'] != target) throw LocalRpcError.conflict;
        final next = {
          'room': source['room'],
          'name': source['name'],
          'members': members,
          'reply': source['reply'],
          'workId': child,
          'parent': linked,
          'id': child,
          'title': String.fromCharCodes(text.runes.take(48)),
        };
        await save(next);
        afterCommit(() => board.notifyChanged(child));
        return next;
      }
      final pending = state.pendingTransfer;
      if (pending != null &&
          (pending.expectedOwnerGeneration != state.ownerGeneration ||
              pending.acceptedRev != state.current.rev)) {
        throw LocalRpcError.denied;
      }
      if (target == state.leadId ||
          state.leadId == null ||
          state.acceptedRev != state.current.rev) {
        throw LocalRpcError.denied;
      }
      final consent = source['consent'];
      if (consent is! RpcValues ||
          source['request'] != consent['operation'] ||
          consent['target'] != target ||
          consent['version'] != version ||
          consent['rev'] != roster[target]?.mandateRev ||
          consent['operation'] != p['consent']) {
        throw LocalRpcError.denied;
      }
      final receipt = await _assignment.assign(caller, {
        'workId': linked,
        'leadId': target,
        'expectedVersion': version,
        'operationId': op,
      });
      // 每次确认只消费当前版本的同意。待核验回执不能自动续签。
      source.remove('consent');
      source.remove('request');
      if (receipt['leadId'] == target) {
        final old = state.leadId!;
        final oldName = roster[old]?.name ?? '原主办';
        final newName = roster[target]!.name;
        await _history.handover(
          linked,
          old,
          target,
          op,
          '本事项已由$oldName移交给$newName。',
        );
      }
      await save(source);
      afterCommit(() => board.notifyChanged(linked));
      return receipt;
    }
    if (action != 'send') throw LocalRpcError.invalidParams;
    final purpose = p['purpose'];
    if (!{'请教', '协助', '询问接手'}.contains(purpose)) {
      throw LocalRpcError.invalidParams;
    }
    final directed = p['directed'];
    if (directed is! bool ||
        directed && target == null ||
        directed && p.containsKey('reply')) {
      throw LocalRpcError.invalidParams;
    }
    if (!directed &&
        (!{'mention', 'first', 'all'}.contains(p['reply']) ||
            (p['reply'] == 'all') != (target == null))) {
      throw LocalRpcError.invalidParams;
    }
    if (purpose != '请教' &&
        (state == null ||
            state.stage != WorkStage.open ||
            target == null ||
            state.leadId == null ||
            state.leadId == target ||
            !members.contains(state.leadId) ||
            directed)) {
      throw LocalRpcError.denied;
    }
    if (purpose != '协助' && p.containsKey('controllerId')) {
      throw LocalRpcError.invalidParams;
    }
    final recipients = directed ? <String>[target!] : members;
    final speakers = target == null
        ? members
        : [target, if (purpose == '协助') state!.leadId!];
    final files = _ids(p['files'] ?? [], limit: 8);
    if (files.isNotEmpty &&
        (linked == null ||
            files.any(
              (v) => !RegExp(r'^file_[0-9]+_[a-f0-9]{64}$').hasMatch(v),
            ))) {
      throw LocalRpcError.invalidParams;
    }
    if (purpose != '请教' && (files.isNotEmpty || p['reply'] != 'mention')) {
      throw LocalRpcError.invalidParams;
    }
    DiscussionController? controller;
    if (purpose == '协助') {
      final options = await _authorizedControllers(state!, guard);
      final selected = p['controllerId'];
      final matches = options.where(
        (c) => selected == null ? c.original : c.id == selected,
      );
      if (matches.length != 1) throw LocalRpcError.denied;
      controller = matches.single;
    }
    final turn = _Turn(
      (
        workId: address,
        topic: source['title'] as String,
        mode: directed ? _Mode.directed : _Mode.group,
        memberIds: recipients,
        recipientIds: recipients,
        text: purpose == '询问接手' ? '你是否愿意接手本话题所关联的事项？' : _label(p['text'], 8000),
        materialIds: files,
      ),
      op,
      version,
      topicId: id,
      controller: controller,
      replyIds: [...speakers],
      candidates: p['reply'] == 'first' && purpose == '请教'
          ? [
              for (final member in members)
                if (member != target && active(member)) roster[member]!,
            ]
          : const [],
      guard: guard,
      purpose: purpose as String,
    );
    if (await _history.duplicate(turn)) return {'accepted': true};
    if (_jobs.length >= 8 || _jobs.containsKey(op)) throw LocalRpcError.busy;
    final leads = [for (final s in speakers) await _speaker(turn, state, s)];
    if (purpose == '询问接手') {
      source.remove('consent');
      source['request'] = op;
    }
    await save(source);
    final seq = await _history.accept(turn, leads.first);
    afterCommit(() {
      final job = Future<void>(() async {
        final watch = Stopwatch()..start();
        String? contribution;
        for (var i = 0; i < leads.length; i++) {
          final speaker = leads[i];
          final integrate = i > 0 && (purpose == '协助' || turn.followUp != null);
          String? failure;
          if (i > 0 && purpose == '协助' && contribution != null) {
            // 先交回原执行链。负责人之后的群内说明不构成受理凭证。
            try {
              turn.handedOff = await _handoff(
                turn,
                leads.first,
                speaker,
                contribution,
                watch,
              );
              if (!turn.handedOff) failure = '执行主控未受理，请核对关联交付和授权。';
            } on TimeoutException {
              failure = '未能确认执行主控是否受理，请先核对原交付。';
            } on LocalRpcError {
              failure = '协助未交接，事项、主控或授权已变化。';
            } on Object {
              failure = '未能确认执行主控是否受理，请核对原交付。';
            }
          }
          final remaining = const Duration(minutes: 2) - watch.elapsed;
          if (failure != null ||
              remaining <= Duration.zero ||
              integrate && contribution == null) {
            await _storage.write(
              () => _leads.database.transaction(
                () => _history.settle(
                  turn,
                  seq,
                  speaker,
                  null,
                  failure ??
                      (integrate && contribution == null
                          ? '未收到完整答复，后续协作已停止。'
                          : '本轮等待超时，其余答复已停止。'),
                ),
              ),
            );
            break;
          }
          contribution = await _answer(
            turn,
            seq,
            speaker,
            last: speaker == leads.last,
            contribution: integrate ? contribution : null,
            timeout: remaining,
          );
          if (i == 0 && turn.followUp != null && contribution != null) {
            leads.add(turn.followUp!);
          }
        }
      }).whenComplete(() => _jobs.remove(op));
      _jobs[op] = (work: address, done: job);
    });
    return {'accepted': true};
  }

  Future<List<DiscussionController>> _authorizedControllers(
    WorkState current,
    Future<void> Function()? guard,
  ) async {
    final lookup = controllers;
    final owner = current.leadId;
    if (lookup == null || handoffAssistance == null) {
      throw LocalRpcError.unavailable;
    }
    if (_closed ||
        _vault != _storage.vaultId ||
        current.stage != WorkStage.open ||
        current.progress.frozen ||
        current.pendingTransfer != null ||
        owner == null ||
        current.itemLeadIds[current.key.workId] != owner ||
        current.acceptedRev != current.current.rev ||
        await _owners.fenceFor(current.key.workId, current.ownerGeneration) ==
            true) {
      throw LocalRpcError.denied;
    }
    await guard?.call();
    final options = await lookup(current).timeout(const Duration(seconds: 10));
    await guard?.call();
    if (_closed || _vault != _storage.vaultId) throw LocalRpcError.unavailable;
    final ids = <String>{};
    for (final option in options) {
      if (!ids.add(_id(option.id)) ||
          option.label.trim().isEmpty ||
          option.label.length > 160) {
        throw LocalRpcError.invalidResult;
      }
    }
    return options;
  }

  Future<bool> _handoff(
    _Turn turn,
    Lead helper,
    Lead owner,
    String contribution,
    Stopwatch watch,
  ) async {
    final controller = turn.controller;
    final submit = handoffAssistance;
    final q = turn.question;
    if (controller == null ||
        submit == null ||
        turn.purpose != '协助' ||
        turn.topicId == null ||
        q.mode != _Mode.group ||
        !q.recipientIds.contains(helper.id) ||
        !q.recipientIds.contains(owner.id) ||
        q.materialIds.isNotEmpty ||
        helper.id == owner.id) {
      throw LocalRpcError.denied;
    }
    const budget = Duration(minutes: 2);
    Future<void> recheck() async {
      if (watch.elapsed >= budget) throw TimeoutException('discussion');
      final current = await _check(turn, helper);
      if (current == null || current.leadId != owner.id) {
        throw LocalRpcError.denied;
      }
      final choices = await _authorizedControllers(current, turn.guard);
      if (!choices.contains(controller)) throw LocalRpcError.denied;
      await _check(turn, owner);
      if (watch.elapsed >= budget) throw TimeoutException('discussion');
    }

    await recheck();
    final state = await _work(q.workId);
    if (state.version != turn.version || state.leadId != owner.id) {
      throw LocalRpcError.conflict;
    }
    return submit((
      workKey: state.key,
      version: turn.version,
      revision: state.current.rev,
      ownerGeneration: state.ownerGeneration,
      leadId: owner.id,
      helperId: helper.id,
      topicId: turn.topicId!,
      controllerId: controller.id,
      operationId: turn.operation,
      instruction: q.text,
      contribution: contribution,
      recheck: recheck,
    )).timeout(budget - watch.elapsed);
  }

  RpcValues _person(Lead l) => {
    'id': l.id,
    'name': l.name,
    'avatar': l.avatarKey,
    'mandate': LeadProfile.read(l.mandate).mandate,
    'active': l.status == LeadStatus.active,
  };

  Future<void> _consent(_Turn turn, Lead lead) async {
    final db = _leads.database;
    final scope = _digest([_leads.scope.account, _leads.scope.persona]);
    final row = await db
        .customSelect(
          'SELECT body FROM desktop_discussion_topics WHERE scope=? AND id=?',
          variables: [Variable<String>(scope), Variable<String>(turn.topicId!)],
        )
        .getSingle();
    final topic = jsonDecode(row.read<String>('body')) as RpcValues;
    if (topic['request'] != turn.operation) return;
    topic['consent'] = {
      'operation': turn.operation,
      'rev': lead.mandateRev,
      'target': lead.id,
      'version': turn.version,
    };
    await db.customStatement(
      'UPDATE desktop_discussion_topics SET body=? WHERE scope=? AND id=?',
      [jsonEncode(topic), scope, turn.topicId],
    );
  }
}
