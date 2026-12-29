/// 巩固调度闸与闸值配置（契约 `03` §3.11、§3.3.5；G17）。
///
/// **这一层只做判定，不做写入。** 管线本体在 `consolidation.dart`，本文件负责
/// 「该不该现在跑」这一个问题的可执行答案：
///
/// - 事件触发：新证据条数达到阈值，或 L2 数值变化达到显著度；
/// - 时间闸：距上次 L1 巩固超过最小间隔；
/// - 空闲窗口：距上次活动超过空闲门槛（§3.11.1 的先决条件）；
/// - 抑制时段：落在用户自填的抑制区间内则不跑。
///
/// 契约 §3.11.2 明令：**不得把这些默认值硬编码在巩固模块里，必须走配置读取。**
/// 因此默认值只出现在 [ConsolidationScheduleConfig] 的 `config-defaults` 区间内
/// （门禁扫描的数字字面量白名单就是这一段），模块其余部分一律读配置对象。
library;

/// 抑制时段（用户自填的绝对时间区间，§3.11.2 的 `suppressWindows`）。
class SuppressWindow {
  const SuppressWindow({required this.start, required this.end});

  final DateTime start;
  final DateTime end;

  /// 时刻是否落在本区间内（左闭右开）。
  bool contains(DateTime moment) {
    if (!end.isAfter(start)) return false;
    return !moment.isBefore(start) && moment.isBefore(end);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'start': start.toIso8601String(),
    'end': end.toIso8601String(),
  };

  static SuppressWindow? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? start = json['start'];
    final Object? end = json['end'];
    if (start is! String || end is! String) return null;
    final DateTime? s = DateTime.tryParse(start);
    final DateTime? e = DateTime.tryParse(end);
    if (s == null || e == null) return null;
    return SuppressWindow(start: s, end: e);
  }
}

/// 巩固调度与防漂移闸的**全部可配项**（契约 `03` §3.11.2 的配置表 + §3.3.5 的三键）。
///
/// 字段与契约配置键一一对应：
///
/// | 契约键 | 本类字段 |
/// |---|---|
/// | `partner.self.consolidate.minIntervalHours` | [minIntervalHours] |
/// | `partner.self.consolidate.minNewEvidenceCount` | [minNewEvidenceCount] |
/// | `partner.self.consolidate.significanceDelta` | [significanceDelta] |
/// | `partner.self.consolidate.suppressWindows` | [suppressWindows] |
/// | `router.diary.dailyAtHour` | [dailyAtHour] |
/// | `partner.self.consolidate.catchUp` | [catchUp] |
/// | `partner.self.consolidate.catchUpMaxDays` | [catchUpMaxDays] |
/// | `partner.self.narrative.maxRevisionsPerSectionPerWindow` | [maxRevisionsPerSectionPerWindow] |
/// | `partner.self.narrative.perSectionCooldownHours` | [perSectionCooldownHours] |
/// | `partner.self.narrative.maxEditRatioPerRevision` | [maxEditRatioPerRevision] |
///
/// 读法上的两个补充键（工程侧可配，落在 §3.3.5「待标定项」范围内）：
/// [oscillationSimilarityThreshold]（反振荡的相似度阈值）与
/// [l2DriftTolerance]（规则四的 L2 偏差阈值）。
class ConsolidationScheduleConfig {
  const ConsolidationScheduleConfig({
    required this.minIntervalHours,
    required this.minNewEvidenceCount,
    required this.significanceDelta,
    required this.suppressWindows,
    this.dailyAtHour = defaultDailyAtHour,
    this.catchUp = defaultCatchUp,
    this.catchUpMaxDays = defaultCatchUpMaxDays,
    required this.maxRevisionsPerSectionPerWindow,
    required this.revisionWindowHours,
    required this.perSectionCooldownHours,
    required this.maxEditRatioPerRevision,
    required this.oscillationSimilarityThreshold,
    required this.l2DriftTolerance,
    required this.confidenceStepPerSource,
    required this.confidenceCap,
  });

  /// 契约默认配置（§3.9.6 表）。
  factory ConsolidationScheduleConfig.defaults() => const ConsolidationScheduleConfig(
    minIntervalHours: defaultMinIntervalHours,
    minNewEvidenceCount: defaultMinNewEvidenceCount,
    significanceDelta: defaultSignificanceDelta,
    suppressWindows: defaultSuppressWindows,
    dailyAtHour: defaultDailyAtHour,
    catchUp: defaultCatchUp,
    catchUpMaxDays: defaultCatchUpMaxDays,
    maxRevisionsPerSectionPerWindow: defaultMaxRevisionsPerSectionPerWindow,
    revisionWindowHours: defaultRevisionWindowHours,
    perSectionCooldownHours: defaultPerSectionCooldownHours,
    maxEditRatioPerRevision: defaultMaxEditRatioPerRevision,
    oscillationSimilarityThreshold: defaultOscillationSimilarityThreshold,
    l2DriftTolerance: defaultL2DriftTolerance,
    confidenceStepPerSource: defaultConfidenceStepPerSource,
    confidenceCap: defaultConfidenceCap,
  );

  /// L1 巩固最小间隔（小时）。
  final int minIntervalHours;

  /// 触发所需的新证据条数。
  final int minNewEvidenceCount;

  /// L2 数值变化多大可提前触发。
  final double significanceDelta;

  /// 每日巩固与汇总触发的本地小时（0..23）。
  final int dailyAtHour;

  /// 错过日界时是否按从旧到新顺序逐日补跑。
  final bool catchUp;

  /// 单次补跑最多处理的日界数。
  final int catchUpMaxDays;

  /// 抑制时段。
  final List<SuppressWindow> suppressWindows;

  /// 单段在一个窗口内最多产生几个新 revision（规则五频率上限）。
  final int maxRevisionsPerSectionPerWindow;

  /// 频率上限的窗口长度（小时）。
  final int revisionWindowHours;

  /// 同一段两次改动之间的冷却期（小时）。
  final int perSectionCooldownHours;

  /// 单次改动正文的最大变化比例（规则五幅度上限）。
  final double maxEditRatioPerRevision;

  /// 反振荡的相似度阈值：候选正文与近期版本的相似度达到该值即判振荡。
  final double oscillationSimilarityThreshold;

  /// 规则四的 L2 偏差阈值：候选声称的 L2 数值与当前值之差超过它即标 stale。
  final double l2DriftTolerance;

  /// 每多一个独立来源给 confidence 加的量（§4.8.2：按来源计数，不按事件次数）。
  final double confidenceStepPerSource;

  /// confidence 上限。
  final double confidenceCap;

  // config-defaults:begin
  /// 数值默认值的**唯一**定义处（门禁扫描的白名单区间）。
  static const int defaultMinIntervalHours = 24;
  static const int minIntervalHoursLowerBound = 1;
  static const int minIntervalHoursUpperBound = 168;

  static const int defaultMinNewEvidenceCount = 1;
  static const int minNewEvidenceCountLowerBound = 1;
  static const int minNewEvidenceCountUpperBound = 50;

  static const double defaultSignificanceDelta = 0.15;
  static const double significanceDeltaLowerBound = 0.05;
  static const double significanceDeltaUpperBound = 0.5;

  static const int defaultDailyAtHour = 0;
  static const int dailyAtHourLowerBound = 0;
  static const int dailyAtHourUpperBound = 23;

  static const bool defaultCatchUp = true;
  static const int defaultCatchUpMaxDays = 90;
  static const int catchUpMaxDaysLowerBound = 1;
  static const int catchUpMaxDaysUpperBound = 365;

  static const List<SuppressWindow> defaultSuppressWindows =
      <SuppressWindow>[];

  /// 规则五三键默认：频率 24 小时窗口内至多 1 次。
  static const int defaultMaxRevisionsPerSectionPerWindow = 1;
  static const int defaultRevisionWindowHours = 24;

  /// 规则五三键默认：冷却 7 天。
  static const int defaultPerSectionCooldownHours = 168;

  /// 规则五三键默认：幅度 30%。
  static const double defaultMaxEditRatioPerRevision = 0.30;

  /// 反振荡相似度阈值（§3.3.5「两版正文高度相似」）。
  static const double defaultOscillationSimilarityThreshold = 0.90;

  /// 规则四的 L2 偏差阈值（§3.3.4，待标定项）。
  static const double defaultL2DriftTolerance = 0.15;

  /// 每多一个独立来源的 confidence 增量。
  static const double defaultConfidenceStepPerSource = 0.05;

  /// confidence 上限。
  static const double defaultConfidenceCap = 0.95;
  // config-defaults:end

  /// 越界项（空列表 = 合法）。契约给了可配范围，这里是它的可执行版本。
  List<String> validate() {
    final List<String> problems = <String>[];
    if (minIntervalHours < minIntervalHoursLowerBound ||
        minIntervalHours > minIntervalHoursUpperBound) {
      problems.add('minIntervalHours');
    }
    if (minNewEvidenceCount < minNewEvidenceCountLowerBound ||
        minNewEvidenceCount > minNewEvidenceCountUpperBound) {
      problems.add('minNewEvidenceCount');
    }
    if (significanceDelta < significanceDeltaLowerBound ||
        significanceDelta > significanceDeltaUpperBound) {
      problems.add('significanceDelta');
    }
    if (dailyAtHour < dailyAtHourLowerBound ||
        dailyAtHour > dailyAtHourUpperBound) {
      problems.add('dailyAtHour');
    }
    if (catchUpMaxDays < catchUpMaxDaysLowerBound ||
        catchUpMaxDays > catchUpMaxDaysUpperBound) {
      problems.add('catchUpMaxDays');
    }
    if (maxRevisionsPerSectionPerWindow < 0) {
      problems.add('maxRevisionsPerSectionPerWindow');
    }
    if (revisionWindowHours <= 0) problems.add('revisionWindowHours');
    if (perSectionCooldownHours < 0) problems.add('perSectionCooldownHours');
    if (maxEditRatioPerRevision < 0 || maxEditRatioPerRevision > 1) {
      problems.add('maxEditRatioPerRevision');
    }
    if (oscillationSimilarityThreshold < 0 ||
        oscillationSimilarityThreshold > 1) {
      problems.add('oscillationSimilarityThreshold');
    }
    if (l2DriftTolerance < 0 || l2DriftTolerance > 1) {
      problems.add('l2DriftTolerance');
    }
    if (confidenceStepPerSource < 0 || confidenceStepPerSource > 1) {
      problems.add('confidenceStepPerSource');
    }
    if (confidenceCap < 0 || confidenceCap > 1) problems.add('confidenceCap');
    return problems;
  }

  bool get isValid => validate().isEmpty;

  ConsolidationScheduleConfig copyWith({
    int? minIntervalHours,
    int? minNewEvidenceCount,
    double? significanceDelta,
    List<SuppressWindow>? suppressWindows,
    int? dailyAtHour,
    bool? catchUp,
    int? catchUpMaxDays,
    int? maxRevisionsPerSectionPerWindow,
    int? revisionWindowHours,
    int? perSectionCooldownHours,
    double? maxEditRatioPerRevision,
    double? oscillationSimilarityThreshold,
    double? l2DriftTolerance,
    double? confidenceStepPerSource,
    double? confidenceCap,
  }) {
    return ConsolidationScheduleConfig(
      minIntervalHours: minIntervalHours ?? this.minIntervalHours,
      minNewEvidenceCount: minNewEvidenceCount ?? this.minNewEvidenceCount,
      significanceDelta: significanceDelta ?? this.significanceDelta,
      suppressWindows: suppressWindows ?? this.suppressWindows,
      dailyAtHour: dailyAtHour ?? this.dailyAtHour,
      catchUp: catchUp ?? this.catchUp,
      catchUpMaxDays: catchUpMaxDays ?? this.catchUpMaxDays,
      maxRevisionsPerSectionPerWindow:
          maxRevisionsPerSectionPerWindow ?? this.maxRevisionsPerSectionPerWindow,
      revisionWindowHours: revisionWindowHours ?? this.revisionWindowHours,
      perSectionCooldownHours:
          perSectionCooldownHours ?? this.perSectionCooldownHours,
      maxEditRatioPerRevision:
          maxEditRatioPerRevision ?? this.maxEditRatioPerRevision,
      oscillationSimilarityThreshold:
          oscillationSimilarityThreshold ?? this.oscillationSimilarityThreshold,
      l2DriftTolerance: l2DriftTolerance ?? this.l2DriftTolerance,
      confidenceStepPerSource:
          confidenceStepPerSource ?? this.confidenceStepPerSource,
      confidenceCap: confidenceCap ?? this.confidenceCap,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'minIntervalHours': minIntervalHours,
    'minNewEvidenceCount': minNewEvidenceCount,
    'significanceDelta': significanceDelta,
    'suppressWindows': <Map<String, Object?>>[
      for (final SuppressWindow w in suppressWindows) w.toJson(),
    ],
    'dailyAtHour': dailyAtHour,
    'catchUp': catchUp,
    'catchUpMaxDays': catchUpMaxDays,
    'maxRevisionsPerSectionPerWindow': maxRevisionsPerSectionPerWindow,
    'revisionWindowHours': revisionWindowHours,
    'perSectionCooldownHours': perSectionCooldownHours,
    'maxEditRatioPerRevision': maxEditRatioPerRevision,
    'oscillationSimilarityThreshold': oscillationSimilarityThreshold,
    'l2DriftTolerance': l2DriftTolerance,
    'confidenceStepPerSource': confidenceStepPerSource,
    'confidenceCap': confidenceCap,
  };

  static ConsolidationScheduleConfig? tryParse(Object? json) {
    if (json is! Map) return null;
    final ConsolidationScheduleConfig base =
        ConsolidationScheduleConfig.defaults();
    int readInt(String key, int fallback) {
      final Object? v = json[key];
      return v is int ? v : fallback;
    }

    double readDouble(String key, double fallback) {
      final Object? v = json[key];
      return v is num ? v.toDouble() : fallback;
    }

    bool readBool(String key, bool fallback) {
      final Object? v = json[key];
      return v is bool ? v : fallback;
    }

    final List<SuppressWindow> windows = <SuppressWindow>[];
    final Object? rawWindows = json['suppressWindows'];
    if (rawWindows is List) {
      for (final Object? item in rawWindows) {
        final SuppressWindow? w = SuppressWindow.tryParse(item);
        if (w != null) windows.add(w);
      }
    }
    return base.copyWith(
      minIntervalHours: readInt('minIntervalHours', base.minIntervalHours),
      minNewEvidenceCount: readInt(
        'minNewEvidenceCount',
        base.minNewEvidenceCount,
      ),
      significanceDelta: readDouble(
        'significanceDelta',
        base.significanceDelta,
      ),
      suppressWindows: windows,
      dailyAtHour: readInt('dailyAtHour', base.dailyAtHour),
      catchUp: readBool('catchUp', base.catchUp),
      catchUpMaxDays: readInt('catchUpMaxDays', base.catchUpMaxDays),
      maxRevisionsPerSectionPerWindow: readInt(
        'maxRevisionsPerSectionPerWindow',
        base.maxRevisionsPerSectionPerWindow,
      ),
      revisionWindowHours: readInt(
        'revisionWindowHours',
        base.revisionWindowHours,
      ),
      perSectionCooldownHours: readInt(
        'perSectionCooldownHours',
        base.perSectionCooldownHours,
      ),
      maxEditRatioPerRevision: readDouble(
        'maxEditRatioPerRevision',
        base.maxEditRatioPerRevision,
      ),
      oscillationSimilarityThreshold: readDouble(
        'oscillationSimilarityThreshold',
        base.oscillationSimilarityThreshold,
      ),
      l2DriftTolerance: readDouble('l2DriftTolerance', base.l2DriftTolerance),
      confidenceStepPerSource: readDouble(
        'confidenceStepPerSource',
        base.confidenceStepPerSource,
      ),
      confidenceCap: readDouble('confidenceCap', base.confidenceCap),
    );
  }
}

/// 配置读取端口。
///
/// **每次判定都重新读**：契约 §3.11.2 要求「用户改动即时生效，不需要重建任何
/// 东西」。把配置在构造时抄一份会让改动要等重启才生效，所以这里读的是端口。
abstract class ConsolidationConfigReader {
  ConsolidationScheduleConfig read();
}

/// 可变配置读取器（测试与壳侧设置页的默认实现）。
///
/// 字段公开可写：**改配置即时生效**是契约 §3.11.2 的要求，
/// 因此不能把配置藏在只读 getter 后面。
class MutableConsolidationConfigReader implements ConsolidationConfigReader {
  MutableConsolidationConfigReader([
    ConsolidationScheduleConfig? config,
  ]) : config = config ?? ConsolidationScheduleConfig.defaults();

  /// 当前配置。改这里立即生效（下一次判定就会读到）。
  ConsolidationScheduleConfig config;

  @override
  ConsolidationScheduleConfig read() => config;
}

/// 调度判定的输入快照。
///
/// 全部字段显式传入：**判定必须是可重放的**（§4.8.5「失败重试同一快照窗口」）。
class ConsolidationScheduleState {
  const ConsolidationScheduleState({
    required this.now,
    required this.newEvidenceCount,
    this.lastConsolidationAt,
    this.lastActivityAt,
    this.l2SignificanceDelta = 0,
  });

  /// 判定时刻。
  final DateTime now;

  /// 自上次巩固以来新增的证据条数。
  final int newEvidenceCount;

  /// 上次 L1 巩固的时刻（null = 从未巩固过）。
  final DateTime? lastConsolidationAt;

  /// 上次有伙伴活动的时刻（null = 无活动记录，视为已空闲）。
  final DateTime? lastActivityAt;

  /// L2 数值自上次以来的变化幅度（0..1）。
  final double l2SignificanceDelta;
}

/// 单个闸的判定结果。
class ScheduleGateOutcome {
  const ScheduleGateOutcome({
    required this.gateId,
    required this.passed,
    required this.reasonCode,
    this.detail = '',
  });

  /// `suppress_window` / `event_trigger` / `time_gate`。
  final String gateId;
  final bool passed;
  final String reasonCode;
  final String detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'gateId': gateId,
    'passed': passed,
    'reasonCode': reasonCode,
    'detail': detail,
  };
}

/// 一次调度判定的结论。
class ConsolidationScheduleDecision {
  const ConsolidationScheduleDecision({
    required this.allowed,
    required this.reasonCode,
    required this.gates,
    required this.summary,
  });

  /// 是否允许现在跑巩固。
  final bool allowed;

  /// 稳定原因码。允许时为 `allowed`，拒绝时是首个未通过闸的原因码。
  final String reasonCode;

  /// 逐闸结果（顺序固定：抑制 → 事件 → 时间；`03` §3.9.4 已废除空闲窗口闸）。
  final List<ScheduleGateOutcome> gates;

  /// 输入摘要（供回看，§3.11.2「每次巩固判定都记录」）。
  final String summary;

  Map<String, Object?> toJson() => <String, Object?>{
    'allowed': allowed,
    'reasonCode': reasonCode,
    'summary': summary,
    'gates': <Map<String, Object?>>[
      for (final ScheduleGateOutcome g in gates) g.toJson(),
    ],
  };
}

/// 巩固调度闸。
///
/// **无状态判定器**：每次 [evaluate] 都重新读配置，因此改配置即时生效；
/// 判定记录留在 [records] 里供回看（不在模块里保存跨轮状态，
/// §3.11.3 禁止队列断点续跑）。
class ConsolidationScheduleGate {
  ConsolidationScheduleGate({required ConsolidationConfigReader configReader})
    : _configReader = configReader;

  final ConsolidationConfigReader _configReader;

  final List<ConsolidationScheduleDecision> _records =
      <ConsolidationScheduleDecision>[];

  /// 判定记录（按时间顺序）。
  List<ConsolidationScheduleDecision> get records =>
      List<ConsolidationScheduleDecision>.unmodifiable(_records);

  /// 当前生效的配置（每次判定重新读）。
  ConsolidationScheduleConfig get config => _configReader.read();

  /// 判定现在该不该跑巩固。
  ConsolidationScheduleDecision evaluate(ConsolidationScheduleState state) {
    final ConsolidationScheduleConfig cfg = config;
    final List<ScheduleGateOutcome> gates = <ScheduleGateOutcome>[];

    // ---- 抑制时段（最先判：命中就不跑，后面的闸不必算）----
    final SuppressWindow? hit = _hitSuppression(cfg, state.now);
    gates.add(
      ScheduleGateOutcome(
        gateId: 'suppress_window',
        passed: hit == null,
        reasonCode: hit == null ? 'suppress_ok' : 'suppressed_window',
        detail: hit == null ? '' : '${hit.start.toIso8601String()}~${hit.end.toIso8601String()}',
      ),
    );

    // ---- 事件触发：新证据条数或 L2 显著度 ----
    final bool enoughEvidence =
        state.newEvidenceCount >= cfg.minNewEvidenceCount;
    final bool significant =
        state.l2SignificanceDelta >= cfg.significanceDelta;
    final bool eventOk = enoughEvidence || significant;
    gates.add(
      ScheduleGateOutcome(
        gateId: 'event_trigger',
        passed: eventOk,
        reasonCode: eventOk
            ? (enoughEvidence ? 'evidence_count_met' : 'significance_met')
            : 'new_evidence_below_threshold',
        detail: 'newEvidence=${state.newEvidenceCount} '
            'l2Delta=${state.l2SignificanceDelta}',
      ),
    );

    // ---- 时间闸：显著度达标可提前触发，其余情况必须等最小间隔 ----
    final bool timeOk = significant || _timeGateOk(cfg, state);
    gates.add(
      ScheduleGateOutcome(
        gateId: 'time_gate',
        passed: timeOk,
        reasonCode: timeOk
            ? (significant ? 'significance_early_trigger' : 'interval_elapsed')
            : 'interval_not_elapsed',
        detail: timeOk
            ? ''
            : 'elapsed=${state.now.difference(state.lastConsolidationAt!).inHours}h',
      ),
    );

    final bool allowed = gates.every((ScheduleGateOutcome g) => g.passed);
    final String reasonCode = allowed
        ? 'allowed'
        : gates
              .firstWhere(
                (ScheduleGateOutcome g) => !g.passed,
                orElse: () => gates.last,
              )
              .reasonCode;

    final ConsolidationScheduleDecision decision = ConsolidationScheduleDecision(
      allowed: allowed,
      reasonCode: reasonCode,
      gates: gates,
      summary: _summary(cfg, state),
    );
    _records.add(decision);
    return decision;
  }

  /// 手动跑一轮的判定（`08` §8.7.3 的「手动跑一次」）。
  ///
  /// **只判抑制时段，其余三闸视为通过**：空闲窗口、事件量、最小间隔是
  /// 「自动调度该不该自己醒来」的条件。用户明确按下按钮后，再拿它们挡一次
  /// 只会得到「点了没反应、也不知道为什么」——那不是节流，是不应答。
  ///
  /// 抑制时段照判：那是用户自己划的「别在这时候干活」，手动也不该越过去；
  /// 命中了把 `suppressed_window` 如实回给界面。
  ///
  /// 三个被跳过的闸**仍写在 gates 里**（passed 为 true、reasonCode 为
  /// `manual_override`）：回看时能看出「这一轮没走常规判据」，直接删掉
  /// 这三行会让记录读起来像「常规判定且通过」。
  ConsolidationScheduleDecision evaluateManual(
    ConsolidationScheduleState state,
  ) {
    final ConsolidationScheduleConfig cfg = config;
    final List<ScheduleGateOutcome> gates = <ScheduleGateOutcome>[];
    final SuppressWindow? hit = _hitSuppression(cfg, state.now);
    gates.add(
      ScheduleGateOutcome(
        gateId: 'suppress_window',
        passed: hit == null,
        reasonCode: hit == null ? 'suppress_ok' : 'suppressed_window',
        detail: hit == null
            ? ''
            : '${hit.start.toIso8601String()}~${hit.end.toIso8601String()}',
      ),
    );
    for (final String gateId in const <String>[
      'event_trigger',
      'time_gate',
    ]) {
      gates.add(
        ScheduleGateOutcome(
          gateId: gateId,
          passed: true,
          reasonCode: 'manual_override',
          detail: '',
        ),
      );
    }
    // 这里只有抑制闸可能不过，故不必再走 firstWhere。
    final bool allowed = gates.every((ScheduleGateOutcome g) => g.passed);
    final ConsolidationScheduleDecision decision = ConsolidationScheduleDecision(
      allowed: allowed,
      reasonCode: allowed ? 'allowed' : 'suppressed_window',
      gates: gates,
      summary: _summary(cfg, state),
    );
    _records.add(decision);
    return decision;
  }

  SuppressWindow? _hitSuppression(
    ConsolidationScheduleConfig cfg,
    DateTime now,
  ) {
    for (final SuppressWindow w in cfg.suppressWindows) {
      if (w.contains(now)) return w;
    }
    return null;
  }

  bool _timeGateOk(ConsolidationScheduleConfig cfg, ConsolidationScheduleState s) {
    final DateTime? last = s.lastConsolidationAt;
    if (last == null) return true;
    return s.now.difference(last) >= Duration(hours: cfg.minIntervalHours);
  }

  String _summary(ConsolidationScheduleConfig cfg, ConsolidationScheduleState s) {
    return 'newEvidence=${s.newEvidenceCount} '
        'l2Delta=${s.l2SignificanceDelta} '
        'minIntervalHours=${cfg.minIntervalHours} '
        'minNewEvidenceCount=${cfg.minNewEvidenceCount} '
        'significanceDelta=${cfg.significanceDelta} '
        'dailyAtHour=${cfg.dailyAtHour} '
        'catchUp=${cfg.catchUp} '
        'catchUpMaxDays=${cfg.catchUpMaxDays} '
        'lastConsolidation=${s.lastConsolidationAt?.toIso8601String() ?? 'none'}';
  }
}

/// 巩固进度（§3.11.4）。
///
/// **总数在构造时定死，完成数上涨不得抬高总数**——否则界面会出现
/// `1/1、2/2、80/80` 的跳动（契约照抄的一条实测细节）。
class ConsolidationProgress {
  ConsolidationProgress({required this.total});

  /// 总数（只读，永不因完成数上涨而改变）。
  final int total;

  int _completed = 0;

  /// 已完成数。
  int get completed => _completed;

  /// 完成一项。总数不变。
  void advance() {
    _completed += 1;
  }

  /// 快照。
  Map<String, Object?> toJson() => <String, Object?>{
    'completed': _completed,
    'total': total,
  };
}
