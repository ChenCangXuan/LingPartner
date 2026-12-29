part of 'dsh_remote_workbench_gateway.dart';

extension _DshDrawerReads on DshRemoteWorkbenchGateway {
  RemoteDrawerSource _requireDrawerSource() =>
      remoteDrawerSource(this) ??
      (throw StateError('No authorized drawer source'));

  void _requireCurrentDrawerSource(RemoteDrawerSource source) {
    if (remoteDrawerSource(this) != source) {
      throw StateError('Drawer source changed');
    }
  }

  void _scopeDrawerObservations(RemoteDrawerSource source) {
    if (_drawerObservationSource == source) return;
    _drawerObservationSource = source;
    _pinnedOverride = null;
    _archivedOverride = null;
    _lastPinned = const <String>{};
    _lastArchived = const <String>{};
  }

  Future<RemoteDrawerSnapshot> _loadDrawer({bool force = false}) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    _scopeDrawerObservations(source);
    final int read = ++_drawerObservationRead;
    final DshClient client = requireClient();
    final List<SessionSummary> rawSessions = await (force
        ? port.sessionDirectory.listSessions(forceRefresh: true)
        : port.listSessions());
    _requireCurrentDrawerSource(source);
    final HostSessionDirectory directory = port.sessionDirectory;
    final Map<String, String> liveDispatchParents =
        directory.latestDispatchParents;
    final Map<String, String> liveHandoffs = directory.latestHandoffs;
    bool isNativeSubagent(SessionSummary s) =>
        s.isSubagent ||
        s.projections.values['subagentIdentity'] is Map ||
        ((s.parentSessionId ?? '').trim().isNotEmpty &&
            s.origin != 'fork' &&
            !liveDispatchParents.containsKey(s.sessionId));
    final List<SessionSummary> visible =
        <SessionSummary>[
          for (final SessionSummary s in rawSessions)
            if (!isNativeSubagent(s) && !s.blank) s,
        ]..sort(
          (SessionSummary a, SessionSummary b) =>
              b.updatedAt.compareTo(a.updatedAt),
        );

    List<Workspace> workspaces = const <Workspace>[];
    Set<String> archived = const <String>{};
    Set<String> pinned = const <String>{};
    try {
      final WorkspaceUpdate first = await port.watchWorkspaces().first.timeout(
        const Duration(seconds: 6),
      );
      // workspace/follow 的首帧在正常链路上是 baseline（已由上游解析成
      // WorkspaceBaseline），只有访问权限变更时才是 type=replace 的未知帧；
      // 早先只认 replace 会让 pinned/archived 在真实链路恒为空集。
      final WorkspaceBaseline? frame = switch (first) {
        final WorkspaceBaseline b => b,
        final WorkspaceUpdate u => workspaceReplaceFrame(u),
      };
      if (frame != null) {
        workspaces = frame.workspaces;
        archived = frame.archivedSessionIds.toSet();
        pinned = frame.pinnedSessionIds.toSet();
      }
    } on Object catch (error) {
      if (remoteDrawerAuthorizationLost(error)) rethrow;
      // 部分环境下 workspace/follow 可能暂无基线帧，降级为按会话直接展示。
    }
    _requireCurrentDrawerSource(source);
    archived = _archivedOverride ?? archived;
    // 待确认条数来自 mux 的挂起事件（审批/提问），不额外发 RPC。
    Map<String, int> pendingBySession = const <String, int>{};
    try {
      pendingBySession = countPendingBySession(client.mux.pendingRequests);
    } on Object {
      // mux 未就绪时按 0 处理，不影响列表本身。
    }
    final lineage = await loadDrawerMirrorLineage(
      mirrorStore: mirrorStore,
      hostId: source.hostId,
      visible: visible,
      workspaces: workspaces,
      archived: archived,
      liveDispatchParents: liveDispatchParents,
      liveHandoffs: liveHandoffs,
    );
    _requireCurrentDrawerSource(source);
    pinned = _pinnedOverride ?? pinned;
    archived = _archivedOverride ?? archived;
    if (read == _drawerObservationRead) {
      _lastPinned = pinned;
      _lastArchived = archived;
    }
    // 冷会话若远端未回传标题，优先用本机镜像库已记住的标题兜底，避免回退成会话编号。
    final Set<String> subagentIds = <String>{
      for (final SessionSummary s in rawSessions)
        if (isNativeSubagent(s)) s.sessionId,
      ...lineage.subagentSessionIds,
    };
    final List<SessionSummary> enrichedVisible = <SessionSummary>[
      for (final SessionSummary s in visible)
        if (!subagentIds.contains(s.sessionId))
          if ((s.title ?? '').trim().isEmpty &&
              lineage.mirrorTitleBySession.containsKey(s.sessionId))
            s.copyWith(
              projections: SessionProjections(
                s.projections.asOfSeq,
                <String, Object?>{
                  ...s.projections.values,
                  'title': lineage.mirrorTitleBySession[s.sessionId],
                },
              ),
            )
          else
            s,
    ];
    return RemoteDrawerSnapshot(
      sessions: enrichedVisible,
      workspaces: workspaces,
      archivedSessionIds: archived,
      pinnedSessionIds: pinned,
      pendingBySession: pendingBySession,
      parentBySession: lineage.parentBySession,
      parentTitleBySession: lineage.parentTitleBySession,
      handoffForward: lineage.handoffForward,
      subagentSessionIds: subagentIds,
      readOnly: !isConnected,
      truncation: RemoteDrawerTruncation(
        delivered: directory.lastDeltaTruncation?.delivered ?? 0,
        totalMatched: directory.lastDeltaTruncation?.totalMatched,
        truncated: directory.lastDeltaTruncation?.truncated ?? false,
      ),
    );
  }
}
