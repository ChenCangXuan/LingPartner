part of 'desktop_plans.dart';

extension _TodoRevisions on DesktopPlans {
  String _todoRevisionOperation(String operation) =>
      'plan:desktop-revise-$operation:0';

  Future<RpcValues> _reviseTodo(
    LocalRpcIdentity caller,
    String id,
    String operation,
    TodoBatch batch, {
    DesktopTodoAccess? todoAccess,
  }) async {
    final key = _todoRevisionOperation(operation);
    final digest = sha256
        .convert(
          utf8.encode(jsonEncode([_persona, _session, id, batch.items])),
        )
        .toString();

    final outcome = await _db.transaction(() async {
      final prior = await _receipt(key);
      if (prior != null) {
        final saved = jsonDecode(prior.recordIdsJson);
        if (prior.status != 'committed' ||
            prior.readBackHash != digest ||
            saved is! List ||
            saved.length != 1 ||
            saved.single is! String ||
            !_identifier.hasMatch(saved.single as String)) {
          throw LocalRpcError.conflict;
        }
        final planId = saved.single as String;
        final frozen = await _store.findPlan(planId);
        if (frozen == null ||
            frozen.personaKey != _persona ||
            frozen.sessionId != _session ||
            frozen.contractVersion != _contract) {
          throw LocalRpcError.failed;
        }
        return (planId: planId, created: false);
      }

      final (:plan, :step, row: _) = await _load(id);
      if (!_isBatch(step)) throw LocalRpcError.denied;
      if (plan.status != 'proposed') throw LocalRpcError.conflict;
      final previous = TodoBatch.parse(step.payload['items']);
      if (!_changesOneTodo(previous, batch)) {
        throw LocalRpcError.conflict;
      }

      final message = await _requireTodoRevisionMessage(id);
      if (todoAccess != null && todoAccess.messageId != 'chat_${message.seq}') {
        throw LocalRpcError.denied;
      }
      if (!await _store.supersede(id)) {
        throw LocalRpcError.conflict;
      }
      final frozen = await _store.freeze(
        personaKey: _persona,
        sessionId: _session,
        contractVersion: _contract,
        steps: [
          _draft({
            'kind': 'task',
            'items': batch.items,
          }),
        ],
      );
      await _moveTodoRevisionMessage(message, frozen.planId);
      await _db
          .into(_db.writeLedgerPartner)
          .insert(
            WriteLedgerPartnerCompanion.insert(
              operationId: key,
              status: 'committed',
              recordIdsJson: jsonEncode([frozen.planId]),
              readBackHash: Value(digest),
              at: _clock().toUtc().toIso8601String(),
            ),
          );
      return (planId: frozen.planId, created: true);
    });

    if (outcome.created) {
      onTodoRevision?.call(outcome.planId, 1, id);
      countdown?.revised(
        caller,
        id,
        outcome.planId,
        batch,
        access: todoAccess,
      );
    }
    return {
      'planId': outcome.planId,
      'previousPlanId': id,
      'status': 'pending',
      'version': 1,
      'operationId': operation,
      'receiptId': operation,
    };
  }

  bool _changesOneTodo(TodoBatch previous, TodoBatch next) {
    if (previous.items.length != next.items.length) return false;
    var changed = 0;
    for (var index = 0; index < previous.items.length; index++) {
      if (jsonEncode(previous.items[index]) !=
          jsonEncode(next.items[index])) {
        changed++;
        if (changed > 1) return false;
      }
    }
    return changed == 1;
  }

  Future<PartnerHistoryRowSnapshot> _requireTodoRevisionMessage(
    String planId,
  ) async {
    final tail =
        await (_db.select(_db.sessionHistory)
              ..where(
                (row) =>
                    row.sessionId.equals(_session) &
                    row.origin.equals(SessionHistoryOrigin.partner) &
                    row.seq.isBiggerThanValue(0),
              )
              ..orderBy([(row) => OrderingTerm.desc(row.seq)])
              ..limit(1))
            .getSingleOrNull();
    if (tail == null) throw LocalRpcError.conflict;
    final rows = await PartnerSessionHistoryStore(_db).payloadsInRange(
      _session,
      startSeq: tail.seq,
      endSeq: tail.seq,
    );
    if (rows.length != 1) throw LocalRpcError.conflict;
    final latest = rows.single;
    final entry = decodeSessionEntry(latest.payload);
    final metadata = metadataOfPayload(latest.payload);
    if (entry == null ||
        entry.seq != latest.seq ||
        entry.kind != 'assistant' ||
        entry.role != 'assistant' ||
        entry.text.trim().isEmpty ||
        metadata == null ||
        metadata['desktopPlanId'] != planId) {
      throw LocalRpcError.conflict;
    }
    return latest;
  }

  Future<void> _moveTodoRevisionMessage(
    PartnerHistoryRowSnapshot message,
    String planId,
  ) async {
    final metadata = metadataOfPayload(message.payload);
    if (metadata == null) throw LocalRpcError.conflict;
    await PartnerSessionHistoryStore(_db).putAll(
      _session,
      {
        message.seq: {
          ...message.payload,
          'metadata': {
            ...metadata,
            'desktopPlanId': planId,
          },
        },
      },
      at: message.updatedAt,
    );
  }
}
