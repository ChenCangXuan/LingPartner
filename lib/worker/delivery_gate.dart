import '../core/work/work_ports.dart';
import '../core/work/work_types.dart';
import 'work_evidence.dart';

/// Only the worker supplies material readers and independent inspectors.
/// UI requests cannot supply a trusted verdict, an inspector or an actor.
final class DeliveryGate {
  const DeliveryGate(this._service);
  final WorkService _service;

  Future<Mutation> present(
    Actor producer,
    String id,
    int baseVersion,
    ArtifactRef ref,
  ) => _service.apply(
    producer,
    WorkCommand(
      ref.work,
      id,
      baseVersion,
      ref.rev,
      ref.originalRef,
      Present(ref.part, ref.material, ref.version, ref.originalRef),
    ),
  );

  Future<Mutation> verify(
    Actor verifier,
    String id,
    int baseVersion,
    ArtifactRef expected, {
    required ReadOriginal read,
    required InspectOriginal check,
  }) async {
    if (verifier.scope != expected.work.scope ||
        verifier.role != WorkRole.verifier ||
        verifier.id.trim().isEmpty ||
        expected.originalRef.trim().isEmpty) {
      return const Mutation(MutationStatus.denied, 0, reason: 'scope');
    }
    final original = await read(expected);
    if (original == null || !original.readable) {
      return const Mutation(MutationStatus.unknown, 0, reason: 'unreadable');
    }
    if (original.hasSnapshotFields && !original.hasValidSnapshot) {
      return const Mutation(MutationStatus.unknown, 0, reason: 'unreadable');
    }
    if (!expected.matches(original.ref)) {
      return const Mutation(
        MutationStatus.stale,
        0,
        reason: 'material-version',
      );
    }
    if (original.producer.trim().isEmpty || original.producer == verifier.id) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'independent-evidence',
      );
    }
    final verdict = await check(original);
    if (verdict == null ||
        verdict.proofRef.trim().isEmpty ||
        verdict.proofRef == expected.originalRef) {
      return const Mutation(
        MutationStatus.unknown,
        0,
        reason: 'missing-evidence',
      );
    }
    if (original.hasSnapshotFields &&
        (verdict.subject != original.bindingKey ||
            verdict.method.trim().isEmpty ||
            verdict.basis.trim().isEmpty)) {
      return const Mutation(
        MutationStatus.unknown,
        0,
        reason: 'evidence-mismatch',
      );
    }
    if (original.hasSnapshotFields) {
      final confirmed = await read(expected);
      if (confirmed == null ||
          !confirmed.readable ||
          !confirmed.hasValidSnapshot ||
          !confirmed.ref.matches(original.ref) ||
          confirmed.bindingKey != original.bindingKey) {
        return const Mutation(
          MutationStatus.unknown,
          0,
          reason: 'authorization-changed',
        );
      }
    }
    return _service.apply(
      verifier,
      WorkCommand(
        expected.work,
        id,
        baseVersion,
        expected.rev,
        expected.originalRef,
        Check(
          expected.part,
          expected.material,
          expected.version,
          verdict.proofRef,
          verdict.passed,
          originalRef: expected.originalRef,
          producer: original.producer,
        ),
      ),
    );
  }

  Future<Mutation> close(Actor actor, WorkCommand command) async {
    if (command.change is! CloseWork) {
      return const Mutation(MutationStatus.denied, 0, reason: 'close-only');
    }
    return _service.apply(actor, command);
  }
}
