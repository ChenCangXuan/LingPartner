part of 'assignment_work_binding.dart';

/// One authenticated work runtime opened for an exact durable binding row.
final class AssignmentWorkRuntimeLease {
  const AssignmentWorkRuntimeLease({
    required this.bindingRow,
    required this.work,
    required this.opened,
    required this.scope,
    required this.source,
  });

  final AssignmentWorkBindingRow bindingRow;
  final WorkKey work;
  final OpenedWorkRuntime opened;
  final WorkScope scope;
  final SourceKey source;
}

Future<WorkRuntime?> _bindingRuntime({
  required AssignmentWorkBinding binding,
  ProvenAccountLink? provenLink,
  required WorkScope scope,
  required SourceKey source,
  required String owner,
  required String localDevice,
  required String legacyProducer,
  required String legacyVerifier,
  required bool Function() current,
  required bool Function(WorkKey) allowsWork,
  required bool Function(String, WorkKey) boundAssignment,
  required WorkLabels? Function(WorkKey) labels,
}) async {
  final delivery = binding.delivery;
  if (delivery != null) {
    try {
      final opened = await delivery.openRuntime(
        database: binding.database,
        scope: scope,
        source: source,
        owner: owner,
        localDevice: localDevice,
        clock: binding.clock,
        provenLink: provenLink,
        current: current,
        allowsWork: allowsWork,
        boundAssignment: boundAssignment,
        labels: labels,
      );
      return opened.runtime;
    } on Object {
      // A configured production chain never falls back to a no-original
      // authority. The caller keeps the binding pending instead.
      return null;
    }
  }
  return WorkRuntime.authority(
    binding.database,
    scope,
    current,
    labels,
    localDevice: localDevice,
    clock: binding.clock,
    provenLink: provenLink,
    authority: WorkAuthority(
      source: source,
      owner: owner,
      producer: legacyProducer,
      verifier: legacyVerifier,
      allows: allowsWork,
      boundAssignment: boundAssignment,
      readOriginal: (_) async => null,
      inspect: (_) async => EvidenceVerdict('binding-not-evidence', false),
      taskAllowed: (_, _, _) => false,
      handoffs: const {},
    ),
  );
}

extension AssignmentWorkDeliveryRuntime on AssignmentWorkBinding {
  /// Opens the production originals runtime for an already verified durable
  /// binding. Both the connection authorization generation and live row are
  /// checked again after opening.
  Future<AssignmentWorkRuntimeLease?> deliveryRuntimeFor({
    required AssignmentWorkBindingRow bindingRow,
    required VerifiedWorkSource verified,
  }) async {
    final delivery = this.delivery;
    if (delivery == null ||
        !current() ||
        !_validVerified(verified) ||
        bindingRow.revokedAtMicros != null) {
      return null;
    }
    final proof = _proofFor(this, verified);
    if (proof == null) return null;
    final source = _sourceOf(verified);
    final scope = (account: verified.account, persona: bindingRow.personaKey);
    if (bindingRow.accountKey != scope.account ||
        bindingRow.personaKey != scope.persona ||
        bindingRow.provider != source.provider ||
        bindingRow.sourceAccount != source.account ||
        bindingRow.device != source.device ||
        bindingRow.service != source.service ||
        bindingRow.workId.trim().isEmpty ||
        bindingRow.assignmentId.trim().isEmpty) {
      return null;
    }
    final epoch = _epochOf(scope);
    bool active() =>
        current() &&
        epoch == _epochOf(scope) &&
        _proofStillCurrent(this, proof);
    if (!active()) return null;
    final assignment = await _assignment(
      bindingRow.assignmentId,
      scope.persona,
    );
    if (assignment == null ||
        !_assignmentMatches(assignment, bindingRow, source, scope) ||
        !active()) {
      return null;
    }
    final currentRow =
        await (database.select(database.assignmentWorkBindings)..where(
              (r) =>
                  r.accountKey.equals(bindingRow.accountKey) &
                  r.personaKey.equals(bindingRow.personaKey) &
                  r.workId.equals(bindingRow.workId) &
                  r.provider.equals(bindingRow.provider) &
                  r.sourceAccount.equals(bindingRow.sourceAccount) &
                  r.device.equals(bindingRow.device) &
                  r.service.equals(bindingRow.service) &
                  r.scope.equals(bindingRow.scope) &
                  r.messageId.equals(bindingRow.messageId) &
                  r.assignmentId.equals(bindingRow.assignmentId) &
                  r.requestId.equals(bindingRow.requestId) &
                  r.authorityDigest.equals(bindingRow.authorityDigest) &
                  r.revokedAtMicros.isNull(),
            ))
            .getSingleOrNull();
    if (currentRow == null || !active()) return null;
    final work = (scope: scope, workId: currentRow.workId);
    final label = _assignmentLabels(assignment, labels?.call(work));
    final opened = await delivery.openRuntime(
      database: database,
      scope: scope,
      source: source,
      owner: scope.account,
      localDevice: source.device,
      clock: clock,
      current: active,
      allowsWork: (key) => active() && key == work,
      boundAssignment: (id, key) =>
          active() && id == currentRow.assignmentId && key == work,
      labels: (key) => key == work ? label : null,
    );
    if (!active()) return null;
    return AssignmentWorkRuntimeLease(
      bindingRow: currentRow,
      work: work,
      opened: opened,
      scope: scope,
      source: source,
    );
  }
}
