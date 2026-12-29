part of 'codex_execution_service.dart';

const _approvals = {
  'item/commandExecution/requestApproval',
  'item/fileChange/requestApproval',
};
const _question = 'item/tool/requestUserInput';

extension _CodexRequests on CodexExecutionService {
  bool _requestCurrent(CodexServerRequest request) {
    if (_authorization?._isolated == true) return false;
    final id = _identity(request.params['threadId']);
    final turn = _identity(request.params['turnId']);
    return (_approvals.contains(request.method) ||
            request.method == _question) &&
        id != null &&
        turn != null &&
        canControlThread(id) &&
        (_authorization == null || _active[id] == turn);
  }

  void _onServerRequest(CodexServerRequest request) {
    if (_closed || !_client.isReady) return;
    final threadId = request.params['threadId'];
    if (_authorization != null &&
        _sending.contains(threadId) &&
        !_active.containsKey(threadId)) {
      _deferred.add(request);
      return;
    }
    if (!_requestCurrent(request)) {
      unawaited(_client.declineUnsupported(request));
      return;
    }
    _requests.add(request);
  }

  Future<void> _reply(
    Object id,
    CodexObject result, {
    CodexServerRequest? expected,
  }) async {
    _requireReady();
    final request = openServerRequests.where((r) => r.id == id).firstOrNull;
    if (request == null ||
        (expected != null && !identical(request, expected))) {
      throw const CodexAppServerFailure('request-not-pending');
    }
    await _checkWorkspace();
    if (!openServerRequests.contains(request)) {
      throw const CodexAppServerFailure('request-not-pending');
    }
    if (_approvals.contains(request.method)) {
      _validateDecision(request, result);
    } else if (request.method == _question) {
      _validateAnswers(request, result);
    } else {
      throw const CodexAppServerFailure('unsupported-server-request');
    }
    await _client.respond(id, result);
  }

  void _validateDecision(CodexServerRequest request, CodexObject result) {
    final choice = result['decision'];
    if (result.length != 1 || (choice != 'accept' && choice != 'decline')) {
      throw const CodexAppServerFailure('invalid-decision');
    }
    final options = request.params['availableDecisions'];
    if (options != null && (options is! List || !options.contains(choice))) {
      throw const CodexAppServerFailure('decision-unavailable');
    }
    final grant = _authorization;
    if (choice == 'decline' || grant == null) return;
    if (request.method == 'item/fileChange/requestApproval' &&
        !grant._writable) {
      throw const CodexAppServerFailure('read-only');
    }
    // 超出已审阅范围的提升、联网和附加权限交还原工具核对。
    final params = request.params;
    if (params['additionalPermissions'] != null ||
        params['networkApprovalContext'] != null ||
        (params['grantRoot'] != null && !grant._matches(params['grantRoot'])) ||
        (params['cwd'] != null && !grant._matches(params['cwd']))) {
      throw const CodexAppServerFailure('approval-out-of-scope');
    }
  }

  void _validateAnswers(CodexServerRequest request, CodexObject result) {
    final questions = request.params['questions'];
    final answers = CodexProtocol.object(result['answers']);
    const invalid = CodexAppServerFailure('invalid-answer');
    if (questions is! List ||
        questions.isEmpty ||
        answers == null ||
        result.length != 1 ||
        questions.length != answers.length) {
      throw invalid;
    }
    final seen = <String>{};
    for (final value in questions) {
      final question = CodexProtocol.object(value);
      final key = _identity(question?['id']);
      if (question == null || key == null || !seen.add(key)) throw invalid;
      final answer = CodexProtocol.object(answers[key]);
      final values = answer?['answers'];
      if (answer == null ||
          answer.length != 1 ||
          values is! List ||
          values.isEmpty ||
          values.any((v) => v is! String || v.trim().isEmpty)) {
        throw invalid;
      }
      final options = question['options'];
      if (options != null && options is! List) throw invalid;
      if (options is List &&
          options.isNotEmpty &&
          question['isOther'] != true) {
        final labels = options
            .map((o) => CodexProtocol.object(o)?['label'])
            .toSet();
        if (!values.every(labels.contains)) throw invalid;
      }
    }
  }
}
