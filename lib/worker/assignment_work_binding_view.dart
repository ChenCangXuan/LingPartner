part of 'assignment_work_binding.dart';

Future<bool> _isFirstWorkerRequest(
  PartnerDatabase database,
  String assignmentId,
  String requestId,
) async {
  final expected = requestId.trim();
  if (expected.isEmpty) return false;
  if (expected !=
      enforcePartnerRequestId(
        assignmentId: assignmentId,
        rawRequestId: expected,
      )) {
    return false;
  }
  final rows = await database
      .customSelect(
        'SELECT request_id, intent FROM worker_deliveries '
        'WHERE assignment_id = ? ORDER BY rowid ASC LIMIT 1',
        variables: <Variable<Object>>[Variable<String>(assignmentId)],
      )
      .get();
  if (rows.isEmpty) return false;
  return rows.first.read<String>('request_id') == expected &&
      rows.first.read<String>('intent') == RequestIntent.nextStep.wire;
}

WorkLabels _assignmentLabels(
  WorkerAssignmentRow assignment,
  WorkLabels? supplied,
) {
  if (supplied != null) return supplied;
  final title = assignment.title.trim();
  final goal = assignment.description.trim();
  return WorkLabels(
    title: title.isEmpty ? '工作' : title,
    goal: goal.isEmpty ? null : goal,
  );
}

bool _sameTargets(List<InputTarget> a, List<InputTarget> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].kind != b[i].kind || a[i].targetId != b[i].targetId) {
      return false;
    }
  }
  return true;
}

bool _sameMaterials(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

extension AssignmentWorkBindingRecovery on AssignmentWorkBinding {
  /// Build a writer grant for startup recovery and then import every durable
  /// binding. Callers get no runtime unless a current authenticated identity,
  /// readable work labels and at least one live assignment all agree.
  Future<AssignmentWorkRuntime?> runtimeFor({
    required String persona,
    Map<WorkKey, WorkLabels> labels = const <WorkKey, WorkLabels>{},
    Iterable<HostAskEntry> pendingAsks = const [],
  }) async {
    final viewGrant = await view(persona: persona, pendingAsks: pendingAsks);
    if (viewGrant == null) return null;
    return _runtimeForGrant(
      grant: viewGrant,
      labels: labels,
      pendingAsks: pendingAsks,
    );
  }

  Future<AssignmentWorkRuntime?> runtimeForSource({
    required String persona,
    required VerifiedWorkSource source,
    Map<WorkKey, WorkLabels> labels = const <WorkKey, WorkLabels>{},
    Iterable<HostAskEntry> pendingAsks = const [],
  }) async {
    final viewGrant = await view(
      persona: persona,
      pendingAsks: pendingAsks,
      persistedIdentity: source,
    );
    if (viewGrant == null) return null;
    return _runtimeForGrant(
      grant: viewGrant,
      labels: labels,
      pendingAsks: pendingAsks,
    );
  }

  Future<AssignmentWorkRuntime?> _runtimeForGrant({
    required VerifiedWorkView grant,
    required Map<WorkKey, WorkLabels> labels,
    required Iterable<HostAskEntry> pendingAsks,
  }) async {
    final epoch = _epochOf(grant.scope);
    final bindings = await _rowsFor(grant.scope, grant.source, liveOnly: true);
    final assignments = <String, WorkKey>{};
    final verifiedLabels = <WorkKey, WorkLabels>{};
    final originals = <String, List<Map<String, Object?>>>{};
    for (final row in bindings) {
      if (!grant.assignments.contains(row.assignmentId)) continue;
      if (!await _bindingVerified(row, grant.scope, grant.source, originals)) {
        continue;
      }
      final assignment = await _assignment(
        row.assignmentId,
        grant.scope.persona,
      );
      if (!_assignmentMatches(assignment, row, grant.source, grant.scope)) {
        continue;
      }
      final key = (scope: grant.scope, workId: row.workId);
      final label = _assignmentLabels(assignment!, labels[key]);
      assignments[row.assignmentId] = key;
      verifiedLabels[key] = label;
    }
    if (!current() ||
        epoch != _epochOf(grant.scope) ||
        (grant.stillAuthorized?.call() ?? true) == false ||
        assignments.isEmpty) {
      return null;
    }
    bool active() =>
        current() &&
        epoch == _epochOf(grant.scope) &&
        (grant.stillAuthorized?.call() ?? true);
    final ProvenRosterScopePort? rosterPort = identity is ProvenRosterScopePort
        ? identity as ProvenRosterScopePort
        : null;
    final ProvenAccountLink? link = rosterPort == null
        ? null
        : await rosterPort.provenLinkFor(grant.scope.persona);
    if (!active()) return null;
    final runtime = await _bindingRuntime(
      provenLink:
          link != null &&
              link.coversWork(grant.scope) &&
              link.coversSource(
                account: grant.source.account,
                device: grant.source.device,
                service: grant.source.service,
              )
          ? link
          : null,
      binding: this,
      scope: grant.scope,
      source: grant.source,
      owner: grant.scope.account,
      localDevice: grant.source.device,
      legacyProducer: 'worker:binding-import',
      legacyVerifier: 'verified:${grant.source.device}',
      current: active,
      allowsWork: (key) => active() && verifiedLabels.containsKey(key),
      boundAssignment: (id, key) =>
          active() && assignments[id] == key && grant.assignments.contains(id),
      labels: (key) => verifiedLabels[key],
    );
    if (runtime == null || !active()) return null;
    return AssignmentWorkRuntime(
      binding: this,
      runtime: runtime,
      assignments: Map.unmodifiable(assignments),
    );
  }

  /// Rehydrate the durable binding and import it into the work graph on
  /// restart. No new grant is inferred from a title or report.
  Future<bool> recover({
    required String persona,
    Map<WorkKey, WorkLabels> labels = const <WorkKey, WorkLabels>{},
    Iterable<HostAskEntry> pendingAsks = const [],
  }) async {
    final resolved = await runtimeFor(
      persona: persona,
      labels: labels,
      pendingAsks: pendingAsks,
    );
    if (resolved == null) return false;
    final imported = await resolved.importVerified();
    return imported >= 0 && current();
  }

  /// The only offline source accepted by the board. It must already have a
  /// non-revoked durable binding and is never derived from another account.
  Future<VerifiedWorkSource?> persistedSourceFor({
    required String persona,
    required VerifiedWorkSource requested,
  }) async {
    bool sameRequested() => current() && identity?.current() == requested;
    if (!sameRequested()) return null;
    if (requested.account.trim().isEmpty ||
        requested.device.trim().isEmpty ||
        requested.service.trim().isEmpty ||
        persona.trim().isEmpty) {
      return null;
    }
    final scope = (account: requested.account, persona: persona);
    final source = _sourceOf(requested);
    final rows = await _rowsFor(scope, source, liveOnly: true);
    if (rows.isEmpty || !sameRequested()) return null;
    final originals = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      if (await _bindingVerified(row, scope, source, originals)) {
        return sameRequested() ? requested : null;
      }
    }
    return null;
  }
}

extension AssignmentWorkBindingGrantResolution on AssignmentWorkBinding {
  Future<VerifiedWorkViewResolution> resolveGrantView({
    required String persona,
    Iterable<HostAskEntry> pendingAsks = const [],
  }) async {
    if (persona.trim().isEmpty) {
      return const VerifiedWorkViewResolution.unverified();
    }
    final resolved = identity;
    if (resolved is ResolvingAssignmentWorkIdentityPort) {
      final result = await resolved.resolve();
      if (result.identity == null) {
        final persistedPort = resolved is PersistedAssignmentWorkIdentityPort
            ? resolved as PersistedAssignmentWorkIdentityPort
            : null;
        if (result.status == 'unavailable' && persistedPort != null) {
          final generation =
              resolved is ConnectionScopedAssignmentWorkIdentityPort
              ? result.generation
              : null;
          final persisted = persistedPort.lastVerified;
          if (persisted != null) {
            return resolveGrantPersisted(
              persona: persona,
              source: _sourceOf(persisted),
              pendingAsks: pendingAsks,
              authorizationGeneration: generation,
            );
          }
        }
        return VerifiedWorkViewResolution.unverified(
          hiddenAssignments: await _hiddenBindings(persona),
        );
      }
      final verified = result.identity!;
      if (!_validVerified(verified)) {
        return VerifiedWorkViewResolution.unverified(
          hiddenAssignments: await _hiddenBindings(persona),
        );
      }
      return _resolveGrantLive(
        persona: persona,
        verified: verified,
        proof: _proofFor(this, verified),
        pendingAsks: pendingAsks,
      );
    }
    final verified = identity?.current();
    final persistedPort = resolved is PersistedAssignmentWorkIdentityPort
        ? resolved as PersistedAssignmentWorkIdentityPort
        : null;
    if (verified == null && !current() && persistedPort != null) {
      final generation = resolved is ConnectionScopedAssignmentWorkIdentityPort
          ? resolved.authorizationGeneration
          : null;
      final persisted = persistedPort.lastVerified;
      if (persisted != null) {
        return resolveGrantPersisted(
          persona: persona,
          source: _sourceOf(persisted),
          pendingAsks: pendingAsks,
          authorizationGeneration: generation,
        );
      }
    }
    if (!_validVerified(verified)) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    return _resolveGrantLive(
      persona: persona,
      verified: verified!,
      proof: _proofFor(this, verified),
      pendingAsks: pendingAsks,
    );
  }

  Future<VerifiedWorkViewResolution> _resolveGrantLive({
    required String persona,
    required VerifiedWorkSource verified,
    required _IdentityProof? proof,
    required Iterable<HostAskEntry> pendingAsks,
  }) async {
    final scope = (account: verified.account, persona: persona);
    final source = _sourceOf(verified);
    final epoch = _epochOf(scope);
    final allRows = await _rowsFor(scope, source, liveOnly: false);
    bool sameVerified() => proof != null && _proofStillCurrent(this, proof);
    if (!sameVerified() || epoch != _epochOf(scope)) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona, verified: verified),
      );
    }
    if (allRows.isEmpty) {
      return VerifiedWorkViewResolution.noBindings(
        source,
        hiddenAssignments: await _hiddenBindings(persona, verified: verified),
      );
    }
    final liveRows = [
      for (final row in allRows)
        if (row.revokedAtMicros == null) row,
    ];
    if (liveRows.isEmpty) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona, verified: verified),
      );
    }
    final grant = await _buildView(
      scope: scope,
      source: source,
      rows: liveRows,
      pendingAsks: pendingAsks,
      epoch: epoch,
      offline: false,
      proof: proof,
    );
    if (!sameVerified() || epoch != _epochOf(scope)) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona, verified: verified),
      );
    }
    if (grant != null) {
      return VerifiedWorkViewResolution(
        state: VerifiedWorkViewState.ready,
        grant: grant,
        source: source,
      );
    }
    return VerifiedWorkViewResolution(
      state: VerifiedWorkViewState.ready,
      source: source,
      grant: VerifiedWorkView(
        (account: verified.account, persona: persona),
        source,
        sessions: const {},
        assignments: const {},
        labels: const {},
        canRead: (_) => false,
        stillAuthorized: () =>
            epoch == _epochOf(scope) &&
            proof != null &&
            _proofStillCurrent(this, proof),
        pendingAsks: pendingAsks,
      ),
    );
  }

  Future<VerifiedWorkViewResolution> resolveGrantPersisted({
    required String persona,
    required SourceKey source,
    required Iterable<HostAskEntry> pendingAsks,
    required int? authorizationGeneration,
  }) async {
    final scope = (account: source.account, persona: persona);
    final epoch = _epochOf(scope);
    bool sameOfflineBoundary() =>
        _offlineBoundaryCurrent(this, authorizationGeneration);
    if (epoch != _epochOf(scope)) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    if (!sameOfflineBoundary()) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    final allRows = await _rowsFor(scope, source, liveOnly: false);
    if (epoch != _epochOf(scope)) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    if (!sameOfflineBoundary()) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    if (allRows.isEmpty) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    final liveRows = [
      for (final row in allRows)
        if (row.revokedAtMicros == null) row,
    ];
    if (liveRows.isEmpty) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    final offlineProof = _offlineProofFor(this, (
      account: source.account,
      device: source.device,
      service: source.service,
    ), authorizationGeneration: authorizationGeneration);
    final grant = await _buildView(
      scope: scope,
      source: source,
      rows: liveRows,
      pendingAsks: pendingAsks,
      epoch: epoch,
      offline: true,
      proof: null,
      offlineProof: offlineProof,
    );
    if (epoch != _epochOf(scope)) {
      return VerifiedWorkViewResolution.revoked(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    if (!sameOfflineBoundary()) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    if (grant == null) {
      return VerifiedWorkViewResolution.unverified(
        hiddenAssignments: await _hiddenBindings(persona),
      );
    }
    return VerifiedWorkViewResolution(
      state: VerifiedWorkViewState.ready,
      source: source,
      grant: grant,
    );
  }
}
