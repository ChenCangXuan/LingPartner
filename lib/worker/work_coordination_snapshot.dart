part of 'work_runtime.dart';

extension WorkCoordinationSnapshotRead on WorkCoordination {
  Future<CoordinationSnapshot> snapshot() async {
    if (!_allows()) {
      return CoordinationSnapshot(
        members: const <CoordinationMember>[],
        assignments: const <CoordinationAssignment>[],
        transfers: const <CoordinationTransfer>[],
        history: const <CoordinationEvent>[],
      );
    }
    await PartnerWorkCoordinationStore.ensure(_database);
    final stored = await PartnerWorkCoordinationSnapshot.readSnapshot(
      database: _database,
      scope: _key.scope,
      workId: _key.workId,
    );
    if (!_allows()) {
      return CoordinationSnapshot(
        members: const <CoordinationMember>[],
        assignments: const <CoordinationAssignment>[],
        transfers: const <CoordinationTransfer>[],
        history: const <CoordinationEvent>[],
      );
    }
    return CoordinationSnapshot(
      members: stored.members.map(
        (member) => CoordinationMember(
          id: member.memberId,
          role: _memberRole(member.role),
          active: member.status == 'active',
          discussionAccess: member.discussion,
          privateChatAccess: member.privateChat,
          approvalAccess: member.approval,
          writeAccess: member.writeAccess,
          materialRefs: member.materialRefs,
        ),
      ),
      assignments: stored.assignments.map(
        (assignment) => CoordinationAssignment(
          id: assignment.assignmentId,
          revision: assignment.revision,
          leadId: assignment.leadId,
          executor: assignment.executor,
          layer: _layer(assignment.role),
          parentAssignmentId: assignment.parentAssignmentId,
          channels: assignment.channels.map(_channel).toList(growable: false),
          payloadRef: assignment.payloadRef,
          payloadDigest: assignment.payloadDigest,
          status: _status(assignment.status),
          resultSource: assignment.resultSource,
          resultRef: assignment.resultRef,
          nativeRequest: assignment.nativeRequest,
          resultDigest: assignment.resultDigest,
          reviewer: assignment.reviewer,
          reviewBasisRefs: assignment.reviewBasisRefs,
          reviewOutcome: assignment.reviewOutcome,
          transferStatus: assignment.transferStatus == null
              ? null
              : _transferStatus(assignment.transferStatus!),
        ),
      ),
      transfers: stored.transfers.map(
        (transfer) => CoordinationTransfer(
          actionId: transfer.actionId,
          assignmentId: transfer.assignmentId,
          revision: transfer.revision,
          fromExecutor: transfer.fromExecutor,
          toExecutor: transfer.toExecutor,
          status: _transferStatus(transfer.status),
          writeAllowed: transfer.writeAllowed,
          approvalTransferred: transfer.approvalTransferred,
          requiresFreshApproval: transfer.requiresFreshApproval,
        ),
      ),
      history: stored.history.map(
        (event) => CoordinationEvent(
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
      ),
    );
  }
}
