part of 'desktop_execution_runtime.dart';

/// 桌面执行页的写入动作。
///
/// 每个动作都只作用于已核实的来源：DSH 走 [DshExecutionPort] 的排队、
/// 队列取消与整会话停止；Codex 走 [CodexExecutionService] 的受管子进程。
/// 拿不到回执时如实返回错误，未知不会当成已执行。
extension DesktopExecutionRuntimeControls on DesktopExecutionRuntime {
  bool get dshCanControl =>
      !_closed && (_dshAuthorization?.canControl ?? false);

  bool get dshCanCancelWholeSession =>
      !_closed && (_dshAuthorization?.canCancelWholeSession ?? false);

  DshExecutionPort _requireDshPort(String sessionId) {
    final port = _dshPort;
    if (_closed ||
        port == null ||
        !port.isLive ||
        !port.knowsSession(sessionId)) {
      throw const DshExecutionException(
        'source-unavailable',
        'The DSH session is not in the verified source scope.',
      );
    }
    return port;
  }

  /// 普通排队发送。DSH Web 没有原子绑轮参数，所以这里只排队，不改插话。
  Future<DshPromptReceipt> queueDshPrompt({
    required String sessionId,
    required String text,
  }) async {
    final port = _requireDshPort(sessionId);
    final receipt = await port.sendPrompt(
      sessionId,
      text: text,
      mode: DshPromptMode.queue,
      requestId: const Uuid().v4(),
    );
    await refreshDshQueue(sessionId);
    return receipt;
  }

  Future<List<DesktopQueuedPrompt>> refreshDshQueue(String sessionId) async {
    final port = _requireDshPort(sessionId);
    final entries = await port.readQueuedPrompts(sessionId);
    final queue = <DesktopQueuedPrompt>[
      for (final entry in entries)
        DesktopQueuedPrompt(id: entry.id, text: entry.text),
    ];
    _dshQueues[sessionId] = List<DesktopQueuedPrompt>.unmodifiable(queue);
    return _dshQueues[sessionId]!;
  }

  List<DesktopQueuedPrompt> dshQueue(String sessionId) =>
      _dshQueues[sessionId] ?? const <DesktopQueuedPrompt>[];

  Future<void> removeDshQueuedPrompt({
    required String sessionId,
    required String itemId,
  }) async {
    final port = _requireDshPort(sessionId);
    await port.updateQueuedPrompt(
      sessionId,
      itemId: itemId,
      action: const DshQueueAction.remove(),
    );
    await refreshDshQueue(sessionId);
  }

  /// 停止整个会话。调用方必须先让用户确认范围，这里只做已确认后的投递。
  Future<DshCancelReceipt> cancelDshWholeSession(String sessionId) =>
      _requireDshPort(sessionId).cancelWholeSession(sessionId, confirmed: true);

  CodexExecutionService _requireCodexService() {
    final service = _codexService;
    if (_closed || service == null || !service.isReady) {
      throw const CodexAppServerFailure('not-ready');
    }
    return service;
  }

  bool get codexCanControl {
    if (_closed) return false;
    final service = _codexService;
    if (service == null || !service.isReady) return false;
    return _codexThreadRecords.keys.any(service.canControlThread);
  }

  List<CodexServerRequest> get pendingCodexRequests {
    final service = _codexService;
    if (_closed || service == null || !service.isReady) {
      return const <CodexServerRequest>[];
    }
    return service.openServerRequests
        .where((request) => _isControllableCodexRequest(this, service, request))
        .toList(growable: false);
  }

  /// 服务端新到的审批或提问请求。界面据此就地更新待答卡片。
  Stream<CodexServerRequest> get codexRequestChanges {
    final service = _codexService;
    if (_closed || service == null || !service.isReady) {
      return const Stream<CodexServerRequest>.empty();
    }
    return service.serverRequests.where(
      (request) => _isControllableCodexRequest(this, service, request),
    );
  }

  /// 发起一个回合。动作编号在发送前登记，返回的是服务端确认的回合编号。
  Future<String> startCodexTurn({
    required String threadId,
    required String text,
  }) async => _requireCodexThreadControl(
    this,
    threadId,
  ).startTurn(threadId, text, actionId: const Uuid().v4());

  Future<String?> codexActiveTurn(String threadId) async =>
      _requireCodexThreadControl(this, threadId).activeTurnId(threadId);

  /// 插话必须带用户看到的那个回合；回合已换会明确拒绝，不改为排队。
  Future<void> steerCodexTurn({
    required String threadId,
    required String text,
    required String expectedTurnId,
  }) async => _requireCodexThreadControl(this, threadId).steerTurn(
    threadId,
    text,
    expectedTurnId: expectedTurnId,
    actionId: const Uuid().v4(),
  );

  Future<bool> interruptCodexTurn({
    required String threadId,
    required String turnId,
  }) async => _requireCodexThreadControl(
    this,
    threadId,
  ).interruptTurn(threadId, turnId);

  Future<void> answerCodexApproval({
    required Object requestId,
    required bool accept,
  }) async {
    final service = _requireCodexService();
    final index = service.openServerRequests.indexWhere(
      (request) => request.id == requestId,
    );
    if (index < 0) {
      throw const CodexAppServerFailure('request-not-pending');
    }
    final request = service.openServerRequests[index];
    final method = request.method;
    if (!method.endsWith('/requestApproval')) {
      throw const CodexAppServerFailure('request-not-approval');
    }
    _requireCodexRequestControl(this, service, request);
    await service.respondToServerRequest(requestId, <String, Object?>{
      'decision': accept ? 'accept' : 'decline',
    });
  }

  Future<void> answerCodexQuestion({
    required Object requestId,
    required CodexObject result,
  }) async {
    final service = _requireCodexService();
    final index = service.openServerRequests.indexWhere(
      (request) => request.id == requestId,
    );
    if (index < 0) {
      throw const CodexAppServerFailure('request-not-pending');
    }
    final request = service.openServerRequests[index];
    final method = request.method;
    if (!method.contains('requestUserInput') &&
        !method.contains('elicitation')) {
      throw const CodexAppServerFailure('request-not-question');
    }
    final answers = result['answers'];
    if (answers is! Map || answers.isEmpty) {
      throw const CodexAppServerFailure('invalid-answer');
    }
    _requireCodexRequestControl(this, service, request);
    await service.respondToServerRequest(requestId, result);
  }

  /// 按动作登记查回执；服务不可用时保持未知，不算明确不存在。
  Future<CodexActionLookup> lookupCodexAction(String actionId) {
    final service = _codexService;
    if (service == null || _closed) {
      return Future<CodexActionLookup>.value(
        const CodexActionLookup(
          CodexLookupOutcome.indeterminate,
          detail: 'service-unavailable',
        ),
      );
    }
    return service.lookupAction(actionId);
  }
}
