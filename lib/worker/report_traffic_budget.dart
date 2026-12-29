/// 报告回收的流量预算与计数器（契约 `02` §2.5.8 的施工口径）。
///
/// ## 这一层解决什么
///
/// 回收链每 5 秒一拍（`kDefaultReportFeedInterval`），在册会话可达 1799 个。
/// 一拍把每个会话都问一遍 `session/projections`（真尾）再翻页，即使**谁都没
/// 动过**也会持续跑流量：实测两天 2.9 GB、单分钟峰值 61 MB。
///
/// 预算层把一拍从「全量扫」改成「**有界扫**」：
///
/// - [maxSessionsPerTick]：一拍最多探这么多个会话，其余**顺延**到下一拍；
/// - [maxBytesPerTick]：一拍最多下载这么多字节的历史，超了同样顺延；
/// - 顺延不是丢弃：轮转游标保证每个待探会话都会在若干拍内轮到，不会饿死。
///
/// ## 预算与正确性无关
///
/// 预算只决定「这一拍扫谁」，不决定「报告会不会被收到」：被顺延的会话在下一
/// 拍照扫，游标只增不减，重复扫描是幂等的（`IngestCodes.duplicateTerminal`）。
/// 所以预算可以随便调小，最坏后果只是回收延迟几拍——**不会丢报告**。
///
/// ## 为什么可变
///
/// 注入的是同一个实例，调用方（`startAttentionFeeds` / 对话页）按人格各造一个
/// 回收器但共享同一份预算账本时，一拍的总开销仍然有界。
class ReportTrafficBudget {
  ReportTrafficBudget({
    this.maxSessionsPerTick = 24,
    this.maxBytesPerTick = 2 * 1024 * 1024,
    this.maxConcurrentSessions = 3,
    this.minTickWindow,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 一拍最多探多少个会话（含只问真尾就返回的那些）。
  ///
  /// 取 24 的依据：5 秒一拍 → 每分钟 12 拍 → 每分钟最多 288 次真尾查询；
  /// 而实测「每分钟 18–27 次 foreground_busy + 1089 个会话每个每拍抛一次」
  /// 的现场是把这个值当成了无穷大。24 足以让一条**正在干活**的会话在 5 秒内
  /// 被扫到（它每拍都在候选里且排在最前）。
  final int maxSessionsPerTick;

  /// 一拍最多下载多少字节的历史（估算值，见 `payload_bytes.dart`）。
  ///
  /// 取 2 MB 的依据：实测 46 分钟 193.6 MB ≈ 每分钟 4.2 MB，而峰值 61 MB/分钟。
  /// 2 MB/拍 × 12 拍/分钟 = 24 MB/分钟的上限，仍高于健康水位，但把病态峰值
  /// 削掉一个数量级；正常使用时每拍远低于此（静止会话根本不产生下载）。
  final int maxBytesPerTick;

  /// 一拍之内**同时**最多几个会话在翻页（对应宿主那侧「前台 3 条」的软上限）。
  ///
  /// 串行扫全表时这条不起作用；但它保证「预算被多个回收器共享」时也不会出现
  /// 十几条 session/page 同时压进宿主——那是 `foreground_busy` 的另一半来源。
  final int maxConcurrentSessions;

  /// 共享预算的最小开拍间隔：多人格回收器在极短时间窗口内先后调 [beginTick] 时，
  /// 未满该窗口不重置本拍计数，避免后启动的链把前一条链刚花掉的额度清零。
  final Duration? minTickWindow;

  final DateTime Function() _clock;
  DateTime? _lastTickStartedAt;

  /// 当前正在翻页的会话数。
  int _inFlight = 0;

  /// 进入一个会话的翻页（翻完必须调 [leaveSession]）。
  void enterSession() => _inFlight++;

  /// 离开一个会话的翻页。
  void leaveSession() {
    if (_inFlight > 0) _inFlight--;
  }

  /// 本拍已经探过的会话数。
  int _sessionsThisTick = 0;

  /// 本拍已经下载的字节数（估算值）。
  int _bytesThisTick = 0;

  /// 开新一拍：清零本拍计数（受 [minTickWindow] 保护时窗内不重复清零）。
  void beginTick() {
    if (minTickWindow != null) {
      final DateTime now = _clock();
      if (_lastTickStartedAt != null &&
          now.difference(_lastTickStartedAt!) < minTickWindow!) {
        return;
      }
      _lastTickStartedAt = now;
    }
    _sessionsThisTick = 0;
    _bytesThisTick = 0;
  }

  /// 本拍是否已经用满并发额度。
  bool get hasConcurrency => _inFlight < maxConcurrentSessions;

  /// 还能不能再探一个会话。
  bool get canProbeSession =>
      _sessionsThisTick < maxSessionsPerTick && hasConcurrency;

  /// 记一次会话探测（无论后面是否真的翻页）。
  void recordSessionProbe() => _sessionsThisTick++;

  /// 还能不能再下一批历史。
  bool get canDownload => _bytesThisTick < maxBytesPerTick;

  /// 记一次下载的估算字节数。
  void recordDownload(int bytes) {
    if (bytes > 0) _bytesThisTick += bytes;
  }

  /// 本拍已探会话数（诊断用）。
  int get sessionsThisTick => _sessionsThisTick;

  /// 本拍已下载字节数（诊断用）。
  int get bytesThisTick => _bytesThisTick;
}

/// 回收链的累计计数器（诊断快照与「还在不在偷跑流量」的判据）。
///
/// 全部是**累计值**，由 [snapshot] 取一份只读快照；不持久化，进程重启归零。
/// 计数器只记数量，**不记会话 id、不记正文、不记路径**（`AGENTS` §3.3）。
class ReportTrafficCounters {
  int ticks = 0;
  int probedSessions = 0;
  int skippedSessions = 0;
  int downloadedBytes = 0;
  int downloadedPages = 0;
  int unreachable = 0;
  int budgetDeferred = 0;
  int backoffSkipped = 0;

  /// 只读快照（诊断快照直接嵌这一段）。
  Map<String, Object?> snapshot() => <String, Object?>{
    'ticks': ticks,
    'probedSessions': probedSessions,
    'skippedSessions': skippedSessions,
    'downloadedBytes': downloadedBytes,
    'downloadedPages': downloadedPages,
    'unreachable': unreachable,
    'budgetDeferred': budgetDeferred,
    'backoffSkipped': backoffSkipped,
  };
}

/// 不可达会话的指数退避表（**按会话**，进程级）。
///
/// ## 为什么必须退避
///
/// 会话被删、历史不可读时 `tailSeq` 每次都抛 `DshRemoteException`。实测 46 分钟
/// 里 1089 个会话共抛 3336 次——全部是同一个会话每 5 秒重试一次。这既是流量，
/// 也是日志噪声与 CPU。
///
/// 退避不是「不再探」：每一档到期后照常探一次，探通了立刻清零，所以会话恢复
/// 之后最多晚 [maxDelayTicks] 拍就能重新收到报告。
///
/// 退避按**拍数**计而不是按时长：一拍的实际间隔由调用方决定（默认 5 秒，测试
/// 里可能更短），按拍数才能既简单又和调用节奏一致。
class ReportProbeBackoff {
  ReportProbeBackoff({
    this.baseTicks = 4,
    this.maxDelayTicks = 60,
  });

  /// 第一次失败后隔多少拍再试。
  final int baseTicks;

  /// 退避上限（拍）。60 拍 × 5 秒 = 5 分钟探一次，足以把重试风暴压掉两个数量级。
  final int maxDelayTicks;

  final Map<String, int> _failures = <String, int>{};
  final Map<String, int> _nextEligibleTick = <String, int>{};

  /// 本次成功：清掉该会话的退避状态。
  void recordSuccess(String sessionId) {
    _failures.remove(sessionId);
    _nextEligibleTick.remove(sessionId);
  }

  /// 本次失败：累计失败次数并按指数推迟下一次。
  void recordFailure(String sessionId, int currentTick) {
    final int failures = (_failures[sessionId] ?? 0) + 1;
    _failures[sessionId] = failures;
    final int shift = failures > 8 ? 8 : failures; // 2^8 已远超上限，防溢出
    final int delay = (baseTicks << shift) > maxDelayTicks
        ? maxDelayTicks
        : (baseTicks << shift);
    _nextEligibleTick[sessionId] = currentTick + delay;
  }

  /// 该会话这一拍能不能探。
  bool isEligible(String sessionId, int currentTick) {
    final int? next = _nextEligibleTick[sessionId];
    return next == null || currentTick >= next;
  }

  /// 当前处于退避中的会话数（诊断用）。
  int get backingOffCount => _nextEligibleTick.length;

  /// 清空（测试隔离）。
  void clear() {
    _failures.clear();
    _nextEligibleTick.clear();
  }
}


/// 进程级回收链计数器登记表（**诊断快照的唯一取值口**）。
///
/// ## 为什么要有这张表
///
/// 诊断快照（`probes.dart::buildRuntimeDiagnosticSnapshot`）是同步构建的，拿不到
/// 回收器实例——回收器由 `ReportInboxFeed.ensureStarted` 内部持有。这里让每个
/// 回收器在构造时登记自己的计数器，快照按标签取值，不需要反查任何单例。
///
/// 键是**标签**（如 `attention#0`），不是会话 id；同标签重复构造只覆盖不增长。
final Map<String, ReportTrafficCounters> _trafficSinks =
    <String, ReportTrafficCounters>{};

/// 登记一条回收链的计数器（同标签覆盖）。
void registerReportTrafficCounters(
  String label,
  ReportTrafficCounters counters,
) {
  _trafficSinks[label] = counters;
}

/// 注销一条回收链的计数器。
void unregisterReportTrafficCounters(String label) {
  _trafficSinks.remove(label);
}

/// 所有已登记回收链的计数快照（诊断文本直接嵌这一段）。
///
/// 只含计数：没有会话 id、没有正文、没有路径（`AGENTS` §3.3）。
Map<String, Object?> reportTrafficSnapshot() => <String, Object?>{
  for (final MapEntry<String, ReportTrafficCounters> e in _trafficSinks.entries)
    e.key: e.value.snapshot(),
};

