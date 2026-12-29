/// Codex App Server 的可写执行边界。
///
/// 只在受管子进程上工作：拉起本机已核实的 Codex CLI，按 NDJSON 双向 RPC
/// 发起线程与回合、插话、终止和应答服务端请求，并为每个动作保留
/// `actionId -> 线程/回合` 登记，供断线后查回执时区分「已确认」「明确不存在」
/// 与「结果未知」。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../worker/execution_access_policy.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';
import 'codex_app_server_client.dart';
import 'codex_app_server_process.dart';
import 'codex_protocol.dart';
import 'codex_readonly_session.dart';
import 'desktop_local_conversation_contract.dart';

part 'codex_execution_actions.dart';
part 'codex_execution_requests.dart';
part 'codex_models.dart';
part 'codex_local_conversation.dart';
part 'codex_workspace_authorization.dart';

/// 一个 Codex App Server 进程与它的全部线程。
///
/// 视图适配器只依赖 [CodexReadSource]；写操作只能经由本服务，并且必须带
/// 稳定的 `actionId`，重复提交同一动作不会再次发出请求。
final class CodexExecutionService implements CodexReadSource {
  CodexExecutionService._(
    this._client,
    this._connectionId,
    this.workspace,
    this._authorization,
    this._preauthorized,
  );

  static const defaultSourceId = 'codex-app-server';
  static const defaultAccountId = 'local-desktop';
  static const _terminalTurnStatuses = <String>{
    'completed',
    'interrupted',
    'failed',
  };

  final CodexAppServerClient _client;
  final String _connectionId;
  final String workspace;
  final CodexWorkspaceAuthorization? _authorization;
  // 兼容外部已核准进程的原有会话。生产 launch 不继承此权限。
  final bool _preauthorized;
  final _opened = <String>{};
  final _settings = <String, ({String? model, String? effort})>{};
  final _deferred = <CodexServerRequest>{};
  final _sending = <String>{};
  final _active = <String, String>{};
  final _ended = <(String, String)>{};
  final _requests = StreamController<CodexServerRequest>.broadcast();
  bool _opening = false;
  bool _revoked = false;

  final _threads = <String>{};
  final _actions = <String, CodexActionRecord>{};
  final _facts = StreamController<CodexReadOnlyFact>.broadcast();
  final _subscriptions = <StreamSubscription<Object?>>[];
  bool _closed = false;

  @override
  String get sourceId => _authorization?.sourceId ?? defaultSourceId;

  @override
  String get accountId => _authorization?.accountId ?? defaultAccountId;

  @override
  bool get isReady {
    if (_closed || _revoked) return false;
    if (_authorization?._current == false) _revoked = true;
    return !_revoked && _client.isReady;
  }

  @override
  String get connectionId => _connectionId;

  @override
  bool get hasFactObserver => isReady;

  @override
  Set<String> get readCapabilities => const <String>{
    'thread/list',
    'thread/read',
    'thread/turns/list',
  };

  @override
  String? get codexVersion => _client.version;

  Stream<CodexReadOnlyFact> get facts => _facts.stream;
  Stream<CodexServerRequest> get serverRequests => _requests.stream;
  List<CodexAppServerAnomaly> get anomalies => _client.anomalies;
  Set<String> get threadIds => Set<String>.unmodifiable(_threads);

  @override
  bool isThreadAuthorized(String threadId) =>
      isReady && _threads.contains(threadId);

  bool canControlThread(String threadId) =>
      isThreadAuthorized(threadId) &&
      (_preauthorized || _opened.contains(threadId));

  Stream<CodexReadOnlyFact> watchThread(String threadId) {
    _requireThread(threadId);
    return facts.where((fact) => fact.threadId == threadId);
  }

  /// 拉起受管进程并完成握手。找不到可信可执行文件时由调用方决定如何呈现。
  static Future<CodexExecutionService> launch({
    required CodexTrustedExecutable executable,
    required String workspace,
    CodexWorkspaceAuthorization? authorization,
    Map<String, String>? environment,
    List<String> arguments = const <String>['app-server'],
    Duration requestTimeout = const Duration(seconds: 30),
  }) async {
    if (authorization != null) {
      if (arguments.length != 1 || arguments.first != 'app-server') {
        throw const CodexAppServerFailure('unsupported-launch-arguments');
      }
      await authorization._check(workspace);
    }
    final process = await CodexAppServerProcess.start(
      executable: executable,
      workspace: workspace,
      arguments: authorization == null ? arguments : const ['app-server'],
      environment: environment,
    );
    return _connect(process, workspace, authorization, false, requestTimeout);
  }

  /// 列出本机已有会话和查看历史不继承进程的写入授权。
  static Future<CodexExecutionService> attachReadOnly(
    CodexAppServerProcess process, {
    required String workspace,
    Duration requestTimeout = const Duration(seconds: 30),
  }) => _connect(process, workspace, null, false, requestTimeout);

  /// 仅供受信调用方接管已经授权的进程或测试传输。旧调用方对原有会话的
  /// 控制由进程提供方核准；新建和恢复一律要求明确的工作区授权。
  static Future<CodexExecutionService> attach(
    CodexAppServerProcess process, {
    required String workspace,
    CodexWorkspaceAuthorization? authorization,
    Duration requestTimeout = const Duration(seconds: 30),
  }) => _connect(
    process,
    workspace,
    authorization,
    authorization == null,
    requestTimeout,
  );

  static Future<CodexExecutionService> _connect(
    CodexAppServerProcess process,
    String workspace,
    CodexWorkspaceAuthorization? authorization,
    bool preauthorized,
    Duration requestTimeout,
  ) async {
    final connectionId =
        'codex-${process.pid}-${DateTime.now().microsecondsSinceEpoch}';
    try {
      await authorization?._check(workspace);
      final client = await CodexAppServerClient.connect(
        process,
        requestTimeout: requestTimeout,
      );
      final service = CodexExecutionService._(
        client,
        connectionId,
        workspace,
        authorization,
        preauthorized,
      );
      if (!service.isReady) {
        await service.close();
        throw const CodexAppServerFailure('authorization-revoked');
      }
      service._listen();
      return service;
    } on Object {
      await process.close();
      rethrow;
    }
  }

  /// 生产默认启动：仅在桌面进程里查找本机已安装的 Codex CLI。
  ///
  /// 找不到可执行文件或启动失败时返回 null，由界面如实显示「未找到可用的
  /// Codex 程序」，绝不冒充已连接。测试宿主（flutter_tester）不启动子进程。
  static Future<CodexExecutionService?> tryLaunchDefault() async {
    if (!Platform.isWindows) {
      throw const CodexAppServerFailure('codex-trusted-launch-not-configured');
    }
    if (Platform.resolvedExecutable.toLowerCase().contains('flutter_tester')) {
      throw const CodexAppServerFailure('codex-trusted-launch-not-configured');
    }
    final executable = const CodexExecutableLocator().resolve();
    if (executable == null) return null;
    final workspace =
        Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
    try {
      return await launch(
        executable: executable,
        workspace: workspace,
        environment: _managedEnvironment(),
      );
    } on CodexAppServerFailure {
      return null;
    } on Object {
      return null;
    }
  }

  /// 只注入显式的受管配置，不修改也不写入用户自己的 Codex 配置目录。
  static Map<String, String>? _managedEnvironment() {
    final home = Platform.environment['LINGPARTNER_CODEX_HOME'];
    if (home == null || home.trim().isEmpty) return null;
    return <String, String>{'CODEX_HOME': home};
  }

  void _listen() {
    _subscriptions.add(
      _client.notifications.listen(
        _onNotification,
        onDone: () {
          if (!_facts.isClosed) unawaited(_facts.close());
          if (!_requests.isClosed) unawaited(_requests.close());
        },
      ),
    );
    _subscriptions.add(_client.serverRequests.listen(_onServerRequest));
  }

  List<CodexServerRequest> get openServerRequests =>
      List.unmodifiable(_client.openServerRequests.where(_requestCurrent));

  void _onNotification(CodexObject record) {
    if (!isReady) return;
    final method = record['method'];
    final params = CodexProtocol.object(record['params']);
    if (method is! String || params == null) return;
    final nested = _identity(CodexProtocol.object(params['thread'])?['id']);
    final threadId = _identity(params['threadId']) ?? nested;
    if (threadId == null ||
        !canControlThread(threadId) ||
        (params.containsKey('thread') && nested != threadId) ||
        (params.containsKey('threadId') && params['threadId'] != threadId)) {
      return;
    }
    final turn = CodexTurnFacts.read(params);
    final id = turn.turnId;
    if (params.containsKey('turnId') && params['turnId'] != id) return;
    if (method == 'model/rerouted') _settings.remove(threadId);
    if (method == 'turn/completed' && turn.terminal && id != null) {
      _finishTurn(threadId, id);
    }
    if (const {
      'thread/closed',
      'thread/deleted',
      'thread/archived',
      'thread/settings/updated',
    }.contains(method)) {
      _opened.remove(threadId);
      _active.remove(threadId);
      _client.forgetRequests(threadId);
    }
    if (method.startsWith('item/reasoning/') ||
        method.startsWith('rawResponse') ||
        CodexProtocol.object(params['item'])?['type'] == 'reasoning') {
      return;
    }
    _facts.add(
      CodexReadOnlyFact(
        sourceId: sourceId,
        accountId: accountId,
        connectionId: _connectionId,
        threadId: threadId,
        turnId: id,
        method: method,
        terminal: method == 'turn/completed' && turn.terminal,
        payload: params,
      ),
    );
  }

  Future<CodexThreadPage> listThreads({int limit = 100, String? cursor}) async {
    await _checkWorkspace();
    final grant = _authorization;
    final result = await _client.call('thread/list', <String, Object?>{
      'limit': limit,
      'sortKey': 'updated_at',
      'sortDirection': 'desc',
      'archived': false,
      'cursor': ?cursor,
      'cwd': ?grant?.root.path,
    });
    _requireReady();
    final data = result['data'];
    if (data is! List ||
        (result['nextCursor'] != null &&
            _identity(result['nextCursor']) == null)) {
      throw const CodexAppServerFailure('invalid-response');
    }
    final threads = <CodexObject>[];
    for (final value in data) {
      final thread = CodexProtocol.object(value);
      final id = _identity(thread?['id']);
      if (thread == null || id == null) continue;
      if (grant != null && !grant._candidate(thread)) continue;
      threads.add(thread);
      _threads.add(id);
    }
    return CodexThreadPage(
      threads: threads,
      nextCursor: _identity(result['nextCursor']),
    );
  }

  @override
  Future<CodexThreadDetail> readThread(
    String threadId, {
    bool includeTurns = false,
  }) async {
    _requireThread(threadId);
    if (includeTurns) _requireControl(threadId);
    await _checkWorkspace();
    final result = await _client.call('thread/read', <String, Object?>{
      'threadId': threadId,
      'includeTurns': includeTurns,
    });
    final thread = CodexProtocol.object(result['thread']);
    if (thread == null || _identity(thread['id']) != threadId) {
      throw const CodexAppServerFailure('thread-mismatch');
    }
    _requireThread(threadId);
    if (_authorization?._candidate(thread) == false) {
      _threads.remove(threadId);
      _opened.remove(threadId);
      _client.forgetRequests(threadId);
      throw const CodexAppServerFailure('workspace-mismatch');
    }
    return CodexThreadDetail(thread: thread);
  }

  @override
  Future<CodexTurnPage> listTurns(
    String threadId, {
    String? cursor,
    int limit = 50,
  }) => _turns(threadId, cursor: cursor, limit: limit, full: false);

  Future<CodexTurnPage> _turns(
    String threadId, {
    required String? cursor,
    required int limit,
    required bool full,
  }) async {
    _requireThread(threadId);
    await _checkWorkspace();
    final result = await _client.call('thread/turns/list', <String, Object?>{
      'threadId': threadId,
      'limit': limit,
      'sortDirection': 'desc',
      'itemsView': full ? 'full' : 'summary',
      'cursor': ?cursor,
    });
    final data = result['data'];
    if ((result['threadId'] != null && result['threadId'] != threadId) ||
        data is! List ||
        (result['nextCursor'] != null &&
            _identity(result['nextCursor']) == null)) {
      throw const CodexAppServerFailure('invalid-response');
    }
    _requireThread(threadId);
    final turns = <CodexObject>[];
    for (final value in data) {
      final turn = CodexProtocol.object(value);
      if (turn == null ||
          _identity(turn['id']) == null ||
          (turn['threadId'] != null && turn['threadId'] != threadId)) {
        throw const CodexAppServerFailure('turn-mismatch');
      }
      turns.add(turn);
    }
    return CodexTurnPage(
      turns: turns,
      nextCursor: _identity(result['nextCursor']),
    );
  }

  /// 空工作区无需先调用列表或历史接口。
  Future<String> startThread() => _openThread(null);

  /// 只接受此连接中已核对目录的候选，恢复后再核对一次生效配置。
  Future<String> resumeThread(String threadId) => _openThread(threadId);

  Future<String> startTurn(
    String threadId,
    String text, {
    required String actionId,
  }) => _send(threadId, text, actionId);

  Future<void> steerTurn(
    String threadId,
    String text, {
    required String expectedTurnId,
    required String actionId,
  }) async {
    await _send(threadId, text, actionId, expectedTurnId: expectedTurnId);
  }

  Future<bool> interruptTurn(String threadId, String turnId) =>
      _interrupt(threadId, turnId);

  Future<String?> activeTurnId(String threadId) => _activeTurnId(threadId);

  /// History need not reflect a newly accepted turn until the app server
  /// persists it. Only use it to fill a known terminal receipt.
  bool hasTerminalReceipt(String actionId, String threadId, String turnId) {
    final record = _actions[actionId];
    return record != null &&
        record.phase == CodexActionPhase.confirmed &&
        record.threadId == threadId &&
        record.turnId == turnId;
  }

  Future<CodexActionLookup> lookupAction(String actionId) => _lookup(actionId);

  /// 保留当前连接发出的对象。相同原生编号在重连后可能属于另一条请求。
  Future<void> answerApproval(
    CodexServerRequest request, {
    required bool accept,
  }) => _reply(request.id, {
    'decision': accept ? 'accept' : 'decline',
  }, expected: request);

  Future<void> answerQuestion(
    CodexServerRequest request, {
    required Map<String, List<String>> answers,
  }) => _reply(request.id, {
    'answers': {
      for (final e in answers.entries) e.key: {'answers': e.value},
    },
  }, expected: request);

  /// 已有动作协议的本连接入口，同样只接受一次性决策或完整题目答案。
  Future<void> respondToServerRequest(Object requestId, CodexObject result) =>
      _reply(requestId, result);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final action in _actions.values) {
      if (action.phase == CodexActionPhase.bound) {
        action.phase = CodexActionPhase.indeterminate;
        action.detail = 'closed-before-terminal';
      }
    }
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _client.close();
    if (!_facts.isClosed) await _facts.close();
    if (!_requests.isClosed) await _requests.close();
  }

  Future<void> _checkWorkspace() async {
    _requireReady();
    await _authorization?._check(workspace);
    _requireReady();
  }

  void _requireControl(String threadId) {
    _requireThread(threadId);
    if (!canControlThread(threadId)) {
      throw const CodexAppServerFailure('thread-not-open');
    }
  }

  void _requireReady() {
    if (!isReady) {
      if (_revoked) throw const CodexAppServerFailure('authorization-revoked');
      throw const CodexAppServerFailure('not-ready');
    }
  }

  void _requireThread(String threadId) {
    _requireReady();
    if (!_threads.contains(threadId)) {
      throw const CodexAppServerFailure('unauthorized-thread');
    }
  }

  void _requireActionId(String actionId) {
    if (actionId.trim().isEmpty || actionId.length > 200) {
      throw const CodexAppServerFailure('invalid-action');
    }
  }

  String? _identity(Object? value) =>
      value is String && value.trim().isNotEmpty ? value : null;
}
