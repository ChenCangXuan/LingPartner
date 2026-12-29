/// 补洞（历史缺口回填）的闸门与计数器。
///
/// ## 为什么补洞要单独设闸
///
/// 上游 `packages/dsh_client` 的 `_SessionWatch._fill` 是**写死一页 500 条、
/// 无页数上限、无字节上限、无并发去重**的循环：只要 `_lastSeq` 与首帧快照之间
/// 有缺口，它就一直往回翻，直到补满为止。实测里一条会话断开几分钟再打开，
/// 缺口几千条，一次就能翻出十几 MB，而且每次重连都重来一遍。
///
/// 该包是 vendored 第三方代码（见 `packages/dsh_client/VENDORED.md` 纪律），
/// 本仓不为限流去改它。lib 侧**唯一**能关掉这条路的开关是
/// `WatchOptions.initialLastSeq`：补洞分支的入口条件写死为
/// `if (_lastSeq >= 0 && snapshot.cursor > _lastSeq)`，传 `-1` 即整段不可达。
///
/// 于是策略变成「开流前先量缺口」：
/// * 缺口 <= [HistoryRepairBudget.maxGapRecords]：保留游标，增量续接。因为该值
///   远小于上游补洞的 500 条/页，这种小缺口**最多补一页**。
/// * 缺口 > 阈值：丢掉游标开干净窗口。代价是首屏多取一页窗口（100 条），
///   换掉的是几千条的连环翻页。
///
/// 探缺口本身用 `session/projections`（只回 `asOfSeq` 与投影值，几百字节，
/// 不含 records），比拉一页历史便宜两个数量级。
library;

/// 开流前对「本地游标 vs 服务端尾号」的判定结果。
enum HistoryGapVerdict {
  /// 本地没游标，或探不到服务端尾号：按无游标开流（本身就是干净窗口）。
  unknown,

  /// 缺口在阈值内：保留游标，按增量续接（上游最多补一页）。
  incremental,

  /// 缺口超阈值：放弃游标开干净窗口，绝不让上游按 500 条/页连环补洞。
  freshWindow,

  /// 服务端尾号小于本地游标：宿主会话发生回滚，必须清空本地缓存并以全新窗口重建。
  rollback,
}

/// 补洞闸：一个阈值加一次判定。
class HistoryRepairBudget {
  const HistoryRepairBudget({
    this.maxGapRecords = defaultMaxGapRecords,
    this.probeTimeout = const Duration(milliseconds: 800),
  });

  /// 缺口超过这么多条就整段重来，不再让上游往回翻。
  ///
  /// 取 120 的理由：上游补洞一页 500 条，120 条的缺口一次就补齐（一页）；
  /// 再大就可能要翻多页，而每页都不受我们控制。
  static const int defaultMaxGapRecords = 120;

  /// 上游 `_fill` 写死的一页条数（`session_api.dart` 里 `maxMessages: 500`）。
  /// 这里只用于「阈值低于它 → 小缺口最多一页」这个推理，不去改它。
  static const int upstreamFillPageMessages = 500;

  /// 探缺口的一次 RPC 最多等这么久，超时按「探不到」处理，不拖慢开流。
  final Duration probeTimeout;

  /// 缺口上限（条）。
  final int maxGapRecords;

  /// 这条缺口该不该放弃游标。
  bool needsFullResync(int gapRecords) => gapRecords > maxGapRecords;

  /// 给定缺口，上游最多会翻几页（用于诊断与单测断言）。
  int fillPagesFor(int gapRecords) {
    if (gapRecords <= 0) return 0;
    return (gapRecords + upstreamFillPageMessages - 1) ~/ upstreamFillPageMessages;
  }

  /// 判定一次：本地游标与（可空的）服务端尾号。
  HistoryGapVerdict verdictFor({required int localCursor, required int? remoteTail}) {
    if (localCursor < 0 || remoteTail == null) return HistoryGapVerdict.unknown;
    if (remoteTail < localCursor) return HistoryGapVerdict.rollback;
    final int gap = remoteTail - localCursor;
    if (gap <= 0) return HistoryGapVerdict.incremental;
    return needsFullResync(gap) ? HistoryGapVerdict.freshWindow : HistoryGapVerdict.incremental;
  }

  /// 判定结果对应的续接点：只有 [HistoryGapVerdict.incremental] 才保留游标。
  int initialLastSeqFor(HistoryGapVerdict verdict, int localCursor) {
    if (verdict != HistoryGapVerdict.incremental) return -1;
    return localCursor < 0 ? -1 : localCursor;
  }
}

/// 补洞路径的累计计数器（诊断快照用）。
///
/// 只有计数：不记会话 id、不记正文、不记路径（`AGENTS` §3.3）。
class HistoryRepairCounters {
  /// 探过几次缺口（真正发出 `session/projections` 的次数）。
  int probes = 0;

  /// 探测失败/超时，按「无游标」兜底开流的次数。
  int probeFailures = 0;

  /// 缺口在阈值内、按增量续接的次数（上游最多补一页）。
  int incremental = 0;

  /// 缺口超阈值、丢掉游标开干净窗口的次数（等价一次 resync，但只取一页）。
  int fullResyncs = 0;

  /// 同一会话同一时刻的重复探测被合并掉的次数。
  int coalesced = 0;

  /// 观察流固定无游标开流（从不参与补洞）的次数。
  int observeFresh = 0;

  /// 检测到宿主会话回滚或同序号时间线分叉并触发清缓存重建的次数。
  int rollbacks = 0;

  Map<String, Object?> snapshot() => <String, Object?>{
    'probes': probes,
    'probeFailures': probeFailures,
    'incremental': incremental,
    'fullResyncs': fullResyncs,
    'coalesced': coalesced,
    'observeFresh': observeFresh,
    'rollbacks': rollbacks,
  };
}

/// 探缺口的并发合并：同一会话同一时刻只发一次 `session/projections`。
///
/// 首屏与观察器可能同时为同一条会话开流，两次探测内容完全一样，
/// 合并掉省一次往返，也避免两条开流拿到不一致的尾号。
class HistoryProbeCoalescer {
  final Map<String, Future<int?>> _inFlight = <String, Future<int?>>{};

  /// 当前正在探测的会话数（诊断用）。
  int get inFlight => _inFlight.length;

  /// 跑一次探测；同键已有在飞的就复用它的结果。
  Future<int?> run(String sessionId, Future<int?> Function() probe, {void Function()? onCoalesced}) {
    final Future<int?>? running = _inFlight[sessionId];
    if (running != null) {
      onCoalesced?.call();
      return running;
    }
    final Future<int?> started = probe();
    _inFlight[sessionId] = started;
    return started.whenComplete(() {
      if (identical(_inFlight[sessionId], started)) _inFlight.remove(sessionId);
    });
  }

  /// 清空（测试隔离 / 重连后重置）。
  void clear() => _inFlight.clear();
}
