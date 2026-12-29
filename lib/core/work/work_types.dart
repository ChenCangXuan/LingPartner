/// Immutable facts shared by the local worker and the trusted desktop.
library;

part 'work_progress.dart';

typedef WorkScope = ({String account, String persona});
typedef WorkKey = ({WorkScope scope, String workId});

enum WorkRole { owner, producer, verifier, observer, taskLedger }

enum WorkStage { open, done, cancelled }

enum FollowUpKind { collect, verify, close, notifyOwner }

enum MutationStatus {
  applied,
  duplicate,
  stale,
  conflict,
  denied,
  pending,
  unknown,
}

/// Supplied by the authenticated caller, never deserialized from a command.
final class Actor {
  const Actor(this.scope, this.id, this.role);
  final WorkScope scope;
  final String id;
  final WorkRole role;
}

final class Part {
  Part(this.id, this.textRef, {Iterable<String> dependsOn = const []})
    : dependsOn = List.unmodifiable(dependsOn);
  final String id;
  final String textRef;
  final List<String> dependsOn;
}

sealed class WorkChange {
  const WorkChange();
  List<Object> get fields;
}

final class SetRequirements extends WorkChange {
  SetRequirements(
    Iterable<Part> parts, {
    this.reopen = false,
    this.link,
    this.initial,
  }) : parts = List.unmodifiable(parts);
  final List<Part> parts;
  final bool reopen;
  final String? link;
  final WorkProgress? initial;
  @override
  List<Object> get fields => [
    'requirements',
    reopen,
    [link, initial?.toJson()],
    for (final p in parts) [p.id, p.textRef, p.dependsOn],
  ];
}

final class Present extends WorkChange {
  const Present(this.partId, this.materialId, this.version, this.evidenceRef);
  final String partId;
  final String materialId;
  final int version;
  final String evidenceRef;
  @override
  List<Object> get fields => [
    'present',
    partId,
    materialId,
    version,
    evidenceRef,
  ];
}

final class Check extends WorkChange {
  const Check(
    this.partId,
    this.materialId,
    this.version,
    this.evidenceRef,
    this.passed, {
    this.originalRef,
    this.producer,
  });
  final String partId;
  final String materialId;
  final int version;
  final String evidenceRef;
  final bool passed;
  final String? originalRef;
  final String? producer;
  @override
  List<Object> get fields => [
    'check',
    partId,
    materialId,
    version,
    evidenceRef,
    passed,
    [originalRef, producer],
  ];
}

final class CloseWork extends WorkChange {
  const CloseWork();
  @override
  List<Object> get fields => const ['close'];
}

final class ConfirmNotice extends WorkChange {
  const ConfirmNotice(this.noticeId);
  final String noticeId;
  @override
  List<Object> get fields => ['received', noticeId];
}

final class WorkCommand {
  const WorkCommand(
    this.key,
    this.id,
    this.baseVersion,
    this.rev,
    this.sourceRef,
    this.change,
  );
  final WorkKey key;
  final String id;
  final int baseVersion;
  final int rev;
  final String sourceRef;
  final WorkChange change;
}

typedef MaterialVersion = ({
  String id,
  int version,
  String producer,
  String evidenceRef,
});
typedef Verification = ({
  String materialId,
  int version,
  String checkedBy,
  String evidenceRef,
  bool passed,
});
typedef OwnerNotice = ({String id, DateTime? receivedAt});
typedef DueAction = ({
  WorkKey key,
  int rev,
  String id,
  FollowUpKind kind,
  String? partId,
  DateTime at,
});

typedef RetiredMaterial = ({
  String partId,
  MaterialVersion material,
  Verification? check,
});

/// A handover requested for explicit open items while the old writer still has
/// an in-flight action or submitted material waiting for independent checking.
final class PendingWorkTransfer {
  PendingWorkTransfer({
    required this.toLeadId,
    required Iterable<String> itemRefs,
    required this.expectedOwnerGeneration,
    required this.acceptedRev,
    required this.requestedAt,
  }) : itemRefs = List.unmodifiable(itemRefs);

  final String toLeadId;
  final List<String> itemRefs;
  final int expectedOwnerGeneration;
  final int acceptedRev;
  final DateTime requestedAt;
}

final class WorkOwnershipEvent {
  WorkOwnershipEvent({
    required this.sequence,
    required this.workId,
    required this.ownerGeneration,
    required this.ownerId,
    required this.kind,
    required Iterable<String> itemRefs,
    required this.actorRef,
    required this.actionId,
    required this.createdAt,
  }) : itemRefs = List.unmodifiable(itemRefs);

  final int sequence;
  final String workId;
  final int ownerGeneration;
  final String? ownerId;
  final String kind;
  final List<String> itemRefs;
  final String actorRef;
  final String actionId;
  final DateTime createdAt;
}

final class WorkRevision {
  WorkRevision(
    this.rev,
    this.sourceRef,
    Map<String, Part> parts, {
    Map<String, MaterialVersion> materials = const {},
    Map<String, Verification> checks = const {},
    Iterable<RetiredMaterial> superseded = const [],
  }) : parts = Map.unmodifiable(parts),
       materials = Map.unmodifiable(materials),
       checks = Map.unmodifiable(checks),
       superseded = List.unmodifiable(superseded);

  final int rev;
  final String sourceRef;
  final Map<String, Part> parts;
  final Map<String, MaterialVersion> materials;
  final Map<String, Verification> checks;
  final List<RetiredMaterial> superseded;

  bool verified(String id) {
    final proof = materials[id];
    final check = checks[id];
    return proof != null &&
        check != null &&
        check.passed &&
        check.materialId == proof.id &&
        check.version == proof.version &&
        proof.producer != check.checkedBy;
  }
}

final class WorkState {
  WorkState(
    this.key,
    this.ownerId,
    this.version,
    this.current,
    this.changedAt, {
    Iterable<WorkRevision> history = const [],
    this.notice,
    WorkProgress? progress,
    this.leadId,
    this.ownerGeneration = 0,
    this.acceptedRev = 0,
    this.pendingTransfer,
    Map<String, String> itemLeadIds = const {},
  }) : progress = progress ?? WorkProgress(),
       history = List.unmodifiable(history),
       itemLeadIds = Map.unmodifiable(itemLeadIds);

  final WorkKey key;
  final String ownerId;
  final int version;
  final WorkRevision current;
  final DateTime changedAt;
  final List<WorkRevision> history;
  final OwnerNotice? notice;
  final WorkProgress progress;
  final String? leadId;
  final int ownerGeneration;
  final int acceptedRev;
  final PendingWorkTransfer? pendingTransfer;
  final Map<String, String> itemLeadIds;
  WorkStage get stage => progress.phase == WorkPhase.cancelled
      ? WorkStage.cancelled
      : notice == null
      ? WorkStage.open
      : WorkStage.done;

  WorkState withOwnership({
    String? leadId,
    int? ownerGeneration,
    int? acceptedRev,
    PendingWorkTransfer? pendingTransfer,
    bool clearPendingTransfer = false,
    Map<String, String>? itemLeadIds,
  }) => WorkState(
    key,
    ownerId,
    version,
    current,
    changedAt,
    history: history,
    notice: notice,
    progress: progress,
    leadId: leadId,
    ownerGeneration: ownerGeneration ?? this.ownerGeneration,
    acceptedRev: acceptedRev ?? this.acceptedRev,
    pendingTransfer: clearPendingTransfer
        ? null
        : pendingTransfer ?? this.pendingTransfer,
    itemLeadIds: itemLeadIds ?? this.itemLeadIds,
  );
}

final class Mutation {
  const Mutation(
    this.status,
    this.currentVersion, {
    this.reason,
    this.changedIds = const [],
  });
  final MutationStatus status;
  final int currentVersion;
  final String? reason;
  final List<String> changedIds;
}

typedef PolicyFacts = ({Actor actor, DateTime now});
typedef ChangeSet = ({WorkState? next, Mutation result});
