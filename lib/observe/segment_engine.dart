/// 活动段引擎（契约 `08` §8.9.3、§8.3.4；V33、V34）。
///
/// ## 一条铁律：时长只由 `obs_events` 算
///
/// §8.3.4 原文：
///
/// > 时长由程序算，模型输出里的时长结论被拦截。
///
/// `obs_events` 是「活动持续时长」的**唯一权威来源**（§8.9.3）。
/// 段引擎算时长只读它，不读模型输出——因为拼图是**离散采样点**，
/// 六帧之间的空隙没有证据。模型从六个点编出一段连续时长，
/// 会把所有下游推断污染掉（那正是 `DurationClaimGuard` 要拦的东西）。
///
/// ## 段的纠正规则（§8.9.3）
///
/// > 用户纠正改写整段——改 `primaryLabel` + `labelSource=user_corrected`，
/// > **追加一条修订，不覆盖原值**；低置信段降为 `unknown` 归档，**不删除**。
///
/// 两条都要落成结构：
/// - 「追加不覆盖」→ [SegmentRevision] 链，原段保留；
/// - 「降为 unknown 归档」→ [SegmentArchival]，不是删除。
library;

import 'understanding_validator.dart' show WellbeingBoundary;

/// 活动标签闭集（与 `understanding_validator.dart` 的 `ActivityLabel` 同义）。
///
/// 段标签来自模型给的活动标签，但**段标签允许 `mixed`**：
/// 一段里可能既有工作又有娱乐（§8.9.3 的 `mixJson`）。
/// 那个 `mixed` 是**段的属性**，不是模型的第七个标签——
/// 所以它在本文件独立定义，不去改 `ActivityLabel` 的七值闭集。
enum SegmentLabel {
  focusedWork('focused_work'),
  entertainment('entertainment'),
  communication('communication'),
  informationSeeking('information_seeking'),
  transactions('transactions'),
  systemOps('system_ops'),
  unknown('unknown'),

  /// 混合（一段里多种活动）。**只用于段标签，不用于逐帧标签。**
  mixed('mixed');

  const SegmentLabel(this.wire);

  final String wire;

  static SegmentLabel? tryParse(String? value) {
    for (final SegmentLabel l in values) {
      if (l.wire == value) return l;
    }
    return null;
  }

  /// 逐帧标签的七值闭集（不含 `mixed`）。
  static const List<String> frameLevelWires = <String>[
    'focused_work',
    'entertainment',
    'communication',
    'information_seeking',
    'transactions',
    'system_ops',
    'unknown',
  ];
}

/// 段标签的来源（`activity_segments.labelSource` 三值闭集）。
enum LabelSource {
  /// 由确定性规则切段（时间相邻 + 同一包名/活动）。
  rule('rule'),

  /// 由模型判定。
  model('model'),

  /// 用户纠正过。
  userCorrected('user_corrected');

  const LabelSource(this.wire);

  final String wire;

  static LabelSource? tryParse(String? value) {
    for (final LabelSource s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  static const List<String> allWires = <String>[
    'rule',
    'model',
    'user_corrected',
  ];
}

/// 一条观察事件（`obs_events` 的最小读模型）。
///
/// **它是段引擎的唯一输入**：段的起止、时长、占比全部由它算。
class ObsEventRecord {
  const ObsEventRecord({
    required this.id,
    required this.occurredAt,
    required this.kind,
    this.packageName,
    this.activity,
    this.value,
  });

  final String id;

  /// 事件发生时刻（墙钟毫秒）。
  final DateTime occurredAt;

  /// 九类闭集之一（`window` / `screen` / `rotation` / `input_pulse` /
  /// `input_settle` / `interaction` / `dropped` / `throttled` / `failed`）。
  final String kind;

  final String? packageName;
  final String? activity;

  /// 事件值（`off` / `keyguard` / `portrait` / `dropped` …）。
  final String? value;

  /// 是否属于「活动切换」类事件（只有这类才切段）。
  ///
  /// `screen`/`rotation`/`dropped`/`throttled`/`failed` 是**状态或故障**事件，
  /// 它们不进段边界——把它们当边界会让「灭屏 3 秒」变成一个新段，
  /// 而那个段的内容是「没有内容」。
  bool get isActivityBoundary =>
      kind == 'window' || kind == 'interaction' || kind == 'input_settle';

  /// 是否为「用户排除」类事件。
  bool get isExclusion => kind == 'screen' && value == 'excluded';
}

/// 一个活动段（`activity_segments` 的最小写模型）。
class ActivitySegment {
  const ActivitySegment({
    required this.id,
    required this.startAt,
    required this.endAt,
    required this.primaryLabel,
    required this.labelSource,
    required this.confidenceMilli,
    required this.obsRange,
    this.mixJson,
    this.interleaved = false,
    this.wellbeingFlags,
  });

  final String id;
  final DateTime startAt;
  final DateTime endAt;
  final SegmentLabel primaryLabel;
  final LabelSource labelSource;

  /// 置信度（毫表示，0–1000，避免浮点）。
  final int confidenceMilli;

  /// `fromEventId..toEventId`。
  final String obsRange;

  /// 混合标签 JSON。
  final String? mixJson;

  /// 是否多任务交替（`1` 时抑制候选，§8.9.4）。
  final bool interleaved;

  /// wellbeing 风险信号（§8.4.4：只出信号，不出情绪事实断言）。
  final String? wellbeingFlags;

  /// **时长**。它由 `endAt - startAt` 算，而这两个值来自 `obs_events`。
  Duration get duration => endAt.difference(startAt);

  /// 时长（分钟，用于候选的「偏离多久」字段）。
  int get durationMinutes => duration.inMinutes;

  /// 是否低置信（需要降为 `unknown` 归档）。
  ///
  /// 阈值来自配置，**不写死**——本类只接受调用方传入的阈值。
  bool isLowConfidence(int thresholdMilli) => confidenceMilli < thresholdMilli;
}

/// 一条段的修订（§8.9.3「追加一条修订，不覆盖原值」）。
///
/// **修订链而不是原地改**：`supersedes` 指向被修订的前一段，
/// 前一段保留在库里。这样「用户改过什么」永远可查（V34 的判据
/// 是「用户改写段标签后**原值仍可查**」）。
class SegmentRevision {
  const SegmentRevision({
    required this.segment,
    required this.supersedes,
    required this.revisedAt,
    this.revisedBy,
    this.previousLabel,
    this.previousLabelSource,
  });

  /// 修订后的段（`labelSource` 必须是 `userCorrected`）。
  final ActivitySegment segment;

  /// 被修订的前一段 ID。
  final String supersedes;

  final DateTime revisedAt;

  /// 修订者（`user`；系统侧不得代改）。
  final String? revisedBy;

  /// **被改写掉的原值**（§8.9.3「追加一条修订，不覆盖原值」；V34）。
  ///
  /// 原值本来可以靠 `supersedes` 回查前一段，这里再带一份的理由不是省事：
  /// 修订链是**导出件**（用户要能看见「我改过什么」）。只带 ID 的导出
  /// 在库里查不到原行时（保留期滚动已经把它滚掉）就自证不了原值，
  /// V34 的判据「原值仍可查」随之失效。带上原值让这条判据**不依赖
  /// 那一行还活着**。
  final SegmentLabel? previousLabel;

  /// 原值的来源（`rule` / `model`）。与 [previousLabel] 同生同灭。
  final LabelSource? previousLabelSource;

  /// 形态校验：修订必须指向别的段、且来源是用户纠正。
  bool get isValid =>
      supersedes != segment.id &&
      segment.labelSource == LabelSource.userCorrected;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': segment.id,
    'supersedes': supersedes,
    'revisedAt': revisedAt.toIso8601String(),
    'labelSource': segment.labelSource.wire,
    'primaryLabel': segment.primaryLabel.wire,
    if (previousLabel != null) 'previousLabel': previousLabel!.wire,
    if (previousLabelSource != null)
      'previousLabelSource': previousLabelSource!.wire,
    if (revisedBy != null) 'revisedBy': revisedBy,
  };
}

/// 一次用户纠正的**作用域**（§8.4.3；V18）。
///
/// ## 判据的形状
///
/// V18 要的不是「纠正生效了」，而是「**只有**这一段被改」。常见的错法
/// 是把这条纠正当成规则：用户说「这段不是娱乐，是在查资料」，于是引擎
/// 把所有 `entertainment` 段、或所有同包名同活动的段一并改掉——那是拿
/// 一次用户输入当对**其他画面**的事实断言，而 §8.4.3 明确不许「同类画面
/// 的模型标签被强制改写」。
///
/// ## 为什么本类在结构上表达不了「扩散」
///
/// 它只有一个 `revised`（新段）与 `untouched`（原样保留的其余段），
/// **没有**批量改写的入口，也没有 `propagate` 这类布尔开关。想扩散必须动
/// 这个类的结构，而动结构会在 `observation_audit_chain_test.dart` 的
/// V18 组里红。
class SegmentCorrection {
  const SegmentCorrection({
    required this.revision,
    required this.revised,
    required this.original,
    required this.untouched,
  });

  /// 修订记录（含 `supersedes` 与被改写前的原值）。
  final SegmentRevision revision;

  /// 改写后的那一段（`labelSource=user_corrected`）。
  final ActivitySegment revised;

  /// 被纠正那一段的**原段对象**（V34「原值仍可查」的载体）。
  final ActivitySegment original;

  /// 其余段：**逐字保留原对象**（不是重建的副本）。
  ///
  /// 保留原对象而不是复制，判据才落得下来：「第二段仍然是 `model`」
  /// 是同一个实例的同一个字段，不是「看起来仍然像 model」。
  final List<ActivitySegment> untouched;

  /// 修订链导出口：原段**不删**，新段追加在最后（§8.9.3）。
  List<ActivitySegment> get projected => List<ActivitySegment>.unmodifiable(
    <ActivitySegment>[...untouched, original, revised],
  );

  /// 活跃段（呈现口）：新段顶替原段，其余不动。
  ///
  /// 两个口分开的理由是 §8.9.3 的两句话并不矛盾：「追加一条修订、
  /// 不覆盖原值」是**审计面**，「用户纠正改写整段」是**呈现面**。
  /// 只留一个列表就会二选一：要么原值在界面上重复出现，
  /// 要么原值根本查不到。
  List<ActivitySegment> get active => List<ActivitySegment>.unmodifiable(
    <ActivitySegment>[...untouched, revised],
  );

  /// 被改写的段数（V18 恒为 1）。
  int get revisedCount => 1;

  /// 按 ID 找纠正后的段形态（V18 的对照入口）。
  ActivitySegment? segmentById(String id) {
    if (id == revised.id) return revised;
    if (id == original.id) return original;
    for (final ActivitySegment s in untouched) {
      if (s.id == id) return s;
    }
    return null;
  }
}

/// 低置信段的归档动作（§8.9.3「降为 unknown 归档，不删除」）。
class SegmentArchival {
  const SegmentArchival({
    required this.segmentId,
    required this.reason,
    required this.archivedAt,
  });

  final String segmentId;

  /// `low-confidence`。
  final String reason;

  final DateTime archivedAt;

  /// **归档不是删除**：本类刻意没有任何 `delete` 语义的字段或方法。
  /// 归档的段仍然可查（只是不参与活跃投影）。
  bool get isDeletion => false;
}

/// 切段配置（**全部可配，不写死**）。
class SegmentConfig {
  const SegmentConfig({
    this.minSegmentDuration = const Duration(minutes: 1),
    this.maxGap = const Duration(minutes: 5),
    this.lowConfidenceThresholdMilli = 400,
  });

  /// 短于此值的段不独立成段（并入前一段）。
  ///
  /// 理由：30 秒的段在「他在干什么」这个问题上没有意义，
  /// 但会让段数爆炸、把真实的活动切成碎片。
  final Duration minSegmentDuration;

  /// 超过此间隔即断开成两个段。
  ///
  /// 与 `minSegmentDuration` 是两件事：前者防碎片化，后者防「睡了 8 小时
  /// 还被算成一个段」。
  final Duration maxGap;

  /// 低置信阈值（毫表示）。低于它的段降为 `unknown` 归档。
  final int lowConfidenceThresholdMilli;

  /// wellbeing「偏高」档：每小时活动切换次数达到此值（§8.4.4）。
  ///
  /// 口径是**每小时切换次数**而不是绝对次数：一段五分钟切三次与
  /// 一段两小时切三次是两件事，用绝对次数会把长段永远判成高风险。
  static const double wellbeingElevatedMinSwitchesPerHour = 12;

  /// wellbeing「高」档：每小时活动切换次数达到此值。
  ///
  /// 12 / 30 的取法：12 次/小时 = 每五分钟换一次，已经算碎；
  /// 30 次/小时 = 每两分钟换一次，是「一直在跳」的形态。
  /// **测试必须引用这两个常量**，重写魔数会让阈值调整时测试静默失效。
  static const double wellbeingHighMinSwitchesPerHour = 30;
}

/// 段引擎。
///
/// **它不判「这帧像不像在学习」**——那归模型（C7）。
/// 它只做三件确定性的事：
/// 1. 按事件时间与间隔切段；
/// 2. 由 `obs_events` 算每段时长与占比；
/// 3. 提供修订与归档的合法形态。
abstract final class SegmentEngine {
  /// 从事件流切段。
  ///
  /// [labelFor] 由调用方给（**模型判定的结果**），段引擎不自己判标签。
  /// 不给标签时段的 `primaryLabel` 为 `unknown`——那是「没有模型判定」
  /// 的诚实表达，不是「猜一个」。
  static List<ActivitySegment> segment({
    required List<ObsEventRecord> events,
    required SegmentConfig config,
    SegmentLabel Function(ObsEventRecord event)? labelFor,
    int Function(ObsEventRecord event)? confidenceFor,
    LabelSource Function(ObsEventRecord event)? labelSourceFor,
    bool Function(ObsEventRecord event)? interleavedFor,
    String idPrefix = 'seg',
  }) {
    final List<ObsEventRecord> sorted = List<ObsEventRecord>.of(events)
      ..sort(
        (ObsEventRecord a, ObsEventRecord b) =>
            a.occurredAt.compareTo(b.occurredAt),
      );

    final List<ObsEventRecord> boundaries = <ObsEventRecord>[
      for (final ObsEventRecord e in sorted)
        if (e.isActivityBoundary) e,
    ];

    if (boundaries.isEmpty) return const <ActivitySegment>[];

    // 最后一个已知事件的时刻。**最后一段的终点取它，不取 `start + maxGap`**：
    // 用 maxGap 外推等于凭空造时长，而时长必须由 `obs_events` 算（§8.3.4）。
    final DateTime lastKnownAt = sorted.last.occurredAt;

    // 先按「边界到边界」切出原始段，再合并过短的。
    //
    // **maxGap 的语义是「超过它即断开」**（§8.9.6 的段配置）：我们在 t=0 看到
    // 某活动、下一条边界在 t=10，只能声称「至少持续到 t=0」，不能声称
    // 「持续了 10 分钟」——中间没有任何证据。所以每段的终点被钳到
    // `start + maxGap`。这也是「时长只由 obs_events 算」的严格读法：
    // 事件之间的空隙不是时长，是**未观测**。
    final List<_RawSpan> raw = <_RawSpan>[];
    for (int i = 0; i < boundaries.length; i++) {
      final ObsEventRecord start = boundaries[i];
      final DateTime upper;
      final String toId;
      if (i + 1 < boundaries.length) {
        upper = boundaries[i + 1].occurredAt;
        toId = boundaries[i + 1].id;
      } else {
        // 最后一条边界：证据只到最后一个已知事件。
        upper = lastKnownAt;
        toId = start.id;
      }
      final DateTime clampedUpper = start.occurredAt.add(config.maxGap);
      final DateTime end =
          upper.isBefore(clampedUpper) ? upper : clampedUpper;

      // 零长度（最后一条边界就是最后一个事件）：**不成段**。
      // 它不并入前一段——并入会凭空延长前一段的时长。
      if (end.difference(start.occurredAt) <= Duration.zero) continue;

      raw.add(
        _RawSpan(
          event: start,
          startAt: start.occurredAt,
          end: end,
          fromId: start.id,
          toId: toId,
        ),
      );
    }

    // 合并：短于 minSegmentDuration 的段并入前一段。
    //
    // 并入时**终点仍受 maxGap 钳制**：前一段的起点决定它能声称多久。
    // 不重新钳制的话，一次合并就能把「未观测的空隙」变成时长。
    final List<_RawSpan> merged = <_RawSpan>[];
    for (final _RawSpan span in raw) {
      final Duration d = span.end.difference(span.startAt);
      if (d < config.minSegmentDuration && merged.isNotEmpty) {
        final _RawSpan prev = merged.removeLast();
        final DateTime prevCeiling = prev.startAt.add(config.maxGap);
        final DateTime candidate = span.end;
        final DateTime end =
            candidate.isBefore(prevCeiling) ? candidate : prevCeiling;
        merged.add(
          _RawSpan(
            event: prev.event,
            startAt: prev.startAt,
            end: end,
            fromId: prev.fromId,
            toId: span.toId,
          ),
        );
        continue;
      }
      merged.add(span);
    }

    final List<ActivitySegment> out = <ActivitySegment>[];
    for (int i = 0; i < merged.length; i++) {
      final _RawSpan span = merged[i];
      // 合并后仍然过短（例如整段只有一条边界、且与最后事件同一时刻）：
      // 不成段。**不成段不等于丢事件**——事件仍在 `obs_events` 里。
      if (span.end.difference(span.startAt) < config.minSegmentDuration &&
          out.isEmpty) {
        continue;
      }

      final SegmentLabel label = labelFor == null
          ? SegmentLabel.unknown
          : labelFor(span.event);
      final int confidence =
          confidenceFor == null ? 0 : confidenceFor(span.event);
      final LabelSource source = labelSourceFor == null
          ? (labelFor == null || label == SegmentLabel.unknown
                ? LabelSource.rule
                : LabelSource.model)
          : labelSourceFor(span.event);
      final bool isInterleaved =
          interleavedFor != null && interleavedFor(span.event);

      // 段内活动切换次数：本段时间窗里落了多少条活动边界事件。
      // **只数时间窗内的**：窗外的切换属于别的段，算进来会让相邻两段
      // 拿到同一个数字，那就不是「这一段的密度」了。
      final int switches = boundaries
          .where(
            (ObsEventRecord e) =>
                !e.occurredAt.isBefore(span.startAt) &&
                e.occurredAt.isBefore(span.end),
          )
          .length;

      out.add(
        ActivitySegment(
          id: '$idPrefix-$i',
          startAt: span.startAt,
          endAt: span.end,
          primaryLabel: label,
          // 没有模型判定时来源是 `rule`（确定性切段），不是 `model`。
          labelSource: source,
          confidenceMilli: confidence,
          obsRange: '${span.fromId}..${span.toId}',
          interleaved: isInterleaved,
          // **每段都写**（含 `none`）：留 null 会让「没有风险」与
          // 「没算过」在库里长得一样，下游分不开。
          wellbeingFlags: wellbeingFlagsFor(
            switches: switches,
            duration: span.end.difference(span.startAt),
          ),
        ),
      );
    }
    return out;
  }

  /// 由段内活动切换密度算 wellbeing 信号（§8.4.4）。
  ///
  /// 产出形态固定是 `wellbeing_risk:<level>`：`WellbeingBoundary` 只认
  /// 这一个前缀（闭集 none/elevated/high），换个写法下游会当作没信号。
  ///
  /// **只出信号，不出结论**：本函数不知道「用户难不难过」，它只知道
  /// 「这一段的切换频率有多高」。信号与结论的边界在契约里是硬的。
  static String wellbeingFlagsFor({
    required int switches,
    required Duration duration,
  }) {
    // 一次切换 = 一条边界事件之后的「换了个活动」。段首那条不算切换。
    final int transitions = switches > 1 ? switches - 1 : 0;
    final double hours = duration.inSeconds / 3600.0;
    if (hours <= 0 || transitions <= 0) {
      return '${WellbeingBoundary.signalPrefix}none';
    }
    final double perHour = transitions / hours;
    if (perHour >= SegmentConfig.wellbeingHighMinSwitchesPerHour) {
      return '${WellbeingBoundary.signalPrefix}high';
    }
    if (perHour >= SegmentConfig.wellbeingElevatedMinSwitchesPerHour) {
      return '${WellbeingBoundary.signalPrefix}elevated';
    }
    return '${WellbeingBoundary.signalPrefix}none';
  }

  /// 算每段的占比（按 `obs_events` 的总覆盖时长）。
  ///
  /// **分母是段时长之和，不是墙钟总时长**：用户没有观察数据的时间
  /// 不该被算进「他在干什么」的分母里——那会把占比系统性压低。
  static Map<String, double> proportions(List<ActivitySegment> segments) {
    final int total = segments.fold<int>(
      0,
      (int sum, ActivitySegment s) => sum + s.duration.inMilliseconds,
    );
    if (total <= 0) return const <String, double>{};
    return <String, double>{
      for (final ActivitySegment s in segments)
        s.id: s.duration.inMilliseconds / total,
    };
  }

  /// 由段构造一条用户修订（§8.9.3）。
  ///
  /// **新 ID、指向旧段、来源必须是 `userCorrected`**——三条一起构成
  /// 「追加不覆盖」的可执行形态。原标签与原来源同时进修订记录
  /// （V34「原值仍可查」，理由见 [SegmentRevision.previousLabel]）。
  static SegmentRevision revise({
    required ActivitySegment original,
    required SegmentLabel newLabel,
    required DateTime at,
    required int confidenceMilli,
  }) => SegmentRevision(
    segment: ActivitySegment(
      id: '${original.id}-rev-${at.millisecondsSinceEpoch}',
      startAt: original.startAt,
      endAt: original.endAt,
      primaryLabel: newLabel,
      labelSource: LabelSource.userCorrected,
      confidenceMilli: confidenceMilli,
      obsRange: original.obsRange,
      mixJson: original.mixJson,
      interleaved: original.interleaved,
      wellbeingFlags: original.wellbeingFlags,
    ),
    supersedes: original.id,
    revisedAt: at,
    revisedBy: 'user',
    previousLabel: original.primaryLabel,
    previousLabelSource: original.labelSource,
  );

  /// 应用一次用户纠正（§8.9.3 + §8.4.3；V34、V18）。
  ///
  /// 三件事同时成立才算对：
  /// 1. **追加不覆盖**：原段仍在投影列表里，且修订记录带着它的原值；
  /// 2. 新段 `labelSource=user_corrected`；
  /// 3. **作用域只有这一段**：其余段是同一批对象，同标签、同包名的段
  ///    一律不被改写（V18）。
  ///
  /// 找不到目标段时返回 null——**不猜**「用户大概是想改最近那一段」。
  static SegmentCorrection? applyCorrection({
    required List<ActivitySegment> segments,
    required String segmentId,
    required SegmentLabel newLabel,
    required DateTime at,
    required int confidenceMilli,
  }) {
    final int index = segments.indexWhere(
      (ActivitySegment s) => s.id == segmentId,
    );
    if (index < 0) return null;
    final ActivitySegment original = segments[index];
    final SegmentRevision revision = revise(
      original: original,
      newLabel: newLabel,
      at: at,
      confidenceMilli: confidenceMilli,
    );
    return SegmentCorrection(
      revision: revision,
      revised: revision.segment,
      original: original,
      untouched: List<ActivitySegment>.unmodifiable(<ActivitySegment>[
        for (int i = 0; i < segments.length; i++)
          if (i != index) segments[i],
      ]),
    );
  }

  /// 纠正是否应当传播到其他段（§8.4.3；V18）。
  ///
  /// **恒 false，且它存在的全部理由是把「传播」这个动作显式判死**：
  /// 调用方（设置页、对话里的「不是这样」入口）拿得到这个 API，
  /// 就等于拿到一条明确的答复——「同类画面」不构成改写依据。
  /// 没有这个方法时，实现者会自己去补一段「按标签批量改」的代码；
  /// 有了它，那条路有个名字，而且名字后面写着 false。
  static bool shouldPropagateCorrection({
    required ActivitySegment corrected,
    required ActivitySegment candidate,
  }) => false;

  /// 低置信段是否需要归档。
  static SegmentArchival? archiveIfLowConfidence({
    required ActivitySegment segment,
    required SegmentConfig config,
    required DateTime at,
  }) {
    if (!segment.isLowConfidence(config.lowConfidenceThresholdMilli)) {
      return null;
    }
    return SegmentArchival(
      segmentId: segment.id,
      reason: 'low-confidence',
      archivedAt: at,
    );
  }

  /// 段时长之和（供「今天观察了多少」这类呈现，**不是内容判断**）。
  static Duration totalObserved(List<ActivitySegment> segments) =>
      segments.fold<Duration>(
        Duration.zero,
        (Duration sum, ActivitySegment s) => sum + s.duration,
      );
}

/// 切段过程中的一个原始跨度（内部用）。
class _RawSpan {
  const _RawSpan({
    required this.event,
    required this.startAt,
    required this.end,
    required this.fromId,
    required this.toId,
  });

  /// 段起始事件（**标签与置信度从它取**，因为它们描述的是「这一刻在做什么」）。
  final ObsEventRecord event;

  /// 段起点时刻（= `event.occurredAt`，单独存是为了让合并时不必重建事件）。
  final DateTime startAt;

  final DateTime end;
  final String fromId;
  final String toId;
}
