import '../../core/work/work_types.dart';
import 'work_links.dart' show SourceKey;

final class CoordinationStoredReceipt {
  const CoordinationStoredReceipt({
    required this.fingerprint,
    required this.status,
    required this.currentVersion,
    required this.reason,
    required this.changedIds,
  });

  final String fingerprint;
  final MutationStatus status;
  final int currentVersion;
  final String? reason;
  final List<String> changedIds;
}

final class CoordinationStoredMember {
  const CoordinationStoredMember({
    required this.memberId,
    required this.role,
    required this.status,
    required this.discussion,
    required this.privateChat,
    required this.approval,
    required this.writeAccess,
    required this.materialRefs,
    required this.updatedAt,
  });

  final String memberId;
  final String role;
  final String status;
  final bool discussion;
  final bool privateChat;
  final bool approval;
  final bool writeAccess;
  final List<String> materialRefs;
  final DateTime updatedAt;
}

final class CoordinationStoredAssignment {
  const CoordinationStoredAssignment({
    required this.assignmentId,
    required this.revision,
    required this.leadId,
    required this.executor,
    required this.role,
    required this.parentAssignmentId,
    required this.channels,
    required this.payloadRef,
    required this.payloadDigest,
    required this.status,
    required this.resultSource,
    required this.resultRef,
    required this.nativeRequest,
    required this.resultDigest,
    required this.reviewer,
    required this.reviewBasisRefs,
    required this.reviewOutcome,
    required this.transferStatus,
    required this.createdAt,
    required this.updatedAt,
  });

  final String assignmentId;
  final int revision;
  final String leadId;
  final String executor;
  final String role;
  final String? parentAssignmentId;
  final List<String> channels;
  final String payloadRef;
  final String payloadDigest;
  final String status;
  final SourceKey? resultSource;
  final String? resultRef;
  final String? nativeRequest;
  final String? resultDigest;
  final String? reviewer;
  final List<String> reviewBasisRefs;
  final String? reviewOutcome;
  final String? transferStatus;
  final DateTime createdAt;
  final DateTime updatedAt;

  CoordinationStoredAssignment copyWith({
    String? status,
    String? executor,
    SourceKey? resultSource,
    String? resultRef,
    String? nativeRequest,
    String? resultDigest,
    String? reviewer,
    List<String>? reviewBasisRefs,
    String? reviewOutcome,
    String? transferStatus,
    DateTime? updatedAt,
    bool clearResult = false,
    bool clearReview = false,
  }) => CoordinationStoredAssignment(
    assignmentId: assignmentId,
    revision: revision,
    leadId: leadId,
    role: role,
    parentAssignmentId: parentAssignmentId,
    channels: channels,
    payloadRef: payloadRef,
    payloadDigest: payloadDigest,
    status: status ?? this.status,
    executor: executor ?? this.executor,
    resultSource: clearResult ? null : resultSource ?? this.resultSource,
    resultRef: clearResult ? null : resultRef ?? this.resultRef,
    nativeRequest: clearResult ? null : nativeRequest ?? this.nativeRequest,
    resultDigest: clearResult ? null : resultDigest ?? this.resultDigest,
    reviewer: clearReview ? null : reviewer ?? this.reviewer,
    reviewBasisRefs: clearReview
        ? const <String>[]
        : reviewBasisRefs ?? this.reviewBasisRefs,
    reviewOutcome: clearReview ? null : reviewOutcome ?? this.reviewOutcome,
    transferStatus: transferStatus ?? this.transferStatus,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

final class CoordinationStoredTransfer {
  const CoordinationStoredTransfer({
    required this.actionId,
    required this.assignmentId,
    required this.revision,
    required this.fromExecutor,
    required this.toExecutor,
    required this.oldWriterCanWrite,
    required this.outcomeKnown,
    required this.priorActionEffective,
    required this.approvalRefs,
    required this.status,
    required this.writeAllowed,
    required this.approvalTransferred,
    required this.requiresFreshApproval,
    required this.createdAt,
  });

  final String actionId;
  final String assignmentId;
  final int revision;
  final String fromExecutor;
  final String toExecutor;
  final bool oldWriterCanWrite;
  final bool outcomeKnown;
  final bool priorActionEffective;
  final List<String> approvalRefs;
  final String status;
  final bool writeAllowed;
  final bool approvalTransferred;
  final bool requiresFreshApproval;
  final DateTime createdAt;
}

/// One approval recorded by the trusted side for exactly one action content.
///
/// The record binds the approved verb, assignment, layer, material scope and
/// payload. Re-using an approval id for different content is refused, and a
/// replayed approval never creates a second delivery.
final class CoordinationStoredApproval {
  const CoordinationStoredApproval({
    required this.approvalId,
    required this.approverId,
    required this.verb,
    required this.assignmentId,
    required this.revision,
    required this.layer,
    required this.recipient,
    required this.payloadRef,
    required this.payloadDigest,
    required this.materialRefs,
    required this.actionId,
    required this.createdAt,
  });

  final String approvalId;
  final String approverId;
  final String verb;
  final String assignmentId;
  final int revision;
  final String layer;
  final String recipient;
  final String payloadRef;
  final String payloadDigest;
  final List<String> materialRefs;
  final String actionId;
  final DateTime createdAt;
}

final class CoordinationStoredEvent {
  const CoordinationStoredEvent({
    required this.sequence,
    required this.actionId,
    required this.verb,
    required this.revision,
    required this.sender,
    required this.recipient,
    required this.payloadRef,
    required this.payloadDigest,
    required this.channels,
    required this.resultSource,
    required this.nativeRequest,
    required this.evidenceRef,
    required this.outcome,
    required this.reason,
    required this.createdAt,
  });

  final int sequence;
  final String actionId;
  final String verb;
  final int revision;
  final String sender;
  final String recipient;
  final String payloadRef;
  final String payloadDigest;
  final List<String> channels;
  final SourceKey? resultSource;
  final String? nativeRequest;
  final String? evidenceRef;
  final String outcome;
  final String? reason;
  final DateTime createdAt;
}

final class CoordinationStoredMessage {
  const CoordinationStoredMessage({
    required this.sequence,
    required this.messageId,
    required this.actionId,
    required this.revision,
    required this.audience,
    required this.sender,
    required this.senderRole,
    required this.recipient,
    required this.kind,
    required this.body,
    required this.materialRefs,
    required this.createdAt,
  });

  final int sequence;
  final String messageId;
  final String actionId;
  final int revision;
  final String audience;
  final String sender;
  final String senderRole;
  final String? recipient;
  final String kind;
  final String body;
  final List<String> materialRefs;
  final DateTime createdAt;
}

final class CoordinationStoredSnapshot {
  const CoordinationStoredSnapshot({
    required this.members,
    required this.assignments,
    required this.transfers,
    required this.history,
    required this.messages,
  });

  final List<CoordinationStoredMember> members;
  final List<CoordinationStoredAssignment> assignments;
  final List<CoordinationStoredTransfer> transfers;
  final List<CoordinationStoredEvent> history;
  final List<CoordinationStoredMessage> messages;
}
