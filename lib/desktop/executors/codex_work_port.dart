import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../worker/execution_access_policy.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';
import 'codex_app_server_client.dart';
import 'codex_app_server_process.dart';
import 'codex_execution_service.dart';
import 'codex_protocol.dart';
import 'codex_readonly_session.dart';
import 'desktop_local_conversation_contract.dart';
import 'work_tool_port.dart';

part 'codex_windows_install.dart';
part 'codex_work_port_messages.dart';
part 'codex_work_port_requests.dart';

/// 一次交办独占一个受管连接，只控制经该连接新建或恢复的线程。
final class CodexWorkPort implements WorkToolPort, WorkToolOutputs {
  CodexWorkPort._(
    this._service,
    this.sessionId,
    this._writable,
    this._modelLocked,
  );

  /// 仅查询这次目录授权下可用的模型和推理档位，不创建或读取会话。
  static Future<List<({String model, List<String> efforts})>> choices({
    required DesktopWorkspaceGrantRecord root,
    required String accountId,
    required bool Function() isCurrent,
  }) => _choices(root, accountId, isCurrent, null);

  @visibleForTesting
  static Future<List<({String model, List<String> efforts})>>
  choicesForTesting({
    required CodexAppServerProcess process,
    required DesktopWorkspaceGrantRecord root,
    required String accountId,
    required bool Function() isCurrent,
  }) => _choices(root, accountId, isCurrent, process);

  static Future<List<({String model, List<String> efforts})>> _choices(
    DesktopWorkspaceGrantRecord root,
    String accountId,
    bool Function() isCurrent,
    CodexAppServerProcess? fixture,
  ) async {
    try {
      final service = await _connect(
        root,
        false,
        accountId,
        isCurrent,
        fixture,
      );
      try {
        return await service.listModels();
      } finally {
        await service.close();
      }
    } on Object catch (error) {
      throw _failure(error);
    }
  }

  /// 指定模型与档位仅用于新建临时、隔离的只读会话。追问须保留当前连接。
  /// 后台已向本人展示并确认本次目录、权限、外部工具和审批方式。
  /// 无论新建或恢复，先交还会话供后台绑定，首条消息只由 send 发出。
  /// [expectedOrigin] 仅用于只读恢复已核实的本机外部会话，固定原模型和提供方。
  static Future<CodexWorkPort> open({
    required DesktopWorkspaceGrantRecord root,
    required bool writable,
    required String accountId,
    required bool Function() isCurrent,
    String? resume,
    bool requireAccount = false,
    String? expectedAccount,
    String? model,
    String? effort,
    ({String model, String provider})? expectedOrigin,
  }) => _open(
    root,
    writable,
    accountId,
    isCurrent,
    resume,
    model,
    effort,
    requireAccount: requireAccount,
    expectedAccount: expectedAccount,
    expectedOrigin: expectedOrigin,
  );

  @visibleForTesting
  static Future<CodexWorkPort> openForTesting({
    required CodexAppServerProcess process,
    required DesktopWorkspaceGrantRecord root,
    required bool writable,
    required String accountId,
    required bool Function() isCurrent,
    String? resume,
    String? model,
    String? effort,
    ({String model, String provider})? expectedOrigin,
  }) => _open(
    root,
    writable,
    accountId,
    isCurrent,
    resume,
    model,
    effort,
    expectedOrigin: expectedOrigin,
    fixture: process,
  );

  static Future<CodexExecutionService> _connect(
    DesktopWorkspaceGrantRecord root,
    bool writable,
    String accountId,
    bool Function() isCurrent,
    CodexAppServerProcess? fixture, {
    String? model,
    String? effort,
    ({String model, String provider})? expectedOrigin,
  }) {
    final grant = CodexWorkspaceAuthorization(
      root: root,
      access: ExecutionAccessGrant(
        mode: writable ? ExecutionAccessMode.full : ExecutionAccessMode.read,
      ),
      accountId: accountId,
      initialReviewConfirmed: true,
      isCurrent: isCurrent,
      model: model,
      effort: effort,
      expectedOrigin: expectedOrigin,
    );
    return fixture == null
        ? _launch(grant)
        : CodexExecutionService.attach(
            fixture,
            workspace: root.path,
            authorization: grant,
            requestTimeout: const Duration(seconds: 2),
          );
  }

  static Future<CodexWorkPort> _open(
    DesktopWorkspaceGrantRecord root,
    bool writable,
    String accountId,
    bool Function() isCurrent,
    String? resume,
    String? model,
    String? effort, {
    ({String model, String provider})? expectedOrigin,
    CodexAppServerProcess? fixture,
    bool requireAccount = false,
    String? expectedAccount,
  }) async {
    CodexExecutionService? service;
    try {
      final origin = expectedOrigin;
      if (origin != null &&
          (resume == null ||
              resume.trim().isEmpty ||
              resume.trim() != resume ||
              resume.length > 256 ||
              writable ||
              model != null ||
              effort != null ||
              !_validOriginText(origin.model) ||
              !_validOriginText(origin.provider))) {
        await fixture?.close();
        throw const CodexAppServerFailure('external-readonly-only');
      }
      if ((model != null || effort != null) &&
          (writable || resume != null || model == null || effort == null)) {
        await fixture?.close();
        throw const CodexAppServerFailure('isolated-new-only');
      }
      service = await _connect(
        root,
        writable,
        accountId,
        isCurrent,
        fixture,
        model: model,
        effort: effort,
        expectedOrigin: origin,
      );
      if (requireAccount) {
        final binding = await service.readAccountBinding();
        if (binding == null ||
            (expectedAccount != null && binding != expectedAccount)) {
          throw const WorkToolFailure('无法核对原 Codex 账号，请在电脑上检查登录状态。');
        }
      }
      final id = resume == null
          ? await service.startThread()
          : await _resume(
              service,
              resume,
              expectedOrigin: origin,
              workspace: root.path,
            );
      final port = CodexWorkPort._(
        service,
        id,
        writable,
        model != null || origin != null,
      );
      if (resume != null) {
        final detail = await service.readThread(id, includeTurns: true);
        if (origin != null) {
          _checkOriginThread(
            detail.thread,
            id: id,
            workspace: root.path,
            origin: origin,
            requireIdle: true,
          );
        }
        port._history.restore(detail.thread, visibleOnly: origin != null);
      }
      if (!port.connected) {
        throw const WorkToolFailure('Codex 连接或授权已失效，请重新核对会话。');
      }
      port._subscriptions.add(
        service.watchThread(id).listen(port._onFact, onDone: port._lost),
      );
      port._subscriptions.add(
        service.serverRequests.listen((_) {
          if (port._syncRequests()) port._notify();
        }),
      );
      port._syncRequests();
      return port;
    } on Object catch (error) {
      await service?.close();
      throw _failure(error);
    }
  }

  static Future<CodexExecutionService> _launch(
    CodexWorkspaceAuthorization grant,
  ) async {
    if (!grant.isCurrent() || grant.accountId.trim().isEmpty) {
      throw const WorkToolFailure('本次授权已失效，请重新确认。');
    }
    final verified = await verifiedProgram(grant.root);
    final home = Platform.environment['LINGPARTNER_CODEX_HOME'];
    return CodexExecutionService.launch(
      executable: verified,
      workspace: grant.root.path,
      authorization: grant,
      environment: home == null || home.trim().isEmpty
          ? null
          : {'CODEX_HOME': home},
    );
  }

  static Future<CodexTrustedExecutable> verifiedProgram(
    DesktopWorkspaceGrantRecord? root,
  ) async {
    const missing = WorkToolFailure('未找到可信的 Codex 程序，请检查本机安装。');
    if (!Platform.isWindows ||
        Platform.resolvedExecutable.toLowerCase().contains('flutter_tester')) {
      throw missing;
    }
    final env = Platform.environment;
    // 只允许受管位置和已有安装目录，不把系统搜索路径交给定位器。
    final managed = env['LINGPARTNER_CODEX_PATH'];
    final found = CodexExecutableLocator(
      explicitPath: managed ?? _packagedCodex(),
      environment: {if (managed == null) 'LOCALAPPDATA': ?env['LOCALAPPDATA']},
    ).resolve();
    if (found == null) throw missing;
    final path = await File(found.path).resolveSymbolicLinks();
    final verified = CodexTrustedExecutable.tryCreate(path);
    if (verified == null ||
        !p.equals(found.path, path) ||
        !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) ||
        (root != null && p.isWithin(root.path, path))) {
      throw missing;
    }
    return verified;
  }

  static Future<String> _resume(
    CodexExecutionService service,
    String id, {
    ({String model, String provider})? expectedOrigin,
    String? workspace,
  }) async {
    String? cursor;
    final seen = <String>{};
    if (id.trim().isNotEmpty && id.length <= 256) {
      do {
        final page = await service.listThreads(cursor: cursor);
        final matches = page.threads
            .where((row) => row['id'] == id)
            .toList(growable: false);
        if (matches.isNotEmpty) {
          if (expectedOrigin != null) {
            if (matches.length != 1 || workspace == null) {
              throw const CodexAppServerFailure('origin-mismatch');
            }
            _checkOriginThread(
              matches.single,
              id: id,
              workspace: workspace,
              origin: expectedOrigin,
            );
            return service.resumeThreadFromListing(id, matches.single);
          }
          return service.resumeThread(id);
        }
        cursor = page.nextCursor;
      } while (cursor != null && seen.add(cursor));
    }
    throw const WorkToolFailure('当前工作区找不到原来的 Codex 会话，请核对交办。');
  }

  final CodexExecutionService _service;
  final bool _writable;
  final bool _modelLocked;
  final _history = _Transcript();
  final _changes = StreamController<void>.broadcast();
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _sent = <String, String>{};
  final _pending = <CodexServerRequest, _Prompt?>{};
  final _early = <CodexReadOnlyFact>[];
  Future<void>? _closing;
  bool _sending = false;
  bool _stopping = false;
  String? _turn;
  String? _lastOperation;
  String? _completedAnswer;
  bool _recovering = false;
  bool _turnFailed = false;

  String? get confirmedModel => _service.confirmedSettings(sessionId)?.model;
  String? get confirmedEffort => _service.confirmedSettings(sessionId)?.effort;

  /// 发送前重新核对登录账号。两次都无法识别也不能视为同一账号。
  Future<String?> accountBinding() async {
    if (!connected) return null;
    try {
      final binding = await _service.readAccountBinding();
      return connected ? binding : null;
    } on CodexAppServerFailure {
      return null;
    }
  }

  /// 只有最近一次发送的成功回合才可交付。展示中的增量与旧历史不作依据。
  String? get completedAnswer =>
      connected && !running ? _completedAnswer : null;

  @override
  final String sessionId;
  @override
  bool get connected =>
      _closing == null && _service.canControlThread(sessionId);
  @override
  bool get running => connected && (_sending || _turn != null);
  @override
  bool get canInterrupt =>
      connected && _turn != null && !_stopping && !_recovering;
  @override
  Stream<void> get changes => _changes.stream;
  @override
  Set<String> get changedFiles => Set.unmodifiable(_history.written);
  @override
  List<WorkToolLine> get lines => List.unmodifiable(_history.lines);
  @override
  List<WorkToolAsk> get requests => !connected
      ? const []
      : List.unmodifiable([
          for (final prompt in _pending.values)
            if (prompt != null) ...prompt.remaining,
        ]);

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  void _requireConnected() {
    if (!connected) {
      _lost();
      throw const WorkToolFailure('Codex 连接或授权已失效，请重新核对会话。');
    }
  }

  @override
  Future<void> send(String text, {required String operationId}) async {
    _requireConnected();
    final previous = _sent[operationId];
    if (previous != text || operationId != _lastOperation) {
      _completedAnswer = null;
    }
    if (previous != null) {
      if (previous == text) return;
      throw const WorkToolFailure('这次发送的内容已变更，请核对原消息。');
    }
    if (running || _stopping) {
      throw const WorkToolFailure('请等当前回合结束后再发送。');
    }
    _lastOperation = operationId;
    _turnFailed = false;
    _sending = true;
    _notify();
    try {
      final id = await _service.startTurn(
        sessionId,
        text,
        actionId: operationId,
      );
      _requireConnected();
      _sent[operationId] = text;
      _turn = id;
      _history.begin(id, text);
      // 通知可能早于发送回执。拿到真实回合号后才展示同一回合的内容。
      _sending = false;
      for (final fact in _early.toList(growable: false)) {
        if (fact.turnId == _turn) _apply(fact);
      }
      _requireConnected();
      _syncRequests();
      if (_turn == id &&
          _service.hasTerminalReceipt(operationId, sessionId, id)) {
        unawaited(_checkReceipt(operationId, id));
      }
    } on Object catch (error) {
      throw _onError(error);
    } finally {
      _early.clear();
      _sending = false;
      _notify();
    }
  }

  @override
  Future<void> interrupt() async {
    _requireConnected();
    final id = _turn;
    if (id == null || !canInterrupt) {
      throw const WorkToolFailure('当前没有可以停止的回合。');
    }
    _stopping = true;
    _notify();
    try {
      final ended = await _service.interruptTurn(sessionId, id);
      _requireConnected();
      if (_turn != id) return;
      if (!ended) throw const WorkToolFailure('尚未确认本轮已结束，请等待 Codex 回报。');
      // 回读只能证明结束，不能推断是中断还是自然完成。
      _finish(null);
    } on Object catch (error) {
      throw _onError(error);
    } finally {
      _stopping = false;
      _notify();
    }
  }

  @override
  Future<void> answer(
    String requestId, {
    String? optionId,
    String? text,
  }) async {
    _requireConnected();
    if (_syncRequests()) _notify();
    final prompt = _pending.values
        .whereType<_Prompt>()
        .where((p) => p.has(requestId))
        .firstOrNull;
    if (prompt == null || prompt.busy || _stopping) {
      throw const WorkToolFailure('这项请求已变更或正在处理，请核对当前问题。');
    }
    try {
      await prompt.answer(_service, requestId, optionId, text);
      _requireConnected();
    } on Object catch (error) {
      throw _onError(error);
    } finally {
      _syncRequests();
      _notify();
    }
  }

  bool _syncRequests() {
    final before = _pending.length;
    final active = connected && _turn != null
        ? _service.openServerRequests
              .where(
                (r) =>
                    r.params['threadId'] == sessionId &&
                    r.params['turnId'] == _turn,
              )
              .toSet()
        : const <CodexServerRequest>{};
    _pending.removeWhere((r, _) => !active.contains(r));
    var changed = before != _pending.length;
    for (final request in active) {
      if (_pending.containsKey(request)) continue;
      changed = true;
      final prompt = _Prompt.parse(request, _service.workspace, _writable);
      _pending[request] = prompt;
      if (prompt == null) {
        _history.failure('这项请求无法在这里安全处理，请在 Codex 中核对或停止本轮。');
      }
    }
    return changed;
  }

  WorkToolFailure _onError(Object error) {
    final failure = _failure(error);
    if (!connected ||
        error is CodexAppServerFailure &&
            (error.indeterminate || error.code.startsWith('workspace-'))) {
      if (_closing == null) {
        _history.failure(failure.message);
        unawaited(close());
      }
    }
    return failure;
  }

  void _lost() {
    if (_closing != null) return;
    _history.failure('Codex 连接或授权已失效，请核对原会话中的执行结果。');
    unawaited(close());
  }

  @override
  Future<void> close() => _closing ??= _dispose();

  Future<void> _dispose() async {
    _turn = null;
    _pending.clear();
    _early.clear();
    _sent.clear();
    _completedAnswer = null;
    _notify();
    try {
      for (final sub in _subscriptions) {
        await sub.cancel();
      }
      await _service.close();
    } on Object {
      _history.failure('未能确认 Codex 已退出，请检查原会话。');
      _notify();
    } finally {
      unawaited(_changes.close());
    }
  }
}

WorkToolFailure _failure(Object error) {
  if (error is WorkToolFailure) return error;
  if (error is CodexAppServerFailure) {
    if (error.indeterminate) {
      return const WorkToolFailure('暂时无法确认操作结果，请在原会话中核对，避免重复提交。');
    }
    return WorkToolFailure(switch (error.code) {
      'authorization-required' || 'authorization-revoked' => '本次授权已失效，请重新确认。',
      'workspace-required' ||
      'workspace-unavailable' ||
      'workspace-identity-changed' ||
      'workspace-mismatch' => '无法核实已授权的工作区，请重新选择目录。',
      'read-only-workspace' =>
        'Codex 只允许读取这个目录，尚未发送。可以改选只读，或先在 Codex 中设置工作区写入。',
      'isolated-new-only' => '指定模型和推理档位时，只能新建只读临时会话。',
      'external-readonly-only' => '接续本机外部会话只能只读恢复原会话，不能新建、写入或另选模型。',
      'isolation-unconfirmed' => '无法确认 Codex 已隔离工具和外部指令，已停止连接。',
      'model-unavailable' => '当前 Codex 不提供所选模型或推理档位，请重新选择。',
      'model-mismatch' => 'Codex 实际使用的模型、提供方或推理档位不符，已停止连接。',
      'origin-mismatch' => '原会话的来源或可见状态与已确认的不一致，已停止连接。',
      'thread-mismatch' => '无法确认原会话身份，已停止连接。',
      'execution-policy-mismatch' => 'Codex 的实际权限与本次授权不符，已停止连接。',
      'thread-not-idle' => '原会话仍在运行或状态不明，请先核对。',
      'invalid-action' || 'empty-prompt' || 'line-too-long' => '请检查消息是否为空或过长。',
      'request-not-pending' => '这项请求已经处理或失效。',
      'invalid-answer' ||
      'invalid-decision' ||
      'decision-unavailable' => '请核对可选项和回答内容。',
      'read-only' || 'approval-out-of-scope' => '这项操作超出了本次工作区授权。',
      _ => 'Codex 未能执行本次操作，请检查连接和会话状态。',
    });
  }
  return const WorkToolFailure('暂时无法使用 Codex，请检查安装、授权和会话状态。');
}

bool _validOriginText(String value) =>
    value.isNotEmpty &&
    value.trim() == value &&
    value.length <= 256 &&
    !value.contains(RegExp(r'[\x00-\x1f\x7f]'));

bool _sameOriginWorkspace(Object? path, String workspace) =>
    path is String &&
    path.trim() == path &&
    normalizeWorkspaceRootPathForBinding(path) ==
        normalizeWorkspaceRootPathForBinding(workspace);

void _checkOriginThread(
  CodexObject thread, {
  required String id,
  required String workspace,
  required ({String model, String provider}) origin,
  bool requireIdle = false,
}) {
  if (thread['id'] != id) {
    throw const CodexAppServerFailure('thread-mismatch');
  }
  if (!_sameOriginWorkspace(thread['cwd'], workspace)) {
    throw const CodexAppServerFailure('workspace-mismatch');
  }
  final source = thread['source'];
  if (source is! String ||
      !canReadCodexConversation(thread) ||
      thread['parentThreadId'] != null ||
      thread['ancestorThreadId'] != null ||
      thread['archived'] == true ||
      thread['isSubagent'] == true ||
      thread['ephemeral'] == true) {
    throw const CodexAppServerFailure('origin-mismatch');
  }
  if (thread['model'] != origin.model ||
      thread['modelProvider'] != origin.provider) {
    throw const CodexAppServerFailure('model-mismatch');
  }
  if (requireIdle) {
    final status = thread['status'];
    final type = status is String
        ? status
        : CodexProtocol.object(status)?['type'];
    if (type != 'idle') {
      throw const CodexAppServerFailure('thread-not-idle');
    }
  }
}
