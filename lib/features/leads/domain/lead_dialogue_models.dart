/// 长期负责人的对话、执行代次与问询模型。
///
/// 对应长期负责人方案「长期往来怎样延续」「问询、移交与讨论」两节：
/// 私聊地址按负责人身份稳定，消息与正文引用分开保存，问询随人和事接续到
/// 当前执行代次与当前主办。
library;

enum DialogueKind {
  partner('partner'),
  lead('lead'),
  group('group');

  const DialogueKind(this.wireValue);

  final String wireValue;

  static DialogueKind fromWire(String? raw) {
    return DialogueKind.values.firstWhere(
      (DialogueKind value) => value.wireValue == raw,
      orElse: () => DialogueKind.lead,
    );
  }
}

enum ConsultationKind {
  question('question'),
  review('review'),
  handoff('handoff');

  const ConsultationKind(this.wireValue);

  final String wireValue;

  static ConsultationKind fromWire(String? raw) {
    return ConsultationKind.values.firstWhere(
      (ConsultationKind value) => value.wireValue == raw,
      orElse: () => ConsultationKind.question,
    );
  }
}

enum ConsultationVisibility {
  private('private'),
  workGroup('workGroup'),
  public('public');

  const ConsultationVisibility(this.wireValue);

  final String wireValue;

  static ConsultationVisibility fromWire(String? raw) {
    return ConsultationVisibility.values.firstWhere(
      (ConsultationVisibility value) => value.wireValue == raw,
      orElse: () => ConsultationVisibility.private,
    );
  }
}

enum ConsultationState {
  pendingSend('pendingSend'),
  delivered('delivered'),
  accepted('accepted'),
  needsMore('needsMore'),
  replied('replied'),
  verified('verified'),
  cancelled('cancelled');

  const ConsultationState(this.wireValue);

  final String wireValue;

  bool get isOpen => this != verified && this != cancelled;

  bool get isTerminal => this == verified || this == cancelled;

  static ConsultationState fromWire(String? raw) {
    return ConsultationState.values.firstWhere(
      (ConsultationState value) => value.wireValue == raw,
      orElse: () => ConsultationState.pendingSend,
    );
  }
}

/// 问询携带的原始问题或证据引用；受限原件只给有权限的人看正文。
final class ConsultationOriginal {
  const ConsultationOriginal({
    required this.ref,
    this.restricted = false,
    this.title,
  });

  final String ref;
  final bool restricted;
  final String? title;

  Map<String, Object?> toJson() => <String, Object?>{
    'ref': ref,
    'restricted': restricted,
    if (title != null) 'title': title,
  };

  static ConsultationOriginal? fromJson(Object? raw) {
    if (raw is String) {
      final String ref = raw.trim();
      return ref.isEmpty ? null : ConsultationOriginal(ref: ref);
    }
    if (raw is! Map) return null;
    final String ref = '${raw['ref'] ?? ''}'.trim();
    if (ref.isEmpty || ref.length > 240) return null;
    final Object? title = raw['title'];
    return ConsultationOriginal(
      ref: ref,
      restricted: raw['restricted'] == true,
      title: title is String && title.trim().isNotEmpty ? title.trim() : null,
    );
  }
}

/// 问询附带的材料；受限名单或附件按查看者当前权限重新过滤。
final class ConsultationMaterial {
  const ConsultationMaterial({
    required this.ref,
    required this.kind,
    this.restricted = false,
    this.title,
  });

  final String ref;
  final String kind;
  final bool restricted;
  final String? title;

  Map<String, Object?> toJson() => <String, Object?>{
    'ref': ref,
    'kind': kind,
    'restricted': restricted,
    if (title != null) 'title': title,
  };

  static ConsultationMaterial? fromJson(Object? raw) {
    if (raw is String) {
      final String ref = raw.trim();
      return ref.isEmpty ? null : ConsultationMaterial(ref: ref, kind: 'other');
    }
    if (raw is! Map) return null;
    final String ref = '${raw['ref'] ?? ''}'.trim();
    if (ref.isEmpty || ref.length > 240) return null;
    final Object? kind = raw['kind'];
    final Object? title = raw['title'];
    return ConsultationMaterial(
      ref: ref,
      kind: kind is String && kind.trim().isNotEmpty ? kind.trim() : 'other',
      restricted: raw['restricted'] == true,
      title: title is String && title.trim().isNotEmpty ? title.trim() : null,
    );
  }
}

final class Consultation {
  Consultation({
    required this.requestId,
    required this.workId,
    required this.rev,
    this.partId,
    required this.executionGeneration,
    required this.initiator,
    required this.recipient,
    this.parentId,
    required this.rootId,
    required this.kind,
    required Iterable<ConsultationOriginal> originals,
    required Iterable<ConsultationMaterial> materials,
    required this.visibility,
    required this.state,
    this.dueAt,
    required this.actionId,
    required this.questionKey,
    required this.createdAt,
    required this.updatedAt,
  }) : originals = List.unmodifiable(originals),
       materials = List.unmodifiable(materials);

  final String requestId;
  final String workId;
  final int rev;
  final String? partId;
  final int executionGeneration;
  final String initiator;
  final String recipient;
  final String? parentId;
  final String rootId;
  final ConsultationKind kind;
  final List<ConsultationOriginal> originals;
  final List<ConsultationMaterial> materials;
  final ConsultationVisibility visibility;
  final ConsultationState state;
  final DateTime? dueAt;
  final String actionId;
  final String questionKey;
  final DateTime createdAt;
  final DateTime updatedAt;

  Consultation copyWith({
    ConsultationState? state,
    int? executionGeneration,
    DateTime? updatedAt,
  }) => Consultation(
    requestId: requestId,
    workId: workId,
    rev: rev,
    partId: partId,
    executionGeneration: executionGeneration ?? this.executionGeneration,
    initiator: initiator,
    recipient: recipient,
    parentId: parentId,
    rootId: rootId,
    kind: kind,
    originals: originals,
    materials: materials,
    visibility: visibility,
    state: state ?? this.state,
    dueAt: dueAt,
    actionId: actionId,
    questionKey: questionKey,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

final class ConsultationReply {
  ConsultationReply({
    required this.requestId,
    required this.messageId,
    required this.messageRef,
    required this.byRef,
    required this.toRef,
    required this.bodyRef,
    required this.restricted,
    required Iterable<ConsultationMaterial> attachments,
    required this.terminal,
    required this.createdAt,
  }) : attachments = List.unmodifiable(attachments);

  final String requestId;
  final String messageId;
  final String messageRef;
  final String byRef;
  final String toRef;
  final String bodyRef;
  final bool restricted;
  final List<ConsultationMaterial> attachments;
  final bool terminal;
  final DateTime createdAt;
}

final class ConsultationReplyResult {
  const ConsultationReplyResult({
    required this.reply,
    required this.state,
    required this.duplicate,
    required this.conflict,
    required this.conflictReason,
  });

  final ConsultationReply? reply;
  final ConsultationState state;
  final bool duplicate;
  final bool conflict;
  final String? conflictReason;
}

final class ConsultationAskResult {
  const ConsultationAskResult({
    required this.consultation,
    required this.duplicate,
    required this.actionReused,
  });

  final Consultation? consultation;
  final bool duplicate;
  final bool actionReused;
}

/// 查看者能看到问询的哪一层；群与低权限负责人只拿到允许的层。
final class ConsultationAccess {
  const ConsultationAccess({
    required this.canReadPrivateBody,
    required this.canReadRestrictedRoster,
    required this.canReadRestrictedAttachments,
  });

  static const ConsultationAccess full = ConsultationAccess(
    canReadPrivateBody: true,
    canReadRestrictedRoster: true,
    canReadRestrictedAttachments: true,
  );
  static const ConsultationAccess group = ConsultationAccess(
    canReadPrivateBody: false,
    canReadRestrictedRoster: false,
    canReadRestrictedAttachments: false,
  );
  static const ConsultationAccess restricted = ConsultationAccess(
    canReadPrivateBody: false,
    canReadRestrictedRoster: false,
    canReadRestrictedAttachments: false,
  );

  final bool canReadPrivateBody;
  final bool canReadRestrictedRoster;
  final bool canReadRestrictedAttachments;

  Map<String, Object?> toJson() => <String, Object?>{
    'canReadPrivateBody': canReadPrivateBody,
    'canReadRestrictedRoster': canReadRestrictedRoster,
    'canReadRestrictedAttachments': canReadRestrictedAttachments,
  };
}

/// 过滤后的问询视图；受限正文、标题、名单与附件不进入可见字段。
final class ConsultationView {
  ConsultationView({
    required this.requestId,
    required this.state,
    required Iterable<String> visibleOriginalRefs,
    required Iterable<String> visibleOriginalTitles,
    required Iterable<String> visibleReplyRefs,
    required Iterable<String> visibleMaterialRefs,
    required Iterable<String> visibleMaterialTitles,
    required Iterable<String> visibleAttachmentPreviews,
    required this.rosterShared,
    required this.awaitingAccessVisible,
  }) : visibleOriginalRefs = List.unmodifiable(visibleOriginalRefs),
       visibleOriginalTitles = List.unmodifiable(visibleOriginalTitles),
       visibleReplyRefs = List.unmodifiable(visibleReplyRefs),
       visibleMaterialRefs = List.unmodifiable(visibleMaterialRefs),
       visibleMaterialTitles = List.unmodifiable(visibleMaterialTitles),
       visibleAttachmentPreviews = List.unmodifiable(visibleAttachmentPreviews);

  final String requestId;
  final ConsultationState state;
  final List<String> visibleOriginalRefs;
  final List<String> visibleOriginalTitles;
  final List<String> visibleReplyRefs;
  final List<String> visibleMaterialRefs;
  final List<String> visibleMaterialTitles;
  final List<String> visibleAttachmentPreviews;
  final bool rosterShared;
  final bool awaitingAccessVisible;

  bool get visibleOriginalQuestion => visibleOriginalRefs.isNotEmpty;

  bool get visibleReply => visibleReplyRefs.isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
    'requestId': requestId,
    'state': state.wireValue,
    'visibleOriginalQuestion': visibleOriginalQuestion,
    'visibleReply': visibleReply,
    'visibleOriginalRefs': visibleOriginalRefs,
    'visibleOriginalTitles': visibleOriginalTitles,
    'visibleReplyRefs': visibleReplyRefs,
    'visibleMaterialRefs': visibleMaterialRefs,
    'visibleMaterialTitles': visibleMaterialTitles,
    'visibleAttachmentPreviews': visibleAttachmentPreviews,
    'rosterShared': rosterShared,
    'awaitingAccessVisible': awaitingAccessVisible,
  };
}

final class Dialogue {
  Dialogue({
    required this.dialogueId,
    required this.kind,
    this.leadId,
    required this.addressKey,
    required Iterable<String> participantRefs,
    required this.createdAt,
  }) : participantRefs = List.unmodifiable(participantRefs);

  final String dialogueId;
  final DialogueKind kind;
  final String? leadId;
  final String addressKey;
  final List<String> participantRefs;
  final DateTime createdAt;
}

final class DialogueMessage {
  const DialogueMessage({
    required this.dialogueId,
    required this.clientMessageId,
    required this.messageRef,
    required this.seq,
    required this.origin,
    required this.bodyRef,
    this.quoteRef,
    this.workRef,
    required this.createdAt,
  });

  final String dialogueId;
  final String clientMessageId;
  final String messageRef;
  final int seq;
  final String origin;
  final String bodyRef;
  final String? quoteRef;
  final String? workRef;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'messageRef': messageRef,
    'seq': seq,
    'origin': origin,
    'bodyRef': bodyRef,
    if (quoteRef != null) 'quoteRef': quoteRef,
    if (workRef != null) 'workRef': workRef,
    'createdAt': createdAt.microsecondsSinceEpoch,
  };
}

final class DialoguePostResult {
  const DialoguePostResult({
    required this.dialogueId,
    required this.messageRef,
    required this.seq,
    required this.duplicate,
    required this.conflict,
    this.message,
  });

  final String dialogueId;
  final String messageRef;
  final int seq;
  final bool duplicate;
  final bool conflict;
  final DialogueMessage? message;
}

final class DialogueThread {
  DialogueThread({
    required this.dialogue,
    required Iterable<DialogueMessage> messages,
  }) : messages = List.unmodifiable(messages);

  final Dialogue dialogue;
  final List<DialogueMessage> messages;
}

final class ExecutionBinding {
  const ExecutionBinding({
    required this.workId,
    required this.partId,
    required this.executionGeneration,
    required this.tool,
    required this.sessionRef,
    required this.cursor,
    required this.checkpointRef,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
  });

  final String workId;
  final String partId;
  final int executionGeneration;
  final String tool;
  final String sessionRef;
  final String cursor;
  final String checkpointRef;
  final String state;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'workId': workId,
    'partId': partId,
    'executionGeneration': executionGeneration,
    'tool': tool,
    'sessionRef': sessionRef,
    'cursor': cursor,
    'checkpointRef': checkpointRef,
    'state': state,
  };
}

final class RebindResult {
  const RebindResult({
    required this.binding,
    required this.previousGeneration,
    required this.changed,
    required this.carriedOpenRequests,
  });

  final ExecutionBinding binding;
  final int previousGeneration;
  final bool changed;
  final int carriedOpenRequests;
}
