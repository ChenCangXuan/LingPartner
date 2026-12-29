/// 待机节奏：**停多久**（批 IDLE-IMPL；设计真源 `docs/reports/2026-11-23-待机动画节奏机制设计.md` §2.2）。
///
/// ## 它只回答一个问题
///
/// 一条自主动作**播完一圈之后**要停多久。播哪条、什么时候换、从哪个表面出
/// 全部归 `ActionScheduler`（本文件不碰）；本文件是纯函数 + 一个注入的
/// [Random]，零 Flutter 依赖、零 IO、零定时器。
///
/// ## 为什么单独成文件而不是塞进调度器
///
/// 停顿分布是**产品观感参数**，不是调度状态机的一部分：它要能被单测逐点验算
/// （固定 `u` 序列 → 期望毫秒）、能被 10000 次采样验均值、能整体换掉而不动
/// 调度器的任何一个分支。塞进调度器后这三件事都得开它的全部依赖。
///
/// ## 「停」的语义（2026-11-23 主控修正后的口径）
///
/// 停顿期画面**不冻结**：回到 `idle` 槽的循环动画继续播（那一圈 120 帧 /
/// 9999ms 自带闭眼、单眼眨、呼吸）。「停」指的是**不再换别的动作**。
/// 所以本文件只产出**时长**；停顿时显示哪张图由 `PlaybackDecision` 决定。
///
/// ## 公式（设计 §2.2.2，逐字落地）
///
/// | 档 | 原始区间 | 公式 |
/// |---|---|---|
/// | `idle`（常规待机） | 3000–9000 | `clamp(2000 + roundMs*(0.25+0.30u), 3000, 9000)` |
/// | `drowsy`（困了） | 6000–15000 | `clamp(4000 + roundMs*(0.50+0.50u), 6000, 15000)` |
/// | `intro`（首次进入） | 800–1500 | `800 + 700u`（与圈长无关） |
///
/// 再乘两个乘子（不新增状态）：
/// - 空闲深度 `depth`：`<10min: 1.0` / `10–60min: 1.4` / `>60min: 2.0`；
/// - 安静模式 `quiet`：关 `1.0` / 开 `2.0`；
/// - 最终 `restMs = min(20000, round(raw * depth * quiet / 50) * 50)`。
///
/// `u` 取 `[0, 1)`（`Random.nextDouble` 的值域），取整到 50ms 是为了让
/// 日志与门禁读数可逐字比对：浮点毫秒写进日志会出现 `4199.999` 这类噪声。
///
/// ## 随机源纪律（设计 §2.2.3）
///
/// **不复用** `ActionPicker` / `PresenceCoordinator` 的
/// `Random()`：节奏 RNG 与动作 RNG 一旦共用，「调停顿分布」会顺带改变
/// 「抽到哪条动作」，两个变量锁死在一起就没法各自回归。
library;

import 'dart:math';

/// 停顿档位。
enum IdleRestKind {
  /// 首次进入（打开对话页 / 浮窗从隐藏恢复 / 换 pack 根后第一次）。
  intro('intro'),

  /// 常规待机（`SceneId.idle`）。
  idle('idle'),

  /// 困了（`SceneId.drowsy`）。
  drowsy('drowsy');

  const IdleRestKind(this.wire);

  /// 稳定 wire 值（日志与门禁按它筛，不按 `name`）。
  final String wire;
}

/// 空闲深度三档（设计 §2.2.2）。
enum IdleDepth {
  /// 距上次真实用户交互 < 10 分钟。
  fresh('fresh', 1.0),

  /// 10–60 分钟。
  settled('settled', 1.4),

  /// > 60 分钟。
  longIdle('long-idle', 2.0);

  const IdleDepth(this.wire, this.multiplier);

  final String wire;
  final double multiplier;

  /// 按「距上次真实用户交互」的时长取档。
  ///
  /// **起点是真实用户交互，不是 1Hz `idleTick`**（设计 §2.2.2）：
  /// `idleTick` 只推进时钟，若拿它当起点，深度永远停在 `fresh`。
  static IdleDepth fromIdleDuration(Duration sinceInteraction) {
    if (sinceInteraction >= IdleRhythmConfig.longIdleAfter) {
      return IdleDepth.longIdle;
    }
    if (sinceInteraction >= IdleRhythmConfig.settledAfter) {
      return IdleDepth.settled;
    }
    return IdleDepth.fresh;
  }
}

/// 编译期参数（设计 §2.4：**不进 manifest、不进 `SeatArtTuningStore`**）。
///
/// 理由：前者是外部可下载资源，包作者写一个字段就能改变用户看到的节奏；
/// 后者的语义是「逐素材缩放偏移 + 手动钉住」，它的 `manualArtKey != null`
/// 已经意味着暂停自动播放，塞全局节奏参数会让调试面板承担产品开关职责。
abstract final class IdleRhythmConfig {
  /// 一条动作播几圈就停。**固定 1 圈**：不是包属性，包作者不能决定观感。
  static const int roundCount = 1;

  /// 取整粒度（ms）。
  static const int granularityMs = 50;

  /// 最终上限（ms）。安静模式 × 2 也压不过它。
  static const int absoluteMaxMs = 20000;

  // ── idle 档 ──────────────────────────────────────────────────────────
  static const int idleBaseMs = 2000;
  static const double idleSlopeMin = 0.25;
  static const double idleSlopeSpan = 0.30;
  static const int idleMinMs = 3000;
  static const int idleMaxMs = 9000;

  // ── drowsy 档 ────────────────────────────────────────────────────────
  static const int drowsyBaseMs = 4000;
  static const double drowsySlopeMin = 0.50;
  static const double drowsySlopeSpan = 0.50;
  static const int drowsyMinMs = 6000;
  static const int drowsyMaxMs = 15000;

  // ── intro 档（与圈长无关） ───────────────────────────────────────────
  static const int introBaseMs = 800;
  static const double introSlopeSpan = 700;
  static const int introMinMs = 800;
  static const int introMaxMs = 1500;

  // ── 深度阈值 ─────────────────────────────────────────────────────────
  static const Duration settledAfter = Duration(minutes: 10);
  static const Duration longIdleAfter = Duration(minutes: 60);

  // ── 安静模式 ─────────────────────────────────────────────────────────
  static const double quietMultiplier = 2.0;

  /// 生产种子盐。
  ///
  /// 种子的用途是「同一天重启得到同一序列，跨日换新序列」：这既让现场取证
  /// 可复现（同一份日志能重放），又不会让用户觉得「每天都是同一套节奏」。
  /// 它**不读用户正文、不联网**。
  static const int seedSalt = 0x5EED_1D1E;

  /// 按本地日期播种（设计 §2.2.3：`seed = salt ^ (year*10000+month*100+day)`）。
  static int seedFor(DateTime localDate) {
    final int dayKey =
        localDate.year * 10000 + localDate.month * 100 + localDate.day;
    return seedSalt ^ dayKey;
  }
}

/// 一次停顿的乘子输入（设计 §2.4：`IdleRhythmSettings` 承载 seed/depth/quiet）。
class IdleRhythmSettings {
  const IdleRhythmSettings({
    this.depth = IdleDepth.fresh,
    this.quiet = false,
  });

  /// 空闲深度档。
  final IdleDepth depth;

  /// 安静模式（设置 → 沟通与协同页的开关）。
  final bool quiet;

  double get quietMultiplier =>
      quiet ? IdleRhythmConfig.quietMultiplier : 1.0;

  IdleRhythmSettings copyWith({IdleDepth? depth, bool? quiet}) =>
      IdleRhythmSettings(depth: depth ?? this.depth, quiet: quiet ?? this.quiet);

  @override
  String toString() => 'IdleRhythmSettings(depth: ${depth.wire}, quiet: $quiet)';
}

/// 纯函数部分：**逐点可验算**（G2 / G6 直接调它，不经过任何对象状态）。
abstract final class IdleRhythmMath {
  /// 原始停顿（未乘乘子，已按档位 clamp）。
  ///
  /// [u] 必须落在 `[0, 1)`；越界不抛，按端点收敛（门禁用例故意喂边界值）。
  static int rawMs({
    required IdleRestKind kind,
    required int roundMs,
    required double u,
  }) {
    final double unit = u.clamp(0.0, 1.0);
    switch (kind) {
      case IdleRestKind.intro:
        final double intro =
            IdleRhythmConfig.introBaseMs + IdleRhythmConfig.introSlopeSpan * unit;
        return intro
            .round()
            .clamp(IdleRhythmConfig.introMinMs, IdleRhythmConfig.introMaxMs);
      case IdleRestKind.idle:
        final double idle = IdleRhythmConfig.idleBaseMs +
            roundMs * (IdleRhythmConfig.idleSlopeMin +
                IdleRhythmConfig.idleSlopeSpan * unit);
        return idle
            .round()
            .clamp(IdleRhythmConfig.idleMinMs, IdleRhythmConfig.idleMaxMs);
      case IdleRestKind.drowsy:
        final double drowsy = IdleRhythmConfig.drowsyBaseMs +
            roundMs * (IdleRhythmConfig.drowsySlopeMin +
                IdleRhythmConfig.drowsySlopeSpan * unit);
        return drowsy
            .round()
            .clamp(IdleRhythmConfig.drowsyMinMs, IdleRhythmConfig.drowsyMaxMs);
    }
  }

  /// 乘乘子并取整到 [IdleRhythmConfig.granularityMs]，最后压 [IdleRhythmConfig.absoluteMaxMs]。
  static int withMultipliers(
    int rawMs, {
    required IdleDepth depth,
    required bool quiet,
  }) {
    final double quietMultiplier =
        quiet ? IdleRhythmConfig.quietMultiplier : 1.0;
    final double scaled = rawMs * depth.multiplier * quietMultiplier;
    final int stepped =
        (scaled / IdleRhythmConfig.granularityMs).round() *
            IdleRhythmConfig.granularityMs;
    return stepped.clamp(0, IdleRhythmConfig.absoluteMaxMs);
  }
}

/// 节奏策略：持有**自己的** [Random]，只产出时长。
///
/// 与 [IdleRhythmMath] 的分工：数学部分纯函数（门禁逐点验算），本类负责
/// 「取一次 `u`」与「套乘子」。两者分开是为了让 G6 的 10000 次采样既能验
/// 分布，又能在需要时跳过随机直接验公式。
class IdleRhythmPolicy {
  IdleRhythmPolicy({required Random random}) : _rng = random;

  /// 生产用「同日可复现」的种子（见 [IdleRhythmConfig.seedFor]）。
  factory IdleRhythmPolicy.forDate(DateTime localDate) =>
      IdleRhythmPolicy(random: Random(IdleRhythmConfig.seedFor(localDate)));

  /// 随机源。字段名与构造参数名**故意不同**（`random` vs `_rng`）：
  /// 同名会让 `prefer_initializing_formals` 要求写成 `this._random`，
  /// 而那会把私有字段名暴露成构造参数名。
  final Random _rng;

  /// 抽一次 `u`（诊断/门禁用：G6 要断言「前 64 项逐字节可复现」）。
  double nextUnit() => _rng.nextDouble();

  /// 下一次停顿的毫秒数（已乘乘子、已压上限）。
  int nextRestMs({
    required IdleRestKind kind,
    required int roundMs,
    IdleRhythmSettings settings = const IdleRhythmSettings(),
  }) {
    final int raw = IdleRhythmMath.rawMs(
      kind: kind,
      roundMs: roundMs,
      u: nextUnit(),
    );
    return IdleRhythmMath.withMultipliers(
      raw,
      depth: settings.depth,
      quiet: settings.quiet,
    );
  }

  /// 给定 `u` 的一次完整计算（门禁逐点验算用，不动 RNG 状态）。
  static int restMsFor({
    required IdleRestKind kind,
    required int roundMs,
    required double u,
    IdleRhythmSettings settings = const IdleRhythmSettings(),
  }) {
    final int raw = IdleRhythmMath.rawMs(kind: kind, roundMs: roundMs, u: u);
    return IdleRhythmMath.withMultipliers(
      raw,
      depth: settings.depth,
      quiet: settings.quiet,
    );
  }
}

/// 三层待机参数（批 IDLE-LAND；设计真源 `docs/reports/2026-11-23-三层待机与状态覆盖机制设计.md` §5.2）。
///
/// ## 它回答三个问题
///
/// 1. **多久之后才允许抽一次节目**（纯静期下限与上限）；
/// 2. **这一次抽中的概率是多少**（每小时次数按呼吸段时长折算）；
/// 3. **覆盖（忙态）连续持有画面多久必须回一段呼吸**。
///
/// 与 [IdleRhythmConfig] 的分工：那份管「一段呼吸多长」（已验收，本批不动），
/// 这份管「呼吸结束之后做什么」。两者都只许在本文件里定义，`ActionScheduler`
/// 里不许出现裸数字常量（设计 §5.1 第 1 条）。
///
/// ## 为什么不进设置界面
///
/// 设计 §5.1 第 4 条：新增参数一律不进设置界面。这些是产品观感参数，
/// 由本文件给默认值、由取证结果调默认值，不给用户开关。
class IdleLayerConfig {
  const IdleLayerConfig({
    this.microChancePerHour = 20,
    this.performanceChancePerHour = 3,
    this.microQuietFactor = 2.0,
    this.microQuietFloorMs = 6000,
    this.microQuietCeilMs = 30000,
    this.coverageMaxContinuousMs = 90000,
    this.coverageBreathMs = 6000,
    this.coverMinDwellMs = 800,
  });

  /// L2 待机小节目的抽取强度（次/小时）。
  final int microChancePerHour;

  /// L3 表演节目的抽取强度（次/小时）。
  final int performanceChancePerHour;

  /// 纯静期 = 最近一段呼吸时长 × 本系数，再夹到 floor–ceil。
  final double microQuietFactor;

  /// 纯静期下限（ms）。
  final int microQuietFloorMs;

  /// 纯静期上限（ms）。
  final int microQuietCeilMs;

  /// 覆盖连续持有画面的上限（ms）：到点必须插一段覆盖呼吸。
  final int coverageMaxContinuousMs;

  /// 覆盖呼吸窗时长（ms）。
  final int coverageBreathMs;

  /// 同一覆盖键的最小停留（ms）：不足该值的重触发只刷新内容、不重播。
  final int coverMinDwellMs;

  // ── 区间（设计 §5.2；越界由 [validate] 抛错，**不夹取**） ──────────
  static const int microChancePerHourMin = 6;
  static const int microChancePerHourMax = 60;
  static const int performanceChancePerHourMin = 0;
  static const int performanceChancePerHourMax = 12;
  static const double microQuietFactorMin = 1.0;
  static const double microQuietFactorMax = 4.0;
  static const int microQuietFloorMsMin = 3000;
  static const int microQuietFloorMsMax = 15000;
  static const int microQuietCeilMsMin = 15000;
  static const int microQuietCeilMsMax = 60000;
  static const int coverageMaxContinuousMsMin = 30000;
  static const int coverageMaxContinuousMsMax = 300000;
  static const int coverageBreathMsMin = 4000;
  static const int coverageBreathMsMax = 15000;
  static const int coverMinDwellMsMin = 400;
  static const int coverMinDwellMsMax = 2000;

  /// 分层随机源的种子盐（与节奏盐 [IdleRhythmConfig.seedSalt] 不同）。
  static const int layerSalt = 0x1DE0_0002;

  /// 分层种子：节奏种子异或本盐，保证两个随机流互不相关（设计 §2.8）。
  static int layerSeedFor(DateTime localDate) =>
      IdleRhythmConfig.seedFor(localDate) ^ layerSalt;

  /// 纯静期（ms）：最近一段呼吸 [breathUnitMs] × 系数，夹到 floor–ceil。
  int quietNeedMs(int breathUnitMs) {
    final double scaled = breathUnitMs * microQuietFactor;
    return scaled.round().clamp(microQuietFloorMs, microQuietCeilMs);
  }

  /// 单段命中概率：每小时 [ratePerHour] 次，按 [segmentMs] 折算。
  ///
  /// 必须用**本段**时长而不是累积呼吸时长，否则频率会翻倍（设计 §2.7）。
  double chanceFor(int ratePerHour, int segmentMs) {
    if (segmentMs <= 0) {
      return 0;
    }
    final double p = ratePerHour / 3600 * (segmentMs / 1000);
    return p > 1.0 ? 1.0 : p;
  }

  /// 校验四条硬约束与各自区间；**越界抛错，不夹取**（设计 §6.2 G4）。
  void validate() {
    _requireRange(
      'microChancePerHour',
      microChancePerHour,
      microChancePerHourMin,
      microChancePerHourMax,
    );
    _requireRange(
      'performanceChancePerHour',
      performanceChancePerHour,
      performanceChancePerHourMin,
      performanceChancePerHourMax,
    );
    _requireRange(
      'microQuietFactor',
      microQuietFactor,
      microQuietFactorMin,
      microQuietFactorMax,
    );
    _requireRange(
      'microQuietFloorMs',
      microQuietFloorMs,
      microQuietFloorMsMin,
      microQuietFloorMsMax,
    );
    _requireRange(
      'microQuietCeilMs',
      microQuietCeilMs,
      microQuietCeilMsMin,
      microQuietCeilMsMax,
    );
    _requireRange(
      'coverageMaxContinuousMs',
      coverageMaxContinuousMs,
      coverageMaxContinuousMsMin,
      coverageMaxContinuousMsMax,
    );
    _requireRange(
      'coverageBreathMs',
      coverageBreathMs,
      coverageBreathMsMin,
      coverageBreathMsMax,
    );
    _requireRange(
      'coverMinDwellMs',
      coverMinDwellMs,
      coverMinDwellMsMin,
      coverMinDwellMsMax,
    );

    // ① 表演强度不得高于小节目的四分之一：否则「待机」会变成演出频道。
    if (performanceChancePerHour > microChancePerHour * 0.25) {
      throw ArgumentError.value(
        performanceChancePerHour,
        'performanceChancePerHour',
        '必须 ≤ microChancePerHour × 0.25（当前 micro=$microChancePerHour）',
      );
    }
    // ② 纯静期下限不得低于 6000ms：这是「演完必须有纯静期」的底线。
    if (microQuietFloorMs < 6000) {
      throw ArgumentError.value(
        microQuietFloorMs,
        'microQuietFloorMs',
        '不得小于 6000（纯静期下限）',
      );
    }
    if (microQuietFloorMs > microQuietCeilMs) {
      throw ArgumentError.value(
        microQuietFloorMs,
        'microQuietFloorMs',
        '不得大于 microQuietCeilMs（$microQuietCeilMs）',
      );
    }
    // ③ 上下限必须严格递增，否则 [quietNeedMs] 的夹取区间退化。
    if (microQuietCeilMs <= microQuietFloorMs) {
      throw ArgumentError.value(
        microQuietCeilMs,
        'microQuietCeilMs',
        '必须大于 microQuietFloorMs（$microQuietFloorMs）',
      );
    }
    // ④ 覆盖呼吸窗不得长于纯静期上限：否则覆盖结束的呼吸会比一次纯静期还长。
    if (microQuietCeilMs < coverageBreathMs) {
      throw ArgumentError.value(
        coverageBreathMs,
        'coverageBreathMs',
        '不得大于 microQuietCeilMs（$microQuietCeilMs）',
      );
    }
  }

  static void _requireRange(
    String name,
    num value,
    num min,
    num max,
  ) {
    if (value < min || value > max) {
      throw ArgumentError.value(value, name, '越界，允许区间 $min–$max');
    }
  }

  @override
  String toString() =>
      'IdleLayerConfig(micro: $microChancePerHour/h, performance: '
      '$performanceChancePerHour/h, quiet: $microQuietFloorMs–$microQuietCeilMs, '
      'coverBreath: $coverageBreathMs, coverMax: $coverageMaxContinuousMs)';
}

