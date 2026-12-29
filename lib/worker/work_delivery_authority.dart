import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart' show SourceKey;
import '../router/input_ref.dart';
import 'work_delivery_bridge.dart';
import 'work_delivery_registry.dart';
import 'work_delivery_support.dart';

/// Trusted application entry for authoring delivery requirements and for
/// supplying associations the shell can prove from its authenticated state.
///
/// Install the production bridge first, then obtain this service with
/// [workDeliveryAuthorityOf]. Reports and model output must never call it.
final class WorkDeliveryAuthority {
  WorkDeliveryAuthority(this._bridge, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final WorkDeliveryBridge _bridge;
  final DateTime Function() _clock;

  WorkDeliverySupport get _support => _bridge.support;

  /// Pending observations available for trusted association. Their raw proof
  /// fields remain locator hints and are not evidence for this API.
  Future<List<WorkMaterialCandidate>> pendingCandidates({
    int? limit = 256,
    WorkKey? work,
  }) => _support.registry.then(
    (registry) => registry.candidates(
      statuses: const {'pending', 'presented'},
      limit: limit,
      work: work,
    ),
  );

  /// Declares the exact requirements for one captured user input. Every part
  /// must carry the real material version authorized by the caller.
  Future<void> authorizeInputRequirements({
    required WorkScope scope,
    required SourceKey source,
    required InputRef inputRef,
    required TrustedWorkRequirements requirements,
  }) async {
    _checkRequirements(requirements);
    await _support.declareInputRequirements(
      scope: scope,
      source: source,
      inputRef: inputRef,
      requirements: requirements,
      clock: _clock,
    );
    await _bridge.processPending();
  }

  /// Declares one later work revision before its trusted SetRequirements
  /// command is applied. Replays the pending queue after the declaration.
  Future<void> authorizeRevisionRequirements({
    required WorkKey work,
    required int rev,
    required String sourceRef,
    required String authorityDigest,
    required String messageDigest,
    required TrustedWorkRequirements requirements,
  }) async {
    _checkRequirements(requirements);
    await _support.declareRevisionRequirements(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
      authorityDigest: authorityDigest,
      messageDigest: messageDigest,
      requirements: requirements,
      clock: _clock,
    );
    await _bridge.processPending();
  }

  /// Publishes one user/application-authorized requirements revision for an
  /// existing verified work and applies its SetRequirements command.
  ///
  /// This is the reliable entry for a work-detail review surface: the work id
  /// and exact requirements come from the trusted caller, the current binding
  /// supplies source identity, and the version/message digests never come from
  /// a report. Pending observations are replayed after a committed revision.
  Future<Mutation> authorizeWorkRequirements({
    required WorkKey work,
    required TrustedWorkRequirements requirements,
    bool replayPending = true,
  }) async {
    _checkRequirements(requirements);
    final verified = await _bridge.verifiedBindingFor(work);
    if (verified == null || verified.messageDigest.trim().isEmpty) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'original-unverified',
      );
    }
    final access = await _bridge.trustedWorkAccessFor(work);
    if (access == null ||
        !_sameBinding(access.binding, verified.binding) ||
        !verified.stillCurrent) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'work-unverified',
      );
    }
    if (!access.editable) {
      return const Mutation(MutationStatus.pending, 0, reason: 'work-frozen');
    }
    final registry = await _support.registry;
    final existing = registry.requirementsFor(
      work: work,
      rev: access.currentRev,
      sourceRef: access.currentSourceRef,
    );
    if (existing != null &&
        workRequirementDigest(existing) ==
            workRequirementDigest(requirements)) {
      if (replayPending) await _bridge.processPending();
      return const Mutation(MutationStatus.duplicate, 0);
    }
    final rev = access.nextRev;
    final requirementDigest = workRequirementDigest(requirements);
    final sourceRef =
        'trusted-requirements:${work.workId}:rev:$rev:'
        '${requirementDigest.substring(0, 16)}';
    final authorityDigest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object?>[
              access.binding.authorityDigest,
              verified.messageDigest,
              work.scope.account,
              work.scope.persona,
              work.workId,
              access.currentRev,
              access.currentSourceRef,
              rev,
              sourceRef,
              requirementDigest,
            ]),
          ),
        )
        .toString();
    final rechecked = await _bridge.trustedWorkAccessFor(work);
    if (rechecked == null ||
        !_sameBinding(rechecked.binding, access.binding) ||
        rechecked.currentRev != access.currentRev ||
        rechecked.currentSourceRef != access.currentSourceRef ||
        !verified.stillCurrent) {
      return const Mutation(
        MutationStatus.denied,
        0,
        reason: 'authorization-changed',
      );
    }
    await _support.bindDeclaredRequirements(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
      authorityDigest: authorityDigest,
      messageDigest: verified.messageDigest,
      requirements: requirements,
      clock: _clock,
    );
    final mutation = await _bridge.applyOwnerRequirements(
      work: work,
      targetRev: rev,
      sourceRef: sourceRef,
      commandId: 'trusted-requirements:${work.workId}:$rev',
      change: SetRequirements([
        for (final part in requirements.parts) part.part,
      ], reopen: true),
    );
    if (mutation.status == MutationStatus.applied ||
        mutation.status == MutationStatus.duplicate) {
      if (replayPending) await _bridge.processPending();
    }
    return mutation;
  }

  /// Associates one pending observation with proven dispatch facts. Use the
  /// exact candidate returned by [pendingCandidates]; never copy version,
  /// round, part or path claims from a model report.
  Future<void> authorizeDelivery({
    required String candidateId,
    required WorkKey work,
    required int rev,
    required String partId,
    required String materialId,
    required int version,
    String? versionRef,
    bool replayPending = true,
  }) async {
    await _support.registry.then(
      (registry) => registry.authorizeDelivery(
        candidateId: candidateId,
        work: work,
        rev: rev,
        partId: partId,
        materialId: materialId,
        version: version,
        versionRef: versionRef,
        recordedAt: _clock(),
      ),
    );
    if (replayPending) await _bridge.processPending();
  }

  Future<void> processPending({WorkKey? work}) =>
      _bridge.processPending(work: work);

  static void _checkRequirements(TrustedWorkRequirements requirements) {
    if (!requirements.isValid) {
      throw ArgumentError('invalid trusted work requirements');
    }
    if (requirements.parts.any((part) => part.version == null)) {
      throw ArgumentError('trusted material version is required');
    }
  }

  static bool _sameBinding(
    AssignmentWorkBindingRow left,
    AssignmentWorkBindingRow right,
  ) =>
      left.assignmentId == right.assignmentId &&
      left.requestId == right.requestId &&
      left.accountKey == right.accountKey &&
      left.personaKey == right.personaKey &&
      left.workId == right.workId &&
      left.provider == right.provider &&
      left.sourceAccount == right.sourceAccount &&
      left.device == right.device &&
      left.service == right.service &&
      left.scope == right.scope &&
      left.messageId == right.messageId &&
      left.authorityDigest == right.authorityDigest &&
      left.messageDigest == right.messageDigest &&
      left.revokedAtMicros == null &&
      right.revokedAtMicros == null;
}

WorkDeliveryAuthority? workDeliveryAuthorityOf(PartnerDatabase database) {
  final bridge = workDeliveryBridgeOf(database);
  return bridge == null ? null : WorkDeliveryAuthority(bridge);
}
