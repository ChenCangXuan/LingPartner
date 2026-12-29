import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dsh_client/dsh_client.dart' show SessionLogEvent, ToolCallEvent;
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart' show SourceKey;
import '../data/db/work_store.dart' show PartnerWorkStore;
import '../data/session_history_store.dart';
import '../router/input_ref.dart';
import '../router/session_entry_json.dart';
import 'assignment_work_binding.dart';
import 'deliverable_ingest_helper.dart';
import 'models/workpad_proof_models.dart';
import 'work_delivery_registry.dart';
import 'work_delivery_material_reader.dart';
import 'work_delivery_support.dart';
import 'work_evidence.dart';
import 'work_follow_up_cycle.dart';
import 'work_original_files.dart';
import 'work_original_store.dart';
import 'work_query.dart' show WorkLabels;
import 'work_runtime.dart';

part 'work_delivery_bridge_drive.dart';
part 'work_delivery_bridge_follow_up.dart';
part 'work_delivery_bridge_read.dart';
part 'work_delivery_bridge_tail.dart';
part 'work_delivery_bridge_verified.dart';

final Expando<WorkDeliveryBridge> _workDeliveryBridges =
    Expando<WorkDeliveryBridge>('work-delivery-bridge');

const int _maxOriginalBytes = 20 * 1024 * 1024;

typedef _DeliveryProof = ({VerifiedWorkSource verified, int? generation});
typedef _CandidateMaterial = ({
  Uint8List bytes,
  String fileName,
  String versionRef,
  bool originalSource,
});
typedef _CandidateRead = ({_CandidateMaterial? material, String? failure});

enum _DeliverySourceFailure { authorization, assignment, session, candidate }

typedef _BoundAttachments = ({
  List<PersistedChatAttachment> attachments,
  List<String> materialVersions,
});

final class TrustedWorkAccess {
  const TrustedWorkAccess({
    required this.work,
    required this.source,
    required this.binding,
    required this.currentRev,
    required this.currentSourceRef,
    required this.nextRev,
    required this.editable,
  });

  final WorkKey work;
  final SourceKey source;
  final AssignmentWorkBindingRow binding;
  final int currentRev;
  final String currentSourceRef;
  final int nextRev;
  final bool editable;
}

WorkDeliveryBridge? workDeliveryBridgeOf(PartnerDatabase database) =>
    _workDeliveryBridges[database];

Future<int> observeWorkPresentation({
  required PartnerDatabase database,
  required String? hostId,
  required String sessionId,
  required WorkerAssignmentRow? row,
  required SessionLogEvent event,
  required DateTime Function() clock,
  required bool historical,
}) async {
  final bridge = workDeliveryBridgeOf(database);
  if (bridge == null || row == null) return 0;
  return bridge.observePresented(
    hostId: hostId,
    sessionId: sessionId,
    row: row,
    event: event,
    clock: clock,
    historical: historical,
  );
}

Future<int> observeWorkReportProof({
  required PartnerDatabase database,
  required String? hostId,
  required String sessionId,
  required WorkerAssignmentRow row,
  required String eventRef,
  required List<ProofItem> proof,
  required Object? rawProof,
  required bool historical,
  required DateTime eventTime,
}) async {
  final bridge = workDeliveryBridgeOf(database);
  if (bridge == null) return 0;
  return bridge.observeReport(
    hostId: hostId,
    sessionId: sessionId,
    row: row,
    eventRef: eventRef,
    proof: proof,
    rawProof: rawProof,
    historical: historical,
    eventTime: eventTime,
  );
}

Future<void> processPendingWorkDelivery(
  PartnerDatabase database, {
  WorkKey? work,
}) async {
  await workDeliveryBridgeOf(database)?.processPending(work: work);
}

/// Production bridge from authenticated reports and displayed files into the
/// original store, current work revision and verification gate.
final class WorkDeliveryBridge {
  WorkDeliveryBridge._(
    this.database,
    this.support,
    this._identity,
    this._current,
    this._clock,
  );

  static void install({
    required PartnerDatabase database,
    required WorkDeliverySupport support,
    required AssignmentWorkIdentityPort? identity,
    required bool Function() current,
    DateTime Function()? clock,
  }) {
    if (support.filesDir.isEmpty || identity == null) return;
    final bridge = WorkDeliveryBridge._(
      database,
      support,
      identity,
      current,
      clock ?? DateTime.now,
    );
    _workDeliveryBridges[database] = bridge;
    unawaited(bridge.processPending().catchError((Object _) {}));
  }

  final PartnerDatabase database;
  WorkDeliverySupport support;
  final AssignmentWorkIdentityPort? _identity;
  final bool Function() _current;
  final DateTime Function() _clock;
  Future<void> _queue = Future<void>.value();

  Future<WorkDeliveryRegistry> get _registry => support.registry;

  Future<int> observePresented({
    required String? hostId,
    required String sessionId,
    required WorkerAssignmentRow row,
    required SessionLogEvent event,
    required DateTime Function() clock,
    required bool historical,
  }) async {
    final binding = await _bindingOf(row.id);
    if (binding == null) return 0;
    final records = extractPresentedDeliverableRecordsFromEvent(event);
    if (records.isEmpty) return 0;
    final callId = event is ToolCallEvent
        ? event.callId.trim()
        : '${event.data['callId'] ?? ''}'.trim();
    final eventRef =
        'present:${hostId ?? ''}:$sessionId:${event.seq}:${callId.isEmpty ? event.seq : callId}';
    var count = 0;
    for (var i = 0; i < records.length; i++) {
      final entry = records[i];
      final candidate = _candidateFrom(
        binding: binding,
        sessionId: sessionId,
        eventRef: eventRef,
        itemIndex: i,
        observedAt: clock().toUtc().toIso8601String(),
        historical: historical,
        item: entry.item,
        raw: entry.raw,
      );
      if (candidate == null) continue;
      await (await _registry).observe(candidate);
      count++;
    }
    return count;
  }

  Future<int> observeReport({
    required String? hostId,
    required String sessionId,
    required WorkerAssignmentRow row,
    required String eventRef,
    required List<ProofItem> proof,
    required Object? rawProof,
    required bool historical,
    required DateTime eventTime,
  }) async {
    if (proof.isEmpty) return 0;
    final rawProofMatches = _matchRawProof(proof, rawProof);
    if (rawProofMatches == null) return 0;
    final binding = await _bindingOf(row.id);
    if (binding == null) return 0;
    var count = 0;
    for (var i = 0; i < proof.length; i++) {
      final raw = rawProofMatches[i];
      if (raw == null) continue;
      final candidate = _candidateFrom(
        binding: binding,
        sessionId: sessionId,
        eventRef: 'report:${hostId ?? ''}:$eventRef:$i',
        itemIndex: i,
        observedAt: eventTime.toUtc().toIso8601String(),
        historical: historical,
        item: proof[i],
        raw: raw,
      );
      if (candidate == null) continue;
      await (await _registry).observe(candidate);
      count++;
    }
    return count;
  }

  WorkMaterialCandidate? _candidateFrom({
    required AssignmentWorkBindingRow binding,
    required String sessionId,
    required String eventRef,
    required int itemIndex,
    required String observedAt,
    required bool historical,
    required ProofItem item,
    required Map<String, Object?> raw,
  }) {
    final hints = _readHints(raw);
    final work = (
      scope: (account: binding.accountKey, persona: binding.personaKey),
      workId: binding.workId,
    );
    final fileName = item.value.trim().isNotEmpty
        ? item.value.trim()
        : (item.pathOrUrl == null ? 'original' : _baseName(item.pathOrUrl!));
    return WorkMaterialCandidate(
      id: workCandidateId(
        work: work,
        assignmentId: binding.assignmentId,
        sessionId: sessionId,
        eventRef: eventRef,
        itemIndex: itemIndex,
      ),
      work: work,
      assignmentId: binding.assignmentId,
      sessionId: sessionId,
      eventRef: eventRef,
      observedAt: observedAt,
      historical: historical,
      fileName: fileName,
      status: historical ? 'historical' : 'pending',
      reason: historical
          ? 'historical-report'
          : hints.invalid
          ? 'invalid-structured-hint'
          : 'observed',
      requestedWorkId: hints.workId,
      requestedWorkRev: hints.workRev,
      partId: hints.partId,
      materialId: hints.materialId,
      version: hints.version,
      libraryId: hints.libraryId,
      attachmentIndex: hints.attachmentIndex,
      pathHint: item.pathOrUrl?.trim(),
      invalidHint: hints.invalid,
      observedRev: null,
    );
  }

  Future<AssignmentWorkBindingRow?> _bindingOf(String assignmentId) async {
    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
              (r) =>
                  r.assignmentId.equals(assignmentId) &
                  r.revokedAtMicros.isNull(),
            ))
            .get();
    return rows.length == 1 ? rows.single : null;
  }

  Future<void> processPending({int limit = 32, WorkKey? work}) {
    final result = _queue.then((_) => _processBatch(limit, onlyWork: work));
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Replaces the remote reader for queued delivery work. A bridge already
  /// installed on this database keeps the identity and authorization bindings
  /// used to create it.
  void replaceRemoteFiles(WorkRemoteFileReader? reader) {
    support = support.withRemoteFiles(reader);
  }

  Future<TrustedWorkAccess?> trustedWorkAccessFor(WorkKey work) async {
    final proof = await _resolveProof();
    if (proof == null) return null;
    final source = (
      provider: 'dsh',
      account: proof.verified.account,
      device: proof.verified.device,
      service: proof.verified.service,
    );
    final bindings =
        await (database.select(database.assignmentWorkBindings)..where(
              (row) =>
                  row.accountKey.equals(work.scope.account) &
                  row.personaKey.equals(work.scope.persona) &
                  row.workId.equals(work.workId) &
                  row.provider.equals(source.provider) &
                  row.sourceAccount.equals(source.account) &
                  row.device.equals(source.device) &
                  row.service.equals(source.service) &
                  row.revokedAtMicros.isNull(),
            ))
            .get();
    if (bindings.length != 1 || !_sameProof(proof)) return null;
    final binding = bindings.single;
    if (await _liveAssignment(binding, proof.verified) == null ||
        !_sameProof(proof)) {
      return null;
    }
    final state = await PartnerWorkStore(
      database,
      work.scope,
      proof.verified.device,
    ).read(work);
    if (state == null || state.current.rev < 1 || !_sameProof(proof)) {
      return null;
    }
    return TrustedWorkAccess(
      work: work,
      source: source,
      binding: binding,
      currentRev: state.current.rev,
      currentSourceRef: state.current.sourceRef,
      nextRev: state.current.rev + 1,
      editable: !state.progress.frozen,
    );
  }

  Future<Mutation> applyOwnerRequirements({
    required WorkKey work,
    required int targetRev,
    required String sourceRef,
    required String commandId,
    required SetRequirements change,
  }) async {
    const denied = Mutation(MutationStatus.denied, 0, reason: 'scope');
    final proof = await _resolveProof();
    if (proof == null) return denied;
    final source = (
      provider: 'dsh',
      account: proof.verified.account,
      device: proof.verified.device,
      service: proof.verified.service,
    );
    final bindings =
        await (database.select(database.assignmentWorkBindings)..where(
              (row) =>
                  row.accountKey.equals(work.scope.account) &
                  row.personaKey.equals(work.scope.persona) &
                  row.workId.equals(work.workId) &
                  row.provider.equals(source.provider) &
                  row.sourceAccount.equals(source.account) &
                  row.device.equals(source.device) &
                  row.service.equals(source.service) &
                  row.revokedAtMicros.isNull(),
            ))
            .get();
    if (bindings.length != 1 || !_sameProof(proof)) return denied;
    final bindingRow = bindings.single;
    final live = await _liveAssignment(bindingRow, proof.verified);
    if (live == null || !_sameProof(proof)) return denied;
    final title = live.title.trim().isEmpty ? live.id : live.title.trim();
    final binding = AssignmentWorkBinding(
      database: database,
      identity: _identity,
      current: _current,
      clock: _clock,
      delivery: support,
    );
    final resolved = await binding.runtimeFor(
      persona: work.scope.persona,
      labels: <WorkKey, WorkLabels>{work: WorkLabels(title: title)},
    );
    if (resolved == null || !_sameProof(proof)) return denied;
    final state = await resolved.runtime.read(work);
    if (state == null || state.current.rev + 1 != targetRev) {
      return const Mutation(MutationStatus.stale, 0, reason: 'work-revision');
    }
    if (!_sameProof(proof)) return denied;
    final mutation = await resolved.runtime.intent(
      WorkCommand(
        work,
        commandId,
        state.version,
        state.current.rev,
        sourceRef,
        change,
      ),
    );
    return _sameProof(proof) ? mutation : denied;
  }

  Future<void> _processBatch(int limit, {WorkKey? onlyWork}) async {
    final proof = await _resolveProof();
    if (proof == null || limit <= 0) return;
    final registry = await _registry;
    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
              (row) =>
                  row.accountKey.equals(proof.verified.account) &
                  row.provider.equals('dsh') &
                  row.sourceAccount.equals(proof.verified.account) &
                  row.device.equals(proof.verified.device) &
                  row.service.equals(proof.verified.service),
            ))
            .get();
    final works = <WorkKey>{
      for (final row in rows)
        (
          scope: (account: row.accountKey, persona: row.personaKey),
          workId: row.workId,
        ),
    };
    final ordered =
        works.where((work) => onlyWork == null || work == onlyWork).toList()
          ..sort((left, right) {
            final account = left.scope.account.compareTo(right.scope.account);
            if (account != 0) return account;
            final persona = left.scope.persona.compareTo(right.scope.persona);
            if (persona != 0) return persona;
            return left.workId.compareTo(right.workId);
          });
    final activeWorks = <WorkKey, AssignmentWorkRuntimeLease>{};
    for (final work in ordered) {
      if (!_sameProof(proof)) break;
      final pending = await registry.candidates(
        statuses: const {'pending', 'presented'},
        work: work,
        limit: null,
      );
      for (final candidate in pending) {
        if (!_sameProof(proof)) break;
        if (candidate.historical) continue;
        final lease = await _processCandidate(candidate, proof);
        if (lease != null) activeWorks[lease.work] = lease;
      }
    }
    for (final lease in activeWorks.values) {
      if (!_sameProof(proof)) break;
      try {
        await _WorkDeliveryBridgeDrive(this)._advance(lease, proof);
      } on Object {
        // A missing receipt or source stays pending in the work store.
      }
    }
  }

  Future<_DeliveryProof?> _resolveProof() async {
    if (!_current()) return null;
    final identity = _identity;
    if (identity == null) return null;
    var verified = identity.current();
    int? generation = identity is ConnectionScopedAssignmentWorkIdentityPort
        ? identity.authorizationGeneration
        : null;
    if (verified == null && identity is ResolvingAssignmentWorkIdentityPort) {
      final resolved = await identity.resolve();
      verified = resolved.identity;
      if (verified == null) return null;
      generation = identity is ConnectionScopedAssignmentWorkIdentityPort
          ? resolved.generation
          : generation;
    }
    if (!_validVerifiedSource(verified)) return null;
    final proof = (verified: verified!, generation: generation);
    return _sameProof(proof) ? proof : null;
  }

  bool _sameProof(_DeliveryProof proof) {
    if (!_current() || _identity?.current() != proof.verified) return false;
    final identity = _identity;
    if (identity is ConnectionScopedAssignmentWorkIdentityPort) {
      return proof.generation != null &&
          identity.authorizationGeneration == proof.generation;
    }
    return proof.generation == null;
  }

  Future<AssignmentWorkRuntimeLease?> _processCandidate(
    WorkMaterialCandidate original,
    _DeliveryProof proof,
  ) async {
    final registry = await _registry;
    var candidate = original;
    Future<void> update({
      String? status,
      String? reason,
      int? observedRev,
      int? baseVersion,
      int? verifyBaseVersion,
      String? partId,
      String? materialId,
      int? version,
      String? originalPart,
      String? originalMaterial,
      int? originalVersion,
      String? originalRef,
      String? contentSha256,
      String? proofRef,
    }) async {
      candidate = await registry.update(
        candidate.withUpdate(
          status: status,
          reason: reason,
          observedRev: observedRev,
          baseVersion: baseVersion,
          verifyBaseVersion: verifyBaseVersion,
          partId: partId,
          materialId: materialId,
          version: version,
          originalPart: originalPart,
          originalMaterial: originalMaterial,
          originalVersion: originalVersion,
          originalRef: originalRef,
          contentSha256: contentSha256,
          proofRef: proofRef,
        ),
      );
    }

    if (candidate.isTerminal || candidate.historical) return null;
    final bindingRow = await _bindingForCandidate(candidate, proof.verified);
    if (bindingRow == null) {
      await update(status: 'pending', reason: 'authorization-pending');
      return null;
    }
    final binding = AssignmentWorkBinding(
      database: database,
      identity: _identity,
      current: _current,
      clock: _clock,
      delivery: support,
    );
    final lease = await binding.deliveryRuntimeFor(
      bindingRow: bindingRow,
      verified: proof.verified,
    );
    if (lease == null || !_sameProof(proof)) {
      await update(status: 'pending', reason: 'authorization-pending');
      return null;
    }
    try {
      return await _WorkDeliveryBridgeDrive(this)
          ._drive(lease, candidate, proof, update);
    } on Object {
      await update(status: 'pending', reason: 'local-check-unavailable');
      return null;
    }
  }

  Future<AssignmentWorkBindingRow?> _bindingForCandidate(
    WorkMaterialCandidate candidate,
    VerifiedWorkSource verified,
  ) async {
    if (candidate.work.scope.account != verified.account) return null;
    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
              (r) =>
                  r.accountKey.equals(candidate.work.scope.account) &
                  r.personaKey.equals(candidate.work.scope.persona) &
                  r.workId.equals(candidate.work.workId) &
                  r.assignmentId.equals(candidate.assignmentId) &
                  r.provider.equals('dsh') &
                  r.sourceAccount.equals(verified.account) &
                  r.device.equals(verified.device) &
                  r.service.equals(verified.service) &
                  r.revokedAtMicros.isNull(),
            ))
            .get();
    return rows.length == 1 ? rows.single : null;
  }

  Future<WorkerAssignmentRow?> _liveAssignment(
    AssignmentWorkBindingRow row,
    VerifiedWorkSource verified,
  ) =>
      (database.select(database.workerAssignments)..where(
            (r) =>
                r.id.equals(row.assignmentId) &
                r.personaKey.equals(row.personaKey) &
                r.kind.equals('remote') &
                r.hostId.equals(verified.device) &
                r.originSessionId.equals(row.scope) &
                r.archivedAt.isNull(),
          ))
          .getSingleOrNull();

  Future<_BoundAttachments?> _boundAttachments(
    AssignmentWorkBindingRow binding,
  ) async {
    final payloads = await PartnerSessionHistoryStore(database)
        .payloadsOf(binding.scope);
    final matches = <_BoundAttachments>[];
    for (final payload in payloads) {
      final input = InputRef.fromPayload(
        payload,
        persona: binding.personaKey,
        scope: binding.scope,
      );
      if (input == null || input.messageId != binding.messageId) continue;
      matches.add((
        attachments: attachmentsOfPayload(payload),
        materialVersions: input.materialVersions,
      ));
    }
    return matches.length == 1 ? matches.single : null;
  }

  Future<bool> _isBoundOriginalSource(
    AssignmentWorkBindingRow binding,
    WorkMaterialCandidate candidate,
  ) async {
    if (candidate.libraryId != null) return false;
    final bound = await _boundAttachments(binding);
    if (bound == null) return false;
    final attachments = bound.attachments;
    final index = candidate.attachmentIndex;
    if (index != null) {
      if (index < 0 || index >= attachments.length) return false;
      final localPath = attachments[index].localPath;
      return localPath != null && localPath.trim().isNotEmpty;
    }
    final hint = candidate.pathHint?.trim();
    if (hint == null || hint.isEmpty) return false;
    var hits = 0;
    for (final attachment in attachments) {
      final saved = attachment.localPath;
      if (saved == null) continue;
      if (p.equals(
        p.normalize(p.absolute(saved)),
        p.normalize(p.absolute(hint)),
      )) {
        hits++;
      }
    }
    return hits == 1;
  }

  Future<bool> _deliverySourceCurrent({
    required AssignmentWorkBindingRow binding,
    required WorkMaterialCandidate candidate,
    required _DeliveryProof proof,
    required String expectedSessionId,
    required bool originalSource,
  }) async =>
      await _deliverySourceFailure(
        binding: binding,
        candidate: candidate,
        proof: proof,
        expectedSessionId: expectedSessionId,
        originalSource: originalSource,
      ) ==
      null;

  Future<_DeliverySourceFailure?> _deliverySourceFailure({
    required AssignmentWorkBindingRow binding,
    required WorkMaterialCandidate candidate,
    required _DeliveryProof proof,
    required String expectedSessionId,
    required bool originalSource,
  }) async {
    if (!_sameProof(proof)) return _DeliverySourceFailure.authorization;
    final live = await _liveAssignment(binding, proof.verified);
    if (live == null) return _DeliverySourceFailure.assignment;
    if (live.sessionId != expectedSessionId) {
      return _DeliverySourceFailure.session;
    }
    if (!originalSource && live.sessionId != candidate.sessionId) {
      return _DeliverySourceFailure.candidate;
    }
    return null;
  }

  String _deliverySourceReason(
    _DeliverySourceFailure failure, {
    required bool authorized,
  }) => switch (failure) {
    _DeliverySourceFailure.authorization ||
    _DeliverySourceFailure.assignment => 'authorization-changed',
    _DeliverySourceFailure.session => 'work-not-open',
    _DeliverySourceFailure.candidate =>
      authorized ? 'authorization-changed' : 'source-session-mismatch',
  };

  WorkRequirementPart? _selectPart(
    TrustedWorkRequirements requirements,
    String actualFileName,
  ) {
    final alias = actualFileName.trim();
    final exact = requirements.parts
        .where((part) => part.aliases.any((item) => item.trim() == alias))
        .toList();
    if (exact.length == 1) return exact.single;
    if (exact.length > 1) return null;
    return requirements.parts.length == 1 ? requirements.parts.single : null;
  }

  static bool _olderVersionExists(
    WorkState state,
    String partId,
    String materialId,
    int version,
  ) {
    final current = state.current.materials[partId];
    if (current != null &&
        current.id == materialId &&
        current.version == version) {
      return false;
    }
    for (final revision in [...state.history, state.current]) {
      for (final material in revision.materials.values.followedBy(
        revision.superseded.map((entry) => entry.material),
      )) {
        if (material.id == materialId && material.version >= version) {
          return true;
        }
      }
    }
    return false;
  }
}
