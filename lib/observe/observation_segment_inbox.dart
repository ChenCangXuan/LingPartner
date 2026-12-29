/// 观察段收件箱（RW-20；`02` §2.11.1 规则 1/2、§2.11.3；`08` §8.9.3）。
///
/// ## 它拦的是哪个失败形态
///
/// 观察链路的产物是三级：帧 → 事件 → **活动段**。RW-20 的判据原文是
/// 「活动变化后队列只新增活动段条目（**条数 = 段数，不是帧数**）」。
/// 首版如果让帧当条目用，10 分钟静止画面就能塞进几十条「观察」行——那正是
/// 这条判据要防的东西。所以本类是**段与 Router 队列之间唯一的闸口**：
/// 帧从不进这里，只有切好的段进得来。
///
/// ## 为什么不是「所有段都 1:1 入队」
///
/// `02` §2.11.1 的规则 2 是**硬准入**：「活动段默认只落库不进上下文；
/// 只有**偏离候选**与 **wellbeing 信号**进队列」。全收等于用违反硬规则去
/// 换一条测试绿（`08` §8.5.3：不得用确定性代码替代语义判断，所以这里
/// **不造**「标签变化 = 偏离候选」这类代理判据）。于是 [offer] 只放行
/// wellbeing 信号段；`interleaved`（多任务交替）段一律拒——§8.9.4 原文
/// 「交替段催一句毫无价值」。
///
/// **这条准入的直接后果**：`activity_segments.wellbeing_flags` 目前没有
/// 生产者（`segment_engine.dart` 只定义字段与透传，全仓无赋值点），
/// 所以生产上本队列**常态为空**。那是规则 2 的预期结果，不是缺陷；
/// 等 wellbeing 判定接上，队列才会有内容。
///
/// ## 为什么去重键不是 `segment.id`
///
/// `segment_engine.dart` 的 id 是 `seg-$i`，`$i` 是**本次切段的局部下标**，
/// 每次从 0 起，跨窗口必然重复。按 id 去重会把「不同窗口的两条段」误判成
/// 同一条，于是第二条被静默吞掉。所以键取 `startAt|endAt`（D4）。
///
/// ## 为什么这里不返回 `AttentionItem`
///
/// `AttentionItem` 在 `lib/router/event_batch.dart`。若本文件 import 它，
/// `lib/observe/` 就反向依赖了 `lib/router/`——`test/observe/zero_write_test.dart`
/// 的 V37 import 白名单明令禁止（实测：一行 `import '../router/event_batch.dart';`
/// 即判红）。依赖方向只能是 Router 读观察段，不能是观察段读 Router。
/// 故本类产出中立的 [ObservationQueueEntry]，由 `conversation_runner.dart`
/// 翻成 `AttentionItem`（那一侧本来就在 Router 里）。
library;

import 'segment_engine.dart';
import 'understanding_validator.dart';

/// 一条「可以进 Router 队列」的观察段（**不是** `AttentionItem`）。
///
/// 它只带段自身的事实：时间、标签、wellbeing 信号。**不带任何帧信息**——
/// 没有 `frameId`，没有 `obs_frames`，也没有 `obsRange`（事件 id 链）：
/// 队列条目一旦能追溯到帧，下游就会开始按帧计数，RW-20 想守的粒度立刻失守。
class ObservationQueueEntry {
  const ObservationQueueEntry({
    required this.id,
    required this.startAt,
    required this.endAt,
    required this.label,
    required this.arrivedAt,
    this.wellbeingFlags,
    this.urgent = false,
    this.taskIdRef,
    this.planLabel,
    this.deviationMinutes,
    this.activitySummary,
    this.decisionId,
    this.planVersion,
  });

  /// 稳定键：`obs-seg-<startMs>-<endMs>`（与 [ObservationSegmentInbox.keyFor] 同源）。
  final String id;

  final DateTime startAt;
  final DateTime endAt;

  /// 段标签的 wire 值（`focused_work` / `mixed` …）。
  final String label;

  /// 入队时刻（不是段结束时刻）。
  final DateTime arrivedAt;

  /// wellbeing 信号（闭集 `wellbeing_risk:elevated|high`）。
  final String? wellbeingFlags;

  /// 是否需要立即叫醒伙伴（计划偏离超阈值时为 true）。
  final bool urgent;

  /// 偏离对应的任务引用（形如 `task:12`，不含正文隐私字段）。
  final String? taskIdRef;

  /// 计划名称（供对话与唤醒模板参考）。
  final String? planLabel;

  /// 持续偏离分钟数（仅由程序时钟算出）。
  final int? deviationMinutes;

  /// 视觉理解给出的一句画面摘要。
  final String? activitySummary;

  /// 主动关怀决定编号（展示回执与回应的幂等键）。
  final String? decisionId;

  /// 候选所属计划版本（改期后旧候选作废）。
  final int? planVersion;

  /// 进上下文的正文：**只有时间段与标签**。
  ///
  /// 刻意不含帧 id、不含底层事件区间：条目的可读内容就是
  /// 「哪段时间在做什么、有没有 risk 信号或偏离」，绝不泄漏底层标识符。
  String get text {
    if (urgent && taskIdRef != null) {
      final String planPart =
          (planLabel != null && planLabel!.trim().isNotEmpty)
          ? '计划「${planLabel!.trim()}」'
          : '当前计划（$taskIdRef）';
      final String minsPart = deviationMinutes == null
          ? ''
          : '，已持续约 $deviationMinutes 分钟';
      final String summaryPart =
          (activitySummary != null && activitySummary!.trim().isNotEmpty)
          ? '（画面：${activitySummary!.trim()}）'
          : '';
      return '计划偏离提醒 ${_stamp(startAt)}-${_stamp(endAt)}：$planPart 与当前活动 $label 不一致$minsPart$summaryPart';
    }
    final String signal = wellbeingFlags == null ? '' : '（$wellbeingFlags）';
    return '观察段 ${_stamp(startAt)}-${_stamp(endAt)} $label$signal';
  }

  /// 对齐摘要文本（供 `PartnerTurnRequest.alignmentStatus` 注入）。
  String alignmentStatusLine() {
    final String planPart = (planLabel != null && planLabel!.trim().isNotEmpty)
        ? '「${planLabel!.trim()}」'
        : (taskIdRef ?? '当前计划');
    final String minsPart = deviationMinutes == null
        ? ''
        : '持续约 $deviationMinutes 分钟，';
    final String summaryPart =
        (activitySummary != null && activitySummary!.trim().isNotEmpty)
        ? '，画面：${activitySummary!.trim()}'
        : '';
    return '正在偏离$planPart：$minsPart活动 $label$summaryPart（taskRef=$taskIdRef）';
  }

  @override
  String toString() => text;
}

/// 月-日 时:分（不引 intl：本工程没这个依赖，且格式必须逐字稳定）。
String _stamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
}

/// 观察段收件箱：**段进、帧不进**，规则 2 硬准入，单次最多取 20 条。
///
/// 「不丢弃，只延后」（`02` §2.11.3）在这里落到两处：
/// 1. 容量 100 满时丢**最旧**一条并计 [dropped]（有界内存，不是静默消失）；
/// 2. [drain] 单次只取 20 条，其余**留在队列**，下一轮继续消费。
class ObservationSegmentInbox {
  ObservationSegmentInbox({
    int capacity = defaultCapacity,
    int drainLimit = defaultDrainLimit,
    DateTime Function()? clock,
  }) : capacity = capacity < 1 ? 1 : capacity,
       drainLimit = drainLimit < 1 ? 1 : drainLimit,
       _clock = clock ?? DateTime.now;

  /// 进程内唯一实例（`main.dart` 装配、对话页消费）。
  static final ObservationSegmentInbox instance = ObservationSegmentInbox();

  /// 单来源候选池上限。
  ///
  /// **它就是 `AttentionKind.sourcePoolLimit`（=100）**。本文件不能 import
  /// `lib/router/`（见文件头），所以这里写数值，跨层一致性由
  /// `test/router/observation_queue_test.dart` 断言（那里两侧都看得到）。
  static const int defaultCapacity = 100;

  /// 单次 drain 上限 = 单来源单轮上限。
  ///
  /// **它就是 `AttentionKind.observationSegment.limit`（=20）**；同上，
  /// 一致性由 `test/router/observation_queue_test.dart` 断言。
  static const int defaultDrainLimit = 20;

  /// 记住多少个历史去重键。
  ///
  /// 去重键必须活过 drain（否则同一段会在下一轮被重复投递），但也不能无限
  /// 增长（一天的段也有上千条）。取容量的 5 倍：足够覆盖「同一批窗口重复切段」
  /// 的时间尺度，单条键约 26 字节，量级可忽略。
  static const int maxRememberedKeys = defaultCapacity * 5;

  final int capacity;
  final int drainLimit;
  final DateTime Function() _clock;

  final List<ObservationQueueEntry> _pending = <ObservationQueueEntry>[];

  /// 最近一次被 `drain()` 取走的条目（按 id 索引），供回合失败原样退回。
  final Map<String, ObservationQueueEntry> _lastDrained =
      <String, ObservationQueueEntry>{};

  /// 已投放过的段键（`startAt|endAt`）。有界，见 [maxRememberedKeys]。
  final Set<String> _seen = <String>{};

  int _dropped = 0;

  /// 当前排队条数。
  int get length => _pending.length;

  /// 队列内是否有需要立即唤醒伙伴的紧急偏离候选。
  bool get hasUrgent => _pending.any((ObservationQueueEntry e) => e.urgent);

  /// 窥探当前队列中最新一条紧急偏离的对齐状态摘要（不消费）。
  String? latestUrgentAlignmentStatus() {
    for (int i = _pending.length - 1; i >= 0; i--) {
      final ObservationQueueEntry entry = _pending[i];
      if (entry.urgent) return entry.alignmentStatusLine();
    }
    return null;
  }

  /// 因容量满被丢掉的条数（**丢弃必须可数**，不能静默）。
  int get dropped => _dropped;

  /// 去重键（D4）：`startAt|endAt` 的毫秒值。
  ///
  /// 不用 `segment.id`：那是 `seg-$i`，跨窗口必重。
  static String keyFor(ActivitySegment segment) =>
      '${segment.startAt.millisecondsSinceEpoch}|'
      '${segment.endAt.millisecondsSinceEpoch}';

  /// 投一段进来。**返回是否被接收**。
  ///
  /// 三道闸按序判：
  /// 1. `interleaved` → 拒（§8.9.4）；
  /// 2. 不是 wellbeing 信号 → 拒（规则 2 硬准入）；`wellbeing_risk:none`
  ///    也算「没有信号」——放它进来等于「所有段都入队」；
  /// 3. 同 `startAt|endAt` 已投过 → 拒（D4 去重）。
  bool offer(ActivitySegment segment) {
    if (segment.interleaved) return false;
    final String? flags = segment.wellbeingFlags;
    if (!WellbeingBoundary.isAllowedSignal(flags)) return false;
    // 闭集里的 `none` 是「没有风险信号」，不是信号本身。放行它会让
    // 「显式标了 none 的每一段」都进队列——那就是 1:1 全收换个写法。
    if (WellbeingBoundary.levelOf(flags) == 'none') return false;

    final String key = keyFor(segment);
    if (_seen.contains(key)) return false;

    // 满则丢最旧（有界 100），并计数。
    while (_pending.length >= capacity) {
      _pending.removeAt(0);
      _dropped++;
    }

    _pending.add(
      ObservationQueueEntry(
        id:
            'obs-seg-${segment.startAt.millisecondsSinceEpoch}-'
            '${segment.endAt.millisecondsSinceEpoch}',
        startAt: segment.startAt,
        endAt: segment.endAt,
        label: segment.primaryLabel.wire,
        arrivedAt: _clock(),
        wellbeingFlags: flags,
      ),
    );
    _rememberKey(key);
    return true;
  }

  /// 投递一条持续偏离计划的紧急候选（与普通观察段共用同一收件箱与下游批处理闸门）。
  bool offerPlanDeviation({
    required String taskIdRef,
    String? planLabel,
    required DateTime windowStart,
    required DateTime windowEnd,
    required DateTime observedAt,
    required String activityLabel,
    required int deviationMinutes,
    String? activitySummary,
    String? decisionId,
    int? planVersion,
  }) {
    final String key = decisionId != null && decisionId.isNotEmpty
        ? 'dev|$taskIdRef|$decisionId'
        : 'dev|$taskIdRef|${windowStart.millisecondsSinceEpoch}|'
              '${observedAt.millisecondsSinceEpoch ~/ (5 * 60 * 1000)}';
    if (_seen.contains(key)) return false;

    while (_pending.length >= capacity) {
      _pending.removeAt(0);
      _dropped++;
    }

    _pending.add(
      ObservationQueueEntry(
        id: decisionId != null && decisionId.isNotEmpty
            ? 'obs-dev-$decisionId'
            : 'obs-dev-$taskIdRef-${observedAt.millisecondsSinceEpoch}',
        startAt: windowStart,
        endAt: windowEnd,
        label: activityLabel,
        arrivedAt: _clock(),
        urgent: true,
        taskIdRef: taskIdRef,
        planLabel: planLabel,
        deviationMinutes: deviationMinutes,
        activitySummary: activitySummary,
        decisionId: decisionId,
        planVersion: planVersion,
      ),
    );
    _rememberKey(key);
    return true;
  }

  void _rememberKey(String key) {
    _seen.add(key);
    while (_seen.length > maxRememberedKeys) {
      _seen.remove(_seen.first);
    }
  }

  /// 取走至多 [drainLimit] 条，其余**留在队列**（D3）。
  ///
  /// 为什么在源头限流而不是让下游 `batch.deferred` 接：`deferred` 全仓没有
  /// 消费方（`router_service.dart` 只把它写进一行日志），把超出部分交给它
  /// 等于静默丢弃。留在本队列里，下一轮自然接着取。
  List<ObservationQueueEntry> drain() {
    if (_pending.isEmpty) return const <ObservationQueueEntry>[];
    final int n = _pending.length < drainLimit ? _pending.length : drainLimit;
    final List<ObservationQueueEntry> taken = _pending.sublist(0, n);
    _pending.removeRange(0, n);
    _lastDrained
      ..clear()
      ..addEntries(
        taken.map((ObservationQueueEntry e) => MapEntry<String, ObservationQueueEntry>(e.id, e)),
      );
    return taken;
  }

  /// 把本轮取走但未展示的紧急关怀条目原样退回队首（按 id 去重、不突破容量）。
  void requeueCareByIds(Iterable<String> ids) {
    final Set<String> existing = <String>{
      for (final ObservationQueueEntry e in _pending) e.id,
    };
    final List<ObservationQueueEntry> restore = <ObservationQueueEntry>[];
    for (final String id in ids) {
      final ObservationQueueEntry? entry = _lastDrained[id];
      if (entry != null && existing.add(entry.id)) restore.add(entry);
    }
    if (restore.isEmpty) return;
    _pending.insertAll(0, restore);
    while (_pending.length > capacity) {
      _pending.removeLast();
      _dropped++;
    }
  }

  /// 诊断导出：队列里剩余条目的正文（供日志/排障对照）。
  ///
  /// 只导出 [ObservationQueueEntry.text]，因此**不可能**出现帧 id 或
  /// `obs_frames` 行——RW-20 的「队列导出里无 obs_frames 行」由结构保证，
  /// 不靠调用方自觉。
  List<String> dumpForDiagnostics() => <String>[
    for (final ObservationQueueEntry entry in _pending) entry.text,
  ];

  /// 清空（滑出授权/测试隔离用）。
  void clear() {
    _pending.clear();
    _seen.clear();
    _dropped = 0;
    _lastDrained.clear();
  }
}
