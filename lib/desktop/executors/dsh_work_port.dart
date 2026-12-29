import 'dart:async';

import 'package:dsh_client/dsh_client.dart'
    show
        AssistantMessageEvent,
        SessionLogEvent,
        TurnEndedEvent,
        UserMessageEvent;

import 'dsh_execution_models.dart';
import 'dsh_execution_port.dart';
import 'work_tool_port.dart';

/// 只持有一个已选工作区的会话。账号、主机授权和共享连接由调用方管理。
///
/// 后台用 DshExecutionWriteGrant.scope 绑定已核实的渠道、服务地址、账号与主机。
/// 用户明确授权后以此为 serviceId 调用 DshExecutionSessions.bind，同步复核
/// stillAuthorized。切换来源或撤权时调用方须撤销旧 sessions，重新选择工作区。
final class DshWorkPort implements WorkToolPort {
  DshWorkPort._(this._binding);

  /// 新建只取得会话编号，便于调用方先保存关联，再独立发送首条消息。
  /// 恢复失败时保留原关联，绝不改为新建。每次发送使用独立的 operationId。
  /// 打开后先读 lines，再通过 changes 重读；只订阅宿主已提交的可见正文。
  static Future<DshWorkPort> open({
    required DshExecutionSessions sessions,
    required DshWorkspaceChoice workspace,
    required String operationId,
    String? resume,
  }) async {
    if (!sessions.isLive) throw _unavailable;
    if (!sessions.canCreate) {
      throw const WorkToolFailure('请先允许向当前电脑上的 DSH 发送消息。');
    }
    DshWorkPort? work;
    try {
      final binding = resume == null
          ? await sessions.create(workspace, operationId: operationId)
          : await sessions.open(workspace, sessionId: resume, resume: true);
      work = DshWorkPort._(binding);
      if (resume != null) await work._follow();
      if (!work.connected) throw _unavailable;
      return work;
    } on Object catch (error) {
      await work?.close();
      throw _failure(
        error,
        resume == null ? '未能确认会话是否已创建，请先在 DSH 中核对。' : '无法恢复所选会话，请在 DSH 中检查。',
      );
    }
  }

  static const _unavailable = WorkToolFailure('DSH 会话连接或授权已失效，请重新连接。');
  static const _unconfirmed = WorkToolFailure('无法确认消息是否送达，请先在 DSH 中核对，避免重复发送。');

  final DshSessionBinding _binding;
  final _changes = StreamController<void>.broadcast();
  final _history = <WorkToolLine>[];
  final _pending = <String, String>{};
  final _submitted = <String>{};
  final _snapshot = Completer<void>();
  StreamSubscription<DshExecutionEvent>? _followEvents;
  Future<void> _tail = Future<void>.value();
  WorkToolFailure? _stopped;
  bool _syncing = false;
  bool _running = false;
  int _cursor = -1;

  @override
  String get sessionId => _binding.sessionId;
  @override
  bool get connected =>
      !_changes.isClosed && _stopped == null && !_syncing && _binding.isLive;
  @override
  bool get running => connected && _running;
  @override
  Stream<void> get changes => _changes.stream;
  @override
  List<WorkToolLine> get lines {
    if (_changes.isClosed) return const [];
    if (_stopped != null || !_binding.isLive) {
      return List.unmodifiable([
        WorkToolLine(
          WorkToolSpeaker.failure,
          (_stopped ?? _unavailable).message,
        ),
      ]);
    }
    return List.unmodifiable([
      ..._history,
      for (final prompt in _pending.values.toSet())
        WorkToolLine(WorkToolSpeaker.notice, prompt),
      if (_syncing)
        const WorkToolLine(WorkToolSpeaker.notice, '正在重新同步 DSH 会话。'),
    ]);
  }

  @override
  bool get canInterrupt => false;
  @override
  List<WorkToolAsk> get requests => const [];
  @override
  Future<void> interrupt() async {
    throw const WorkToolFailure('无法单独中断本轮，请在 DSH 中操作。');
  }

  @override
  Future<void> answer(
    String requestId, {
    String? optionId,
    String? text,
  }) async {
    throw const WorkToolFailure('请在 DSH 中处理审批或回答问题。');
  }

  @override
  Future<void> send(String text, {required String operationId}) async {
    if (!connected) throw _stopped ?? _unavailable;
    if (!_submitted.add(operationId)) {
      throw const WorkToolFailure('这条消息已提交过，请先核对会话。');
    }
    // 只串行交接给宿主，不等待上一轮结束。排队由 DshSessionBinding 负责。
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await previous;
      if (!connected) throw _stopped ?? _unavailable;
      final first = _binding.port == null;
      try {
        await _binding.sendPrompt(text: text, requestId: operationId);
      } on Object catch (error) {
        if (first && _binding.firstRequestId == operationId && connected) {
          // 回执丢失或清单更新较迟时只补查同一条人类消息，不再发起写入。
          if (!await _confirmFirst(error)) {
            _stop(_unconfirmed);
            throw _unconfirmed;
          }
        } else {
          final failure = _failure(error, _unconfirmed.message);
          if (!_binding.isLive ||
              error is DshExecutionException &&
                  const {
                    'workspace-unavailable',
                    'session-out-of-scope',
                    'unauthorized',
                  }.contains(error.code)) {
            _stop(failure);
          }
          throw failure;
        }
      }
      if (first) await _follow();
      if (!connected) throw _stopped ?? _unavailable;
    } finally {
      done.complete();
    }
  }

  Future<bool> _confirmFirst(Object error) async {
    if (error is! DshExecutionException ||
        !const {
          'first-message-pending',
          'timeout',
          'transport',
          'unexpected',
        }.contains(error.code)) {
      return false;
    }
    try {
      return await _binding.refresh();
    } on Object {
      return false;
    }
  }

  Future<void> _follow() async {
    final port = _binding.port;
    if (port == null || !connected) throw _unavailable;
    try {
      _followEvents = port
          .follow(sessionId)
          .listen(
            _receive,
            onError: (Object error) =>
                _stop(_failure(error, _unavailable.message)),
            onDone: () => _stop(_unavailable),
          );
      await _snapshot.future.timeout(const Duration(seconds: 15));
    } on Object {
      _stop(const WorkToolFailure('无法读取 DSH 会话，请在原会话中检查进度。'));
    }
    if (!connected) throw _stopped ?? _unavailable;
  }

  static const _approval = '请到 DSH 中确认操作。';
  static const _question = '请到 DSH 中回答问题。';

  void _receive(DshExecutionEvent event) {
    if (_changes.isClosed || _stopped != null) return;
    if (!_binding.isLive) return _stop(_unavailable);
    switch (event) {
      case DshExecutionSnapshot():
        if (event.sessionId != sessionId ||
            !identical(event.source, _binding.port?.source)) {
          return _stop(_unavailable);
        }
        _history.clear();
        if (event.hasMore) {
          _history.add(
            const WorkToolLine(WorkToolSpeaker.notice, '更早的消息可在 DSH 中查看。'),
          );
        }
        _pending
          ..clear()
          ..addAll({
            for (final request in event.pendingApprovals)
              request.eventId: _approval,
            for (final request in event.pendingQuestions)
              request.eventId: _question,
          });
        _cursor = -1;
        for (final record in event.events) {
          if (record.seq <= event.cursor) _append(record);
        }
        _cursor = event.cursor;
        _running = event.running;
        _syncing = false;
        if (!_snapshot.isCompleted) _snapshot.complete();
      case DshExecutionMessage():
        if (event.sessionId != sessionId ||
            !identical(event.source, _binding.port?.source)) {
          return _stop(_unavailable);
        }
        _append(event.event);
      case DshExecutionTurnStarted():
        if (event.seq <= _cursor) return;
        _cursor = event.seq;
        _running = true;
      case DshExecutionTurnEnded():
        if (event.seq <= _cursor) return;
        _cursor = event.seq;
        _running = false;
        _end(event.reason);
      case DshExecutionStatus():
        _running = event.running;
      case DshExecutionApproval():
        _pending[event.request.eventId] = _approval;
      case DshExecutionQuestion():
        _pending[event.request.eventId] = _question;
      case DshExecutionRequestClosed():
        _pending.remove(event.eventId);
      case DshExecutionFailure():
        final sessionError = event.code == 'session-error';
        if (sessionError) _running = false;
        _history.add(
          WorkToolLine(
            WorkToolSpeaker.failure,
            sessionError ? 'DSH 报告会话出错，请检查执行结果。' : '请在 DSH 中核对待处理的请求。',
          ),
        );
      case DshExecutionDisconnected():
        if (event.reason != 'snapshot-required') return _stop(_unavailable);
        _syncing = true;
        _pending.clear();
    }
    _changes.add(null);
  }

  // Message.text 只含可见正文。过滤注入上下文、压缩替换帧、推理及工具参数。
  void _append(SessionLogEvent record) {
    if (record.seq <= _cursor || record.isSurfaceReplacement) return;
    _cursor = record.seq;
    switch (record) {
      case UserMessageEvent() when record.isHumanPrompt:
        final id = record.requestId;
        if (id != null) _submitted.add(id);
        _message(WorkToolSpeaker.user, record.message.text);
      case AssistantMessageEvent():
        _message(WorkToolSpeaker.assistant, record.message.text);
      case TurnEndedEvent():
        _end(record.reason.kind);
      default:
        break;
    }
  }

  void _message(WorkToolSpeaker speaker, String value) {
    if (value.trim().isNotEmpty) _history.add(WorkToolLine(speaker, value));
  }

  void _end(String reason) {
    if (reason == 'completed' || reason == 'forked') return;
    if (reason == 'aborted' || reason == 'interrupted') {
      _history.add(const WorkToolLine(WorkToolSpeaker.notice, '本轮已中断。'));
      return;
    }
    _history.add(
      WorkToolLine(WorkToolSpeaker.failure, switch (reason) {
        'blocked' => '本轮执行受阻，请在 DSH 中检查。',
        'error' => '本轮执行出错。',
        'max-tokens' => '本轮已达到长度上限。',
        _ => '无法确认本轮执行结果。',
      }),
    );
  }

  static WorkToolFailure _failure(Object error, String fallback) {
    if (error is WorkToolFailure) return error;
    if (error is! DshExecutionException) return WorkToolFailure(fallback);
    return switch (error.code) {
      'invalid-prompt' => const WorkToolFailure('消息为空或过长，请修改后发送。'),
      'invalid-request' => const WorkToolFailure('无法识别这次操作，请重新发起。'),
      'workspace-unavailable' ||
      'session-out-of-scope' => const WorkToolFailure('当前工作区或会话不可用，请重新选择。'),
      'session/writer-held' ||
      'writer-unavailable' ||
      'resume-in-progress' => const WorkToolFailure('所选会话暂时无法恢复，请在 DSH 中检查。'),
      'read-only' ||
      'authorization-revoked' ||
      'authorization-expired' ||
      'service-unavailable' ||
      'closed' ||
      'unauthorized' => _unavailable,
      _ => WorkToolFailure(fallback),
    };
  }

  void _stop(WorkToolFailure failure) {
    if (_changes.isClosed || _stopped != null) return;
    _stopped = failure;
    _submitted.clear();
    _history.clear();
    _pending.clear();
    _binding.revoke();
    if (!_snapshot.isCompleted) _snapshot.complete();
    _changes.add(null);
  }

  @override
  Future<void> close() async {
    if (_changes.isClosed) return;
    final closed = _changes.close();
    _binding.revoke();
    _history.clear();
    _pending.clear();
    _submitted.clear();
    if (!_snapshot.isCompleted) _snapshot.complete();
    await _followEvents?.cancel();
    await closed;
  }
}
