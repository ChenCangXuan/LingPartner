part of 'remote_session_port.dart';

extension _HistoryAccess on RemoteSessionPort {
  /// 只查缓存：**窗口被完整覆盖**（`[from, to]` 每一行都在）才返回整页，
  /// 否则返回 null 让调用方走网络。
  ///
  /// 「完整覆盖」的判据是**条数等于窗口宽度**而不是「有没有拿到东西」：
  /// 窗口里缺中间某一段时，拿半页糊上去会让用户翻到一半突然断档。
  Future<HistoryPage?> _loadFromCacheOnly(
    String sessionId, {
    required int from,
    required int to,
    required int want,
  }) async {
    final RemoteSessionCache? cache = _cache;
    if (cache == null || to < from) return null;
    final List<SessionLogEvent> events = await _loadLocalEvents(
      sessionId,
      from: from,
      to: to,
    );
    final int expected = to - from + 1;
    final bool complete = events.length >= expected &&
        events.first.seq == from &&
        events.last.seq == to;
    if (!complete) return null;
    return HistoryPage(events, from > 0);
  }

  /// 取本地缓存里 `[from, to]` 的已解析事件（单行损坏跳过，不阻断整页）。
  Future<List<SessionLogEvent>> _loadLocalEvents(
    String sessionId, {
    required int from,
    required int to,
  }) async {
    final List<Object> rows =
        await _cache?.range(sessionId, from: from, to: to) ?? const <Object>[];
    final List<SessionLogEvent> events = <SessionLogEvent>[];
    for (final Object row in rows) {
      if (row is! Map) continue;
      final Map<String, Object?> payload = Map<String, Object?>.from(row);
      try {
        events.add(SessionLogEvent.fromJson(payload));
      } on Object {
        // 单行损坏不阻断整页：跳过该行，其余仍可本地命中。
      }
    }
    events.sort((SessionLogEvent a, SessionLogEvent b) => a.seq.compareTo(b.seq));
    return events;
  }

  /// 真正走网络的一页：条数上限、字节上限、落库、失败退避。
  Future<HistoryPage> _fetchAndMerge(
    DshClient client,
    String sessionId, {
    required int beforeSeq,
    required int maxMessages,
    required List<SessionLogEvent> localEvents,
  }) async {
    final target = _cache;
    final int? cursor = await target?.cursorOf(sessionId);
    try {
      final HistoryPage page = await client.history(
        sessionId,
        throughSeq: cursor ?? beforeSeq,
        beforeSeq: beforeSeq,
        maxMessages: HistoryPageBudget.clampMaxMessages(maxMessages),
        turnWindow: RemoteHistoryWindow.pageTurns,
      );
      historyTraffic.requests++;
      // ---- 字节上限：服务端会忽略 maxMessages，收到之后必须自己再截一刀 ----
      //
      // 超过 2 MB 的响应会被宿主插件改走 replay，重连时再拉一遍；所以超过
      // 单页上限的页只留离 beforeSeq 最近的那一段，其余下翻再说。
      List<SessionLogEvent> events = page.events;
      final int bytes = HistoryPageBudget.bytesOf(events);
      historyTraffic.downloadedBytes += bytes;
      final List<SessionLogEvent>? trimmed =
          HistoryPageBudget.trimToBudget(events);
      if (trimmed != null) {
        historyTraffic.oversizedPages++;
        events = trimmed;
      }
      if (target != null) await _persistAll(sessionId, events, cache:target);
      _historyBackoff.recordSuccess(sessionId);
      return _mergePage(localEvents, events, page.hasMore || trimmed != null);
    } on Object {
      _historyBackoff.recordFailure(sessionId);
      if (localEvents.isEmpty) rethrow;
      // 网络段失败：离线仍翻出已缓存段落；hasMore 保持 true 提示前面可能还有。
      return HistoryPage(localEvents, true);
    }
  }

  /// 本地与网络两段按 seq 合并（同 seq 保留网络那条：服务端是更新后的事实）。
  HistoryPage _mergePage(
    List<SessionLogEvent> localEvents,
    List<SessionLogEvent> remoteEvents,
    bool hasMore,
  ) {
    if (remoteEvents.isEmpty) return HistoryPage(localEvents, hasMore);
    final Map<int, SessionLogEvent> merged = <int, SessionLogEvent>{};
    for (final SessionLogEvent event in localEvents) {
      merged[event.seq] = event;
    }
    for (final SessionLogEvent event in remoteEvents) {
      merged[event.seq] = event;
    }
    final List<SessionLogEvent> ordered = merged.values.toList()
      ..sort((SessionLogEvent a, SessionLogEvent b) => a.seq.compareTo(b.seq));
    return HistoryPage(ordered, hasMore);
  }
}
