part of 'desktop_plans.dart';

extension DesktopDeliveryPlans on DesktopPlans {
  /// Work items share a single chat transaction, then get independent
  /// approval and execution. Dependencies are bound to frozen plan IDs.
  DesktopDeliveryDraft workBrief(RpcValues raw) {
    var used = false;
    return DesktopDeliveryDraft(
      separateWork: true,
      discard: () async {},
      freeze: (operation) async {
        if (used) throw const FormatException();
        used = true;
        final group = DesktopWorkBrief.parse(raw, requestId: operation);
        final plans = <int, String>{};
        while (plans.length < group.items.length) {
          final item = group.items.firstWhere(
            (it) =>
                !plans.containsKey(it.position) &&
                it.dependsOn.every(plans.containsKey),
          );
          final proposal = item.proposal;
          if (RegExp(r'\{\{\s*附件').hasMatch(proposal['body'] as String)) {
            throw const FormatException();
          }
          final assignee = item.assignee;
          final recipient = assignee == null
              ? null
              : await assignment?.recipientNamed(assignee);
          final step = _draft({
            ...proposal,
            'briefTicket': group.ticket,
            if (assignee != null) ...{
              'recipientName': assignee,
              'recipientId': ?recipient?.id,
              'mandate': ?recipient?.revision,
            },
            'afterPlans': [for (final other in item.dependsOn) plans[other]!],
          }, internalWork: true);
          final plan = await _store.freeze(
            personaKey: _persona,
            sessionId: _session,
            contractVersion: _contract,
            steps: [step],
          );
          plans[item.position] = plan.planId;
        }
        return [for (final item in group.items) plans[item.position]!];
      },
    );
  }

  Future<void> _checkPrerequisites(
    LocalRpcIdentity? caller,
    FrozenStep step,
  ) async {
    final name = step.payload['recipientName'];
    if (name is String) {
      final verified = await assignment?.recipientNamed(name);
      if (verified == null ||
          verified.id != step.payload['recipientId'] ||
          verified.revision != step.payload['mandate']) {
        throw LocalRpcError.conflict;
      }
    }
    final list = step.payload['afterPlans'];
    if (list is! List || list.isEmpty) return;
    if (caller == null) throw LocalRpcError.denied;
    for (final id in list.cast<String>()) {
      final source = await _load(id);
      if (source.step.module != 'work' ||
          source.step.payload['briefTicket'] != step.payload['briefTicket'] ||
          source.plan.status != 'completed') {
        throw LocalRpcError.conflict;
      }
      final view = await _view(id);
      final workId = view['recordId'];
      if (workId is! String || view['status'] != 'committed') {
        throw LocalRpcError.conflict;
      }
      final task = await currentWork(caller, workId, const []);
      if (task == null || task['stage'] != 'done' || task['workId'] != workId) {
        throw LocalRpcError.conflict;
      }
    }
  }

  Future<String> _createAssigned(
    LocalRpcIdentity caller,
    String planId,
    FrozenStep step,
  ) => _db.transaction(() async {
    await _checkPrerequisites(caller, step);
    final service = assignment;
    final lead = step.payload['recipientId'];
    if (service == null || lead is! String) throw LocalRpcError.denied;
    final id = await _create(caller, planId, step);
    final receipt = await service.assign(caller, {
      'operationId': _uuid.v5(planId, 'assign'),
      'workId': id,
      'expectedVersion': 1,
      'leadId': lead,
    });
    if (receipt['workId'] != id ||
        receipt['leadId'] != lead ||
        receipt['pendingLeadId'] != null) {
      throw LocalRpcError.conflict;
    }
    return id;
  });

  /// 只收本轮的个人事项。每一项依旧走单独的审核、执行和回执。
  DesktopDeliveryDraft delivery(List<RpcValues> proposals) {
    final staged = <DesktopNoteMaterial>[];
    var used = false;
    return DesktopDeliveryDraft(
      freeze: (_) async {
        if (used || proposals.length < 2 || proposals.length > 3) {
          throw const FormatException();
        }
        used = true;
        final kinds = <String>{};
        final ids = <String>[];
        for (final raw in proposals) {
          final source = Map<String, Object?>.of(raw);
          final kind = source['kind'];
          if (kind is! String ||
              !const {'task', 'note', 'collection'}.contains(kind) ||
              !kinds.add(kind)) {
            throw const FormatException();
          }
          final batch = source.remove(DesktopChatMaterialBatch.proposalKey);
          if (batch != null && batch is! DesktopChatMaterialBatch) {
            throw const FormatException();
          }
          if (kind == 'task' && !source.containsKey('items')) {
            throw const FormatException();
          }
          final prepared = await _prepareMaterialDraft(
            source,
            batch as DesktopChatMaterialBatch?,
          );
          staged.addAll(prepared.staged);
          if (kind == 'note' &&
              prepared.staged.any((item) => item.saveToLibrary)) {
            throw const FormatException();
          }
          final plan = await _store.freeze(
            personaKey: _persona,
            sessionId: _session,
            contractVersion: _contract,
            steps: [prepared.step],
          );
          ids.add(plan.planId);
        }
        return List.unmodifiable(ids);
      },
      discard: () => _notes.materialStore.discardStages(staged),
    );
  }
}
