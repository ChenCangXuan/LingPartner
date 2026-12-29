import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../core/work/work_types.dart';
import '../core/work/work_account_scope.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart';
import '../remote/host_ask_bridge.dart' show HostAskEntry;
import '../data/session_history_store.dart';
import '../router/input_ref.dart';
import 'mission_board/linked_work_snapshot.dart'
    show VerifiedWorkView, VerifiedWorkViewResolution, VerifiedWorkViewState;
import 'delivery_selector.dart' show RequestIntent;
import 'partner_request_id.dart' show enforcePartnerRequestId;
import 'work_checklist.dart';
import 'work_evidence.dart' show EvidenceVerdict;
import 'work_query.dart';
import 'work_runtime.dart';
import 'work_delivery_registry.dart';
import 'work_delivery_support.dart';
import 'assignment_work_identity.dart';

export 'assignment_work_identity.dart';

part 'assignment_work_binding_view.dart';
part 'assignment_work_binding_recovery.dart';
part 'assignment_work_binding_runtime.dart';
part 'assignment_work_delivery.dart';

/// Production bridge from one persisted user message to one real assignment.
///
/// Every readable decision is checked again after asynchronous work. The
/// assignment and binding are retained on denial; only the verified view hides
/// them, so the legacy assignment chain remains compatible.
final class AssignmentWorkBinding {
  AssignmentWorkBinding({
    required this.database,
    required this.identity,
    required this.current,
    required this.clock,
    this.labels,
    this.taskDatabase,
    this.delivery,
  });

  final PartnerDatabase database;
  final AssignmentWorkIdentityPort? identity;
  final bool Function() current;
  final DateTime Function() clock;
  final WorkLabels Function(WorkKey key)? labels;
  final TaskDatabase? taskDatabase;
  final WorkDeliverySupport? delivery;

  int _epochOf(WorkScope scope) => _revocationLedgerOf(database).epochOf(scope);

  Future<AssignmentWorkBindingResult> bindPersisted({
    required String assignmentId,
    required InputRef inputRef,
    required String requestId,
  }) async {
    try {
      final resolved = identity;
      if (resolved is ResolvingAssignmentWorkIdentityPort) {
        final result = await resolved.resolve();
        if (result.identity == null) {
          if (result.retryable) {
            final Future<AssignmentWorkIdentityResolution>? waiting =
                resolved is AwaitingAssignmentWorkIdentityPort &&
                    result.status == 'pending'
                ? resolved.awaitResolution()
                : null;
            return _pendingBinding(
              binding: this,
              assignmentId: assignmentId,
              inputRef: inputRef,
              requestId: requestId,
              wait: waiting,
            );
          }
          return _denied('identity-unverified');
        }
      }
      final verified = identity?.current();
      if (verified == null) return _denied('identity-unverified');
      return await bind(
        assignmentId: assignmentId,
        inputRef: inputRef,
        requestId: requestId,
      );
    } catch (error) {
      if (error is _BindingRevoked) return _denied('revoked');
      if (error is _BindingConflict) return _denied('message-already-bound');
      if (error is StateError) return _denied('binding-failed');
      return _denied('binding-failed');
    }
  }

  Future<AssignmentWorkBindingResult> bind({
    required String assignmentId,
    required InputRef inputRef,
    required String requestId,
  }) async {
    if (!current()) return _denied('revoked');
    final verified = identity?.current();
    if (verified == null ||
        verified.account.trim().isEmpty ||
        verified.device.trim().isEmpty ||
        verified.service.trim().isEmpty ||
        inputRef.persona.trim().isEmpty ||
        inputRef.scope.trim().isEmpty ||
        inputRef.messageId.trim().isEmpty) {
      return _denied('identity-unverified');
    }
    final proof = _proofFor(this, verified);
    if (proof == null) return _denied('revoked');
    bool sameIdentity() => _proofStillCurrent(this, proof);
    final scope = (account: verified.account, persona: inputRef.persona);
    final epoch = _epochOf(scope);
    bool stillAllowedScope() => sameIdentity() && _epochOf(scope) == epoch;
    if (inputRef.targetRefs.length > 1) {
      return _denied('target-not-unique');
    }
    if (requestId.trim().isEmpty) return _denied('request-unverified');

    final row = await _assignment(assignmentId, inputRef.persona);
    if (row == null) return _denied('assignment-not-found');
    if (row.kind != 'remote' ||
        row.hostId != verified.device ||
        row.originSessionId != inputRef.scope ||
        row.archivedAt != null) {
      return _denied('assignment-identity-mismatch');
    }
    if (!await _isFirstWorkerRequest(database, assignmentId, requestId)) {
      return _denied('request-not-first');
    }
    if (!stillAllowedScope()) return _denied('revoked');

    final originals = await PartnerSessionHistoryStore(
      database,
    ).payloadsOf(inputRef.scope);
    final original = InputRef.findMessage(
      originals,
      messageId: inputRef.messageId,
      persona: inputRef.persona,
      scope: inputRef.scope,
    );
    if (original == null) return _denied('original-missing');
    final originalUtc = original.localTime.toUtc();
    final expectedUtc = inputRef.localTime.toUtc();
    if (originalUtc != expectedUtc ||
        original.offsetMinutes != inputRef.offsetMinutes ||
        !_sameTargets(original.targetRefs, inputRef.targetRefs) ||
        !_sameMaterials(original.materialVersions, inputRef.materialVersions) ||
        !_sameQuote(original, inputRef)) {
      return _denied('original-mismatch');
    }
    if (!stillAllowedScope()) return _denied('revoked');

    final source = (
      provider: 'dsh',
      account: verified.account,
      device: verified.device,
      service: verified.service,
    );
    final textRef = 'message/${inputRef.messageId}';
    final authorityDigest = _authorityDigest(
      scope: scope,
      source: source,
      inputScope: inputRef.scope,
      messageId: inputRef.messageId,
      assignmentId: assignmentId,
    );
    final linkedTaskRef = await _initialLinkedTaskRef(row);
    if (!stillAllowedScope()) return _denied('revoked');
    final messageDigest = _digest(original.toJson());
    final existing = await _messageBinding(scope: scope, inputRef: inputRef);
    if (existing != null) {
      if (!stillAllowedScope() || existing.revokedAtMicros != null) {
        return _denied('revoked');
      }
      if (existing.assignmentId != assignmentId ||
          existing.messageDigest != messageDigest ||
          existing.authorityDigest != authorityDigest) {
        return _denied('message-already-bound');
      }
      return AssignmentWorkBindingResult(
        status: 'bound',
        workId: existing.workId,
      );
    }
    if (!stillAllowedScope()) return _denied('revoked');
    final WorkKey key = (scope: scope, workId: const Uuid().v4());
    bool stillAllowed(WorkKey candidate) =>
        candidate == key && stillAllowedScope();
    final delivery = this.delivery;
    TrustedWorkRequirements? declared;
    if (delivery != null) {
      declared = await delivery.requirementsForInput(
        scope: scope,
        source: source,
        inputRef: inputRef,
        messageDigest: messageDigest,
      );
      if (!stillAllowedScope()) return _denied('revoked');
      if (declared != null) {
        await delivery.bindDeclaredRequirements(
          work: key,
          rev: 1,
          sourceRef: 'message:${inputRef.messageId}',
          authorityDigest: authorityDigest,
          messageDigest: messageDigest,
          requirements: declared,
          clock: clock,
        );
      }
    }
    final parts = declared == null
        ? <Part>[Part('original', textRef)]
        : <Part>[for (final part in declared.parts) part.part];
    final runtime = await _bindingRuntime(
      binding: this,
      scope: scope,
      source: source,
      owner: verified.account,
      localDevice: verified.device,
      legacyProducer: verified.account,
      legacyVerifier: 'verified:${verified.device}:${verified.service}',
      current: sameIdentity,
      allowsWork: stillAllowed,
      boundAssignment: (id, candidate) =>
          id == assignmentId && stillAllowed(candidate),
      labels: (candidate) => labels?.call(candidate),
    );
    if (runtime == null) return _denied('originals-unavailable');
    final mutation = await runtime.intent(
      WorkCommand(
        key,
        'assignment-source:$assignmentId',
        0,
        0,
        'message:${inputRef.messageId}',
        SetRequirements(parts, link: linkedTaskRef),
      ),
    );
    if (mutation.status != MutationStatus.applied &&
        mutation.status != MutationStatus.duplicate) {
      return AssignmentWorkBindingResult(
        status: 'denied',
        reason: mutation.status.name,
      );
    }

    if (!stillAllowedScope()) return _denied('revoked');
    final imported = await runtime.importAssignments({assignmentId: key});
    final linked =
        await (database.select(database.workSessionLinks)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.workId.equals(key.workId) &
                  r.originRef.equals('assignment/$assignmentId'),
            ))
            .getSingleOrNull();
    if (!stillAllowedScope()) return _denied('revoked');
    if (imported < 1 && linked == null) {
      final mirror =
          await (database.select(database.hostSessionMirror)..where(
                (r) =>
                    r.sessionId.equals(row.sessionId) &
                    r.hostId.equals(verified.device),
              ))
              .getSingleOrNull();
      if (mirror != null) return _denied('import-unverified');
    }

    try {
      await database.transaction(() async {
        if (!stillAllowedScope()) {
          throw const _BindingRevoked();
        }
        final table = database.assignmentWorkBindings;
        final previous =
            await (database.select(table)..where(
                  (r) =>
                      r.accountKey.equals(scope.account) &
                      r.personaKey.equals(scope.persona) &
                      r.provider.equals(source.provider) &
                      r.sourceAccount.equals(source.account) &
                      r.device.equals(source.device) &
                      r.service.equals(source.service) &
                      r.scope.equals(inputRef.scope) &
                      r.messageId.equals(inputRef.messageId) &
                      r.assignmentId.equals(assignmentId),
                ))
                .getSingleOrNull();
        if (previous != null) {
          if (previous.workId != key.workId ||
              previous.messageDigest != messageDigest ||
              previous.requestId != requestId ||
              previous.authorityDigest != authorityDigest ||
              previous.revokedAtMicros != null) {
            throw const _BindingConflict();
          }
          return;
        }
        if (!stillAllowedScope()) {
          throw const _BindingRevoked();
        }
        await database
            .into(table)
            .insert(
              AssignmentWorkBindingRow(
                accountKey: scope.account,
                personaKey: scope.persona,
                workId: key.workId,
                provider: source.provider,
                sourceAccount: source.account,
                device: source.device,
                service: source.service,
                scope: inputRef.scope,
                messageId: inputRef.messageId,
                messageDigest: messageDigest,
                assignmentId: assignmentId,
                requestId: requestId,
                authorityDigest: authorityDigest,
                createdAtMicros: clock().toUtc().microsecondsSinceEpoch,
              ),
            );
      });
    } on _BindingRevoked {
      return _denied('revoked');
    }
    if (!stillAllowedScope()) return _denied('revoked');
    return AssignmentWorkBindingResult(status: 'bound', workId: key.workId);
  }

  Future<String?> _initialLinkedTaskRef(WorkerAssignmentRow assignment) async {
    final tasks = taskDatabase;
    final taskId = int.tryParse(assignment.linkedTaskId?.trim() ?? '');
    if (tasks == null || taskId == null || taskId <= 0) return null;
    final row = await (tasks.select(
      tasks.tasks,
    )..where((task) => task.id.equals(taskId))).getSingleOrNull();
    if (row == null || row.deletedAt != null) return null;
    return WorkChecklistTarget(
      taskId: taskId,
      expectedVersion: row.version,
      seriesId: 'legacy-task:$taskId',
      instanceId: 'task-row:$taskId',
    ).ref;
  }

  Future<VerifiedWorkView?> view({
    required String persona,
    Iterable<HostAskEntry> pendingAsks = const [],
    VerifiedWorkSource? persistedIdentity,
  }) async {
    if (!current()) return null;
    final verified = persistedIdentity ?? identity?.current();
    if (!_validVerified(verified) || persona.trim().isEmpty) {
      return null;
    }
    final sourceIdentity = verified!;
    if (persistedIdentity != null && identity?.current() != persistedIdentity) {
      return null;
    }
    final proof = _proofFor(this, sourceIdentity);
    if (proof == null) return null;
    final scope = (account: sourceIdentity.account, persona: persona);
    final source = _sourceOf(sourceIdentity);
    final epoch = _epochOf(scope);
    final rows = await _rowsFor(scope, source, liveOnly: true);
    if (!current() || epoch != _epochOf(scope)) return null;
    return _buildView(
      scope: scope,
      source: source,
      rows: rows,
      pendingAsks: pendingAsks,
      epoch: epoch,
      offline: false,
      proof: proof,
    );
  }

  Future<VerifiedWorkView?> _buildView({
    required WorkScope scope,
    required SourceKey source,
    required List<AssignmentWorkBindingRow> rows,
    required Iterable<HostAskEntry> pendingAsks,
    required int epoch,
    required bool offline,
    _IdentityProof? proof,
    _IdentityProof? offlineProof,
  }) async {
    final assignments = <String>{};
    final sessions = <String>{};
    final visibleLabels = <WorkKey, WorkLabels>{};
    final originals = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      if (!await _bindingVerified(row, scope, source, originals)) continue;
      final assignment = await _assignment(row.assignmentId, scope.persona);
      if (!_assignmentMatches(assignment, row, source, scope)) {
        continue;
      }
      final verifiedAssignment = assignment!;
      final key = (scope: scope, workId: row.workId);
      assignments.add(row.assignmentId);
      sessions.add(verifiedAssignment.sessionId);
      visibleLabels[key] = _assignmentLabels(
        verifiedAssignment,
        labels?.call(key),
      );
    }
    bool active() =>
        epoch == _epochOf(scope) &&
        (offline
            ? offlineProof != null &&
                  _offlineProofStillCurrent(this, offlineProof)
            : proof != null && _proofStillCurrent(this, proof));
    if (visibleLabels.isEmpty || !active()) return null;
    return VerifiedWorkView(
      scope,
      source,
      sessions: sessions,
      assignments: assignments,
      labels: visibleLabels,
      canRead: (_) => active(),
      stillAuthorized: active,
      pendingAsks: pendingAsks,
    );
  }

  /// 唯一公开入口。实现按职责放在视图分片，调用方看到的仍是类方法。
  Future<VerifiedWorkViewResolution> resolveView({
    required String persona,
    Iterable<HostAskEntry> pendingAsks = const [],
  }) => AssignmentWorkBindingGrantResolution(this).resolveGrantView(
    persona: persona,
    pendingAsks: pendingAsks,
  );

  Future<List<AssignmentWorkBindingRow>> _rowsFor(
    WorkScope scope,
    SourceKey source, {
    required bool liveOnly,
  }) {
    final query = database.select(database.assignmentWorkBindings);
    query.where((r) {
      final base =
          r.accountKey.equals(scope.account) &
          r.personaKey.equals(scope.persona) &
          r.provider.equals(source.provider) &
          r.sourceAccount.equals(source.account) &
          r.device.equals(source.device) &
          r.service.equals(source.service);
      return liveOnly ? base & r.revokedAtMicros.isNull() : base;
    });
    return query.get();
  }

  Future<bool> _bindingVerified(
    AssignmentWorkBindingRow row,
    WorkScope scope,
    SourceKey source,
    Map<String, List<Map<String, Object?>>> originals,
  ) async {
    if (row.accountKey != scope.account ||
        row.personaKey != scope.persona ||
        row.provider != source.provider ||
        row.sourceAccount != source.account ||
        row.device != source.device ||
        row.service != source.service ||
        row.revokedAtMicros != null) {
      return false;
    }
    final expected = _authorityDigest(
      scope: scope,
      source: source,
      inputScope: row.scope,
      messageId: row.messageId,
      assignmentId: row.assignmentId,
    );
    if (row.authorityDigest != expected) return false;
    final payloads = originals[row.scope] ??= await PartnerSessionHistoryStore(
      database,
    ).payloadsOf(row.scope);
    final original = InputRef.findMessage(
      payloads,
      messageId: row.messageId,
      persona: scope.persona,
      scope: row.scope,
    );
    if (original == null || original.targetRefs.length > 1) return false;
    if (!await _isFirstWorkerRequest(
      database,
      row.assignmentId,
      row.requestId,
    )) {
      return false;
    }
    return _digest(original.toJson()) == row.messageDigest;
  }

  bool _assignmentMatches(
    WorkerAssignmentRow? assignment,
    AssignmentWorkBindingRow row,
    SourceKey source,
    WorkScope scope,
  ) =>
      assignment != null &&
      assignment.id == row.assignmentId &&
      assignment.personaKey == scope.persona &&
      assignment.kind == 'remote' &&
      assignment.hostId == source.device &&
      assignment.originSessionId == row.scope &&
      assignment.sessionId.trim().isNotEmpty &&
      assignment.archivedAt == null;

  Future<Set<String>> _hiddenBindings(
    String persona, {
    VerifiedWorkSource? verified,
  }) async {
    if (verified == null) return const <String>{};
    final rows =
        await (database.select(database.assignmentWorkBindings)..where(
              (r) =>
                  r.personaKey.equals(persona) &
                  r.accountKey.equals(verified.account) &
                  r.sourceAccount.equals(verified.account) &
                  r.device.equals(verified.device) &
                  r.service.equals(verified.service),
            ))
            .get();
    return _idsOf(rows);
  }

  static Set<String> _idsOf(Iterable<AssignmentWorkBindingRow> rows) =>
      Set<String>.unmodifiable({for (final row in rows) row.assignmentId});

  static String _authorityDigest({
    required WorkScope scope,
    required SourceKey source,
    required String inputScope,
    required String messageId,
    required String assignmentId,
  }) => _digest([
    scope.account,
    scope.persona,
    source.provider,
    source.account,
    source.device,
    source.service,
    inputScope,
    messageId,
    assignmentId,
  ]);

  static bool _sameQuote(InputRef a, InputRef b) {
    final left = a.quotedItem;
    final right = b.quotedItem;
    if (left == null || right == null) return left == null && right == null;
    return left.kind == right.kind && left.targetId == right.targetId;
  }

  Future<WorkerAssignmentRow?> _assignment(String id, String persona) =>
      (database.select(database.workerAssignments)
            ..where((r) => r.id.equals(id) & r.personaKey.equals(persona)))
          .getSingleOrNull();

  Future<AssignmentWorkBindingRow?> _messageBinding({
    required WorkScope scope,
    required InputRef inputRef,
  }) =>
      (database.select(database.assignmentWorkBindings)..where(
            (r) =>
                r.accountKey.equals(scope.account) &
                r.personaKey.equals(scope.persona) &
                r.scope.equals(inputRef.scope) &
                r.messageId.equals(inputRef.messageId),
          ))
          .getSingleOrNull();

  AssignmentWorkBindingResult _denied(String reason) =>
      AssignmentWorkBindingResult(status: 'denied', reason: reason);

  static String _digest(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();
}

final class _BindingConflict implements Exception {
  const _BindingConflict();
}

final class _BindingRevoked implements Exception {
  const _BindingRevoked();
}
