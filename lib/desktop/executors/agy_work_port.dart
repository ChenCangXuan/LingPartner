import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';
import 'acp_execution_service.dart';
import 'execution_view_contract.dart';
import 'work_tool_port.dart';

part 'agy_work_port_history.dart';

/// 一条已审阅的工作绑定独占一条 ACP 连接。调用方负责核实账号、程序与恢复来源，
/// 切换绑定时调用 close。目录登记本身不授予执行权限。
final class AgyWorkPort implements WorkToolPort {
  AgyWorkPort._(this._service, this._scope) {
    // loadSession 在返回前就会发出历史消息，必须先订阅。
    _subscription = _service.events.listen(_receive);
  }

  static Future<AgyWorkPort> open({
    required DesktopWorkspaceGrantRecord root,
    required String executable,
    required bool Function() isCurrent,
    String? resume,
  }) => _open(
    _Scope(root, isCurrent, FileSystemWorkspaceBackend().inspectRoot),
    () => AcpExecutionService.launch(
      executable: executable,
      workspace: root.path,
    ),
    resume,
  );

  /// 只接入模拟字节流。与生产入口共用握手之后的全部逻辑。
  @visibleForTesting
  static Future<AgyWorkPort> openForTesting({
    required DesktopWorkspaceGrantRecord root,
    required bool Function() isCurrent,
    required Future<WorkspaceRootInspection> Function(String) inspectRoot,
    required AcpTransport Function() transport,
    String? resume,
  }) => _open(
    _Scope(root, isCurrent, inspectRoot),
    () => AcpExecutionService.connect(
      transport: transport(),
      workspace: root.path,
    ),
    resume,
  );

  static Future<AgyWorkPort> _open(
    _Scope scope,
    Future<AcpExecutionService> Function() launch,
    String? resume,
  ) async {
    await scope.verify();
    if (!scope.current) throw _expired;
    AgyWorkPort? port;
    try {
      final service = await launch();
      port = AgyWorkPort._(service, scope);
      await scope.verify();
      port._requireConnected();
      if (resume == null) {
        await service.newSession();
      } else {
        // 由握手能力决定 load / resume，失败时保留原绑定。
        await service.loadSession(resume);
        // 异步广播可能仍在逐条投递同一批历史，先让它们进入首屏快照。
        await Future<void>.delayed(Duration.zero);
      }
      await scope.verify();
      port._requireConnected();
      return port;
    } on Object catch (error) {
      await port?.close();
      throw _failure(error);
    }
  }

  final AcpExecutionService _service;
  final _Scope _scope;
  final _history = _History();
  final _changes = StreamController<void>.broadcast();
  late final StreamSubscription<AcpEvent> _subscription;
  final _submitted = <String>{};
  bool _checkingSend = false;
  String? _turn;
  bool _stopping = false;
  Future<void>? _closing;

  @override
  String get sessionId => _service.sessionId!;

  bool get _current {
    if (_closing != null) return false;
    if (_scope.current) return true;
    // 撤权立即隐藏内容。调用方后续 await close() 仍能收到清理错误。
    close().ignore();
    return false;
  }

  @override
  bool get connected => _current && !_service.isClosed;

  @override
  bool get running => connected && _turn != null;

  bool get _acceptingActions =>
      running && !_stopping && _turn == _service.activeTurn;

  @override
  bool get canInterrupt => _acceptingActions;

  @override
  Stream<void> get changes => _changes.stream;

  @override
  List<WorkToolLine> get lines => _current ? _history.lines : const [];

  @override
  List<WorkToolAsk> get requests {
    if (!_acceptingActions) return const [];
    return List.unmodifiable([
      for (final permission in _service.pendingPermissions)
        if (permission.turnId == _turn) _ask(permission),
    ]);
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  void _receive(AcpEvent event) {
    if (!_current || event.sessionId != _service.sessionId) return;
    if (event.kind == TimelineKind.status) {
      _turn = null;
      _history.failure(_failure(_service.failure).message);
    } else {
      if (!event.replay && (event.turnId == null || event.turnId != _turn)) {
        return;
      }
      _history.add(event);
      if (event.kind == TimelineKind.turn && !event.replay) {
        _turn = null;
        _stopping = false;
      }
    }
    _notify();
  }

  void _requireConnected() {
    if (!connected) throw _failure(_service.failure ?? _expired);
  }

  // 目录探测异步完成，调用处在提交动作前同步核对当前绑定和连接。
  Future<void> _verify() async {
    _requireConnected();
    try {
      await _scope.verify();
    } on WorkToolFailure {
      await close();
      rethrow;
    }
  }

  @override
  Future<void> send(String text, {required String operationId}) async {
    _requireConnected();
    final key = operationId.trim();
    if (key.isEmpty) throw const WorkToolFailure('缺少本次发送的标识。');
    if (_submitted.contains(key)) {
      throw const WorkToolFailure('这条消息已经提交，请勿重复发送。');
    }
    if (_checkingSend || running) throw _busy;
    _checkingSend = true;
    try {
      await _verify();
      _requireConnected();
      final result = _service.sendPrompt(text);
      final turn = _service.activeTurn;
      if (turn == null) {
        // 输入检查未通过时没有对应回合，由调用处接收明确拒绝。
        await result;
        throw const WorkToolFailure('工具未接收这条消息。');
      }
      _submitted.add(key);
      _turn = turn;
      _history.user(text);
      _notify();
      // 此处只提交。回合结束和断流都由 events 报告，等待结果会阻塞审批与中断。
      result.ignore();
    } on Object catch (error) {
      throw _failure(error);
    } finally {
      _checkingSend = false;
    }
  }

  @override
  Future<void> interrupt() async {
    if (!canInterrupt) throw const WorkToolFailure('当前没有可中断的回复。');
    final turn = _turn!;
    _stopping = true;
    _notify();
    try {
      await _verify();
      _requireConnected();
      await _service.interrupt(turn);
      // 收到原回合的停止原因前保留 running。
    } on Object catch (error) {
      if (_turn == turn) {
        _stopping = false;
        _notify();
      }
      throw _failure(error);
    }
  }

  @override
  Future<void> answer(
    String requestId, {
    String? optionId,
    String? text,
  }) async {
    if (text != null || optionId == null) {
      throw const WorkToolFailure('请从本次权限请求中选择一项。');
    }
    if (!_acceptingActions) throw _expiredRequest;
    await _verify();
    if (!_acceptingActions) throw _expiredRequest;
    try {
      // 服务按连接生成 requestRef，并在实际写入前再次检查撤销和回合归属。
      await _service.answerPermission(requestId, optionId: optionId);
    } on Object catch (error) {
      throw _failure(error);
    }
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _turn = null;
    _history.clear();
    _submitted.clear();
    _notify();
    unawaited(_changes.close());
    try {
      await Future.wait<void>([_subscription.cancel(), _service.close()]);
    } on Object {
      throw _cleanup;
    }
  }
}

final class _Scope {
  _Scope(this.root, this.isCurrent, this.inspect);
  final DesktopWorkspaceGrantRecord root;
  final bool Function() isCurrent;
  final Future<WorkspaceRootInspection> Function(String) inspect;

  bool get current {
    try {
      return isCurrent();
    } on Object {
      return false;
    }
  }

  Future<void> verify() async {
    if (!current) throw _expired;
    try {
      final identity = await inspect(root.path);
      if (root.rootId != workspaceRootIdForIdentity(root.identityDigest) ||
          identity.identityDigest != root.identityDigest ||
          normalizeWorkspaceRootPathForBinding(identity.canonicalPath) !=
              normalizeWorkspaceRootPathForBinding(root.path)) {
        throw _folder;
      }
    } on Object {
      throw _folder;
    }
  }
}

const _expired = WorkToolFailure('工作会话已失效，请重新连接。');
const _expiredRequest = WorkToolFailure('这次请求已失效，请查看最新请求。');
const _folder = WorkToolFailure('无法核实原工作目录，请重新选择并确认。');
const _busy = WorkToolFailure('上一条消息仍在处理，请稍后再发送。');
const _cleanup = WorkToolFailure('无法确认工具已退出，请检查后再连接。');

WorkToolFailure _failure(Object? error) {
  if (error is WorkToolFailure) return error;
  if (error is! AcpFailure) return const WorkToolFailure('工具连接异常，请检查后再试。');
  return switch (error.code) {
    'invalid-workspace' => _folder,
    'expired' => _expiredRequest,
    'busy' => _busy,
    'cleanup-failed' => _cleanup,
    'closed' => _expired,
    'invalid-prompt' => const WorkToolFailure('消息为空或过长，请修改后再发送。'),
    'option-not-offered' => const WorkToolFailure('该选项不在本次权限请求中。'),
    'auth-required' => const WorkToolFailure('请先在工具中登录，再重新连接。'),
    'untrusted-executable' ||
    'launch-failed' => const WorkToolFailure('无法启动已选的程序，请检查安装位置。'),
    'platform-unsupported' ||
    'unsupported-agent' => const WorkToolFailure('当前环境或工具版本不支持这项连接。'),
    'unverified-permission-mode' => const WorkToolFailure(
      '无法确认工具会逐次询问权限，已停止连接。',
    ),
    'load-unsupported' => const WorkToolFailure('此版本的工具不支持恢复原会话。'),
    'invalid-session' ||
    'session-mismatch' ||
    'history-limit' => const WorkToolFailure('无法核实会话或读取完整历史，已停止连接。'),
    'idle-timeout' => const WorkToolFailure('会话长时间未使用，已断开连接。'),
    _ when error.indeterminate => const WorkToolFailure(
      '工具连接中断，执行结果未知。请核实后再决定是否重试。',
    ),
    _ => const WorkToolFailure('工具未能处理请求，请检查后再试。'),
  };
}
