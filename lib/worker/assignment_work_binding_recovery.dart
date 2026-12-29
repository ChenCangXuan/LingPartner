part of 'assignment_work_binding.dart';

typedef _IdentityProof = ({
  VerifiedWorkSource source,
  int? authorizationGeneration,
});

bool _validVerified(VerifiedWorkSource? source) =>
    source != null &&
    source.account.trim().isNotEmpty &&
    source.device.trim().isNotEmpty &&
    source.service.trim().isNotEmpty;

SourceKey _sourceOf(VerifiedWorkSource source) => (
  provider: 'dsh',
  account: source.account,
  device: source.device,
  service: source.service,
);

_IdentityProof? _proofFor(
  AssignmentWorkBinding binding,
  VerifiedWorkSource source,
) {
  final port = binding.identity;
  if (port is ConnectionScopedAssignmentWorkIdentityPort) {
    if (port.current() != source) return null;
    return (
      source: source,
      authorizationGeneration: port.authorizationGeneration,
    );
  }
  return (source: source, authorizationGeneration: null);
}

_IdentityProof _offlineProofFor(
  AssignmentWorkBinding binding,
  VerifiedWorkSource source, {
  required int? authorizationGeneration,
}) {
  final port = binding.identity;
  if (port is ConnectionScopedAssignmentWorkIdentityPort) {
    return (
      source: source,
      authorizationGeneration: authorizationGeneration,
    );
  }
  return (source: source, authorizationGeneration: null);
}

bool _offlineBoundaryCurrent(
  AssignmentWorkBinding binding,
  int? authorizationGeneration,
) {
  final port = binding.identity;
  if (port is ConnectionScopedAssignmentWorkIdentityPort) {
    return authorizationGeneration != null &&
        port.authorizationGeneration == authorizationGeneration &&
        port.current() == null;
  }
  return true;
}

bool _proofStillCurrent(AssignmentWorkBinding binding, _IdentityProof proof) {
  if (!binding.current()) return false;
  final live = binding.identity?.current();
  if (live == null || live != proof.source) return false;
  final port = binding.identity;
  if (port is ConnectionScopedAssignmentWorkIdentityPort) {
    return proof.authorizationGeneration != null &&
        port.authorizationGeneration == proof.authorizationGeneration;
  }
  return proof.authorizationGeneration == null;
}

bool _offlineProofStillCurrent(
  AssignmentWorkBinding binding,
  _IdentityProof proof,
) {
  final port = binding.identity;
  if (port is ConnectionScopedAssignmentWorkIdentityPort) {
    return proof.authorizationGeneration != null &&
        port.authorizationGeneration == proof.authorizationGeneration &&
        port.current() == null;
  }
  return proof.authorizationGeneration == null;
}

AssignmentWorkBindingResult _pendingBinding({
  required AssignmentWorkBinding binding,
  required String assignmentId,
  required InputRef inputRef,
  required String requestId,
  required Future<AssignmentWorkIdentityResolution>? wait,
}) => AssignmentWorkBindingResult(
  status: 'pending',
  reason: 'identity-pending',
  continuation: wait == null
      ? null
      : _continuePendingBinding(
          binding: binding,
          assignmentId: assignmentId,
          inputRef: inputRef,
          requestId: requestId,
          wait: wait,
        ),
);

Future<AssignmentWorkBindingResult> _continuePendingBinding({
  required AssignmentWorkBinding binding,
  required String assignmentId,
  required InputRef inputRef,
  required String requestId,
  required Future<AssignmentWorkIdentityResolution> wait,
}) async {
  try {
    final next = await wait;
    if (next.identity == null) {
      return AssignmentWorkBindingResult(
        status: next.retryable ? 'pending' : 'denied',
        reason: next.retryable ? 'identity-pending' : 'identity-unverified',
      );
    }
    final live = binding.identity?.current();
    if (live == null) {
      return const AssignmentWorkBindingResult(
        status: 'denied',
        reason: 'revoked',
      );
    }
    if (live != next.identity) {
      return const AssignmentWorkBindingResult(
        status: 'denied',
        reason: 'identity-unverified',
      );
    }
    return await binding.bind(
      assignmentId: assignmentId,
      inputRef: inputRef,
      requestId: requestId,
    );
  } catch (_) {
    return const AssignmentWorkBindingResult(
      status: 'denied',
      reason: 'binding-failed',
    );
  }
}
