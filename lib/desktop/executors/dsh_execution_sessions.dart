part of 'dsh_execution_port.dart';

/// 只能从当前宿主取得，不能把本机路径、同名工作区或旧连接的选择当成授权。
final class DshWorkspaceChoice {
  const DshWorkspaceChoice._(
    this._owner,
    this.workspaceId,
    this.path,
    this.title,
  );

  final DshExecutionSessions _owner;
  final String? workspaceId;
  final String path;
  final String title;
}

typedef DshSessionCandidate = ({
  String sessionId,
  String? title,
  bool running,
  bool needsResume,
});

/// 由后台为一个已核实的账号、主机和连接创建。serviceId 是该来源的稳定引用
/// （可用 DshExecutionWriteGrant.scope），stillAuthorized 同步复核本次选择和授权。
/// 切换来源或改变授权时先 revoke，再重新 bind。此处不登录、不接管宿主生命周期。
final class DshExecutionSessions {
  DshExecutionSessions._(this._root, this._timeout);

  static Future<DshExecutionSessions> bind({
    required DshClient client,
    required String serviceId,
    required bool Function() stillAuthorized,
    DshExecutionAuthorization authorization =
        const DshExecutionAuthorization.desktopReadOnly(),
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final source = await DshExecutionSource.authorize(
      client: client,
      serviceId: serviceId,
      kind: DshExecutionSourceKind.authorizedWebService,
      connectedSessionIds: const {},
      authorization: authorization,
      stillAuthorized: stillAuthorized,
    );
    final root = DshExecutionPort(source: source);
    root._requireReadable();
    return DshExecutionSessions._(root, timeout);
  }

  final DshExecutionPort _root;
  final Duration _timeout;
  final _bindings = <DshSessionBinding>{};
  final _created = <String>{};
  final _resuming = <String>{};

  DshClient get _client => _root._client;
  String get serviceId => _root.source.serviceId;
  bool get isLive => _root.isLive;
  bool get canCreate => _root.canContinue;

  void revoke() {
    _root.revoke();
    for (final binding in _bindings.toList()) {
      binding.revoke();
    }
    _created.clear();
  }

  Future<T> _read<T>(Future<T> Function() call) async {
    _root._requireReadable();
    try {
      final value = await call().timeout(_timeout);
      _root._requireReadable();
      return value;
    } on Object catch (error) {
      _root._requireReadable();
      throw _root._mapError(error);
    }
  }

  Future<WorkspaceBaseline> _baseline() => _read(() async {
    // 在流上设超时，使超时和正常首帧都能取消底层 workspace/follow。
    final frame = await _client.watchWorkspaces().timeout(_timeout).first;
    if (frame is WorkspaceBaseline) return frame;
    final replacement = workspaceReplaceFrame(frame);
    if (replacement != null) return replacement;
    throw _workspaceError();
  });

  Future<List<DshWorkspaceChoice>> workspaces() async {
    final base = await _baseline();
    _root._requireReadable();
    return [
      for (final ws in base.workspaces)
        if (ws.workspaceId.trim().isNotEmpty && ws.path.trim().isNotEmpty)
          DshWorkspaceChoice._(this, ws.workspaceId, ws.path, ws.title),
    ];
  }

  /// 仅供用户在远端目录选择器中明确选定一个未分组目录后使用。
  Future<DshWorkspaceChoice> directory(String path) async {
    if (path.trim().isEmpty) throw _workspaceError();
    final result = await _read(() => _client.listDirectory(path));
    if (result.path != path) throw _workspaceError();
    return DshWorkspaceChoice._(this, null, result.path, result.path);
  }

  Future<List<DshSessionCandidate>> sessions(
    DshWorkspaceChoice workspace,
  ) async {
    final catalog = await _catalog(workspace);
    _root._requireReadable();
    return [
      for (final row in catalog.sessions)
        if (!row.blank)
          (
            sessionId: row.sessionId,
            title: row.title,
            running: row.running,
            needsResume: !row.agentAvailable,
          ),
    ];
  }

  /// 单独建会话以便后台先保存事项关联。不会隐式发送，也不会从空会话列表挑选。
  /// session/create 没有创建幂等键，调用方须跨重连保存操作结果，未知时不可重建。
  Future<DshSessionBinding> create(
    DshWorkspaceChoice workspace, {
    required String operationId,
  }) async {
    _root._requireWritable('create');
    _root._requireRequestId(operationId);
    final before = await _catalog(workspace);
    _root._requireWritable('create');
    if (!_created.add(operationId)) {
      throw const DshExecutionException(
        'creation-already-requested',
        'Check the previous creation before continuing.',
      );
    }
    final created = await _createOrResume(workspace: workspace);
    _root._requireWritable('create');
    final id = created.sessionId;
    if (id.trim().isEmpty ||
        id.trim() != id ||
        before.known.contains(id) ||
        _client.subagentRoute(id) != null ||
        _bindings.any((binding) => binding.sessionId == id)) {
      throw const DshExecutionException(
        'creation-unverified',
        'The host did not return a new root session.',
      );
    }
    return _bind(workspace, id);
  }

  /// 现有会话必须仍在当前工作区的候选中。只有用户要求恢复且宿主无写者时，
  /// 才对原编号调用 session/create。写者冲突、编号变化等均不另开会话。
  Future<DshSessionBinding> open(
    DshWorkspaceChoice workspace, {
    required String sessionId,
    bool resume = false,
  }) async {
    final catalog = await _catalog(workspace);
    _root._requireReadable();
    final row = catalog.sessions
        .where((s) => s.sessionId == sessionId)
        .singleOrNull;
    if (row == null || row.blank) throw _root._outOfScope();
    if (!row.agentAvailable) {
      if (!resume || row.running) {
        throw const DshExecutionException(
          'writer-unavailable',
          'The session has no available writer.',
        );
      }
      _root._requireWritable('resume');
      if (!_resuming.add(sessionId)) {
        throw const DshExecutionException(
          'resume-in-progress',
          'Session resume is in progress.',
        );
      }
      try {
        final result = await _createOrResume(sessionId: sessionId);
        _root._requireWritable('resume');
        if (result.sessionId != sessionId) throw _root._outOfScope();
      } finally {
        _resuming.remove(sessionId);
      }
    }
    final binding = _bind(workspace, sessionId);
    try {
      await binding._attach();
      return binding;
    } on Object {
      binding.revoke();
      rethrow;
    }
  }

  Future<SessionCreated> _createOrResume({
    DshWorkspaceChoice? workspace,
    String? sessionId,
  }) async {
    try {
      return await _client
          .createSession(
            sessionId: sessionId,
            workspaceId: workspace?.workspaceId,
            cwd: workspace?.workspaceId == null ? workspace?.path : null,
          )
          .timeout(_timeout);
    } on Object catch (error) {
      _root._requireReadable();
      throw _root._mapError(error);
    }
  }

  DshSessionBinding _bind(DshWorkspaceChoice workspace, String id) {
    final binding = DshSessionBinding._(workspace, id);
    _bindings.add(binding);
    return binding;
  }

  // 工作区成员关系与实际 cwd 都须符合选择。未分组目录不能接管同路径的分组会话。
  Future<({List<SessionSummary> sessions, Set<String> known})> _catalog(
    DshWorkspaceChoice choice,
  ) async {
    if (!identical(choice._owner, this)) throw _workspaceError();
    if (choice.workspaceId == null) await directory(choice.path);
    final all = await _read(_client.listSessions);
    final base = await _baseline();
    _root._requireReadable();
    final selected = base.workspaces
        .where((ws) => ws.workspaceId == choice.workspaceId)
        .singleOrNull;
    if (choice.workspaceId != null && selected?.path != choice.path) {
      throw _workspaceError();
    }
    final members = selected?.sessionIds.toSet();
    final excluded = {
      ...base.archivedSessionIds,
      for (final ws in base.workspaces)
        if (ws != selected) ...ws.sessionIds,
    };
    final known = <String>{};
    final duplicates = <String>{};
    for (final session in all) {
      if (!known.add(session.sessionId)) duplicates.add(session.sessionId);
    }
    return (
      known: {...known, ...excluded, ...?members},
      sessions: [
        for (final s in all)
          if (s.sessionId.trim().isNotEmpty &&
              !duplicates.contains(s.sessionId) &&
              !excluded.contains(s.sessionId) &&
              (members == null || members.contains(s.sessionId)) &&
              s.cwd == choice.path &&
              !s.isSubagent &&
              (s.parentSessionId ?? '').isEmpty &&
              _client.subagentRoute(s.sessionId) == null)
            s,
      ],
    );
  }

  DshExecutionException _workspaceError() => const DshExecutionException(
    'workspace-unavailable',
    'Select an available workspace on this host.',
  );
}
