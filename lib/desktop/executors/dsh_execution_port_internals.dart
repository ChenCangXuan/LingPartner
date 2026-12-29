part of 'dsh_execution_port.dart';

extension DshExecutionPortInternals on DshExecutionPort {
  void _requireReadable() {
    if (!source.isCurrent) throw _liveError();
  }

  void _requireSession(String sessionId) {
    _requireReadable();
    _requireSessionId(sessionId);
    if (!knowsSession(sessionId)) throw _outOfScope();
  }

  void _requireSessionId(String sessionId) {
    if (sessionId.trim().isEmpty) {
      throw const DshExecutionException(
        'invalid-session',
        'The session is missing.',
      );
    }
  }

  void _requireRequest(String sessionId, String eventId) {
    _requireSession(sessionId);
    if (eventId.trim().isEmpty) {
      throw const DshExecutionException(
        'invalid-request',
        'The pending request is missing.',
      );
    }
  }

  void _requireRequestId(String requestId) {
    if (requestId.trim().isEmpty || requestId.length > 200) {
      throw const DshExecutionException(
        'invalid-request',
        'The request id is invalid.',
      );
    }
  }

  Future<List<SessionSummary>> _visibleSessions({
    required bool requireWriter,
  }) async {
    _requireReadable();
    if (source.connectedSessionIds.isEmpty) {
      return const <SessionSummary>[];
    }
    final workspace = _workspace;
    if (workspace != null) {
      final catalog = await workspace._owner._catalog(workspace);
      _requireReadable();
      return catalog.sessions
          .where(
            (session) =>
                knowsSession(session.sessionId) &&
                !session.blank &&
                (!requireWriter || session.agentAvailable),
          )
          .toList(growable: false);
    }
    final List<SessionSummary> sessions;
    try {
      sessions = await _client.listSessions();
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireReadable();
    return sessions
        .where(
          (session) =>
              source.connectedSessionIds.contains(session.sessionId) &&
              !session.isSubagent &&
              _client.subagentRoute(session.sessionId) == null &&
              !session.blank &&
              (!requireWriter || session.agentAvailable),
        )
        .toList(growable: false);
  }

  Future<SessionSummary> _requireWriterSession(String sessionId) async {
    _requireSession(sessionId);
    final sessions = await _visibleSessions(requireWriter: true);
    _requireReadable();
    final current = sessions
        .where((session) => session.sessionId == sessionId)
        .firstOrNull;
    if (current == null) throw _outOfScope();
    return current;
  }

  int _readCursor(String? cursor) {
    if (cursor == null) return 0;
    final value = int.tryParse(cursor);
    if (value == null || value < 0) {
      throw const DshExecutionException(
        'invalid-cursor',
        'The session list cursor is invalid.',
      );
    }
    return value;
  }

  DshExecutionException _liveError() {
    if (source.isRevoked) {
      return const DshExecutionException(
        'authorization-revoked',
        'The DSH execution authorization was revoked.',
      );
    }
    if (source.client.mux.state != DshConnectionState.connected) {
      return _unavailable();
    }
    return const DshExecutionException(
      'authorization-expired',
      'The verified connection generation is no longer current.',
    );
  }

  DshExecutionException _unavailable() => const DshExecutionException(
    'service-unavailable',
    'The authorized DSH Web service is not connected and verified.',
  );

  DshExecutionException _outOfScope() => const DshExecutionException(
    'session-out-of-scope',
    'The session is not in the verified service scope.',
  );

  DshExecutionException _forbidden(String capability) => DshExecutionException(
    'capability-denied',
    'This source cannot use $capability.',
  );

  DshExecutionException _requestNotPending() => const DshExecutionException(
    'request-not-pending',
    'The request is not the current pending object for this generation.',
  );

  DshExecutionException _answerConfirmationUnsupported() =>
      const DshExecutionException(
        'answer-confirmation-unsupported',
        'The Host API acknowledges settled requests, so answer delivery cannot be confirmed.',
      );

  DshExecutionException _mapError(Object error) => switch (error) {
    DshExecutionException() => error,
    TimeoutException() => const DshExecutionException(
      'timeout',
      'The host did not confirm the operation in time.',
    ),
    DshRemoteException() => DshExecutionException(
      error.code,
      'The host refused the session operation.',
    ),
    DshCarrierRefusedException() => const DshExecutionException(
      'unauthorized',
      'The connection was refused.',
    ),
    DshHttpException() => DshExecutionException(
      error.isUnauthorized || error.isForbidden
          ? 'unauthorized'
          : 'transport-${error.statusCode}',
      'The host request failed.',
    ),
    DshClosedException() => const DshExecutionException(
      'closed',
      'The DSH Web client is closed.',
    ),
    DshException() => const DshExecutionException(
      'transport',
      'The host request failed.',
    ),
    _ => const DshExecutionException(
      'unexpected',
      'The DSH Web service returned an unexpected error.',
    ),
  };

  String _connectionReason(DshConnectionState state) => switch (state) {
    DshConnectionState.unauthorized => 'unauthorized',
    DshConnectionState.closed => 'closed',
    DshConnectionState.reconnecting => 'reconnecting',
    _ => 'disconnected',
  };

  int? _currentTurn(SessionSnapshotEvent snapshot) {
    if (snapshot.activeAttempt case final attempt?) return attempt.turn;
    int? openTurn;
    for (final event in snapshot.events) {
      if (event is TurnStartedEvent) openTurn = event.turn;
      if (event is TurnEndedEvent && event.turn == openTurn) openTurn = null;
    }
    return openTurn;
  }

  Map<String, _ActualPending> _actualPending(String sessionId) {
    if (!source.isCurrent || !source.connectedSessionIds.contains(sessionId)) {
      return const {};
    }
    final result = <String, _ActualPending>{};
    for (final event in _client.mux.pendingRequests) {
      switch (event) {
        case ApprovalRequestedEvent(:final request)
            when request.sessionId == sessionId:
          result[request.eventId] = _ActualPending.approval(request);
        case UserQuestionRequestedEvent(:final request)
            when request.sessionId == sessionId:
          result[request.eventId] = _ActualPending.question(request);
        default:
          break;
      }
    }
    return result;
  }
}

enum _RequestState { pending, open, closed, poisoned }

final class _TrackedRequest {
  _TrackedRequest({required this.state, this.kind, this.fingerprint});

  _RequestState state;
  final DshPendingRequestKind? kind;
  final String? fingerprint;
}

final class _ActualPending {
  _ActualPending.approval(ApprovalRequest request)
    : kind = DshPendingRequestKind.approval,
      approval = request,
      question = null,
      fingerprint = _approvalFingerprint(request);

  _ActualPending.question(UserQuestionRequest request)
    : kind = DshPendingRequestKind.question,
      approval = null,
      question = request,
      fingerprint = _questionFingerprint(request);

  final DshPendingRequestKind kind;
  final ApprovalRequest? approval;
  final UserQuestionRequest? question;
  final String fingerprint;
}

String _approvalFingerprint(ApprovalRequest request) => _canonicalJson({
  'kind': 'approval',
  'eventId': request.eventId,
  'sessionId': request.sessionId,
  'toolName': request.toolName,
  'callId': request.callId,
  'reason': request.reason,
  'displayReason': request.displayReason,
  'raw': request.raw,
});

String _questionFingerprint(UserQuestionRequest request) => _canonicalJson({
  'kind': 'question',
  'eventId': request.eventId,
  'sessionId': request.sessionId,
  'waitCallId': request.waitCallId,
  'timed': request.timed,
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
        'intent': question.intent,
      },
  ],
  'raw': request.raw,
});

String _canonicalJson(Object? value) {
  try {
    return jsonEncode(_canonicalValue(value));
  } on Object {
    return value.toString();
  }
}

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final entries = value.entries.toList()
      ..sort(
        (left, right) => left.key.toString().compareTo(right.key.toString()),
      );
    return <String, Object?>{
      for (final entry in entries)
        entry.key.toString(): _canonicalValue(entry.value),
    };
  }
  if (value is Iterable) {
    return value.map(_canonicalValue).toList(growable: false);
  }
  return value;
}
