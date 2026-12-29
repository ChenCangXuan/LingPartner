/// 受控后台会话缓存预热器（`BackgroundWarmer`，方案 §1.4 #2）。
///
/// 纪律：
/// 1. 仅预热近期活跃的顶层会话（自动跳过 `subagent` 子会话与已热会话）；
/// 2. 分块写入 [RemoteSessionCache] 并在块间与会话间让步，不堵 SQLite 单写通道；
/// 3. **弱网 + 前台交互自动暂停**：当传输路径为 `relay` / `turn` / 未知且前台正在交互时，
///    立即暂停预热不与前台抢带宽；处于空闲状态或高速直连（`lan` / `p2p`）时放行。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import 'remote_session_cache.dart';

/// 预热器单次拉取窗口回调（生产调用 `DshClient.history`，测试可注入桩）。
typedef WarmSessionFetcher =
    Future<List<SessionLogEvent>> Function(
      String sessionId, {
      required int maxMessages,
    });

/// 预热器可观测计数（仅计数，不含会话正文）。
class BackgroundWarmerStats {
  int passes = 0;
  int warmedSessions = 0;
  int skippedSubagents = 0;
  int skippedAlreadyWarm = 0;
  int pausedForWeakNetwork = 0;
  int chunksWritten = 0;
  int errors = 0;
}

/// 受控后台会话预热器。
class BackgroundWarmer {
  BackgroundWarmer({
    this.maxSessionsPerPass = 5,
    this.messagesPerSession = 30,
    this.writeChunkSize = 20,
    this.recentWindow = const Duration(hours: 24),
    DateTime Function()? clock,
    Future<void> Function()? yieldHook,
  }) : _clock = clock ?? DateTime.now,
       _yieldHook = yieldHook ?? _defaultYield;

  final int maxSessionsPerPass;
  final int messagesPerSession;
  final int writeChunkSize;
  final Duration recentWindow;
  final DateTime Function() _clock;
  final Future<void> Function() _yieldHook;

  final BackgroundWarmerStats stats = BackgroundWarmerStats();

  String _transportPath = '';
  bool _foregroundInteracting = false;
  bool _manuallyPaused = false;
  bool _stopped = false;
  bool _running = false;
  final Map<String, DateTime> _warmedAtBySession = <String, DateTime>{};

  static Future<void> _defaultYield() => Future<void>.delayed(Duration.zero);

  /// 高速直连路径（局域网或 P2P 直连）。
  bool get isHighSpeedPath {
    final String normalized = _transportPath.trim().toLowerCase();
    return normalized == 'lan' || normalized == 'p2p';
  }

  /// 当前是否因弱网且前台交互而被门控暂停。
  bool get isPausedByNetworkGate => _foregroundInteracting && !isHighSpeedPath;

  /// 当前是否处于暂停态（人工暂停或弱网门控暂停）。
  bool get isPaused => _stopped || _manuallyPaused || isPausedByNetworkGate;

  bool get isForegroundInteracting => _foregroundInteracting;
  String get transportPath => _transportPath;

  void setTransportPath(String path) {
    _transportPath = path;
  }

  void setForegroundInteracting(bool interacting) {
    _foregroundInteracting = interacting;
  }

  void pause() {
    _manuallyPaused = true;
  }

  void resume() {
    _manuallyPaused = false;
  }

  void stop() {
    _stopped = true;
  }

  void reset() {
    _stopped = false;
    _manuallyPaused = false;
    _warmedAtBySession.clear();
  }

  /// 跑一轮受控预热：挑选近期活跃顶层会话，分块让步写入 [cache]。
  ///
  /// 返回本轮实际完成预热的会话数；若当前处于弱网且前台交互，直接暂停返回 0。
  Future<int> warmOnce({
    required List<SessionSummary> sessions,
    required RemoteSessionCache cache,
    required WarmSessionFetcher fetcher,
    String? excludeSessionId,
  }) async {
    if (_stopped || _manuallyPaused || _running) return 0;
    if (isPausedByNetworkGate) {
      stats.pausedForWeakNetwork++;
      return 0;
    }
    _running = true;
    stats.passes++;
    int warmed = 0;
    try {
      final DateTime cutoff = _clock().toUtc().subtract(recentWindow);
      final List<SessionSummary> candidates = <SessionSummary>[];
      for (final SessionSummary s in sessions) {
        if (s.sessionId.isEmpty || s.sessionId == excludeSessionId) continue;
        if (s.isSubagent) {
          stats.skippedSubagents++;
          continue;
        }
        if (s.blank) continue;
        if (!s.running && s.updatedAt.toUtc().isBefore(cutoff)) continue;
        final DateTime? lastWarmed = _warmedAtBySession[s.sessionId];
        if (lastWarmed != null && !s.updatedAt.isAfter(lastWarmed)) {
          stats.skippedAlreadyWarm++;
          continue;
        }
        candidates.add(s);
      }
      candidates.sort(
        (SessionSummary a, SessionSummary b) =>
            b.updatedAt.compareTo(a.updatedAt),
      );
      final List<SessionSummary> batch = candidates
          .take(maxSessionsPerPass)
          .toList(growable: false);

      for (final SessionSummary target in batch) {
        if (_stopped || _manuallyPaused) break;
        if (isPausedByNetworkGate) {
          stats.pausedForWeakNetwork++;
          break;
        }
        try {
          final List<SessionLogEvent> events = await fetcher(
            target.sessionId,
            maxMessages: messagesPerSession,
          );
          if (_stopped || _manuallyPaused) break;
          if (isPausedByNetworkGate) {
            stats.pausedForWeakNetwork++;
            break;
          }
          if (events.isNotEmpty) {
            final bool completed = await _writeChunked(
              cache,
              target.sessionId,
              events,
            );
            if (!completed) break;
          }
          _warmedAtBySession[target.sessionId] = target.updatedAt;
          warmed++;
          stats.warmedSessions++;
        } on Object {
          stats.errors++;
        }
        await _yieldHook();
      }
      return warmed;
    } finally {
      _running = false;
    }
  }

  Future<bool> _writeChunked(
    RemoteSessionCache cache,
    String sessionId,
    List<SessionLogEvent> events,
  ) async {
    final int chunkSize = writeChunkSize <= 0 ? 20 : writeChunkSize;
    for (int start = 0; start < events.length; start += chunkSize) {
      if (_stopped || _manuallyPaused) return false;
      if (isPausedByNetworkGate) {
        stats.pausedForWeakNetwork++;
        return false;
      }
      final int end =
          start + chunkSize < events.length ? start + chunkSize : events.length;
      final Map<int, Object> payloads = <int, Object>{
        for (final SessionLogEvent e in events.sublist(start, end))
          e.seq: RemoteSessionCache.eventPayload(e),
      };
      await cache.putAll(sessionId, payloads);
      stats.chunksWritten++;
      if (end < events.length) {
        await _yieldHook();
      }
    }
    return true;
  }
}
