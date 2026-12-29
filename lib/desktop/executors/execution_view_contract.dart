library;

enum ExecutionProvider { dsh, codex }

enum CapabilityState { available, unavailable, unknown }

enum ExecutionFreshness { live, stale, unavailable, unknown }

enum ExecutionCapability {
  read,
  follow,
  answerApproval,
  answerQuestion,
  sendPrompt,
  queuePrompt,
  editQueue,
  steerCurrentTurn,
  cancelWholeSession,
  stopCurrentTurn,
}

enum TimelineKind {
  userMessage,
  assistantMessage,
  reasoning,
  plan,
  toolCall,
  approval,
  question,
  artifact,
  diff,
  status,
  turn,
  unknown,
}

enum TimelineStatus {
  unknown,
  idle,
  active,
  streaming,
  pending,
  running,
  awaitingApproval,
  awaitingInput,
  updated,
  succeeded,
  failed,
  rejected,
  cancelled,
  completed,
  interrupted,
}

enum ToolCategory {
  none,
  command,
  file,
  external,
  search,
  collaboration,
  other,
}

enum ActionKind {
  answerApproval,
  answerQuestion,
  sendPrompt,
  queuePrompt,
  editQueue,
  steerCurrentTurn,
  cancelWholeSession,
  stopCurrentTurn,
}

enum ActionState {
  available,
  observed,
  answered,
  rejected,
  cancelled,
  closedUnknown,
  unavailable,
  unknown,
}

final class ExecutionSourceRef {
  const ExecutionSourceRef._({
    required this.provider,
    required this.service,
    required this.identity,
    required this.thread,
    required this.epoch,
    required this.connectionCurrent,
  });

  static ExecutionSourceRef? tryCreate({
    required ExecutionProvider provider,
    required String service,
    required String identity,
    required String thread,
    required String epoch,
    required bool connectionCurrent,
  }) {
    if (!_present(service) ||
        !_present(identity) ||
        !_present(thread) ||
        !_present(epoch)) {
      return null;
    }
    return ExecutionSourceRef._(
      provider: provider,
      service: service,
      identity: identity,
      thread: thread,
      epoch: epoch,
      connectionCurrent: connectionCurrent,
    );
  }

  factory ExecutionSourceRef({
    required ExecutionProvider provider,
    required String service,
    required String identity,
    required String thread,
    required String epoch,
    required bool connectionCurrent,
  }) {
    final value = tryCreate(
      provider: provider,
      service: service,
      identity: identity,
      thread: thread,
      epoch: epoch,
      connectionCurrent: connectionCurrent,
    );
    if (value == null) {
      throw ArgumentError('Execution source identity is incomplete.');
    }
    return value;
  }

  final ExecutionProvider provider;
  final String service;
  final String identity;
  final String thread;
  final String epoch;
  final bool connectionCurrent;

  ExecutionSourceRef withCurrent(bool current) => ExecutionSourceRef._(
    provider: provider,
    service: service,
    identity: identity,
    thread: thread,
    epoch: epoch,
    connectionCurrent: current,
  );

  bool sameScope(ExecutionSourceRef other) =>
      provider == other.provider &&
      service == other.service &&
      identity == other.identity &&
      thread == other.thread;

  Map<String, Object?> toWire() => <String, Object?>{
    'provider': provider.name,
    'service': service,
    'identity': identity,
    'thread': thread,
    'epoch': epoch,
    'connectionCurrent': connectionCurrent,
  };

  @override
  bool operator ==(Object other) =>
      other is ExecutionSourceRef &&
      provider == other.provider &&
      service == other.service &&
      identity == other.identity &&
      thread == other.thread &&
      epoch == other.epoch;

  @override
  int get hashCode => Object.hash(provider, service, identity, thread, epoch);
}

final class ThreadCapabilities {
  const ThreadCapabilities({
    this.read = CapabilityState.unknown,
    this.follow = CapabilityState.unknown,
    this.answerApproval = CapabilityState.unknown,
    this.answerQuestion = CapabilityState.unknown,
    this.sendPrompt = CapabilityState.unknown,
    this.queuePrompt = CapabilityState.unknown,
    this.editQueue = CapabilityState.unknown,
    this.steerCurrentTurn = CapabilityState.unknown,
    this.cancelWholeSession = CapabilityState.unknown,
    this.stopCurrentTurn = CapabilityState.unknown,
  });

  static const ThreadCapabilities unknown = ThreadCapabilities();

  static const ThreadCapabilities unavailable = ThreadCapabilities(
    read: CapabilityState.unavailable,
    follow: CapabilityState.unavailable,
    answerApproval: CapabilityState.unavailable,
    answerQuestion: CapabilityState.unavailable,
    sendPrompt: CapabilityState.unavailable,
    queuePrompt: CapabilityState.unavailable,
    editQueue: CapabilityState.unavailable,
    steerCurrentTurn: CapabilityState.unavailable,
    cancelWholeSession: CapabilityState.unavailable,
    stopCurrentTurn: CapabilityState.unavailable,
  );

  final CapabilityState read;
  final CapabilityState follow;
  final CapabilityState answerApproval;
  final CapabilityState answerQuestion;
  final CapabilityState sendPrompt;
  final CapabilityState queuePrompt;
  final CapabilityState editQueue;
  final CapabilityState steerCurrentTurn;
  final CapabilityState cancelWholeSession;
  final CapabilityState stopCurrentTurn;

  CapabilityState stateFor(ExecutionCapability capability) =>
      switch (capability) {
        ExecutionCapability.read => read,
        ExecutionCapability.follow => follow,
        ExecutionCapability.answerApproval => answerApproval,
        ExecutionCapability.answerQuestion => answerQuestion,
        ExecutionCapability.sendPrompt => sendPrompt,
        ExecutionCapability.queuePrompt => queuePrompt,
        ExecutionCapability.editQueue => editQueue,
        ExecutionCapability.steerCurrentTurn => steerCurrentTurn,
        ExecutionCapability.cancelWholeSession => cancelWholeSession,
        ExecutionCapability.stopCurrentTurn => stopCurrentTurn,
      };

  Map<String, Object?> toWire() => <String, Object?>{
    'read': read.name,
    'follow': follow.name,
    'answerApproval': answerApproval.name,
    'answerQuestion': answerQuestion.name,
    'sendPrompt': sendPrompt.name,
    'queuePrompt': queuePrompt.name,
    'editQueue': editQueue.name,
    'steerCurrentTurn': steerCurrentTurn.name,
    'cancelWholeSession': cancelWholeSession.name,
    'stopCurrentTurn': stopCurrentTurn.name,
  };
}

final class TimelineCapabilities {
  const TimelineCapabilities({
    this.canOpenBody = false,
    this.canExpand = false,
    this.canAct = false,
  });

  static const TimelineCapabilities none = TimelineCapabilities();

  final bool canOpenBody;
  final bool canExpand;
  final bool canAct;

  Map<String, Object?> toWire() => <String, Object?>{
    'canOpenBody': canOpenBody,
    'canExpand': canExpand,
    'canAct': canAct,
  };
}

final class TimelineOrigin {
  const TimelineOrigin({required this.provider, required this.method});

  final ExecutionProvider provider;
  final String method;

  Map<String, Object?> toWire() => <String, Object?>{
    'provider': provider.name,
    'method': method,
  };
}

final class ActionOption {
  const ActionOption({
    required this.target,
    required this.kind,
    required this.requiredCapability,
    required this.state,
    this.expectedTurn,
    this.expectedRevision,
    this.requestRef,
    this.recipient,
    this.reason,
    this.canExecute = false,
  });

  final ExecutionSourceRef target;
  final ActionKind kind;
  final ExecutionCapability requiredCapability;
  final ActionState state;
  final String? expectedTurn;
  final int? expectedRevision;
  final String? requestRef;
  final String? recipient;
  final String? reason;
  final bool canExecute;

  ActionOption copyWith({
    ActionState? state,
    String? reason,
    bool? canExecute,
  }) => ActionOption(
    target: target,
    kind: kind,
    requiredCapability: requiredCapability,
    state: state ?? this.state,
    expectedTurn: expectedTurn,
    expectedRevision: expectedRevision,
    requestRef: requestRef,
    recipient: recipient,
    reason: reason ?? this.reason,
    canExecute: canExecute ?? this.canExecute,
  );

  Map<String, Object?> toWire() => <String, Object?>{
    'target': target.toWire(),
    'kind': kind.name,
    'requiredCapability': requiredCapability.name,
    'state': state.name,
    'expectedTurn': expectedTurn,
    'expectedRevision': expectedRevision,
    'requestRef': requestRef,
    'recipient': recipient,
    'reason': reason,
    'canExecute': canExecute,
  };
}

final class TimelineItem {
  TimelineItem({
    required this.source,
    required this.turn,
    required this.item,
    required this.sender,
    required this.kind,
    required this.version,
    required this.order,
    required this.bodyRef,
    required this.contentDigest,
    required this.capabilities,
    required this.status,
    required this.origin,
    this.safeSummary,
    this.toolCategory = ToolCategory.none,
    List<ActionOption> actions = const <ActionOption>[],
    this.occurredAt,
  }) : actions = List<ActionOption>.unmodifiable(actions);

  final ExecutionSourceRef source;
  final String? turn;
  final String item;
  final String sender;
  final TimelineKind kind;
  final int? version;
  final int? order;
  final String? bodyRef;
  final String contentDigest;
  final TimelineCapabilities capabilities;
  final TimelineStatus status;
  final TimelineOrigin origin;
  final String? safeSummary;
  final ToolCategory toolCategory;
  final List<ActionOption> actions;
  final DateTime? occurredAt;

  String get thread => source.thread;
  bool get versionKnown => version != null;

  TimelineItem copyWith({
    TimelineCapabilities? capabilities,
    List<ActionOption>? actions,
  }) => TimelineItem(
    source: source,
    turn: turn,
    item: item,
    sender: sender,
    kind: kind,
    version: version,
    order: order,
    bodyRef: bodyRef,
    contentDigest: contentDigest,
    capabilities: capabilities ?? this.capabilities,
    status: status,
    origin: origin,
    safeSummary: safeSummary,
    toolCategory: toolCategory,
    actions: actions ?? this.actions,
    occurredAt: occurredAt,
  );

  Map<String, Object?> toWire() => <String, Object?>{
    'source': source.toWire(),
    'thread': thread,
    'turn': turn,
    'item': item,
    'sender': sender,
    'kind': kind.name,
    'version': version,
    'versionKnown': versionKnown,
    'order': order,
    'bodyRef': bodyRef,
    'contentDigest': contentDigest,
    'capabilities': capabilities.toWire(),
    'status': status.name,
    'origin': origin.toWire(),
    'safeSummary': safeSummary,
    'toolCategory': toolCategory.name,
    'actions': <Map<String, Object?>>[
      for (final option in actions) option.toWire(),
    ],
    'occurredAt': occurredAt?.toUtc().toIso8601String(),
  };
}

final class ThreadView {
  ThreadView({
    required this.source,
    required this.workRef,
    required this.cursor,
    required this.freshness,
    required this.capabilities,
    this.readOnly = true,
    List<ActionOption> currentRequests = const <ActionOption>[],
    this.unavailableReason,
  }) : currentRequests = List<ActionOption>.unmodifiable(currentRequests);

  final ExecutionSourceRef source;
  final String? workRef;
  final String? cursor;
  final ExecutionFreshness freshness;
  final ThreadCapabilities capabilities;
  final bool readOnly;
  final List<ActionOption> currentRequests;
  final String? unavailableReason;

  String get thread => source.thread;
  String get epoch => source.epoch;
  bool get isLive =>
      source.connectionCurrent && freshness == ExecutionFreshness.live;

  ThreadView withRuntime({
    String? cursor,
    ExecutionFreshness? freshness,
    ThreadCapabilities? capabilities,
    List<ActionOption>? currentRequests,
    String? unavailableReason,
  }) => ThreadView(
    source: source,
    workRef: workRef,
    cursor: cursor ?? this.cursor,
    freshness: freshness ?? this.freshness,
    capabilities: capabilities ?? this.capabilities,
    readOnly: true,
    currentRequests: currentRequests ?? this.currentRequests,
    unavailableReason: unavailableReason ?? this.unavailableReason,
  );

  Map<String, Object?> toWire() => <String, Object?>{
    'source': source.toWire(),
    'thread': thread,
    'workRef': workRef,
    'epoch': epoch,
    'cursor': cursor,
    'freshness': freshness.name,
    'capabilities': capabilities.toWire(),
    'readOnly': readOnly,
    'currentRequests': <Map<String, Object?>>[
      for (final option in currentRequests) option.toWire(),
    ],
    'unavailableReason': unavailableReason,
  };
}

final class ExecutionHistoryPage {
  ExecutionHistoryPage({
    required this.thread,
    required List<TimelineItem> items,
    required this.hasMore,
    required this.nextCursor,
    this.issue,
  }) : items = List<TimelineItem>.unmodifiable(items);

  factory ExecutionHistoryPage.unavailable(String issue) =>
      ExecutionHistoryPage(
        thread: null,
        items: const <TimelineItem>[],
        hasMore: false,
        nextCursor: null,
        issue: issue,
      );

  final ThreadView? thread;
  final List<TimelineItem> items;
  final bool hasMore;
  final String? nextCursor;
  final String? issue;

  bool get isAvailable => thread != null;

  Map<String, Object?> toWire() => <String, Object?>{
    'thread': thread?.toWire(),
    'items': <Map<String, Object?>>[for (final item in items) item.toWire()],
    'hasMore': hasMore,
    'nextCursor': nextCursor,
    'issue': issue,
    'isAvailable': isAvailable,
  };
}

final class ExecutionFollowUpdate {
  ExecutionFollowUpdate({
    required this.thread,
    required List<TimelineItem> items,
    required this.sourceActive,
    this.issue,
  }) : items = List<TimelineItem>.unmodifiable(items);

  factory ExecutionFollowUpdate.unavailable(String issue) =>
      ExecutionFollowUpdate(
        thread: null,
        items: const <TimelineItem>[],
        sourceActive: false,
        issue: issue,
      );

  final ThreadView? thread;
  final List<TimelineItem> items;
  final bool sourceActive;
  final String? issue;

  Map<String, Object?> toWire() => <String, Object?>{
    'thread': thread?.toWire(),
    'items': <Map<String, Object?>>[for (final item in items) item.toWire()],
    'sourceActive': sourceActive,
    'issue': issue,
  };
}

bool _present(String value) => value.trim().isNotEmpty;
