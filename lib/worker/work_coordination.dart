part of 'work_runtime.dart';

/// Durable coordination for one work revision.
///
/// Discussion is not authorization. A recipient may receive a discussion
/// invitation without gaining private-chat, approval, material or write
/// access. A formal delivery can submit and request a check but cannot create
/// another formal delivery.
///
/// The sender, the lead and the executor are three different subjects. The
/// sender is the authenticated channel, the lead comes from the work
/// ownership record for this work revision, and the executor comes from the
/// assignment record. No subject is ever taken from another one, and every
/// ability is resolved from its own trusted record.
final class WorkCoordination {
  WorkCoordination._({
    required this._database,
    required this._key,
    required this._revision,
    required this._recordVersion,
    required this._actor,
    required this._authorized,
    required this._clock,
    required this._device,
    required this._trusted,
    required this._rosterAccount,
  });

  final PartnerDatabase _database;
  final WorkKey _key;
  final int _revision;
  final int _recordVersion;
  final CoordinationActor _actor;
  final bool Function() _authorized;
  final DateTime Function() _clock;
  final String Function() _device;
  final CoordinationTrustedSource _trusted;
  final String _rosterAccount;

  CoordinationScope scope({
    required String actionId,
    required String sender,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required String leadId,
    required int ownerGeneration,
  }) => CoordinationScope(
    work: _key,
    revision: _revision,
    recordVersion: _recordVersion,
    ownerGeneration: ownerGeneration,
    actionId: actionId,
    sender: sender,
    recipient: recipient,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    leadId: leadId,
  );

  Future<CoordinationMutation> invite({
    required String actionId,
    required String approvalId,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required Iterable<String> materialRefs,
  }) => _command(
    actionId: actionId,
    needsApproval: true,
    approvalId: approvalId,
    recipient: recipient,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'invite',
    assignmentId: '',
    layer: CoordinationLayer.lead,
    materialRefs: materialRefs,
    channels: const <CoordinationChannel>[CoordinationChannel.discussion],
    missingAbility: (session) => !session.grant.invite
        ? 'invite-not-proven'
        : !session.grant.discussionWrite
        ? 'discussion-not-proven'
        : null,
    apply: (scope, session) async {
      if (session.subjectId != scope.leadId) {
        return _denied('lead-unproven');
      }
      final current = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: recipient,
      );
      final cleanMaterials = _cleanRefs(materialRefs);
      await PartnerWorkCoordinationRecords.writeMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        member: CoordinationStoredMember(
          memberId: recipient,
          role: recipient == scope.leadId ? 'lead' : 'helper',
          status: 'active',
          discussion: true,
          privateChat: current?.privateChat ?? false,
          approval: current?.approval ?? false,
          writeAccess: current?.writeAccess ?? false,
          materialRefs: <String>{
            ...?current?.materialRefs,
            ...cleanMaterials,
          }.toList(growable: false)..sort(),
          updatedAt: _clock().toUtc(),
        ),
      );
      return _applied(scope, <String>[recipient]);
    },
  );

  Future<CoordinationMutation> share({
    required String actionId,
    required String approvalId,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required Iterable<String> materialRefs,
  }) => _command(
    actionId: actionId,
    needsApproval: true,
    approvalId: approvalId,
    recipient: recipient,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'share',
    assignmentId: '',
    layer: CoordinationLayer.lead,
    materialRefs: materialRefs,
    channels: const <CoordinationChannel>[CoordinationChannel.discussion],
    missingAbility: (session) => !session.grant.materialShare
        ? 'material-share-not-proven'
        : !session.grant.discussionWrite
        ? 'discussion-not-proven'
        : null,
    apply: (scope, session) async {
      if (session.subjectId != scope.leadId) {
        return _denied('lead-unproven');
      }
      final member = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: recipient,
      );
      if (member == null || !member.discussion) {
        return _denied('discussion-not-invited');
      }
      final cleanMaterials = _cleanRefs(materialRefs);
      if (cleanMaterials.isEmpty) return _denied('material-empty');
      await PartnerWorkCoordinationRecords.writeMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        member: CoordinationStoredMember(
          memberId: member.memberId,
          role: member.role,
          status: member.status,
          discussion: member.discussion,
          privateChat: member.privateChat,
          approval: member.approval,
          writeAccess: member.writeAccess,
          materialRefs: <String>{
            ...member.materialRefs,
            ...cleanMaterials,
          }.toList(growable: false)..sort(),
          updatedAt: _clock().toUtc(),
        ),
      );
      return _applied(scope, <String>[recipient]);
    },
  );

  Future<CoordinationMutation> assign({
    required String actionId,
    required String approvalId,
    required String assignmentId,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required CoordinationLayer layer,
    required Iterable<CoordinationChannel> channels,
    String? parentAssignmentId,
  }) => _command(
    actionId: actionId,
    needsApproval: true,
    approvalId: approvalId,
    recipient: recipient,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    verb: 'assign',
    assignmentId: assignmentId,
    layer: layer,
    materialRefs: const <String>[],
    channels: channels,
    missingAbility: (session) => !session.grant.delivery
        ? 'delivery-not-proven'
        : !session.grant.write
        ? 'write-not-proven'
        : null,
    apply: (scope, session) async {
      if (layer == CoordinationLayer.lead) {
        return _denied('lead-layer-invalid');
      }
      if (session.subjectId != scope.leadId) {
        return _denied('lead-unproven');
      }
      final cleanAssignment = assignmentId.trim();
      if (cleanAssignment.isEmpty || cleanAssignment.length > 240) {
        return _denied('assignment-id');
      }
      if (recipient == session.subjectId) {
        return _denied('self-assignment');
      }
      if (layer == CoordinationLayer.formalDelivery) {
        if (parentAssignmentId != null) {
          return _denied('formal-cannot-delegate');
        }
      } else {
        final parent = parentAssignmentId == null
            ? null
            : await PartnerWorkCoordinationRecords.readAssignment(
                database: _database,
                scope: _key.scope,
                workId: _key.workId,
                assignmentId: parentAssignmentId,
              );
        if (parent == null || parent.role != CoordinationLayer.lead.name) {
          return _denied('internal-parent');
        }
      }
      final prior = await PartnerWorkCoordinationRecords.readAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignmentId: cleanAssignment,
      );
      if (prior != null) {
        return _denied('assignment-id-reused');
      }
      if (!await _leadMayDeliver(scope.leadId, recipient)) {
        return _denied('recipient-unproven');
      }
      final now = _clock().toUtc();
      final cleanChannels = channels.toSet().toList(growable: false)
        ..sort((a, b) => a.index.compareTo(b.index));
      await PartnerWorkCoordinationRecords.writeAssignment(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        assignment: CoordinationStoredAssignment(
          assignmentId: cleanAssignment,
          revision: _revision,
          leadId: scope.leadId,
          executor: recipient,
          role: layer.name,
          parentAssignmentId: parentAssignmentId,
          channels: cleanChannels.map((channel) => channel.name).toList(),
          payloadRef: payloadRef,
          payloadDigest: payloadDigest,
          status: CoordinationStatus.assigned.name,
          resultSource: null,
          resultRef: null,
          nativeRequest: null,
          resultDigest: null,
          reviewer: null,
          reviewBasisRefs: const <String>[],
          reviewOutcome: null,
          transferStatus: null,
          createdAt: now,
          updatedAt: now,
        ),
      );
      final member = await PartnerWorkCoordinationRecords.readMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        memberId: recipient,
      );
      await PartnerWorkCoordinationRecords.writeMember(
        database: _database,
        scope: _key.scope,
        workId: _key.workId,
        member: CoordinationStoredMember(
          memberId: recipient,
          role: recipient == scope.leadId ? 'lead' : 'helper',
          status: 'active',
          discussion: member?.discussion ?? false,
          privateChat: member?.privateChat ?? false,
          approval: false,
          writeAccess: member?.writeAccess ?? false,
          materialRefs: member?.materialRefs ?? const <String>[],
          updatedAt: now,
        ),
      );
      return _applied(scope, <String>[cleanAssignment, recipient]);
    },
  );

  Future<CoordinationMutation> _command({
    required String actionId,
    required bool needsApproval,
    String? approvalId,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required String verb,
    required String assignmentId,
    required CoordinationLayer layer,
    required Iterable<String> materialRefs,
    required Iterable<CoordinationChannel> channels,
    required Future<CoordinationMutation> Function(
      CoordinationScope scope,
      CoordinationChannelProof session,
    )
    apply,
    required String? Function(CoordinationChannelProof session) missingAbility,
    Future<String> Function(
      CoordinationScope scope,
      CoordinationChannelProof session,
    )?
    resolveRecipient,
    SourceKey? resultSource,
    String? nativeRequest,
    String? evidenceRef,
  }) async {
    if (!_validPayload(actionId, payloadRef, payloadDigest)) {
      return _denied('identity');
    }
    if (!_allows()) return _denied('authorization');
    final String? cleanApproval = needsApproval
        ? (approvalId ?? '').trim()
        : null;
    if (needsApproval &&
        (cleanApproval == null ||
            cleanApproval.isEmpty ||
            cleanApproval.length > 200)) {
      return _denied('approval-unproven');
    }
    try {
      final result = await _database.transaction(() async {
        if (!_allows()) return _denied('authorization');
        await PartnerWorkCoordinationStore.ensure(_database);
        final prior = await PartnerWorkCoordinationRecords.readReceipt(
          _database,
          _key.scope,
          actionId,
        );
        final lead = await _leadRecord();
        if (lead == null) return _denied('lead-unproven');
        final session = await _trusted.channelFor(
          work: _key,
          revision: _revision,
          actor: _actor,
        );
        if (!_allows()) return _denied('authorization');
        if (session == null || session.subjectId.trim().isEmpty) {
          return _denied('channel-unproven');
        }
        await _validateActiveScope(lead);
        final cleanMaterials = _cleanRefs(materialRefs);
        final provisional = this.scope(
          actionId: actionId,
          sender: session.subjectId,
          recipient: recipient,
          payloadRef: payloadRef,
          payloadDigest: payloadDigest,
          leadId: lead.leadId,
          ownerGeneration: lead.ownerGeneration,
        );
        final String resolvedRecipient = recipient.trim().isEmpty
            ? (resolveRecipient == null
                  ? ''
                  : (await resolveRecipient(provisional, session)).trim())
            : recipient;
        if (resolvedRecipient.isEmpty || resolvedRecipient.length > 240) {
          return _denied('identity');
        }
        final fingerprint = await _fingerprint(
          actionId: actionId,
          approvalId: cleanApproval,
          sender: session.subjectId,
          recipient: resolvedRecipient,
          payloadRef: payloadRef,
          payloadDigest: payloadDigest,
          verb: verb,
          assignmentId: assignmentId,
          layer: layer,
          materialRefs: cleanMaterials,
          channels: channels,
          resultSource: resultSource,
          nativeRequest: nativeRequest,
          evidenceRef: evidenceRef,
        );
        if (prior != null) {
          if (prior.fingerprint != fingerprint) {
            return _conflict();
          }
          return CoordinationMutation(
            prior.status == MutationStatus.applied
                ? MutationStatus.duplicate
                : prior.status,
            prior.currentVersion,
            reason: prior.reason,
            changedIds: prior.changedIds,
          );
        }
        // The action's own ability is checked before the approval, so a
        // channel that cannot perform this action at all is reported as
        // such instead of being judged on an approval it never needed.
        final String? missing = missingAbility(session);
        if (missing != null) return _denied(missing);
        if (needsApproval) {
          if (!session.grant.approval) {
            return _denied('approval-not-proven');
          }
          if (!await _confirmApproval(
            approvalId: cleanApproval!,
            actionId: actionId,
            session: session,
            verb: verb,
            assignmentId: assignmentId,
            layer: layer,
            recipient: resolvedRecipient,
            payloadRef: payloadRef,
            payloadDigest: payloadDigest,
            materialRefs: cleanMaterials,
          )) {
            return _denied('approval-unproven');
          }
        }
        final scope = this.scope(
          actionId: actionId,
          sender: session.subjectId,
          recipient: resolvedRecipient,
          payloadRef: payloadRef,
          payloadDigest: payloadDigest,
          leadId: lead.leadId,
          ownerGeneration: lead.ownerGeneration,
        );
        final result = await apply(scope, session);
        await PartnerWorkCoordinationStore.insertEvent(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          revision: _revision,
          actionId: actionId,
          verb: verb,
          sender: session.subjectId,
          recipient: resolvedRecipient,
          accessScope: <String, String>{
            'provider': _actor.provider,
            'account': _actor.account,
            'device': _actor.device,
            'service': _actor.service,
            'subject': session.subjectId,
            'rosterAccount': _rosterAccount,
          },
          payloadRef: payloadRef,
          payloadDigest: payloadDigest,
          role: null,
          parentAssignmentId: null,
          channels: channels.map((channel) => channel.name),
          resultSource: resultSource,
          nativeRequest: nativeRequest,
          evidenceRef: evidenceRef,
          outcome: result.status.name,
          reason: result.reason,
          now: _clock().toUtc(),
        );
        await PartnerWorkCoordinationRecords.writeReceipt(
          database: _database,
          scope: _key.scope,
          actionId: actionId,
          fingerprint: fingerprint,
          result: result.workMutation,
          now: _clock().toUtc(),
        );
        if (!_allows()) throw const _CoordinationRevoked();
        return result;
      });
      return _allows() ? result : _denied('authorization');
    } on _CoordinationRevoked {
      return _denied('authorization');
    } on _CoordinationDenied catch (error) {
      return _denied(error.reason);
    } on FormatException {
      return _denied('reference-invalid');
    }
  }

  /// The lead recorded for this work revision, re-read from the ownership
  /// record. A name alone never identifies a lead.
  Future<CoordinationLeadRecord?> _leadRecord() async {
    final state = await PartnerWorkStore(
      _database,
      _key.scope,
      _device(),
    ).read(_key);
    if (state == null ||
        state.stage != WorkStage.open ||
        state.current.rev != _revision ||
        state.leadId == null ||
        state.leadId!.trim().isEmpty) {
      return null;
    }
    if (!await PartnerWorkCoordinationStore.leadIsActive(
      database: _database,
      scope: _key.scope,
      leadId: state.leadId!,
      rosterAccount: _rosterAccount,
    )) {
      return null;
    }
    return CoordinationLeadRecord(
      leadId: state.leadId!,
      revision: state.current.rev,
      ownerGeneration: state.ownerGeneration,
      ownerId: state.ownerId,
    );
  }

  /// Whether the recorded lead may hand a formal delivery to this recipient.
  ///
  /// A recipient is only reachable when the roster keeps an active entry for
  /// it in the scope this connection proved.
  Future<bool> _leadMayDeliver(String leadId, String recipient) async {
    if (recipient.trim().isEmpty || recipient == leadId) return false;
    return PartnerWorkCoordinationStore.leadIsActive(
      database: _database,
      scope: _key.scope,
      leadId: recipient,
      rosterAccount: _rosterAccount,
    );
  }

  Future<bool> _confirmApproval({
    required String approvalId,
    required String actionId,
    required CoordinationChannelProof session,
    required String verb,
    required String assignmentId,
    required CoordinationLayer layer,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required List<String> materialRefs,
  }) async {
    final cleanApproval = approvalId.trim();
    if (cleanApproval.isEmpty || cleanApproval.length > 200) return false;
    final request = CoordinationApprovalRequest(
      approvalId: cleanApproval,
      approverId: session.subjectId,
      verb: verb,
      assignmentId: assignmentId.trim(),
      revision: _revision,
      layer: layer.name,
      recipient: recipient,
      payloadRef: payloadRef,
      payloadDigest: payloadDigest,
      materialRefs: materialRefs,
    );
    final confirmed = await _trusted.confirmApproval(
      work: _key,
      revision: _revision,
      actor: _actor,
      request: request,
    );
    if (!_allows() || !confirmed) return false;
    final consumed = await PartnerWorkCoordinationRecords.readApproval(
      database: _database,
      scope: _key.scope,
      approvalId: cleanApproval,
    );
    // An approval bound to another action never authorizes a second delivery,
    // even when the caller reuses the same id with different content.
    if (consumed != null && consumed.actionId != actionId) return false;
    return PartnerWorkCoordinationRecords.writeApproval(
      database: _database,
      scope: _key.scope,
      approval: CoordinationStoredApproval(
        approvalId: cleanApproval,
        approverId: session.subjectId,
        verb: verb,
        assignmentId: assignmentId.trim(),
        revision: _revision,
        layer: layer.name,
        recipient: recipient,
        payloadRef: payloadRef,
        payloadDigest: payloadDigest,
        materialRefs: materialRefs,
        actionId: actionId,
        createdAt: _clock().toUtc(),
      ),
    );
  }

  bool _allows() =>
      _authorized() &&
      _actor.account == _key.scope.account &&
      _actor.persona == _key.scope.persona &&
      _actor.provider.trim().isNotEmpty &&
      _actor.device.trim().isNotEmpty &&
      _actor.service.trim().isNotEmpty &&
      _device().trim().isNotEmpty &&
      _rosterAccount.trim().isNotEmpty;

  bool _validPayload(String actionId, String payloadRef, String payloadDigest) {
    final cleanDigest = payloadDigest.trim();
    return actionId.trim().isNotEmpty &&
        actionId.length <= 200 &&
        payloadRef.trim().isNotEmpty &&
        payloadRef.length <= 500 &&
        cleanDigest.length == 64 &&
        RegExp(r'^[0-9a-f]+$').hasMatch(cleanDigest);
  }

  Future<void> _validateActiveScope(CoordinationLeadRecord lead) async {
    await PartnerWorkCoordinationStore.ensure(_database);
    final row = await _database
        .customSelect(
          'SELECT record_version, revision FROM work_roots '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(_key.scope.account),
            Variable<String>(_key.scope.persona),
            Variable<String>(_key.workId),
          ],
        )
        .getSingleOrNull();
    if (row == null ||
        row.data['record_version'] != _recordVersion ||
        row.data['revision'] != _revision ||
        lead.revision != _revision) {
      throw const _CoordinationDenied('stale');
    }
  }

  Future<String> _fingerprint({
    required String actionId,
    required String? approvalId,
    required String sender,
    required String recipient,
    required String payloadRef,
    required String payloadDigest,
    required String verb,
    required String assignmentId,
    required CoordinationLayer layer,
    required Iterable<String> materialRefs,
    required Iterable<CoordinationChannel> channels,
    required SourceKey? resultSource,
    required String? nativeRequest,
    required String? evidenceRef,
  }) async {
    final source = resultSource;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object?>[
              'work-coordination-v2',
              _key.scope.account,
              _key.scope.persona,
              _key.workId,
              _revision,
              _recordVersion,
              actionId,
              approvalId,
              sender,
              recipient,
              payloadRef,
              payloadDigest,
              verb,
              assignmentId.trim(),
              layer.name,
              _cleanRefs(materialRefs),
              channels.map((channel) => channel.name).toList(growable: false),
              source == null
                  ? null
                  : <String>[
                      source.provider,
                      source.account,
                      source.device,
                      source.service,
                    ],
              nativeRequest,
              evidenceRef,
            ]),
          ),
        )
        .toString();
  }

  CoordinationMutation _applied(
    CoordinationScope scope,
    Iterable<String> changed,
  ) => CoordinationMutation(
    MutationStatus.applied,
    scope.recordVersion + 1,
    changedIds: List<String>.unmodifiable(changed),
  );

  CoordinationMutation _duplicate(CoordinationScope scope) =>
      CoordinationMutation(MutationStatus.duplicate, scope.recordVersion + 1);

  CoordinationMutation _pending(CoordinationScope scope, String reason) =>
      CoordinationMutation(
        MutationStatus.pending,
        scope.recordVersion + 1,
        reason: reason,
      );

  CoordinationMutation _denied(String reason) =>
      CoordinationMutation(MutationStatus.denied, 0, reason: reason);

  CoordinationMutation _conflict() => const CoordinationMutation(
    MutationStatus.conflict,
    0,
    reason: 'action-conflict',
  );
}
