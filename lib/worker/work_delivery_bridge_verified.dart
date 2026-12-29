part of 'work_delivery_bridge.dart';

/// One live assignment binding whose authority and original user message were
/// both rechecked by the same authenticated identity as the work query.
final class VerifiedWorkBinding {
  const VerifiedWorkBinding({
    required this.binding,
    required this.assignment,
    required this.source,
    required this.messageDigest,
    required this.current,
  });

  final AssignmentWorkBindingRow binding;
  final WorkerAssignmentRow assignment;
  final SourceKey source;
  final String messageDigest;
  final bool Function() current;

  bool get stillCurrent => current();
}

extension WorkDeliveryBridgeVerification on WorkDeliveryBridge {
  Future<VerifiedWorkBinding?> verifiedBindingFor(WorkKey work) async {
    final proof = await _resolveProof();
    if (proof == null) return null;
    final binding = AssignmentWorkBinding(
      database: database,
      identity: _identity,
      current: _current,
      clock: _clock,
      delivery: support,
    );
    final verified = await binding.view(persona: work.scope.persona);
    if (verified == null ||
        verified.scope != work.scope ||
        verified.source.account != work.scope.account ||
        !verified.labels.containsKey(work) ||
        !_sameProof(proof)) {
      return null;
    }
    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
              (row) =>
                  row.accountKey.equals(work.scope.account) &
                  row.personaKey.equals(work.scope.persona) &
                  row.workId.equals(work.workId) &
                  row.provider.equals(verified.source.provider) &
                  row.sourceAccount.equals(verified.source.account) &
                  row.device.equals(verified.source.device) &
                  row.service.equals(verified.source.service) &
                  row.revokedAtMicros.isNull(),
            ))
            .get();
    if (rows.length != 1) return null;
    final row = rows.single;
    if (!verified.assignments.contains(row.assignmentId)) return null;
    final assignment = await _liveAssignment(row, proof.verified);
    if (assignment == null || !_sameProof(proof)) return null;
    return VerifiedWorkBinding(
      binding: row,
      assignment: assignment,
      source: verified.source,
      messageDigest: row.messageDigest,
      current: () =>
          _sameProof(proof) &&
          (verified.stillAuthorized?.call() ?? true) &&
          _current(),
    );
  }
}
