part of 'work_runtime.dart';

extension WorkCoordinationDiscussion on WorkCoordination {
  /// Posts one explicit discussion message. The sender comes from the
  /// authenticated channel; the lead, owner and member record are re-read by
  /// the service at send time. A conclusion is only a message and never
  /// changes member grants, approvals or external delivery rights.
  Future<CoordinationMutation> postMessage({
    required String actionId,
    required String body,
    CoordinationMessageKind kind = CoordinationMessageKind.message,
    CoordinationAudience audience = CoordinationAudience.group,
    String? recipient,
    Iterable<String> materialRefs = const <String>[],
  }) async {
    final cleanAction = actionId.trim();
    if (cleanAction.isEmpty || cleanAction.length > 200) {
      return _denied('identity');
    }
    final cleanBody = body.trim();
    if (cleanBody.isEmpty) return _denied('message-empty');
    if (cleanBody.length > 8000) return _denied('message-too-long');
    final String target = audience == CoordinationAudience.direct
        ? (recipient ?? '').trim()
        : '';
    if (audience == CoordinationAudience.direct &&
        (target.isEmpty || target.length > 240)) {
      return _denied('direct-recipient');
    }
    final List<String> cleanMaterials;
    try {
      cleanMaterials = _cleanRefs(materialRefs);
    } on FormatException {
      return _denied('reference-invalid');
    }
    final payloadRef = 'discussion/$cleanAction';
    final payloadDigest = sha256
        .convert(
          utf8.encode(
            jsonEncode(<Object?>[
              'work-discussion-v1',
              cleanAction,
              kind.name,
              audience.name,
              target,
              cleanBody,
              cleanMaterials,
            ]),
          ),
        )
        .toString();
    return _command(
      actionId: cleanAction,
      needsApproval: false,
      recipient: target,
      payloadRef: payloadRef,
      payloadDigest: payloadDigest,
      verb: kind == CoordinationMessageKind.conclusion ? 'conclude' : 'discuss',
      assignmentId: '',
      layer: CoordinationLayer.lead,
      materialRefs: cleanMaterials,
      channels: const <CoordinationChannel>[CoordinationChannel.discussion],
      missingAbility: (session) =>
          !session.grant.discussionWrite ? 'discussion-not-proven' : null,
      resolveRecipient: audience == CoordinationAudience.group
          ? (scope, session) async => 'group'
          : null,
      apply: (scope, session) async {
        final state = await PartnerWorkStore(
          _database,
          _key.scope,
          _device(),
        ).read(_key);
        if (state == null ||
            state.stage != WorkStage.open ||
            state.current.rev != _revision) {
          return _denied('stale');
        }
        final sender = session.subjectId.trim();
        final ownerId = state.ownerId.trim();
        final leadId = state.leadId?.trim() ?? '';
        final String senderRole;
        if (ownerId.isNotEmpty && sender == ownerId) {
          senderRole = 'owner';
        } else if (leadId.isNotEmpty && sender == leadId) {
          senderRole = 'lead';
        } else {
          final member = await PartnerWorkCoordinationRecords.readMember(
            database: _database,
            scope: _key.scope,
            workId: _key.workId,
            memberId: sender,
          );
          if (member == null ||
              member.status != 'active' ||
              !member.discussion) {
            return _denied('discussion-not-member');
          }
          senderRole = member.role;
        }
        if (audience == CoordinationAudience.direct) {
          final directTarget = scope.recipient.trim();
          if (directTarget.isEmpty || directTarget == sender) {
            return _denied('direct-recipient');
          }
          final targetAllowed =
              directTarget == ownerId ||
              directTarget == leadId ||
              await _isActiveDiscussionMember(directTarget);
          if (!targetAllowed) return _denied('discussion-not-invited');
        }
        await PartnerWorkCoordinationRecords.writeMessage(
          database: _database,
          scope: _key.scope,
          workId: _key.workId,
          message: CoordinationStoredMessage(
            sequence: 0,
            messageId: cleanAction,
            actionId: cleanAction,
            revision: _revision,
            audience: audience.name,
            sender: sender,
            senderRole: senderRole,
            recipient: audience == CoordinationAudience.direct
                ? scope.recipient
                : null,
            kind: kind.name,
            body: cleanBody,
            materialRefs: cleanMaterials,
            createdAt: _clock().toUtc(),
          ),
        );
        return _applied(scope, <String>[
          cleanAction,
          if (audience == CoordinationAudience.direct) scope.recipient,
        ]);
      },
    );
  }

  /// Reads the discussion visible to the authenticated channel. Group messages
  /// require active discussion membership (or owner/lead); direct messages
  /// are only visible to their sender and recipient. This read never calls a
  /// model and never reads private notes or private chats.
  Future<WorkDiscussionSnapshot> discussion() async {
    if (!_allows()) {
      return const WorkDiscussionSnapshot.unavailable('authorization');
    }
    await PartnerWorkCoordinationStore.ensure(_database);
    final session = await _trusted.channelFor(
      work: _key,
      revision: _revision,
      actor: _actor,
    );
    if (session == null || session.subjectId.trim().isEmpty) {
      return const WorkDiscussionSnapshot.unavailable('channel-unproven');
    }
    if (!_allows()) {
      return const WorkDiscussionSnapshot.unavailable('authorization');
    }
    final state = await PartnerWorkStore(
      _database,
      _key.scope,
      _device(),
    ).read(_key);
    if (state == null || state.current.rev != _revision) {
      return const WorkDiscussionSnapshot.unavailable('stale');
    }
    final stored = await PartnerWorkCoordinationSnapshot.readSnapshot(
      database: _database,
      scope: _key.scope,
      workId: _key.workId,
    );
    if (!_allows()) {
      return const WorkDiscussionSnapshot.unavailable('authorization');
    }
    final viewerId = session.subjectId.trim();
    final ownerId = state.ownerId.trim().isEmpty ? null : state.ownerId.trim();
    final leadId = state.leadId?.trim().isEmpty == true
        ? null
        : state.leadId?.trim();
    CoordinationStoredMember? viewerMember;
    for (final member in stored.members) {
      if (member.memberId == viewerId) {
        viewerMember = member;
        break;
      }
    }
    final isOwner = ownerId == viewerId;
    final isLead = leadId == viewerId;
    final isActiveMember =
        viewerMember != null &&
        viewerMember.status == 'active' &&
        viewerMember.discussion;
    final canReadGroup = isOwner || isLead || isActiveMember;
    final WorkDiscussionRole viewerRole = isOwner
        ? WorkDiscussionRole.owner
        : isLead
        ? WorkDiscussionRole.lead
        : viewerMember == null
        ? WorkDiscussionRole.unknown
        : _discussionRole(viewerMember.role);

    final members = <WorkDiscussionMember>[];
    void addMember(
      String id,
      WorkDiscussionRole role,
      bool active,
      List<String> materialRefs,
    ) {
      if (id.isEmpty || members.any((item) => item.id == id)) return;
      members.add(
        WorkDiscussionMember(
          id: id,
          role: role,
          active: active,
          isViewer: id == viewerId,
          materialRefs: List<String>.unmodifiable(materialRefs),
        ),
      );
    }

    if (ownerId != null) {
      addMember(ownerId, WorkDiscussionRole.owner, true, const <String>[]);
    }
    if (leadId != null && leadId != ownerId) {
      addMember(leadId, WorkDiscussionRole.lead, true, const <String>[]);
    }
    for (final member in stored.members) {
      if (!member.discussion || member.status != 'active') continue;
      addMember(
        member.memberId,
        _discussionRole(member.role),
        true,
        member.materialRefs,
      );
    }

    final messages = <CoordinationMessage>[];
    for (final message in stored.messages) {
      final audience = _discussionAudience(message.audience);
      if (audience == CoordinationAudience.group && !canReadGroup) continue;
      if (audience == CoordinationAudience.direct &&
          message.sender != viewerId &&
          message.recipient != viewerId) {
        continue;
      }
      messages.add(
        CoordinationMessage(
          id: message.messageId,
          actionId: message.actionId,
          revision: message.revision,
          audience: audience,
          sender: message.sender,
          senderRole: message.senderRole,
          recipient: message.recipient,
          kind: _discussionMessageKind(message.kind),
          body: message.body,
          materialRefs: List<String>.unmodifiable(message.materialRefs),
          createdAt: message.createdAt,
        ),
      );
    }

    final events = <CoordinationEvent>[];
    for (final event in stored.history) {
      final directDiscussion =
          (event.verb == 'discuss' || event.verb == 'share') &&
          event.recipient != 'group';
      final visible = directDiscussion
          ? event.sender == viewerId || event.recipient == viewerId
          : isOwner ||
                isLead ||
                event.sender == viewerId ||
                event.recipient == viewerId ||
                (event.channels.contains(CoordinationChannel.discussion.name) &&
                    (event.recipient == 'group' ||
                        event.verb == 'discuss' ||
                        event.verb == 'conclude'));
      if (!visible) continue;
      events.add(
        CoordinationEvent(
          sequence: event.sequence,
          actionId: event.actionId,
          verb: event.verb,
          revision: event.revision,
          sender: event.sender,
          recipient: event.recipient,
          channels: event.channels.map(_channel).toList(growable: false),
          payloadRef: event.payloadRef,
          payloadDigest: event.payloadDigest,
          resultSource: event.resultSource,
          nativeRequest: event.nativeRequest,
          evidenceRef: event.evidenceRef,
          outcome: event.outcome,
          reason: event.reason,
          createdAt: event.createdAt,
        ),
      );
    }

    String? postUnavailableReason;
    if (!session.grant.discussionWrite) {
      postUnavailableReason = 'discussion-not-proven';
    } else if (state.stage != WorkStage.open) {
      postUnavailableReason = 'closed';
    } else if (leadId == null ||
        !await PartnerWorkCoordinationStore.leadIsActive(
          database: _database,
          scope: _key.scope,
          leadId: leadId,
          rosterAccount: _rosterAccount,
        )) {
      postUnavailableReason = 'lead-unproven';
    } else if (!(isOwner || isLead || isActiveMember)) {
      postUnavailableReason = 'discussion-not-member';
    }
    return WorkDiscussionSnapshot(
      available: true,
      reason: null,
      viewerId: viewerId,
      viewerRole: viewerRole,
      leadId: leadId,
      ownerId: ownerId,
      members: List<WorkDiscussionMember>.unmodifiable(members),
      messages: List<CoordinationMessage>.unmodifiable(messages),
      events: List<CoordinationEvent>.unmodifiable(events),
      canPost: postUnavailableReason == null,
      postUnavailableReason: postUnavailableReason,
    );
  }

  Future<bool> _isActiveDiscussionMember(String memberId) async {
    final member = await PartnerWorkCoordinationRecords.readMember(
      database: _database,
      scope: _key.scope,
      workId: _key.workId,
      memberId: memberId,
    );
    return member != null && member.status == 'active' && member.discussion;
  }
}

WorkDiscussionRole _discussionRole(String raw) => switch (raw) {
  'owner' => WorkDiscussionRole.owner,
  'lead' => WorkDiscussionRole.lead,
  'helper' => WorkDiscussionRole.helper,
  'verifier' => WorkDiscussionRole.verifier,
  _ => WorkDiscussionRole.unknown,
};

CoordinationAudience _discussionAudience(String raw) =>
    raw == CoordinationAudience.direct.name
    ? CoordinationAudience.direct
    : CoordinationAudience.group;

CoordinationMessageKind _discussionMessageKind(String raw) =>
    raw == CoordinationMessageKind.conclusion.name
    ? CoordinationMessageKind.conclusion
    : CoordinationMessageKind.message;
