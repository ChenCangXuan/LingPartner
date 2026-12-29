part of 'work_runtime.dart';

final class _CoordinationDenied implements Exception {
  const _CoordinationDenied(this.reason);
  final String reason;
}

final class _CoordinationRevoked implements Exception {
  const _CoordinationRevoked();
}

List<String> _cleanRefs(Iterable<String> values) {
  final Set<String> seen = <String>{};
  for (final value in values) {
    final clean = value.trim();
    if (clean.isEmpty || clean.length > 500) {
      throw const FormatException('reference-invalid');
    }
    seen.add(clean);
  }
  return seen.toList(growable: false)..sort();
}

CoordinationMemberRole _memberRole(String raw) =>
    CoordinationMemberRole.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => CoordinationMemberRole.helper,
    );

CoordinationLayer _layer(String raw) => CoordinationLayer.values.firstWhere(
  (value) => value.name == raw,
  orElse: () => CoordinationLayer.internalSubagent,
);

CoordinationChannel _channel(String raw) =>
    CoordinationChannel.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => CoordinationChannel.discussion,
    );

CoordinationStatus _status(String raw) => CoordinationStatus.values.firstWhere(
  (value) => value.name == raw,
  orElse: () => CoordinationStatus.resultUnknown,
);

CoordinationTransferStatus _transferStatus(String raw) =>
    CoordinationTransferStatus.values.firstWhere(
      (value) => value.name == raw,
      orElse: () => CoordinationTransferStatus.unsafe,
    );

extension WorkRuntimeCoordination on WorkRuntime {
  /// Returns a durable coordination port for this exact live grant and work
  /// revision, or null when the trusted side cannot resolve this channel.
  ///
  /// The port carries only the authenticated channel. The lead, the executor
  /// and every separate ability are resolved later from their own records.
  WorkCoordination? coordinationFor(
    WorkKey key, {
    required int expectedRevision,
    required int expectedRecordVersion,
    required CoordinationTrustedSource trusted,
  }) {
    if (key.scope != scope ||
        expectedRevision < 1 ||
        expectedRecordVersion < 1 ||
        !_current() ||
        !_allows(key)) {
      return null;
    }
    final writer = _writer;
    final link = provenLink;
    if (writer == null ||
        link == null ||
        !link.coversWork(scope) ||
        !link.coversSource(
          account: writer.authority.source.account,
          device: writer.authority.source.device,
          service: writer.authority.source.service,
        ) ||
        link.rosterAccount.trim().isEmpty) {
      return null;
    }
    final source = writer.authority.source;
    // A roster scope this channel cannot prove never yields a port, so no
    // action can be addressed into a scope nobody proved.
    if (!trusted.provesRosterScope(
      work: key,
      actor: CoordinationActor(
        account: source.account,
        persona: scope.persona,
        provider: source.provider,
        device: source.device,
        service: source.service,
      ),
      rosterAccount: link.rosterAccount,
    )) {
      return null;
    }
    return WorkCoordination._(
      database: _db,
      key: key,
      revision: expectedRevision,
      recordVersion: expectedRecordVersion,
      actor: CoordinationActor(
        account: source.account,
        persona: scope.persona,
        provider: source.provider,
        device: source.device,
        service: source.service,
      ),
      authorized: _current,
      clock: writer.clock,
      device: () => link.host,
      trusted: trusted,
      rosterAccount: link.rosterAccount,
    );
  }
}

extension WorkCoordinationDispatch on WorkCoordination {
  Future<CoordinationMutation> _submitResult({
    required String actionId,
    required String assignmentId,
    required String payloadRef,
    required String payloadDigest,
    required CoordinationResultProof proof,
  }) => _command(
    actionId: actionId,
    needsApproval: false,
    recipient: '',
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'submitResult',
    assignmentId: assignmentId,
    layer: CoordinationLayer.formalDelivery,
    materialRefs: proof.materialRefs,
    channels: const <CoordinationChannel>[CoordinationChannel.assignment],
    resultSource: proof.source,
    nativeRequest: proof.nativeRequest,
    evidenceRef: proof.resultRef,
    missingAbility: (session) => !session.grant.resultIntake
        ? 'result-intake-not-proven'
        : !session.grant.write
        ? 'write-not-proven'
        : null,
    resolveRecipient: (scope, session) async {
      final assignment = await PartnerWorkCoordinationRecords.readAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignmentId: assignmentId,
      );
      if (assignment == null) return '';
      // A result is delivered to the recorded lead of this revision, never to
      // a caller-chosen recipient. A lead that is also the executor has no
      // separate recipient, so the result stays unavailable.
      return assignment.leadId;
    },
    apply: (scope, session) async {
      final assignment = await PartnerWorkCoordinationRecords.readAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignmentId: assignmentId,
      );
      if (assignment == null ||
          assignment.revision != _revision ||
          assignment.executor != session.subjectId) {
        return _denied('executor-unproven');
      }
      // A result never goes back to the executor that produced it.
      if (scope.recipient == session.subjectId) {
        return _denied('self-delivery');
      }
      // The caller's own statement must already describe this exact content.
      if (proof.executorId != session.subjectId ||
          proof.assignmentId != assignmentId ||
          proof.subDeliveryId.trim().isEmpty ||
          proof.revision != _revision ||
          proof.payloadRef != payloadRef ||
          proof.payloadDigest != payloadDigest ||
          proof.nativeRequest.trim().isEmpty ||
          proof.resultRef.trim().isEmpty) {
        return _denied('result-source');
      }
      if (assignment.status == CoordinationStatus.accepted.name) {
        return _duplicate(scope);
      }
      final receipt = await _trusted.receiptFor(
        work: _key,
        revision: _revision,
        actor: _actor,
        proof: proof,
      );
      if (!_allows()) return _denied('authorization');
      if (receipt == null) {
        return _denied('receipt-unproven');
      }
      // Every binding is compared against the trusted receipt. A copied
      // receipt, a foreign executor or a different content never registers.
      if (receipt.executorId != session.subjectId ||
          receipt.executorId != assignment.executor ||
          receipt.source != _actor.source ||
          receipt.assignmentId != assignmentId ||
          receipt.subDeliveryId != proof.subDeliveryId ||
          receipt.revision != _revision ||
          receipt.payloadRef != payloadRef ||
          receipt.payloadDigest != payloadDigest ||
          receipt.resultRef.trim().isEmpty ||
          receipt.nativeRequest.trim().isEmpty ||
          receipt.materialRefs.join('\u0000') !=
              _cleanRefs(proof.materialRefs).join('\u0000')) {
        return _denied('receipt-mismatch');
      }
      final member = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: session.subjectId,
      );
      if (member == null || member.status != 'active') {
        return _denied('executor-inactive');
      }
      await PartnerWorkCoordinationRecords.writeAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignment: assignment.copyWith(
          status: CoordinationStatus.submitted.name,
          resultSource: receipt.source,
          resultRef: receipt.resultRef,
          nativeRequest: receipt.nativeRequest,
          resultDigest: receipt.payloadDigest,
          updatedAt: _clock().toUtc(),
        ),
      );
      return _applied(scope, <String>[assignmentId]);
    },
  );

  Future<CoordinationMutation> _requestCheck({
    required String actionId,
    required String assignmentId,
    required String expectedExecutor,
    required String reviewer,
    required String payloadRef,
    required String payloadDigest,
    required Iterable<String> basisRefs,
  }) => _command(
    actionId: actionId,
    needsApproval: false,
    recipient: reviewer,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'requestCheck',
    assignmentId: assignmentId,
    layer: CoordinationLayer.formalDelivery,
    materialRefs: basisRefs,
    channels: const <CoordinationChannel>[CoordinationChannel.assignment],
    missingAbility: (session) => !session.grant.review
        ? 'review-not-proven'
        : !session.grant.write
        ? 'write-not-proven'
        : null,
    apply: (scope, session) async {
      if (session.subjectId != scope.leadId) {
        return _denied('lead-unproven');
      }
      final assignment = await PartnerWorkCoordinationRecords.readAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignmentId: assignmentId,
      );
      if (assignment == null ||
          assignment.revision != _revision ||
          assignment.resultSource == null ||
          assignment.resultRef == null ||
          assignment.resultDigest == null) {
        return _denied('result-missing');
      }
      if (assignment.executor == reviewer) {
        return _denied('reviewer-is-author');
      }
      if (reviewer == session.subjectId) {
        return _denied('reviewer-is-sender');
      }
      if (assignment.executor != expectedExecutor) {
        return _denied('executor-mismatch');
      }
      final cleanBasis = _cleanRefs(basisRefs);
      if (cleanBasis.isEmpty ||
          !cleanBasis.contains(assignment.payloadRef) ||
          !cleanBasis.contains(assignment.resultRef!)) {
        return _denied('review-basis');
      }
      await PartnerWorkCoordinationRecords.writeAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignment: assignment.copyWith(
          status: CoordinationStatus.reviewRequested.name,
          reviewer: reviewer,
          reviewBasisRefs: cleanBasis,
          updatedAt: _clock().toUtc(),
        ),
      );
      await PartnerWorkCoordinationRecords.writeMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        member: CoordinationStoredMember(
          memberId: reviewer,
          role: 'verifier',
          status: 'active',
          discussion: false,
          privateChat: false,
          approval: false,
          writeAccess: false,
          materialRefs: cleanBasis,
          updatedAt: _clock().toUtc(),
        ),
      );
      return _applied(scope, <String>[assignmentId, reviewer]);
    },
  );

  Future<CoordinationMutation> _transfer({
    required String actionId,
    required String assignmentId,
    required String toExecutor,
    required String payloadRef,
    required String payloadDigest,
  }) => _command(
    actionId: actionId,
    needsApproval: false,
    recipient: toExecutor,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'transfer',
    assignmentId: assignmentId,
    layer: CoordinationLayer.formalDelivery,
    materialRefs: const <String>[],
    channels: const <CoordinationChannel>[CoordinationChannel.assignment],
    missingAbility: (session) => !session.grant.transfer
        ? 'transfer-not-proven'
        : !session.grant.write
        ? 'write-not-proven'
        : null,
    apply: (scope, session) async {
      if (session.subjectId != scope.leadId) {
        return _denied('lead-unproven');
      }
      final assignment = await PartnerWorkCoordinationRecords.readAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignmentId: assignmentId,
      );
      if (assignment == null || assignment.revision != _revision) {
        return _denied('assignment-missing');
      }
      if (assignment.executor == toExecutor) {
        return _denied('transfer-to-same-executor');
      }
      if (assignment.status == CoordinationStatus.accepted.name) {
        return _denied('already-accepted');
      }
      final state = await _trusted.writerStateFor(
        work: _key,
        revision: _revision,
        assignmentId: assignmentId,
        fromExecutor: assignment.executor,
        toExecutor: toExecutor,
      );
      if (!_allows()) return _denied('authorization');
      if (state == null) {
        // Without a trusted statement about the previous writer the transfer
        // may only prepare. Nothing is handed to a new writer and the current
        // executor keeps the assignment.
        await PartnerWorkCoordinationRecords.writeTransfer(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          transfer: CoordinationStoredTransfer(
            actionId: actionId,
            assignmentId: assignmentId,
            revision: _revision,
            fromExecutor: assignment.executor,
            toExecutor: toExecutor,
            oldWriterCanWrite: true,
            outcomeKnown: false,
            priorActionEffective: false,
            approvalRefs: const <String>[],
            status: CoordinationTransferStatus.pending.name,
            writeAllowed: false,
            approvalTransferred: false,
            requiresFreshApproval: true,
            createdAt: _clock().toUtc(),
          ),
        );
        return _pending(scope, 'writer-state-unproven');
      }
      if (!await _leadMayDeliver(scope.leadId, toExecutor)) {
        return _denied('recipient-unproven');
      }
      final status = state.priorActionEffective
          ? CoordinationTransferStatus.effectiveAlready
          : !state.canWrite && state.outcomeKnown && !state.priorActionEffective
          ? CoordinationTransferStatus.safe
          : CoordinationTransferStatus.unsafe;
      final allowed = status == CoordinationTransferStatus.safe;
      if (!allowed) {
        await PartnerWorkCoordinationRecords.writeTransfer(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          transfer: CoordinationStoredTransfer(
            actionId: actionId,
            assignmentId: assignmentId,
            revision: _revision,
            fromExecutor: assignment.executor,
            toExecutor: toExecutor,
            oldWriterCanWrite: state.canWrite,
            outcomeKnown: state.outcomeKnown,
            priorActionEffective: state.priorActionEffective,
            approvalRefs: _cleanRefs(state.approvalRefs),
            status: status.name,
            writeAllowed: false,
            approvalTransferred: false,
            requiresFreshApproval: true,
            createdAt: _clock().toUtc(),
          ),
        );
        await PartnerWorkCoordinationRecords.writeAssignment(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          assignment: assignment.copyWith(
            status: CoordinationStatus.resultUnknown.name,
            transferStatus: status.name,
            updatedAt: _clock().toUtc(),
          ),
        );
        return _pending(scope, 'transfer-unsafe');
      }
      // The previous writer loses every write ability for this work before
      // the new writer is recorded.
      final previous = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: assignment.executor,
      );
      if (previous != null) {
        await PartnerWorkCoordinationRecords.writeMember(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          member: CoordinationStoredMember(
            memberId: previous.memberId,
            role: previous.role,
            status: 'inactive',
            discussion: previous.discussion,
            privateChat: previous.privateChat,
            approval: false,
            writeAccess: false,
            materialRefs: previous.materialRefs,
            updatedAt: _clock().toUtc(),
          ),
        );
      }
      await PartnerWorkCoordinationRecords.writeTransfer(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        transfer: CoordinationStoredTransfer(
          actionId: actionId,
          assignmentId: assignmentId,
          revision: _revision,
          fromExecutor: assignment.executor,
          toExecutor: toExecutor,
          oldWriterCanWrite: false,
          outcomeKnown: state.outcomeKnown,
          priorActionEffective: false,
          approvalRefs: _cleanRefs(state.approvalRefs),
          status: status.name,
          writeAllowed: true,
          approvalTransferred: false,
          requiresFreshApproval: true,
          createdAt: _clock().toUtc(),
        ),
      );
      await PartnerWorkCoordinationRecords.writeAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignment: assignment.copyWith(
          status: CoordinationStatus.prepared.name,
          executor: toExecutor,
          clearResult: true,
          clearReview: true,
          transferStatus: status.name,
          updatedAt: _clock().toUtc(),
        ),
      );
      final member = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: toExecutor,
      );
      await PartnerWorkCoordinationRecords.writeMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        member: CoordinationStoredMember(
          memberId: toExecutor,
          role: 'helper',
          status: 'active',
          discussion: member?.discussion ?? false,
          privateChat: member?.privateChat ?? false,
          approval: false,
          writeAccess: false,
          materialRefs: member?.materialRefs ?? const <String>[],
          updatedAt: _clock().toUtc(),
        ),
      );
      return _applied(scope, <String>[assignmentId, toExecutor]);
    },
  );

  Future<CoordinationMutation> submitResult({
    required String actionId,
    required String assignmentId,
    required String payloadRef,
    required String payloadDigest,
    required CoordinationResultProof proof,
  }) => _submitResult(
    actionId: actionId,
    assignmentId: assignmentId,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    proof: proof,
  );

  Future<CoordinationMutation> requestCheck({
    required String actionId,
    required String assignmentId,
    required String expectedExecutor,
    required String reviewer,
    required String payloadRef,
    required String payloadDigest,
    required Iterable<String> basisRefs,
  }) => _requestCheck(
    actionId: actionId,
    assignmentId: assignmentId,
    expectedExecutor: expectedExecutor,
    reviewer: reviewer,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    basisRefs: basisRefs,
  );

  Future<CoordinationMutation> transfer({
    required String actionId,
    required String assignmentId,
    required String toExecutor,
    required String payloadRef,
    required String payloadDigest,
  }) => _transfer(
    actionId: actionId,
    assignmentId: assignmentId,
    toExecutor: toExecutor,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
  );
}
