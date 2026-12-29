import '../core/work/work_types.dart';
import '../data/db/work_links.dart' show SourceKey;

enum CoordinationMode { single, parallel, managed }

enum CoordinationMemberRole { lead, helper, verifier }

enum CoordinationLayer { lead, formalDelivery, internalSubagent }

enum CoordinationChannel { discussion, assignment }

enum CoordinationStatus {
  prepared,
  assigned,
  submitted,
  reviewRequested,
  accepted,
  rejected,
  resultUnknown,
}

enum CoordinationTransferStatus { pending, safe, effectiveAlready, unsafe }

enum CoordinationAudience { group, direct }

enum CoordinationMessageKind { message, conclusion }

enum WorkDiscussionRole { owner, lead, helper, verifier, unknown }

final class CoordinationParticipant {
  const CoordinationParticipant({
    required this.id,
    required this.role,
    required this.canReceiveResults,
    this.active = true,
  });

  final String id;
  final CoordinationMemberRole role;
  final bool canReceiveResults;
  final bool active;
}

final class CoordinationPlanInput {
  CoordinationPlanInput({
    required Iterable<String> workParts,
    required Map<String, Iterable<String>> dependsOn,
    required Iterable<CoordinationParticipant> participants,
    this.mayShareWritableTarget = false,
    this.needsIntegration = false,
    this.needsConflictDecision = false,
    this.needsRootReview = false,
    this.expectedRework = false,
  }) : workParts = List.unmodifiable(workParts),
       dependsOn = Map.unmodifiable({
         for (final entry in dependsOn.entries)
           entry.key: Set<String>.unmodifiable(entry.value),
       }),
       participants = List.unmodifiable(participants);

  final List<String> workParts;
  final Map<String, Set<String>> dependsOn;
  final List<CoordinationParticipant> participants;
  final bool mayShareWritableTarget;
  final bool needsIntegration;
  final bool needsConflictDecision;
  final bool needsRootReview;
  final bool expectedRework;
}

final class CoordinationPlan {
  CoordinationPlan({
    required this.mode,
    required Iterable<String> parallelParts,
    required Iterable<String> sequentialParts,
    required this.leadId,
    required this.coordinationLayer,
  }) : parallelParts = List.unmodifiable(parallelParts),
       sequentialParts = List.unmodifiable(sequentialParts);

  final CoordinationMode mode;
  final List<String> parallelParts;
  final List<String> sequentialParts;
  final String? leadId;
  final CoordinationLayer coordinationLayer;
}

/// The separately proven abilities one live grant holds for one work.
///
/// Every ability is resolved by the trusted side from its own record and is
/// never derived from a caller flag or from another ability. An absent
/// ability keeps its command unavailable.
final class CoordinationGrant {
  const CoordinationGrant({
    required this.discussionWrite,
    required this.materialShare,
    required this.invite,
    required this.delivery,
    required this.write,
    required this.approval,
    required this.resultIntake,
    required this.review,
    required this.transfer,
  });

  /// Nothing is proven. Every command stays unavailable.
  static const CoordinationGrant none = CoordinationGrant(
    discussionWrite: false,
    materialShare: false,
    invite: false,
    delivery: false,
    write: false,
    approval: false,
    resultIntake: false,
    review: false,
    transfer: false,
  );

  final bool discussionWrite;
  final bool materialShare;
  final bool invite;
  final bool delivery;
  final bool write;
  final bool approval;
  final bool resultIntake;
  final bool review;
  final bool transfer;
}

/// The authenticated identity that actually sends on this grant.
///
/// It is deliberately separate from the lead and from the executor: the
/// sender is proven by the live link, the lead comes from the work ownership
/// record and the executor from the assignment record.
final class CoordinationActor {
  const CoordinationActor({
    required this.account,
    required this.persona,
    required this.provider,
    required this.device,
    required this.service,
  });

  final String account;
  final String persona;
  final String provider;
  final String device;
  final String service;

  SourceKey get source =>
      (provider: provider, account: account, device: device, service: service);
}

/// Who one authenticated channel really is on one work, and what it may do.
///
/// The subject is resolved from a durable record of that channel, never from
/// the lead, the executor or a caller string.
final class CoordinationChannelProof {
  const CoordinationChannelProof({
    required this.subjectId,
    required this.source,
    required this.grant,
  });

  final String subjectId;
  final SourceKey source;
  final CoordinationGrant grant;
}

/// The lead recorded for one work revision by the ownership record.
final class CoordinationLeadRecord {
  const CoordinationLeadRecord({
    required this.leadId,
    required this.revision,
    required this.ownerGeneration,
    required this.ownerId,
  });

  final String leadId;
  final int revision;
  final int ownerGeneration;
  final String ownerId;
}

/// One native receipt re-derived by the trusted side.
///
/// Every field comes from the trusted record, never from the caller. A
/// receipt that cannot be re-derived leaves result registration unavailable.
final class CoordinationNativeReceipt {
  const CoordinationNativeReceipt({
    required this.executorId,
    required this.source,
    required this.nativeRequest,
    required this.subDeliveryId,
    required this.assignmentId,
    required this.revision,
    required this.materialRefs,
    required this.payloadRef,
    required this.payloadDigest,
    required this.resultRef,
  });

  final String executorId;
  final SourceKey source;
  final String nativeRequest;
  final String subDeliveryId;
  final String assignmentId;
  final int revision;
  final List<String> materialRefs;
  final String payloadRef;
  final String payloadDigest;
  final String resultRef;
}

/// What the trusted side knows about the previous writer of one assignment.
final class CoordinationWriterState {
  const CoordinationWriterState({
    required this.canWrite,
    required this.outcomeKnown,
    required this.priorActionEffective,
    this.approvalRefs = const <String>[],
  });

  final bool canWrite;
  final bool outcomeKnown;
  final bool priorActionEffective;
  final List<String> approvalRefs;
}

/// One approval the trusted side is asked to confirm for exact content.
final class CoordinationApprovalRequest {
  const CoordinationApprovalRequest({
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
}

/// The trusted side that answers questions coordination must never guess.
///
/// Every method re-derives its answer from a durable record of the
/// authenticated channel. Returning null means "not proven", which keeps the
/// dependent command unavailable. A caller can never supply any of these
/// answers, and no implementation may answer from message content, a report
/// or a caller flag.
abstract interface class CoordinationTrustedSource {
  /// Confirms that this roster scope is the one this authenticated channel
  /// proved for this work.
  ///
  /// A roster scope that cannot be confirmed leaves the coordination port
  /// unavailable, so no action can be addressed into a scope nobody proved.
  bool provesRosterScope({
    required WorkKey work,
    required CoordinationActor actor,
    required String rosterAccount,
  });

  /// Who this authenticated channel is on this work revision, and which
  /// separate abilities it currently holds.
  Future<CoordinationChannelProof?> channelFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
  });

  /// Re-derives one native receipt for an exact submitted result.
  ///
  /// The receipt binds the executor identity, the execution source, the real
  /// native request, the sub-delivery id, the material scope, the action and
  /// the revision. A receipt that cannot be re-derived returns null.
  Future<CoordinationNativeReceipt?> receiptFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationResultProof proof,
  });

  /// What is durably known about the previous writer of one assignment.
  Future<CoordinationWriterState?> writerStateFor({
    required WorkKey work,
    required int revision,
    required String assignmentId,
    required String fromExecutor,
    required String toExecutor,
  });

  /// Confirms one approval was granted for exactly this content.
  Future<bool> confirmApproval({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationApprovalRequest request,
  });
}

final class CoordinationScope {
  const CoordinationScope({
    required this.work,
    required this.revision,
    required this.recordVersion,
    required this.ownerGeneration,
    required this.actionId,
    required this.sender,
    required this.recipient,
    required this.payloadRef,
    required this.payloadDigest,
    required this.leadId,
  });

  final WorkKey work;
  final int revision;
  final int recordVersion;
  final int ownerGeneration;
  final String actionId;
  final String sender;
  final String recipient;
  final String payloadRef;
  final String payloadDigest;
  final String leadId;
}

final class CoordinationMutation {
  const CoordinationMutation(
    this.status,
    this.currentVersion, {
    this.reason,
    this.changedIds = const <String>[],
  });

  final MutationStatus status;
  final int currentVersion;
  final String? reason;
  final List<String> changedIds;

  Mutation get workMutation =>
      Mutation(status, currentVersion, reason: reason, changedIds: changedIds);
}

final class CoordinationSnapshot {
  CoordinationSnapshot({
    required Iterable<CoordinationMember> members,
    required Iterable<CoordinationAssignment> assignments,
    required Iterable<CoordinationTransfer> transfers,
    required Iterable<CoordinationEvent> history,
  }) : members = List.unmodifiable(members),
       assignments = List.unmodifiable(assignments),
       transfers = List.unmodifiable(transfers),
       history = List.unmodifiable(history);

  final List<CoordinationMember> members;
  final List<CoordinationAssignment> assignments;
  final List<CoordinationTransfer> transfers;
  final List<CoordinationEvent> history;
}

final class CoordinationMember {
  const CoordinationMember({
    required this.id,
    required this.role,
    required this.active,
    required this.discussionAccess,
    required this.privateChatAccess,
    required this.approvalAccess,
    required this.writeAccess,
    required this.materialRefs,
  });

  final String id;
  final CoordinationMemberRole role;
  final bool active;
  final bool discussionAccess;
  final bool privateChatAccess;
  final bool approvalAccess;
  final bool writeAccess;
  final List<String> materialRefs;
}

final class CoordinationAssignment {
  const CoordinationAssignment({
    required this.id,
    required this.revision,
    required this.leadId,
    required this.executor,
    required this.layer,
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
  });

  final String id;
  final int revision;
  final String leadId;
  final String executor;
  final CoordinationLayer layer;
  final String? parentAssignmentId;
  final List<CoordinationChannel> channels;
  final String payloadRef;
  final String payloadDigest;
  final CoordinationStatus status;
  final SourceKey? resultSource;
  final String? resultRef;
  final String? nativeRequest;
  final String? resultDigest;
  final String? reviewer;
  final List<String> reviewBasisRefs;
  final String? reviewOutcome;
  final CoordinationTransferStatus? transferStatus;
}

final class CoordinationTransfer {
  const CoordinationTransfer({
    required this.actionId,
    required this.assignmentId,
    required this.revision,
    required this.fromExecutor,
    required this.toExecutor,
    required this.status,
    required this.writeAllowed,
    required this.approvalTransferred,
    required this.requiresFreshApproval,
  });

  final String actionId;
  final String assignmentId;
  final int revision;
  final String fromExecutor;
  final String toExecutor;
  final CoordinationTransferStatus status;
  final bool writeAllowed;
  final bool approvalTransferred;
  final bool requiresFreshApproval;
}

final class CoordinationEvent {
  const CoordinationEvent({
    required this.sequence,
    required this.actionId,
    required this.verb,
    required this.revision,
    required this.sender,
    required this.recipient,
    required this.channels,
    required this.payloadRef,
    required this.payloadDigest,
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
  final List<CoordinationChannel> channels;
  final String payloadRef;
  final String payloadDigest;
  final SourceKey? resultSource;
  final String? nativeRequest;
  final String? evidenceRef;
  final String outcome;
  final String? reason;
  final DateTime createdAt;
}

final class CoordinationMessage {
  const CoordinationMessage({
    required this.id,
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

  final String id;
  final String actionId;
  final int revision;
  final CoordinationAudience audience;
  final String sender;
  final String senderRole;
  final String? recipient;
  final CoordinationMessageKind kind;
  final String body;
  final List<String> materialRefs;
  final DateTime createdAt;
}

final class WorkDiscussionMember {
  const WorkDiscussionMember({
    required this.id,
    required this.role,
    required this.active,
    required this.isViewer,
    required this.materialRefs,
  });

  final String id;
  final WorkDiscussionRole role;
  final bool active;
  final bool isViewer;
  final List<String> materialRefs;
}

final class WorkDiscussionSnapshot {
  const WorkDiscussionSnapshot({
    required this.available,
    required this.reason,
    required this.viewerId,
    required this.viewerRole,
    required this.leadId,
    required this.ownerId,
    required this.members,
    required this.messages,
    required this.events,
    required this.canPost,
    required this.postUnavailableReason,
  });

  const WorkDiscussionSnapshot.unavailable(String reason)
    : available = false,
      reason = reason,
      viewerId = '',
      viewerRole = WorkDiscussionRole.unknown,
      leadId = null,
      ownerId = null,
      members = const <WorkDiscussionMember>[],
      messages = const <CoordinationMessage>[],
      events = const <CoordinationEvent>[],
      canPost = false,
      postUnavailableReason = reason;

  final bool available;
  final String? reason;
  final String viewerId;
  final WorkDiscussionRole viewerRole;
  final String? leadId;
  final String? ownerId;
  final List<WorkDiscussionMember> members;
  final List<CoordinationMessage> messages;
  final List<CoordinationEvent> events;
  final bool canPost;
  final String? postUnavailableReason;
}

/// Native receipt evidence for one submitted result.
///
/// The caller supplies the receipt exactly as the native channel returned it.
/// The trusted side re-derives every binding from its own record, so a copied
/// or invented receipt fails instead of registering a result.
final class CoordinationResultProof {
  const CoordinationResultProof({
    required this.executorId,
    required this.source,
    required this.nativeRequest,
    required this.subDeliveryId,
    required this.assignmentId,
    required this.revision,
    required this.materialRefs,
    required this.payloadRef,
    required this.payloadDigest,
    required this.resultRef,
  });

  final String executorId;
  final SourceKey source;
  final String nativeRequest;
  final String subDeliveryId;
  final String assignmentId;
  final int revision;
  final List<String> materialRefs;
  final String payloadRef;
  final String payloadDigest;
  final String resultRef;
}

/// Trusted evidence that the previous writer can no longer write.
///
/// Every field is resolved by the trusted side from its own record. A caller
/// cannot assert any of them.
final class CoordinationAvailability {
  const CoordinationAvailability({
    required this.canReceiveResults,
    this.reason,
  });

  final bool canReceiveResults;
  final String? reason;
}
