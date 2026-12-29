part of 'codex_execution_service.dart';

enum CodexActionPhase { registered, bound, confirmed, failed, indeterminate }

/// 一个已登记动作的本地事实。它只记录我们实际发出并拿到回执的部分。
final class CodexActionRecord {
  CodexActionRecord({
    required this.actionId,
    required this.threadId,
    required this.kind,
    this.fingerprint,
  });

  final String actionId;
  final String threadId;
  final String kind;
  final String? fingerprint;
  String? turnId;
  CodexActionPhase phase = CodexActionPhase.registered;
  String? detail;

  Map<String, Object?> toWire() => <String, Object?>{
    'actionId': actionId,
    'threadId': threadId,
    'kind': kind,
    'turnId': turnId,
    'phase': phase.name,
  };
}

enum CodexLookupOutcome { found, provenAbsent, indeterminate }

/// 查回执的结论。只有确实读完线程历史且不存在时才给出 [provenAbsent]。
final class CodexActionLookup {
  const CodexActionLookup(
    this.outcome, {
    this.threadId,
    this.turnId,
    this.turnStatus,
    this.detail,
  });

  final CodexLookupOutcome outcome;
  final String? threadId;
  final String? turnId;
  final String? turnStatus;
  final String? detail;

  bool get isConfirmed => outcome == CodexLookupOutcome.found;

  Map<String, Object?> toWire() => <String, Object?>{
    'outcome': outcome.name,
    'threadId': threadId,
    'turnId': turnId,
    'turnStatus': turnStatus,
    'detail': detail,
  };
}

extension _CodexActions on CodexExecutionService {
  Future<String> _send(
    String threadId,
    String text,
    String actionId, {
    String? expectedTurnId,
  }) async {
    _requireControl(threadId);
    _requireActionId(actionId);
    if (text.trim().isEmpty) throw const CodexAppServerFailure('empty-prompt');
    if (expectedTurnId != null && expectedTurnId.trim().isEmpty) {
      throw const CodexAppServerFailure('expected-turn-required');
    }
    final fingerprint = sha256
        .convert(utf8.encode(jsonEncode([threadId, expectedTurnId, text])))
        .toString();
    final previous = _actions[actionId];
    if (previous != null) {
      if (previous.fingerprint != fingerprint) {
        throw const CodexAppServerFailure('action-conflict');
      }
      if (previous.turnId case final id?) return id;
      if (previous.phase == CodexActionPhase.failed) {
        throw CodexAppServerFailure(previous.detail ?? 'action-failed');
      }
      throw const CodexAppServerFailure('action-pending', indeterminate: true);
    }
    if (!_sending.add(threadId)) {
      throw const CodexAppServerFailure('turn-pending', indeterminate: true);
    }
    final steer = expectedTurnId != null;
    final record = CodexActionRecord(
      actionId: actionId,
      threadId: threadId,
      kind: steer ? 'steer' : 'turn',
      fingerprint: fingerprint,
    );
    _actions[actionId] = record;
    try {
      await _checkWorkspace();
      if (steer) {
        if ((_authorization != null && _active[threadId] != expectedTurnId) ||
            await activeTurnId(threadId) != expectedTurnId) {
          throw const CodexAppServerFailure('steer-turn-changed');
        }
      } else if (_authorization != null && _active.containsKey(threadId)) {
        throw const CodexAppServerFailure('thread-not-idle');
      }
      _requireControl(threadId);
      final result = await _client.call(steer ? 'turn/steer' : 'turn/start', {
        'threadId': threadId,
        'expectedTurnId': ?expectedTurnId,
        if (!steer)
          ...(_authorization?._turnParams ??
              {
                'cwd': workspace,
                'approvalPolicy': 'on-request',
                'approvalsReviewer': 'user',
                'sandboxPolicy': {'type': 'readOnly', 'networkAccess': false},
              }),
        'input': [
          {'type': 'text', 'text': text},
        ],
      });
      final turn = CodexTurnFacts.read(result);
      final detail = CodexProtocol.object(result['turn']);
      final id = _identity(turn.turnId) ?? expectedTurnId;
      if (id == null ||
          (result['turn'] != null && _identity(detail?['id']) != id) ||
          (steer && id != expectedTurnId) ||
          (detail?['threadId'] != null && detail?['threadId'] != threadId) ||
          (detail?['turnId'] != null && detail?['turnId'] != id) ||
          (result['threadId'] != null && result['threadId'] != threadId) ||
          (result['turnId'] != null && result['turnId'] != id)) {
        throw const CodexAppServerFailure(
          'turn-identity-missing',
          indeterminate: true,
        );
      }
      record
        ..turnId = id
        ..phase = CodexActionPhase.bound;
      if (turn.terminal || _ended.contains((threadId, id))) {
        _finishTurn(threadId, id);
      } else if (!steer) {
        _active[threadId] = id;
      }
      return id;
    } on CodexAppServerFailure catch (error) {
      final failure = steer && error.code == 'rpc-error'
          ? const CodexAppServerFailure('steer-rejected')
          : error;
      record
        ..phase = failure.indeterminate
            ? CodexActionPhase.indeterminate
            : CodexActionPhase.failed
        ..detail = failure.code;
      throw failure;
    } finally {
      _sending.remove(threadId);
      // 回执和审批可以在同一个标准流数据块里到达。
      for (final request in _client.openServerRequests) {
        if (request.params['threadId'] == threadId &&
            _deferred.remove(request)) {
          _onServerRequest(request);
        }
      }
      _deferred.removeWhere(
        (request) => request.params['threadId'] == threadId,
      );
    }
  }

  void _finishTurn(String threadId, String turnId) {
    _ended.add((threadId, turnId));
    if (_ended.length > maxCodexRecordedTurnEnds) _ended.remove(_ended.first);
    if (_active[threadId] == turnId) _active.remove(threadId);
    _client.forgetRequests(threadId, turnId: turnId);
    for (final action in _actions.values) {
      if (action.threadId == threadId && action.turnId == turnId) {
        action.phase = CodexActionPhase.confirmed;
      }
    }
  }

  Future<bool> _interrupt(String threadId, String turnId) async {
    _requireControl(threadId);
    if (turnId.trim().isEmpty) {
      throw const CodexAppServerFailure('turn-required');
    }
    if (_authorization != null && _active[threadId] != turnId) {
      throw const CodexAppServerFailure('interrupt-turn-changed');
    }
    try {
      await _client.call('turn/interrupt', {
        'threadId': threadId,
        'turnId': turnId,
      });
    } on CodexAppServerFailure catch (error) {
      if (!error.indeterminate) rethrow;
      return _ended.contains((threadId, turnId));
    }
    try {
      if (_ended.contains((threadId, turnId))) return true;
      final page = await listTurns(threadId, limit: 20);
      for (final turn in page.turns) {
        if (turn['id'] == turnId &&
            CodexExecutionService._terminalTurnStatuses.contains(
              turn['status'],
            )) {
          _finishTurn(threadId, turnId);
          return true;
        }
      }
    } on CodexAppServerFailure {
      // 停止已受理，历史缺口不等同于停止完成。
    }
    return _ended.contains((threadId, turnId));
  }

  Future<String?> _activeTurnId(String threadId) async {
    final page = await listTurns(threadId, limit: 20);
    if (page.turns.isEmpty) {
      if (_active.containsKey(threadId)) {
        throw const CodexAppServerFailure(
          'turn-status-unknown',
          indeterminate: true,
        );
      }
      return null;
    }
    final turn = page.turns.first;
    final id = turn['id'] as String;
    if (CodexExecutionService._terminalTurnStatuses.contains(turn['status'])) {
      _finishTurn(threadId, id);
      return null;
    }
    if (turn['status'] != 'inProgress' ||
        (_authorization != null && _active[threadId] != id)) {
      throw const CodexAppServerFailure(
        'turn-status-unknown',
        indeterminate: true,
      );
    }
    return id;
  }

  /// 按动作登记查回执。查不到历史只算未知，绝不冒充明确不存在。
  Future<CodexActionLookup> _lookup(String actionId) async {
    final record = _actions[actionId];
    if (record == null) {
      return const CodexActionLookup(
        CodexLookupOutcome.indeterminate,
        detail: 'action-not-registered',
      );
    }
    final turnId = record.turnId;
    if (turnId == null) {
      return CodexActionLookup(
        CodexLookupOutcome.indeterminate,
        threadId: record.threadId,
        detail: record.detail ?? record.phase.name,
      );
    }
    if (!isReady) {
      return CodexActionLookup(
        CodexLookupOutcome.indeterminate,
        threadId: record.threadId,
        turnId: turnId,
        detail: 'disconnected',
      );
    }
    String? cursor;
    var complete = false;
    try {
      for (var page = 0; page < 10; page++) {
        final turns = await listTurns(
          record.threadId,
          cursor: cursor,
          limit: 100,
        );
        for (final turn in turns.turns) {
          if (turn['id'] != turnId) continue;
          final status = turn['error'] != null && turn['status'] == 'completed'
              ? 'failed'
              : _identity(turn['status']);
          if (CodexExecutionService._terminalTurnStatuses.contains(status)) {
            _finishTurn(record.threadId, turnId);
          }
          return CodexActionLookup(
            CodexLookupOutcome.found,
            threadId: record.threadId,
            turnId: turnId,
            turnStatus: status,
          );
        }
        cursor = turns.nextCursor;
        if (cursor == null) {
          complete = true;
          break;
        }
      }
    } on CodexAppServerFailure {
      return CodexActionLookup(
        CodexLookupOutcome.indeterminate,
        threadId: record.threadId,
        turnId: turnId,
        detail: 'history-unavailable',
      );
    }
    return CodexActionLookup(
      complete
          ? CodexLookupOutcome.provenAbsent
          : CodexLookupOutcome.indeterminate,
      threadId: record.threadId,
      turnId: turnId,
      detail: complete ? null : 'history-incomplete',
    );
  }
}
