import '../core/work/work_account_scope.dart';

typedef VerifiedWorkSource = ({String account, String device, String service});

/// Supplies only the currently authenticated client identity.
///
/// It must not derive identity from message text, a task title or a report.
abstract interface class AssignmentWorkIdentityPort {
  VerifiedWorkSource? current();
}

abstract interface class ResolvingAssignmentWorkIdentityPort
    implements AssignmentWorkIdentityPort {
  Future<AssignmentWorkIdentityResolution> resolve({Duration timeout});
}

/// Waits for an already-started verification without creating a new request.
abstract interface class AwaitingAssignmentWorkIdentityPort
    implements ResolvingAssignmentWorkIdentityPort {
  Future<AssignmentWorkIdentityResolution> awaitResolution();
}

/// A connection-scoped authorization epoch, separate from the durable source.
///
/// A reconnect always advances this epoch, even when the account, device,
/// storage scope and transport generation happen to be identical.
abstract interface class ConnectionScopedAssignmentWorkIdentityPort
    implements AssignmentWorkIdentityPort {
  int get authorizationGeneration;
}

abstract interface class PersistedAssignmentWorkIdentityPort {
  VerifiedWorkSource? get lastVerified;
}

/// A connection that can also prove which roster storage scope it belongs to.
///
/// The roster and the work graph keep their own released storage keys, so a
/// caller that needs to relate the two must ask the authenticated connection
/// instead of deriving one key from the other. Returns null whenever the
/// correspondence cannot be proven for the requested companion.
abstract interface class ProvenRosterScopePort {
  Future<ProvenAccountLink?> provenLinkFor(String persona);
}

final class AssignmentWorkIdentityResolution {
  const AssignmentWorkIdentityResolution({
    required this.identity,
    required this.status,
    required this.generation,
    this.retryable = false,
  });

  final VerifiedWorkSource? identity;
  final String status;
  final int generation;
  final bool retryable;
}

/// Explicitly injected local installation identity.
///
/// This adapter is only for a caller that can prove a local account and device
/// from shell-owned state. It never infers identity from message text.
final class LocalAssignmentWorkIdentity
    implements AssignmentWorkIdentityPort, ProvenRosterScopePort {
  LocalAssignmentWorkIdentity({
    required String account,
    required String device,
    required String service,
    bool Function()? current,
    String? rosterAccount,
  }) : _identity =
           account.trim().isEmpty ||
               device.trim().isEmpty ||
               service.trim().isEmpty
           ? null
           : (
               account: account.trim(),
               device: device.trim(),
               service: service.trim(),
             ),
       _current = current ?? (() => true),
       _rosterAccount = rosterAccount?.trim();

  final VerifiedWorkSource? _identity;
  final bool Function() _current;
  final String? _rosterAccount;

  @override
  VerifiedWorkSource? current() => _current() ? _identity : null;

  /// The roster storage scope this injected identity was explicitly proven for.
  ///
  /// Callers that inject a local identity must also supply the roster scope
  /// they can prove. Without it no ownership write resolves a recipient.
  @override
  Future<ProvenAccountLink?> provenLinkFor(String persona) async {
    final String clean = persona.trim();
    final String? roster = _rosterAccount;
    final VerifiedWorkSource? source = _identity;
    if (clean.isEmpty || roster == null || roster.isEmpty || source == null) {
      return null;
    }
    return ProvenAccountLink(
      rosterAccount: roster,
      workAccount: source.account,
      persona: clean,
      installation: '',
      serverOrigin: '',
      provider: '',
      host: source.device,
      service: source.service,
    );
  }
}

final class AssignmentWorkBindingResult {
  const AssignmentWorkBindingResult({
    required this.status,
    this.workId,
    this.reason,
    this.continuation,
  });

  final String status;
  final String? workId;
  final String? reason;

  /// Resolves a pending identity wait through the original binding request.
  /// Runtime-only; never serialized and never authorizes a new send.
  final Future<AssignmentWorkBindingResult>? continuation;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status,
    if (workId != null) 'workId': workId,
    if (reason != null) 'reason': reason,
  };
}
