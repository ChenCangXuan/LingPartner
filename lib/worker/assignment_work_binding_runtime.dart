part of 'assignment_work_binding.dart';

final Expando<_AssignmentWorkRevocationLedger> _revocationLedgers =
    Expando<_AssignmentWorkRevocationLedger>('assignment-work-revocation');

_AssignmentWorkRevocationLedger _revocationLedgerOf(PartnerDatabase db) =>
    _revocationLedgers[db] ??= _AssignmentWorkRevocationLedger();

final class _AssignmentWorkRevocationLedger {
  final Map<WorkScope, int> _epochs = <WorkScope, int>{};

  int epochOf(WorkScope scope) => _epochs[scope] ?? 0;

  void revoke(WorkScope scope) {
    _epochs[scope] = epochOf(scope) + 1;
  }
}

final class AssignmentWorkRuntime {
  const AssignmentWorkRuntime({
    required this.binding,
    required this.runtime,
    required this.assignments,
  });

  final AssignmentWorkBinding binding;
  final WorkRuntime runtime;
  final Map<String, WorkKey> assignments;

  Future<int> importVerified() => runtime.importAssignments(assignments);

  Future<Mutation> bindOwner(
    WorkKey key, {
    required String actionId,
    required String leadId,
    required int expectedOwnerGeneration,
    required int acceptedRev,
    required int expectedRecordVersion,
    Iterable<String> itemRefs = const <String>[],
  }) => runtime.bindOwner(
    key,
    actionId: actionId,
    leadId: leadId,
    expectedOwnerGeneration: expectedOwnerGeneration,
    acceptedRev: acceptedRev,
    expectedRecordVersion: expectedRecordVersion,
    itemRefs: itemRefs,
  );

  Future<List<WorkOwnershipEvent>> ownershipHistory(WorkKey key) =>
      runtime.ownershipHistory(key);

  Future<bool> revokeAll({required DateTime at}) async {
    final micros = at.toUtc().microsecondsSinceEpoch;
    final updated =
        await (binding.database.update(binding.database.assignmentWorkBindings)
              ..where(
                (r) =>
                    r.accountKey.equals(runtime.scope.account) &
                    r.personaKey.equals(runtime.scope.persona) &
                    r.revokedAtMicros.isNull(),
              ))
            .write(
              AssignmentWorkBindingsCompanion(revokedAtMicros: Value(micros)),
            );
    _revocationLedgerOf(binding.database).revoke(runtime.scope);
    return updated > 0;
  }
}
