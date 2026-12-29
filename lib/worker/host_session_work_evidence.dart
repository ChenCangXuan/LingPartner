part of 'host_session_observer.dart';

/// 同一观察器的子任务聚合与活跃判定，只读本轮快照，不负责同步和开流。
extension _HostSessionWorkEvidence on HostSessionObserver {
  /// 超时提醒只认同一连接、最近成功同步的在跑证据。未知只是不催，不修改工作线。
  ({int runningSubagents, bool waitingChildren})? _activeWorkOf(
    String sessionId,
  ) {
    final now = _clock();
    final synced = _lastSyncedAt;
    final summary = _cachedSessionsById[sessionId];
    if (summary == null ||
        synced == null ||
        _lastSyncedGeneration != _generation ||
        now.difference(synced) > _period * 2) {
      return null;
    }
    // 增量只刷新会话运行态，不含子代理目录。空增量不能替旧摘要续命；
    // 有独立会话观测时优先使用它，不为这条提醒额外拉取列表。
    final catalog = _lastCatalogSync;
    final fresh = catalog != null &&
        catalog.generation == _generation &&
        now.difference(catalog.at) <= _period * 2;
    final children = _collectSubagentSummaries(
      [summary], _cachedSessionsById,
    )[sessionId] ?? const <Map<String, Object?>>[];
    int count = 0;
    bool waiting = _view.waitingChildrenOf(sessionId) ||
        (fresh && children.isEmpty && hasCompactWaitingSubagentsFlag(summary));
    for (final child in children) {
      final id = child['id'] as String;
      final running = _view.runningOf(id);
      if (running ?? (fresh && child['_running'] == true)) count++;
      if (_view.waitingChildrenOf(id) ||
          (running ?? (fresh && isSubagentSummaryOpen(child)))) {
        waiting = true;
      }
    }
    if (!summary.running && !waiting) return null;
    return (runningSubagents: count, waitingChildren: waiting);
  }

  /// 只有宿主最近同步，且曾给出等待标志，才允许到期时做定点核实。
  bool _needsChildCheck(String sessionId) {
    final summary = _cachedSessionsById[sessionId];
    final synced = _lastSyncedAt;
    if (summary == null || synced == null ||
        _lastSyncedGeneration != _generation ||
        _clock().difference(synced) > _period * 2) {
      return false;
    }
    return hasCompactWaitingSubagentsFlag(summary) ||
        (_collectSubagentSummaries([summary], _cachedSessionsById)[sessionId]
            ?.any(isSubagentSummaryOpen) ?? false);
  }

  Map<String, List<Map<String, Object?>>> _collectSubagentSummaries(
    List<SessionSummary> sessions,
    Map<String, SessionSummary> byId,
  ) => collectSubagentSummariesFromList(sessions, byId);

  /// 子会话「未闭合」判据（契约 02 §2.8.6 ②，实测派生 + 无死锁）：
  /// 观测到 running 即未闭合；已 handoff / 已见 turn/end 即闭合；宿主给了
  /// dispatchStatus 按权威派发态判；旧宿主缺该字段时只对「曾运行过且有活跃
  /// watch」的继续等 turn/end，避免流额度受限时无 watch 的子会话锁死父会话。
  bool _isChildOpen(SessionSummary summary) {
    if (summary.running) return true;
    final String id = summary.sessionId;
    if (_handedOff.contains(id)) return false;
    if (_closed.contains(id)) return false;
    final String? status = _knownDispatchStatus[id];
    if (status != null) {
      return status == 'working' || status == 'open';
    }
    if (_openWatch != null && !_watches.containsKey(id)) {
      return false;
    }
    return _everRan.contains(id);
  }
}
