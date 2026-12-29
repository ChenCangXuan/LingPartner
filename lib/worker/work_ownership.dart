part of 'work_runtime.dart';

extension WorkRuntimeOwnership on WorkRuntime {
  /// Explicitly bind or move one or more open ownership items to an active lead.
  ///
  /// The authenticated work authority and work owner are checked before and
  /// after the database transaction. A stale record version, generation or
  /// requirement revision, closed work, inactive target, stale inquiry,
  /// cross-persona id or retired local roster cannot take ownership.
  /// If the previous writer still has an action in flight or submitted material
  /// without independent verification, only a durable pending transfer is kept.
  Future<Mutation> bindOwner(
    WorkKey key, {
    required String actionId,
    required String leadId,
    required int expectedOwnerGeneration,
    required int acceptedRev,
    required int expectedRecordVersion,
    Iterable<String> itemRefs = const <String>[],
  }) async {
    final writer = _writer;
    if (writer == null || !_allows(key)) return WorkRuntime._denied;
    if (scope.account.trim().startsWith(WorkAccountScope.localPrefix)) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'local-scope-separate',
      );
    }
    final cleanAction = actionId.trim();
    final cleanLead = leadId.trim();
    if (cleanAction.isEmpty || cleanAction.length > 200) {
      return const Mutation(MutationStatus.denied, 0, reason: 'action-id');
    }
    if (cleanLead.isEmpty || cleanLead.length > 240) {
      return const Mutation(MutationStatus.denied, 0, reason: 'lead');
    }
    if (expectedOwnerGeneration < 0 ||
        acceptedRev < 0 ||
        expectedRecordVersion < 0) {
      return const Mutation(MutationStatus.denied, 0, reason: 'version');
    }
    final suppliedRefs = _cleanOwnershipRefsFor(itemRefs);
    if (suppliedRefs == null) {
      return const Mutation(MutationStatus.denied, 0, reason: 'transfer-scope');
    }
    final authority = writer.authority;
    final actorOwner = authority.owner.trim();
    final source = authority.source;
    if ([
      actorOwner,
      source.provider,
      source.account,
      source.device,
      source.service,
    ].any((String value) => value.trim().isEmpty)) {
      return WorkRuntime._denied;
    }
    // The roster keeps its own released storage key. Without a link proven
    // for exactly this work scope there is nothing to resolve a lead in, and a
    // lead id alone never identifies a recipient.
    final ProvenAccountLink? link = provenLink;
    if (link == null ||
        !link.coversWork(key.scope) ||
        !link.coversSource(
          account: source.account,
          device: source.device,
          service: source.service,
        )) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'roster-unproven',
      );
    }
    final String rosterAccount = link.rosterAccount;
    if (rosterAccount.trim().isEmpty ||
        rosterAccount.startsWith(WorkAccountScope.localPrefix)) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'roster-unproven',
      );
    }
    final actorRef = _ownershipActorRefOf(authority);
    final fingerprint = _ownershipFingerprintFor(
      key: key,
      leadId: cleanLead,
      expectedOwnerGeneration: expectedOwnerGeneration,
      acceptedRev: acceptedRev,
      expectedRecordVersion: expectedRecordVersion,
      suppliedRefs: suppliedRefs,
      actorRef: actorRef,
    );
    bool allowed() => _allows(key);
    try {
      final Mutation result = await _db.transaction(() async {
        if (!allowed()) return WorkRuntime._denied;
        await PartnerWorkOwnershipStore.ensure(_db);
        final prior = await PartnerWorkOwnershipStore.readReceipt(
          _db,
          scope,
          cleanAction,
        );
        if (prior != null) {
          if (prior.fingerprint != fingerprint) {
            return const Mutation(
              MutationStatus.conflict,
              0,
              reason: 'action-conflict',
            );
          }
          final previous = prior.mutation;
          return Mutation(
            previous.status == MutationStatus.applied
                ? MutationStatus.duplicate
                : previous.status,
            previous.currentVersion,
            reason: previous.reason,
            changedIds: previous.changedIds,
          );
        }
        final state = await writer.store.read(key);
        if (state == null) {
          return const Mutation(MutationStatus.denied, 0, reason: 'not-found');
        }
        if (state.ownerId.trim().isEmpty || state.ownerId != actorOwner) {
          return const Mutation(MutationStatus.denied, 0, reason: 'scope');
        }
        if (state.stage != WorkStage.open) {
          return Mutation(
            MutationStatus.denied,
            state.version,
            reason: 'closed',
          );
        }
        if (expectedOwnerGeneration != state.ownerGeneration) {
          return Mutation(
            MutationStatus.stale,
            state.version,
            reason: 'owner-generation',
          );
        }
        if (acceptedRev != state.current.rev) {
          return Mutation(
            MutationStatus.stale,
            state.version,
            reason: 'revision',
          );
        }
        if (expectedRecordVersion != state.version) {
          return Mutation(
            MutationStatus.stale,
            state.version,
            reason: 'version',
          );
        }
        if (!await _ownershipLeadIsActive(rosterAccount, cleanLead)) {
          return const Mutation(
            MutationStatus.denied,
            0,
            reason: 'lead-invalid',
          );
        }
        final available = _ownershipItems(state);
        final Set<String> openRefs = <String>{
          key.workId,
          for (final String question in state.progress.questions)
            '${key.workId}:$question',
        };
        final List<String> selected;
        if (suppliedRefs.isEmpty) {
          selected = state.leadId == null
              ? openRefs.toList(growable: false)
              : [
                  for (final entry in available.entries)
                    if (entry.value == state.leadId) entry.key,
                ];
        } else {
          selected = suppliedRefs;
        }
        if (selected.isEmpty ||
            selected.any((String ref) => !openRefs.contains(ref)) ||
            state.leadId == null && !selected.contains(key.workId)) {
          return const Mutation(
            MutationStatus.denied,
            0,
            reason: 'transfer-scope',
          );
        }
        selected.sort();
        final bool changesOwner = selected.any(
          (String ref) => available[ref] != cleanLead,
        );
        if (!changesOwner) {
          final same = Mutation(
            MutationStatus.duplicate,
            state.version,
            reason: 'same-owner',
            changedIds: <String>[key.workId, cleanLead],
          );
          await PartnerWorkOwnershipStore.writeReceipt(
            database: _db,
            scope: scope,
            actionId: cleanAction,
            fingerprint: fingerprint,
            result: same,
            now: writer.clock(),
          );
          return same;
        }
        final now = writer.clock().toUtc();
        final bool movesWork = selected.contains(key.workId);
        final bool blocked =
            movesWork &&
            state.leadId != null &&
            state.leadId != cleanLead &&
            _hasUnverifiedWriterWork(state);
        if (blocked) {
          final pending = PendingWorkTransfer(
            toLeadId: cleanLead,
            itemRefs: selected,
            expectedOwnerGeneration: expectedOwnerGeneration,
            acceptedRev: acceptedRev,
            requestedAt: now,
          );
          if (!await PartnerWorkOwnershipStore.writePending(
            database: _db,
            state: state,
            pending: pending,
            actorRef: actorRef,
            actionId: cleanAction,
            now: now,
          )) {
            return Mutation(
              MutationStatus.stale,
              state.version,
              reason: 'version',
            );
          }
          final result = Mutation(
            MutationStatus.pending,
            state.version + 1,
            reason: 'awaiting-verification',
            changedIds: <String>[key.workId, cleanLead],
          );
          await PartnerWorkOwnershipStore.writeReceipt(
            database: _db,
            scope: scope,
            actionId: cleanAction,
            fingerprint: fingerprint,
            result: result,
            now: now,
          );
          if (!allowed()) throw const _Revoked();
          return result;
        }
        final nextItems = <String, String>{...available};
        for (final ref in selected) {
          nextItems[ref] = cleanLead;
        }
        final bool primaryChanged = movesWork && state.leadId != cleanLead;
        final nextLead = primaryChanged ? cleanLead : state.leadId;
        final nextGeneration = primaryChanged
            ? state.ownerGeneration + 1
            : state.ownerGeneration;
        final int nextAcceptedRev = primaryChanged
            ? acceptedRev
            : state.acceptedRev;
        if (nextLead != null && !movesWork) {
          for (final String question in state.progress.questions) {
            final ref = '${key.workId}:$question';
            nextItems.putIfAbsent(ref, () => nextLead);
          }
        }
        if (!await PartnerWorkOwnershipStore.writeApplied(
          database: _db,
          state: state,
          leadId: nextLead,
          ownerGeneration: nextGeneration,
          acceptedRev: nextAcceptedRev,
          itemLeads: nextItems,
          clearPendingTransfer: primaryChanged,
          actorRef: actorRef,
          actionId: cleanAction,
          eventKind: primaryChanged
              ? (state.leadId == null ? 'assign' : 'transfer')
              : 'inquiry-transfer',
          now: now,
        )) {
          return Mutation(
            MutationStatus.stale,
            state.version,
            reason: 'version',
          );
        }
        final result = Mutation(
          MutationStatus.applied,
          state.version + 1,
          changedIds: <String>[key.workId, cleanLead],
        );
        await PartnerWorkOwnershipStore.writeReceipt(
          database: _db,
          scope: scope,
          actionId: cleanAction,
          fingerprint: fingerprint,
          result: result,
          now: now,
        );
        if (!allowed()) throw const _Revoked();
        return result;
      });
      return allowed() ? result : WorkRuntime._denied;
    } on _Revoked {
      return WorkRuntime._denied;
    }
  }

  Future<List<WorkOwnershipEvent>> ownershipHistory(WorkKey key) async {
    if (!_allows(key)) return const <WorkOwnershipEvent>[];
    final result = await PartnerWorkOwnershipStore.readHistory(
      _db,
      scope,
      key.workId,
    );
    return _allows(key) ? result : const <WorkOwnershipEvent>[];
  }

  bool _hasUnverifiedWriterWork(WorkState state) {
    if (state.progress.operations.isNotEmpty) return true;
    for (final entry in state.current.materials.entries) {
      final check = state.current.checks[entry.key];
      if (check == null ||
          check.materialId != entry.value.id ||
          check.version != entry.value.version ||
          check.checkedBy == entry.value.producer) {
        return true;
      }
    }
    return false;
  }

  Map<String, String> _ownershipItems(WorkState state) {
    final result = <String, String>{};
    if (state.stage != WorkStage.open) return result;
    final questions = state.progress.questions.toList()..sort();
    for (final String ref in <String>[
      state.key.workId,
      for (final String question in questions) '${state.key.workId}:$question',
    ]) {
      final String? owner = state.itemLeadIds[ref] ?? state.leadId;
      if (owner != null) result[ref] = owner;
    }
    return result;
  }

  Future<bool> _ownershipLeadIsActive(
    String rosterAccount,
    String leadId,
  ) async {
    try {
      final row = await _db
          .customSelect(
            'SELECT status FROM partner_leads '
            'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
            variables: <Variable<Object>>[
              Variable<String>(rosterAccount),
              Variable<String>(scope.persona),
              Variable<String>(leadId),
            ],
          )
          .getSingleOrNull();
      return row?.data['status'] == 'active';
    } on Object {
      return false;
    }
  }
}

List<String>? _cleanOwnershipRefsFor(Iterable<String> values) {
  final Set<String> seen = <String>{};
  for (final String raw in values) {
    final value = raw.trim();
    if (value.isEmpty || value.length > 240) return null;
    seen.add(value);
    if (seen.length > 128) return null;
  }
  final result = seen.toList()..sort();
  return result;
}

String _ownershipActorRefOf(WorkAuthority authority) {
  final source = authority.source;
  return sha256
      .convert(
        utf8.encode(
          jsonEncode(<String>[
            source.provider,
            source.account,
            source.device,
            source.service,
            authority.owner,
          ]),
        ),
      )
      .toString();
}

String _ownershipFingerprintFor({
  required WorkKey key,
  required String leadId,
  required int expectedOwnerGeneration,
  required int acceptedRev,
  required int expectedRecordVersion,
  required List<String> suppliedRefs,
  required String actorRef,
}) => sha256
    .convert(
      utf8.encode(
        jsonEncode(<Object?>[
          'work-ownership-v2',
          key.scope.account,
          key.scope.persona,
          key.workId,
          leadId,
          expectedOwnerGeneration,
          acceptedRev,
          expectedRecordVersion,
          suppliedRefs,
          actorRef,
        ]),
      ),
    )
    .toString();
