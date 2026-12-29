part of 'work_legacy_linkage.dart';

/// 持久绑定查询、当前授权解析与统一工作运行时构造。绑定查询不信任
/// 业务行里的标题、摘要或报告自述。验收写回前的边界复核也在这里复核同一份绑定。
extension _LegacyWorkBindingLookup on LegacyWorkLinkage {
  Future<_BoundLookup> _boundFor({
    required String assignmentId,
    required String persona,
  }) async {
    final rows = await (partnerDatabase.select(
      partnerDatabase.assignmentWorkBindings,
    )..where((row) => row.assignmentId.equals(assignmentId))).get();
    if (rows.isEmpty) return const _BoundLookup.unbound();
    if (rows.length != 1) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'binding-conflict',
          message: '这份派工存在冲突的绑定记录，未办理',
        ),
      );
    }
    final row = rows.single;
    final effectivePersona = persona.trim();
    if (row.personaKey != effectivePersona ||
        row.revokedAtMicros != null ||
        effectivePersona.trim().isEmpty) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'revoked',
          message: '这份统一工作的授权已失效，未办理',
        ),
      );
    }
    final binding = _binding;
    if (binding != null && !binding.current()) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'authorization',
          message: '当前连接不能确认这份统一工作，未办理',
        ),
      );
    }
    final resolution = await _resolve(effectivePersona);
    final grant = resolution.grant;
    if (resolution.state != VerifiedWorkViewState.ready ||
        grant == null ||
        !grant.assignments.contains(assignmentId) ||
        !(grant.stillAuthorized?.call() ?? true) ||
        row.accountKey != grant.scope.account ||
        row.personaKey != grant.scope.persona ||
        row.provider != grant.source.provider ||
        row.sourceAccount != grant.source.account ||
        row.device != grant.source.device ||
        row.service != grant.source.service) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'authorization',
          message: '当前连接不能确认这份统一工作，未办理',
        ),
      );
    }
    final assignment =
        await (partnerDatabase.select(partnerDatabase.workerAssignments)
              ..where((assignment) => assignment.id.equals(assignmentId)))
            .getSingleOrNull();
    if (!LegacyWorkLinkage._assignmentTargetMatches(assignment, row)) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'scope',
          message: '派工目标身份与统一工作不一致，未办理',
        ),
      );
    }
    final key = (scope: grant.scope, workId: row.workId);
    if (grant.canRead?.call(key) == false || !grant.labels.containsKey(key)) {
      return _BoundLookup.denied(
        const LegacyWorkGuardResult(
          ok: false,
          outcome: 'denied',
          reason: 'scope',
          message: '当前账户无法读取这份统一工作，未办理',
        ),
      );
    }
    return _BoundLookup.bound(_BoundWork(grant: grant, key: key, binding: row));
  }

  Future<VerifiedWorkViewResolution> _resolve(String persona) {
    final binding = _binding;
    if (binding != null) return binding.resolveView(persona: persona);
    final resolver = _resolveView;
    if (resolver != null) return resolver();
    final grant = _currentGrant?.call();
    if (grant == null || grant.scope.persona != persona) {
      return Future.value(const VerifiedWorkViewResolution.unverified());
    }
    return Future.value(
      VerifiedWorkViewResolution(
        state: VerifiedWorkViewState.ready,
        grant: grant,
        source: grant.source,
      ),
    );
  }

  WorkRuntime _runtime(_BoundWork bound) {
    bool active() =>
        bound.grant.canRead?.call(bound.key) != false &&
        (bound.grant.stillAuthorized?.call() ?? true);
    final tasks = TaskRepository(database: taskDatabase, clock: _clock);
    return WorkRuntime.authority(
      partnerDatabase,
      bound.key.scope,
      active,
      (key) => key == bound.key ? bound.grant.labels[key] : null,
      localDevice: bound.grant.source.device,
      clock: _clock,
      authority: WorkAuthority(
        source: bound.grant.source,
        owner: bound.key.scope.account,
        producer: 'legacy-linkage-producer',
        verifier: 'legacy-linkage-verifier',
        allows: (key) => key == bound.key && active(),
        boundAssignment: (id, key) => key == bound.key && active(),
        readOriginal: (_) async => null,
        inspect: (_) async =>
            const EvidenceVerdict('legacy-linkage-not-evidence', false),
        tasks: tasks,
        taskAllowed: (key, _, _) => key == bound.key && active(),
      ),
    );
  }
}

final class _BoundWork {
  const _BoundWork({
    required this.grant,
    required this.key,
    required this.binding,
  });
  final VerifiedWorkView grant;
  final WorkKey key;
  final AssignmentWorkBindingRow binding;
}

final class _BoundLookup {
  const _BoundLookup._({this.hadBinding = false, this.bound, this.denied});
  const _BoundLookup.unbound() : this._();
  const _BoundLookup.bound(_BoundWork value)
    : this._(hadBinding: true, bound: value);
  const _BoundLookup.denied(LegacyWorkGuardResult value)
    : this._(hadBinding: true, denied: value);

  final bool hadBinding;
  final _BoundWork? bound;
  final LegacyWorkGuardResult? denied;
}
