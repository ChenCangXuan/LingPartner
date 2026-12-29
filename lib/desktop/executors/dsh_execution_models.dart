// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

/// The service selected by trusted background code.
final class DshExecutionSource {
  DshExecutionSource._({
    required this._client,
    required this._generation,
    required this._stillAuthorized,
    required this.serviceId,
    required this.kind,
    required Set<String> connectedSessionIds,
    required this.authorization,
  }) : connectedSessionIds = Set<String>.unmodifiable(connectedSessionIds);

  static Future<DshExecutionSource> authorize({
    required DshClient client,
    required String serviceId,
    required DshExecutionSourceKind kind,
    required Set<String> connectedSessionIds,
    required DshExecutionAuthorization authorization,
    // 只允许进一步收窄。账号、主机或本次授权变更后，旧连接即使仍在线也不可用。
    bool Function()? stillAuthorized,
  }) async {
    if (serviceId.trim().isEmpty) {
      throw ArgumentError.value(serviceId, 'serviceId', 'must not be empty');
    }
    if (connectedSessionIds.any((sessionId) => sessionId.trim().isEmpty)) {
      throw ArgumentError.value(
        connectedSessionIds,
        'connectedSessionIds',
        'session ids must not be empty',
      );
    }
    final selected = Set<String>.unmodifiable(connectedSessionIds);
    final generation = client.mux.generation;
    if (client.mux.state != DshConnectionState.connected ||
        generation == null) {
      throw const DshExecutionException(
        'service-unavailable',
        'The authorized DSH Web service is not connected.',
      );
    }
    if (stillAuthorized?.call() == false) {
      throw const DshExecutionException(
        'authorization-expired',
        'The selected host authorization changed.',
      );
    }
    if (selected.isNotEmpty) {
      final List<SessionSummary> sessions;
      try {
        sessions = await client.listSessions();
      } on DshException {
        throw const DshExecutionException(
          'transport',
          'Session verification failed.',
        );
      } on Object {
        throw const DshExecutionException(
          'unexpected',
          'The DSH Web service could not be verified.',
        );
      }
      if (stillAuthorized?.call() == false ||
          !identical(client.mux.generation, generation) ||
          client.mux.state != DshConnectionState.connected) {
        throw const DshExecutionException(
          'authorization-expired',
          'The connection changed while the source was being verified.',
        );
      }
      final verified = <String>{
        for (final session in sessions)
          if (selected.contains(session.sessionId) &&
              !session.isSubagent &&
              client.subagentRoute(session.sessionId) == null &&
              !session.blank &&
              session.agentAvailable)
            session.sessionId,
      };
      if (!selected.every(verified.contains)) {
        throw const DshExecutionException(
          'session-out-of-scope',
          'The selected sessions are not live top-level sessions.',
        );
      }
    }
    return DshExecutionSource._(
      client: client,
      generation: generation,
      stillAuthorized: stillAuthorized,
      serviceId: serviceId,
      kind: kind,
      connectedSessionIds: selected,
      authorization: authorization,
    );
  }

  final DshClient _client;
  final MuxGeneration _generation;
  final bool Function()? _stillAuthorized;
  final StreamController<void> _revocations = StreamController<void>.broadcast(
    sync: true,
  );
  final String serviceId;
  final DshExecutionSourceKind kind;
  final Set<String> connectedSessionIds;
  final DshExecutionAuthorization authorization;
  bool _revoked = false;

  DshClient get client => _client;

  bool get isRevoked => _revoked;

  bool get isCurrent =>
      !_revoked &&
      (_stillAuthorized?.call() ?? true) &&
      identical(_client.mux.generation, _generation) &&
      _client.mux.state == DshConnectionState.connected;

  bool get connectionVerified => isCurrent;
  bool get canFollow => isCurrent && authorization.canFollow;
  bool get canContinue => canFollow && authorization.canContinue;
  bool get canCancelWholeSession =>
      canFollow && authorization.canCancelWholeSession;
  bool get canAnswer => false;
  bool get canSteerCurrentTurn => false;
  Stream<void> get revocations => _revocations.stream;

  void revoke() {
    if (_revoked) return;
    _revoked = true;
    _revocations.add(null);
  }

  Map<String, Object?> toWire() => {
    'serviceId': serviceId,
    'kind': kind.name,
    'connectionVerified': isCurrent,
    'connectedSessionCount': connectedSessionIds.length,
    'canFollow': canFollow,
    'canContinue': canContinue,
    'canSteerCurrentTurn': canSteerCurrentTurn,
    'canAnswer': canAnswer,
    'canCancelWholeSession': canCancelWholeSession,
  };
}

enum DshExecutionSourceKind {
  authorizedWebService,
  separatelyLaunchedWebService,
}

final class DshExecutionAuthorization {
  const DshExecutionAuthorization({
    required this.canFollow,
    required this.canContinue,
    this.canSteerCurrentTurn = false,
    required this.canAnswer,
    required this.canCancelWholeSession,
  });

  const DshExecutionAuthorization.readOnly()
    : canFollow = true,
      canContinue = false,
      canSteerCurrentTurn = false,
      canAnswer = false,
      canCancelWholeSession = false;

  /// The desktop surface follows and reads only. This remains separate from
  /// the reusable protocol port so a broader grant cannot leak into the UI.
  const DshExecutionAuthorization.desktopReadOnly()
    : canFollow = true,
      canContinue = false,
      canSteerCurrentTurn = false,
      canAnswer = false,
      canCancelWholeSession = false;

  /// 用户在桌面执行页明确开启远控写入后使用。
  ///
  /// 只放开 DSH Web 原生支持的普通排队、队列编辑和整会话停止；定向插话与
  /// 精确停轮没有原子接口，保持不可用。审批应答仍不可用，因为宿主对已结案
  /// 请求也返回成功，无法确认是谁答的。
  const DshExecutionAuthorization.desktopControl()
    : canFollow = true,
      canContinue = true,
      canSteerCurrentTurn = false,
      canAnswer = false,
      canCancelWholeSession = true;

  const DshExecutionAuthorization.observeAndAnswer()
    : canFollow = true,
      canContinue = false,
      canSteerCurrentTurn = false,
      canAnswer = true,
      canCancelWholeSession = false;

  const DshExecutionAuthorization.queueAndAnswer()
    : canFollow = true,
      canContinue = true,
      canSteerCurrentTurn = false,
      canAnswer = true,
      canCancelWholeSession = false;

  const DshExecutionAuthorization.fullControl()
    : canFollow = true,
      canContinue = true,
      canSteerCurrentTurn = true,
      canAnswer = true,
      canCancelWholeSession = true;

  final bool canFollow;
  final bool canContinue;
  final bool canSteerCurrentTurn;
  final bool canAnswer;
  final bool canCancelWholeSession;

  /// Whether this source may change the running session.
  bool get canControl => canContinue || canCancelWholeSession;
}

enum DshExecutionCapability { readOnly, answer, control }

enum DshPromptMode { queue, steer }

final class DshQueueAction {
  const DshQueueAction.edit(String text)
    : editText = text,
      remove = false,
      steer = false;

  const DshQueueAction.remove() : editText = null, remove = true, steer = false;

  const DshQueueAction.steer() : editText = null, remove = false, steer = true;

  final String? editText;
  final bool remove;
  final bool steer;
}

final class DshSessionPage {
  const DshSessionPage({
    required this.sessions,
    required this.nextCursor,
    required this.source,
  });

  final List<DshSessionView> sessions;
  final String? nextCursor;
  final DshExecutionSource source;

  bool get hasMore => nextCursor != null;

  Map<String, Object?> toWire() => {
    'sessions': [
      for (final session in sessions)
        {
          'sessionId': session.sessionId,
          'title': session.title,
          'running': session.running,
          'resumable': session.resumable,
          'canRead': session.canRead,
          'canContinue': session.canContinue,
        },
    ],
    'nextCursor': nextCursor,
    'source': source.toWire(),
  };
}

final class DshSessionView {
  const DshSessionView(
    this.summary, {
    this.canReadOverride,
    this.canContinueOverride,
  });

  final SessionSummary summary;
  final bool? canReadOverride;
  final bool? canContinueOverride;

  String get sessionId => summary.sessionId;
  String? get title => summary.title;
  bool get running => summary.running;
  bool get resumable => summary.agentAvailable;
  bool get canContinue =>
      canContinueOverride ?? (summary.agentAvailable && !summary.blank);
  bool get canRead => canReadOverride ?? !summary.blank;
}

final class DshHistoryPage {
  const DshHistoryPage({
    required this.events,
    required this.hasMore,
    required this.newestSeq,
    required this.source,
  });

  final List<SessionLogEvent> events;
  final bool hasMore;
  final int newestSeq;
  final DshExecutionSource source;

  int? get oldestSeq {
    for (final event in events) {
      if (event.seq >= 0) return event.seq;
    }
    return null;
  }

  Map<String, Object?> toWire() => {
    'events': [
      for (final event in events)
        {
          'seq': event.seq,
          'time': event.time.millisecondsSinceEpoch,
          'type': event.type,
          'data': event.data,
        },
    ],
    'hasMore': hasMore,
    'oldestSeq': oldestSeq,
    'newestSeq': newestSeq,
    'source': source.toWire(),
  };
}

final class DshRequestEvidence {
  const DshRequestEvidence({
    required this.eventId,
    required this.sessionId,
    required this.kind,
  });

  factory DshRequestEvidence.fromApproval(ApprovalRequest request) =>
      DshRequestEvidence(
        eventId: request.eventId,
        sessionId: request.sessionId,
        kind: DshPendingRequestKind.approval,
      );

  factory DshRequestEvidence.fromQuestion(UserQuestionRequest request) =>
      DshRequestEvidence(
        eventId: request.eventId,
        sessionId: request.sessionId,
        kind: DshPendingRequestKind.question,
      );

  final String eventId;
  final String sessionId;
  final DshPendingRequestKind kind;

  Map<String, Object?> toWire() => {
    'eventId': eventId,
    'sessionId': sessionId,
    'kind': kind.name,
  };
}

enum DshPendingRequestKind { approval, question }

sealed class DshExecutionEvent {
  const DshExecutionEvent();

  Map<String, Object?> toWire();

  const factory DshExecutionEvent.snapshot({
    required String sessionId,
    required int cursor,
    required bool hasMore,
    required List<SessionLogEvent> events,
    required bool running,
    required int? currentTurn,
    required List<ApprovalRequest> pendingApprovals,
    required List<UserQuestionRequest> pendingQuestions,
    required DshExecutionSource source,
  }) = DshExecutionSnapshot;

  const factory DshExecutionEvent.disconnected({required String reason}) =
      DshExecutionDisconnected;

  const factory DshExecutionEvent.turnStarted({
    required int turn,
    required int seq,
  }) = DshExecutionTurnStarted;

  const factory DshExecutionEvent.turnEnded({
    required int turn,
    required int seq,
    required String reason,
  }) = DshExecutionTurnEnded;

  const factory DshExecutionEvent.status({required bool running}) =
      DshExecutionStatus;

  const factory DshExecutionEvent.approval({
    required ApprovalRequest request,
    required bool canAnswer,
  }) = DshExecutionApproval;

  const factory DshExecutionEvent.question({
    required UserQuestionRequest request,
    required bool canAnswer,
  }) = DshExecutionQuestion;

  const factory DshExecutionEvent.requestClosed({required String eventId}) =
      DshExecutionRequestClosed;

  const factory DshExecutionEvent.failed({
    required String code,
    required String message,
  }) = DshExecutionFailure;
}

final class DshExecutionSnapshot extends DshExecutionEvent {
  const DshExecutionSnapshot({
    required this.sessionId,
    required this.cursor,
    required this.hasMore,
    required this.events,
    required this.running,
    required this.currentTurn,
    required this.pendingApprovals,
    required this.pendingQuestions,
    required this.source,
  });

  final String sessionId;
  final int cursor;
  final bool hasMore;
  final List<SessionLogEvent> events;
  final bool running;
  final int? currentTurn;
  final List<ApprovalRequest> pendingApprovals;
  final List<UserQuestionRequest> pendingQuestions;
  final DshExecutionSource source;

  int? get oldestSeq {
    for (final event in events) {
      if (event.seq >= 0) return event.seq;
    }
    return null;
  }

  @override
  Map<String, Object?> toWire() => {
    'kind': 'snapshot',
    'sessionId': sessionId,
    'cursor': cursor,
    'oldestSeq': oldestSeq,
    'hasMore': hasMore,
    'running': running,
    'currentTurn': currentTurn,
    'pendingApprovals': [
      for (final request in pendingApprovals)
        DshRequestEvidence.fromApproval(request).toWire(),
    ],
    'pendingQuestions': [
      for (final request in pendingQuestions)
        DshRequestEvidence.fromQuestion(request).toWire(),
    ],
    'source': source.toWire(),
  };
}

/// 仅在后台交给既有时间线映射器，前台通知不携带原文。
final class DshExecutionMessage extends DshExecutionEvent {
  const DshExecutionMessage(this.source, this.sessionId, this.event);

  final DshExecutionSource source;
  final String sessionId;
  final SessionLogEvent event;

  @override
  Map<String, Object?> toWire() => {'kind': 'message', 'seq': event.seq};
}

final class DshExecutionDisconnected extends DshExecutionEvent {
  const DshExecutionDisconnected({required this.reason});
  final String reason;

  @override
  Map<String, Object?> toWire() => {'kind': 'disconnected', 'reason': reason};
}

final class DshExecutionTurnStarted extends DshExecutionEvent {
  const DshExecutionTurnStarted({required this.turn, required this.seq});
  final int turn;
  final int seq;

  @override
  Map<String, Object?> toWire() => {
    'kind': 'turn-started',
    'turn': turn,
    'seq': seq,
  };
}

final class DshExecutionTurnEnded extends DshExecutionEvent {
  const DshExecutionTurnEnded({
    required this.turn,
    required this.seq,
    required this.reason,
  });

  final int turn;
  final int seq;
  final String reason;

  @override
  Map<String, Object?> toWire() => {
    'kind': 'turn-ended',
    'turn': turn,
    'seq': seq,
    'reason': reason,
  };
}

final class DshExecutionStatus extends DshExecutionEvent {
  const DshExecutionStatus({required this.running});
  final bool running;

  @override
  Map<String, Object?> toWire() => {'kind': 'status', 'running': running};
}

final class DshExecutionApproval extends DshExecutionEvent {
  const DshExecutionApproval({required this.request, required this.canAnswer});

  final ApprovalRequest request;
  final bool canAnswer;

  DshRequestEvidence get evidence => DshRequestEvidence.fromApproval(request);

  @override
  Map<String, Object?> toWire() => {
    'kind': 'approval',
    'eventId': request.eventId,
    'sessionId': request.sessionId,
    'toolName': request.toolName,
    'callId': request.callId,
    'reason': request.describe('zh'),
    'canAnswer': canAnswer,
  };
}

final class DshExecutionQuestion extends DshExecutionEvent {
  const DshExecutionQuestion({required this.request, required this.canAnswer});

  final UserQuestionRequest request;
  final bool canAnswer;

  DshRequestEvidence get evidence => DshRequestEvidence.fromQuestion(request);

  @override
  Map<String, Object?> toWire() => {
    'kind': 'question',
    'eventId': request.eventId,
    'sessionId': request.sessionId,
    'questions': [
      for (final question in request.questions)
        {
          'id': question.id,
          'question': question.question,
          'detail': question.detail,
          'header': question.header,
          'options': [
            for (final option in question.options)
              {'label': option.label, 'description': option.description},
          ],
          'multiSelect': question.multiSelect,
        },
    ],
    'canAnswer': canAnswer,
  };
}

final class DshExecutionRequestClosed extends DshExecutionEvent {
  const DshExecutionRequestClosed({required this.eventId});
  final String eventId;

  @override
  Map<String, Object?> toWire() => {
    'kind': 'request-closed',
    'eventId': eventId,
  };
}

final class DshExecutionFailure extends DshExecutionEvent {
  const DshExecutionFailure({required this.code, required this.message});
  final String code;
  final String message;

  @override
  Map<String, Object?> toWire() => {
    'kind': 'failure',
    'code': code,
    'message': message,
  };
}

final class DshPromptReceipt {
  const DshPromptReceipt({required this.requestId, required this.mode});
  final String requestId;
  final DshPromptMode mode;

  Map<String, Object?> toWire() => {'requestId': requestId, 'mode': mode.name};
}

enum DshCancelScope { wholeSession }

final class DshCancelReceipt {
  const DshCancelReceipt({
    required this.scope,
    required this.requestedSessionId,
    required this.acceptedByHost,
  });

  final DshCancelScope scope;
  final String requestedSessionId;
  final bool acceptedByHost;

  Map<String, Object?> toWire() => {
    'scope': scope.name,
    'requestedSessionId': requestedSessionId,
    'acceptedByHost': acceptedByHost,
    'cancelledTurn': null,
  };
}

final class DshExecutionException implements Exception {
  const DshExecutionException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'DshExecutionException($code): $message';
}
