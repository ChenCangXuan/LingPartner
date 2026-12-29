part of 'dsh_execution_port.dart';

extension DshExecutionPortRequests on DshExecutionPort {
  /// Queues a prompt after rechecking the bound live writer.
  Future<DshPromptReceipt> sendPrompt(
    String sessionId, {
    required String text,
    required DshPromptMode mode,
    required String requestId,
  }) async {
    _requireWritable('prompt');
    _requireSession(sessionId);
    _validatePrompt(text, requestId);
    if (mode == DshPromptMode.steer) {
      throw const DshExecutionException(
        'steer-unsupported',
        'This DSH Web API cannot atomically bind steering to one turn.',
      );
    }
    if (!await verifySession(sessionId)) throw _outOfScope();
    return _queuePrompt(sessionId, text, requestId);
  }

  void _validatePrompt(String text, String requestId) {
    _requireRequestId(requestId);
    if (text.trim().isEmpty || text.length > 200 * 1024) {
      throw const DshExecutionException(
        'invalid-prompt',
        'The prompt is empty or too large.',
      );
    }
  }

  // 首条消息只能在创建回执和订阅快照都核验后进入这里。
  Future<DshPromptReceipt> _queuePrompt(
    String sessionId,
    String text,
    String requestId,
  ) async {
    _requireWritable('prompt');
    if (_client.subagentRoute(sessionId) != null) throw _outOfScope();
    final String acceptedId;
    try {
      acceptedId = await _client.prompt(
        sessionId,
        text,
        requestId: requestId,
        mode: PromptMode.queue,
      );
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireWritable('prompt');
    if (acceptedId != requestId) {
      throw const DshExecutionException(
        'receipt-mismatch',
        'The Host answered with a different prompt identity.',
      );
    }
    return DshPromptReceipt(requestId: acceptedId, mode: DshPromptMode.queue);
  }

  /// This Session API exposes no verified machine-report tool invocation.
  Future<DshPromptReceipt> reportToOrchestrator(
    String sessionId, {
    required String reportId,
    required String payload,
  }) async {
    _requireSession(sessionId);
    if (reportId.trim().isEmpty || payload.trim().isEmpty) {
      throw const DshExecutionException(
        'invalid-report',
        'The report identity or payload is missing.',
      );
    }
    throw const DshExecutionException(
      'report-tool-unsupported',
      'This DSH Web API has no verified orchestrator report tool.',
    );
  }

  /// Edits or removes a queued prompt; steering is not a queue action here.
  Future<void> updateQueuedPrompt(
    String sessionId, {
    required String itemId,
    required DshQueueAction action,
  }) async {
    _requireWritable('queue-update');
    _requireSession(sessionId);
    if (itemId.trim().isEmpty) {
      throw const DshExecutionException(
        'invalid-queue-item',
        'The queued prompt is missing.',
      );
    }
    if (action.steer) {
      throw const DshExecutionException(
        'steer-unsupported',
        'Queued steering is not enabled for this DSH Web port.',
      );
    }
    if (action.editText != null &&
        (action.editText!.trim().isEmpty ||
            action.editText!.length > 200 * 1024)) {
      throw const DshExecutionException(
        'invalid-prompt',
        'The queued prompt is empty or too large.',
      );
    }
    if (!await verifySession(sessionId)) throw _outOfScope();
    _requireWritable('queue-update');
    try {
      await _client.updateQueue(
        sessionId,
        itemId,
        editText: action.editText,
        remove: action.remove,
        steer: false,
      );
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireWritable('queue-update');
  }

  /// 读取当前排队等待下一轮的输入，只用于展示与取消。
  Future<List<({String id, String text})>> readQueuedPrompts(
    String sessionId,
  ) async {
    _requireSession(sessionId);
    if (!await verifySession(sessionId)) throw _outOfScope();
    _requireReadable();
    final SessionProjections? projections;
    try {
      projections = await _client.projections(sessionId);
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireReadable();
    if (projections == null) {
      throw const DshExecutionException(
        'queue-unavailable',
        'The Host did not return this session inbox.',
      );
    }
    return <({String id, String text})>[
      for (final message in projections.queuedMessages)
        if (message.id.isNotEmpty) (id: message.id, text: message.text),
    ];
  }

  /// Cancels only with an explicit whole-session grant and confirmation.
  Future<DshCancelReceipt> cancelWholeSession(
    String sessionId, {
    required bool confirmed,
  }) async {
    if (!canCancelWholeSession) throw _forbidden('cancel-whole-session');
    _requireSession(sessionId);
    if (!confirmed) {
      throw const DshExecutionException(
        'confirmation-required',
        'Whole-session cancellation requires confirmation.',
      );
    }
    final current = await _requireWriterSession(sessionId);
    if (!current.running) {
      throw const DshExecutionException(
        'turn-not-running',
        'The session has no running turn to cancel.',
      );
    }
    _requireReadable();
    final Object? receipt;
    try {
      receipt = await _client.rpc.call('session/cancel', {
        'request': {'sessionId': sessionId},
      });
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireReadable();
    final accepted = switch (receipt) {
      {'accepted': final bool value} => value,
      _ => false,
    };
    if (!accepted) {
      final hasAcceptedField =
          receipt is Map && receipt.containsKey('accepted');
      throw DshExecutionException(
        hasAcceptedField ? 'cancel-rejected' : 'cancel-receipt-missing',
        hasAcceptedField
            ? 'The Host did not accept whole-session cancellation.'
            : 'The Host returned no trusted whole-session cancellation receipt.',
      );
    }
    return DshCancelReceipt(
      scope: DshCancelScope.wholeSession,
      requestedSessionId: sessionId,
      acceptedByHost: true,
    );
  }

  /// The current Session API cannot stop exactly one turn.
  Future<DshCancelReceipt> stopCurrentTurn(
    String sessionId, {
    required int expectedTurn,
  }) async {
    _requireReadable();
    _requireSession(sessionId);
    if (expectedTurn <= 0) {
      throw const DshExecutionException(
        'invalid-turn',
        'The expected turn is invalid.',
      );
    }
    throw const DshExecutionException(
      'turn-cancel-unsupported',
      'This DSH Web API cannot stop exactly one turn.',
    );
  }

  /// Rejects answers because the client API cannot distinguish stale ok.
  Future<void> answerApproval(
    ApprovalRequest request, {
    required ApprovalDecision decision,
  }) async {
    _requireReadable();
    _requireRequest(request.sessionId, request.eventId);
    if (decision == ApprovalDecision.pass) {
      throw const DshExecutionException(
        'approval-pass-denied',
        'Passing would let another answerer decide this request.',
      );
    }
    if (!source.authorization.canFollow || !source.authorization.canAnswer) {
      throw _forbidden('approval');
    }
    final pending = _actualPending(request.sessionId)[request.eventId];
    if (pending == null ||
        pending.kind != DshPendingRequestKind.approval ||
        !identical(pending.approval, request)) {
      throw _requestNotPending();
    }
    throw _answerConfirmationUnsupported();
  }

  /// Rejects answers because the Host replies ok even when already settled.
  Future<void> answerQuestion(
    UserQuestionRequest request, {
    required List<QuestionAnswer> answers,
  }) async {
    _requireReadable();
    _requireRequest(request.sessionId, request.eventId);
    if (!source.authorization.canFollow || !source.authorization.canAnswer) {
      throw _forbidden('question');
    }
    if (request.questions.isEmpty || answers.isEmpty) {
      throw const DshExecutionException(
        'invalid-question-answer',
        'The question or its answer is missing.',
      );
    }
    final questionIds = request.questions
        .map((question) => question.id)
        .toSet();
    final answerIds = answers.map((answer) => answer.id).toSet();
    if (questionIds.length != request.questions.length ||
        answerIds.length != answers.length ||
        questionIds.length != answerIds.length ||
        !questionIds.containsAll(answerIds) ||
        answers.any(
          (answer) => answer.selected.isEmpty && answer.custom == null,
        )) {
      throw const DshExecutionException(
        'invalid-question-answer',
        'Answers do not match the pending questions.',
      );
    }
    final pending = _actualPending(request.sessionId)[request.eventId];
    if (pending == null ||
        pending.kind != DshPendingRequestKind.question ||
        !identical(pending.question, request)) {
      throw _requestNotPending();
    }
    throw _answerConfirmationUnsupported();
  }
}
