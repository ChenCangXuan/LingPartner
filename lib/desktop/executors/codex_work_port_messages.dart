part of 'codex_work_port.dart';

extension _CodexUpdates on CodexWorkPort {
  void _onFact(CodexReadOnlyFact fact) {
    if (!connected) {
      _lost();
      return;
    }
    if (fact.method == 'serverRequest/resolved') {
      if (_syncRequests()) _notify();
      return;
    }
    if (fact.method == 'thread/status/changed' &&
        CodexThreadStatus.read(fact.payload).phase ==
            CodexThreadPhase.systemError) {
      _lost();
      return;
    }
    if (fact.turnId == null ||
        !const {
          'item/agentMessage/delta',
          'item/completed',
          'turn/completed',
          'error',
          'model/rerouted',
        }.contains(fact.method)) {
      return;
    }
    if (fact.method == 'item/completed' &&
        !const {
          'agentMessage',
          'fileChange',
        }.contains(CodexProtocol.object(fact.payload['item'])?['type'])) {
      return;
    }
    if (_sending) {
      _early.add(fact);
    } else if (fact.turnId == _turn) {
      _apply(fact);
      _notify();
    }
  }

  void _apply(CodexReadOnlyFact fact) {
    final data = fact.payload;
    switch (fact.method) {
      case 'model/rerouted':
        if (!_modelLocked) return;
        _history.failure('Codex 已改用其他模型，无法确认本次结果。');
        unawaited(close());
      case 'item/agentMessage/delta':
        _history.delta(data['itemId'], data['delta']);
      case 'item/completed':
        final item = CodexProtocol.object(data['item']);
        if (item != null &&
            (data['itemId'] == null || data['itemId'] == item['id'])) {
          _history.complete(item, sessionId, fact.turnId!);
        }
      case 'turn/completed':
        final turn = CodexProtocol.object(data['turn']);
        final status = CodexTurnFacts.read(data).status;
        if (!fact.terminal ||
            turn == null ||
            turn['id'] != fact.turnId ||
            turn['status'] != status ||
            !_history._belongs(turn, sessionId, fact.turnId!)) {
          _history.failure('无法确认本轮结果，请在 Codex 中核对。');
          unawaited(close());
          return;
        }
        if (turn['error'] != null || data['error'] != null) _turnFailed = true;
        _history.completeTurn(turn, sessionId, fact.turnId!);
        _finish(status);
      case 'error':
        if (data['willRetry'] != true) {
          _turnFailed = true;
          _history.failure('Codex 报告了执行错误，请核对本轮结果。');
        }
    }
  }

  // 极短的回合可能在发送回执中已经结束。仅补查本次动作，不轮询、不重派。
  Future<void> _checkReceipt(String operation, String id) async {
    try {
      final receipt = await _service.lookupAction(operation);
      if (_turn != id ||
          !connected ||
          !receipt.isConfirmed ||
          receipt.threadId != sessionId ||
          receipt.turnId != id ||
          !const {
            'completed',
            'interrupted',
            'failed',
          }.contains(receipt.turnStatus)) {
        return;
      }
      _finish(receipt.turnStatus, summary: true);
      _notify();
    } on Object catch (error) {
      if (_turn == id && !connected) _onError(error);
    }
  }

  void _finish(String? status, {bool summary = false}) {
    final id = _turn;
    if (id == null) return;
    _pending.clear();
    switch (status) {
      case 'failed':
        _history.failure('Codex 未能完成本轮，请核对执行结果。');
      case 'interrupted':
        _history.notice('本轮已中断。');
      case 'completed':
        if (_turnFailed) {
          _history.failure('本轮存在执行错误，无法确认完整回复。');
        } else if (!summary && _history.answer != null) {
          _completedAnswer = _history.answer;
        } else {
          // 摘要或流式片段不能用来交付。核对结束前不向上层报告空闲。
          if (!_recovering) {
            _recovering = true;
            unawaited(_recoverReply(id));
          }
          return;
        }
      default:
        _history.notice('本轮已结束。');
    }
    _recovering = false;
    _turn = null;
  }

  Future<void> _recoverReply(String id) async {
    try {
      final detail = await _service.readThread(sessionId, includeTurns: true);
      if (_turn != id) return;
      final turns = detail.thread['turns'];
      if (connected && turns is List && !_turnFailed) {
        final matches = turns.whereType<CodexObject>().where(
          (t) => t['id'] == id,
        );
        if (matches.length == 1) {
          final turn = matches.single;
          if (turn['status'] == 'completed' && turn['error'] == null) {
            _history.answer = null;
            _history.completeTurn(turn, sessionId, id);
            _completedAnswer = _history.answer;
          }
        }
      }
    } on Object {
      // 读历史失败不能把一次结束解释为交办成功。
    }
    if (_turn != id) return;
    if (!connected) {
      _lost();
      return;
    }
    if (_completedAnswer == null) _history.failure('本轮已结束，但未取得 Codex 的完整回复。');
    _recovering = false;
    _turn = null;
    _notify();
  }
}

/// 每次只合并当前线程、当前回合的消息。原始工具输出、推理、路径字段和
/// 错误详情不进入消息列表。首发回执已提供用户行，实时回显无需重复追加。
final class _Transcript {
  final lines = <WorkToolLine>[];
  final _positions = <String, int>{};
  final _finalized = <String>{};
  final written = <String>{};
  final _turns = <String>{};
  String? answer;

  void begin(String id, String text) {
    if (!_turns.add(id)) {
      throw const CodexAppServerFailure('turn-reused', indeterminate: true);
    }
    answer = null;
    written.clear();
    _positions.clear();
    _finalized.clear();
    lines.add(WorkToolLine(WorkToolSpeaker.user, text));
  }

  void restore(CodexObject thread, {bool visibleOnly = false}) {
    final threadId = thread['id'];
    final turns = thread['turns'];
    final status = thread['status'];
    if (threadId is! String ||
        turns is! List ||
        (status != 'idle' && CodexProtocol.object(status)?['type'] != 'idle')) {
      throw const WorkToolFailure('无法核对原会话的历史或运行状态。');
    }
    if (visibleOnly && !canReadCodexConversation(thread)) {
      throw const WorkToolFailure('无法核对原会话的来源或可见状态。');
    }
    for (final value in turns) {
      final turn = CodexProtocol.object(value);
      final id = turn?['id'];
      if (turn == null ||
          id is! String ||
          id.trim().isEmpty ||
          (turn['threadId'] != null && turn['threadId'] != threadId) ||
          turn['status'] == 'inProgress') {
        throw const WorkToolFailure('原会话仍在运行或历史记录不完整。');
      }
      if (!_turns.add(id)) continue;
      _positions.clear();
      _finalized.clear();
      final items = turn['items'];
      if (items is! List) continue;
      if (visibleOnly && turn['itemsView'] == 'notLoaded') continue;
      for (final item in items.whereType<CodexObject>()) {
        if (!_belongs(item, threadId, id)) continue;
        if (visibleOnly) {
          final visible = visibleLocalCodexMessage(item);
          if (visible != null) {
            final role = switch (visible.role) {
              DesktopLocalConversationRole.user => WorkToolSpeaker.user,
              DesktopLocalConversationRole.assistant =>
                WorkToolSpeaker.assistant,
            };
            lines.add(WorkToolLine(role, visible.text));
          }
        } else if (item['type'] == 'userMessage') {
          final content = item['content'];
          final text = content is List
              ? content
                    .whereType<CodexObject>()
                    .where((part) => part['type'] == 'text')
                    .map((part) => part['text'])
                    .whereType<String>()
                    .join('\n')
              : item['text'];
          if (text is String && text.trim().isNotEmpty) {
            lines.add(WorkToolLine(WorkToolSpeaker.user, text));
          }
        } else {
          complete(item, threadId, id);
        }
      }
      if (!visibleOnly) {
        if (turn['status'] == 'failed') failure('这轮执行失败。');
        if (turn['status'] == 'interrupted') notice('这轮已中断。');
      }
    }
  }

  bool _belongs(CodexObject item, String thread, String turn) =>
      (item['threadId'] == null || item['threadId'] == thread) &&
      (item['turnId'] == null || item['turnId'] == turn);

  void delta(Object? id, Object? chunk) {
    if (id is! String ||
        id.trim().isEmpty ||
        _finalized.contains(id) ||
        chunk is! String ||
        chunk.isEmpty) {
      return;
    }
    answer = null;
    final index = _positions[id];
    _put(id, index == null ? chunk : lines[index].text + chunk);
  }

  void complete(CodexObject item, String thread, String turn) {
    if (!_belongs(item, thread, turn)) return;
    if (item['type'] == 'fileChange') {
      final changes = item['changes'];
      if (item['status'] != 'completed' || changes is! List) return;
      for (final change in changes.whereType<CodexObject>()) {
        final kind = CodexProtocol.object(change['kind']);
        final file = kind?['move_path'] ?? kind?['movePath'] ?? change['path'];
        if (file is! String || file.isEmpty || file.length > 4096) continue;
        if (kind?['type'] == 'delete') {
          written.remove(file);
        } else if (const {'add', 'update'}.contains(kind?['type']) &&
            written.length < 128) {
          written.add(file);
        }
      }
      return;
    }
    if (item['type'] != 'agentMessage') return;
    answer = null;
    final id = item['id'];
    final text = item['text'];
    if (id is! String ||
        id.trim().isEmpty ||
        text is! String ||
        text.trim().isEmpty) {
      return;
    }
    // 兼容没有 phase 的旧式完整消息，排除进度、部分答案和异步提示。
    final phase = item['phase'];
    final moderation = CodexProtocol.object(item['moderation']);
    final display = CodexProtocol.object(moderation?['display']);
    if ((phase == null || phase == 'final_answer') &&
        item['delivery'] == null &&
        moderation?['moderated'] != true &&
        (display == null || display['mode'] == 'show')) {
      answer = text;
    }
    _finalized.add(id);
    _put(id, text);
  }

  void completeTurn(CodexObject turn, String thread, String id) {
    final items = turn['items'];
    if (turn['id'] != id ||
        !_belongs(turn, thread, id) ||
        items is! List ||
        turn['itemsView'] != null && turn['itemsView'] != 'full') {
      return;
    }
    for (final item in items.whereType<CodexObject>()) {
      complete(item, thread, id);
    }
  }

  void _put(String id, String text) {
    final line = WorkToolLine(WorkToolSpeaker.assistant, text);
    final index = _positions[id];
    if (index == null) {
      _positions[id] = lines.length;
      lines.add(line);
    } else {
      lines[index] = line;
    }
  }

  WorkToolLine notice(String text) {
    final line = WorkToolLine(WorkToolSpeaker.notice, text);
    lines.add(line);
    return line;
  }

  void failure(String text) =>
      lines.add(WorkToolLine(WorkToolSpeaker.failure, text));
}
