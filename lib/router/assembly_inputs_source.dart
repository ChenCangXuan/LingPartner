/// 装配期输入的生产端（契约 `04` §4.4.6，2026-11-09 新增）。
///
/// ## 这个文件补的是什么
///
/// §4.4.5 只定义了「装配器收什么、吐什么」，**没定义每个输入由谁生产**。
/// 生产侧的后果是：`conversation_runner.dart` 构造 `PartnerTurnRequest` 时只传了
/// 7 个字段，其余 8 个（`standingText` / `recallCandidates` / `recallSources` /
/// `alreadyInjected` / `indexIds` / `diffNotice` / `activitySegment` / `affinities`）
/// 全部落到构造默认空值。于是 `context_assembler.dart` 的三个段落分支全不成立，
/// `PartnerContextAssembler` 的 `isNotEmpty` 判假——**每轮 `contextAppend` 恒为空串，记忆一个字都
/// 没进 user message**。
///
/// 本文件就是那 8 个输入的**盘上生产端**：读 `personas/<key>/` 下的真实对象，
/// 产出装配器要的结构。它不装配、不打分、不写盘。
///
/// ## 三条纪律（§4.4.6 末段，逐条落到代码）
///
/// 1. **生产端不存在时如实留空，不伪造**。[TurnInputs.diffNotice] 由
///    `NetDiffObserver` 生产，进程里没有伙伴数据层时留 `null`；
///    [TurnInputs.affinities] 恒空表（缺上一轮提升器）。缺什么就空什么，
///    编一个「大概的净差」会让验收表上的「已实现」永远查不出问题。
/// 2. **生产端必须可达**：本类由 `PartnerConversationRunner` 构造参数注入，
///    从对话入口一路可达（`main.dart` 的接线见交付报告）。
/// 3. **`events` 与 `activitySegment` 不合并**：前者是 `ObservationSegmentInbox`
///    消费后即清的队列（`conversation_runner.dart` 的 `_attentionItems`），
///    后者是每轮都要带的锚点。所以 [activitySegment] 只能由**观察域自己的
///    读取器**给，绝不从 drain 出来的条目反推——队列空的那一轮锚点就会消失。
///
/// ## 为什么读盘走 `MemoryStore` 而不是裸文件句柄
///
/// `test/router/router_loop_test.dart` 的 RW-2 反向断言扫 `lib/router/**`，
/// 禁止出现裸文件/进程/套接字的构造调用。文件 IO 只能经
/// `MemoryStore.readRaw` / `listArea`（唯一心智读入口，且自带路径 jail）。
library;

import '../core/logging/app_logger.dart';
import '../data/memory/memory_content_fingerprint.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/net_diff_observer.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import 'chain_recall.dart';
import 'recall.dart';
import 'recall_service.dart';

/// 一次装配要用的输入（§4.4.6 输入表里那 8 个字段的载体）。
///
/// **名字不叫 `AssemblyInputs`**：`context_assembler.dart` 已有 `AssemblyInput`
/// （装配器的入参），两个只差一个字母的类型并存会让读代码的人反复看错。
class TurnInputs {
  const TurnInputs({
    this.standingText = '',
    this.recallCandidates = const <RecallCandidate>[],
    this.recallSources = const <RecallSource>[],
    this.alreadyInjected = const <String>{},
    this.alreadyInjectedFingerprints = const <String, String>{},
    this.indexIds = const <String>{},
    this.diffNotice,
    this.activitySegment,
    this.affinities = const <String, ObjectAffinity>{},
  });

  /// 八个输入全空的形态。
  ///
  /// **它就是 `PartnerTurnRequest` 那 8 个字段的构造默认值**（`router_service.dart`）。
  /// 「没注入生产端」时用它，旧行为逐字节不变——这是既有单测不传新参数也不变的前提。
  static const TurnInputs empty = TurnInputs();

  /// 常驻段正文。**本层恒空串**（见 [read] 的注释）。
  ///
  /// 常驻段的唯一真源是 `StandingProjection.standingText`（`04` §4.5.6）：
  /// 由 `lib/router/standing_summary.dart::StandingSummary.assemble` 在装配前
  /// 算出，再由 `RouterService` 填进 `AssemblyInput.standingText`。
  /// 本文件**不再自拼常驻条目**（旧的自拼条目路径已整段删除）。
  final String standingText;

  /// 情境召回候选（已过 persona/status 过滤，未打分）。
  final List<RecallCandidate> recallCandidates;

  /// 检索源（§4.5.3 的 eager / routed 分配输入）。
  ///
  /// **消费路径**：
  /// `RouterService._runRecall` 把它原样交给 `RecallQuery.sources`，由
  /// `RecallSourceAllocator` 按 §4.5.3 的 eager / routed 规则分配额度。装配器
  /// 不再读它——装配只消费召回结果，不自己召回（`04` §4.5.6）。
  final List<RecallSource> recallSources;

  /// 本代际已注入过的 ID（去重，§4.5.5 第 6 条）。
  final Set<String> alreadyInjected;

  /// 本代际已注入 ID 对应的内容指纹；用于识别同 ID 的修订版本。
  final Map<String, String> alreadyInjectedFingerprints;

  /// 已在 `MEMORY.md`（L3 索引）里出现过的对象 ID（供「覆盖即隐藏」剔除）。
  final Set<String> indexIds;

  /// 净差通知（§4.3.7）：由 [NetDiffObserver] 比对「上一轮基线与当前盘上状态」
  /// 算出的「加了什么/改了什么/撤了什么」，渲染好的文本直接进 user message 的
  /// 记忆变更段（永不进 system prompt）。
  ///
  /// 三组都空（或首次观察只有静默基线）时为 `null`；没有伙伴数据层、或观察器
  /// 抛错时同样留 `null`（`read` 永不抛）。
  final String? diffNotice;

  /// 当前 activity segment（观察域锚点）。
  ///
  /// 由注入的 `activitySegmentReader` 提供；没有注入就是 `null`——
  /// 「观察域还没接这条读取」的诚实表达，不从 `events` 队列反推。
  final String? activitySegment;

  /// 候选与当前活动段的关联特征（§4.7.3 下一轮提升的输入）。
  ///
  /// **恒空表**：需要**上一轮**的 `NextRoundPromoter` 结果。而
  /// `RouterService.respond` 只在轮内算 `promoteIds`（`router_service.dart`），
  /// 不把 `ObjectAffinity` 回吐（`ObjectAffinity` 的 tags/entities 来自观察域的
  /// 活动段投影，归 07 包）。空表时链式召回的「按需展开」不生效——那是缺上游，
  /// 不是本文件偷懒。
  final Map<String, ObjectAffinity> affinities;

}

/// `alreadyInjected` 的**代际级持有者**（§4.4.6 第 4 行）。
///
/// ## 为什么单立一个类而不是塞进 `PartnerSessionRegistry`
///
/// 先读了 `session_registry.dart`：它承载的是**会话身份**（主对话 / 自建会话 /
/// 派活方归属，RW-21 / RW-24），真源是 `worker_assignments` 表。往那里加一个
/// 「哪些记忆 ID 注入过」的集合，等于把**记忆注入状态**塞进**会话归属登记**——
/// 两件事的生命周期不同（归属跨进程落库，注入状态只活在当前代际），混在一起
/// 之后「清空代际」会变成「清空会话」，那是两个语义。
///
/// 契约 §4.4.6 的落点写的是「`PartnerSessionRegistry` 承载」，**这是可选的实现
/// 建议而不是判据**；判据是下面这条。
///
/// ## 判据（两条）
///
/// 1. **不同代际互不泄漏**：第二代不能继承第一代的去重表，同 ID 必须重新注入；
/// 2. **同一代际可切回**：按代际标签分别保留各自记录，最近使用的若干代际留在
///    有界 LRU 中，切回仍在保留期内的旧代际时恢复它自己的去重表。
///
/// ## 为什么有 [capacity]
///
/// 每代记录数有界（默认 512），代际数也有界（默认 8）。最坏情况只是很久以前
/// 注入过的那条被重新注入，而不是无界内存或永久吞记忆。
class GenerationInjectionLedger {
  GenerationInjectionLedger({
    int capacity = defaultCapacity,
    int maxGenerations = defaultMaxGenerations,
  }) : capacity = capacity < 1 ? 1 : capacity,
       maxGenerations = maxGenerations < 1 ? 1 : maxGenerations;

  /// 默认上界（见类注释的「为什么有 capacity」）。
  static const int defaultCapacity = 512;

  /// 默认保留的最近代际数。
  static const int defaultMaxGenerations = 8;

  final int capacity;
  final int maxGenerations;

  String? _generation;
  final Map<String, Set<String>> _idsByGeneration = <String, Set<String>>{};
  final Map<String, Map<String, String>> _fingerprintsByGeneration =
      <String, Map<String, String>>{};

  /// 当前代际标签（没读过任何代际时为 `null`）。
  String? get generation => _generation;

  /// 当前代际已记录的 ID 条数。
  int get length {
    final String? current = _generation;
    if (current == null) return 0;
    return _idsByGeneration[current]?.length ?? 0;
  }

  /// 取某代际的去重表（只读快照）。
  ///
  /// 读取会把该代际标记为最近使用；未保留的代际返回空集，不影响其它代际。
  Set<String> snapshotFor(String generation) {
    final Set<String>? existing = _idsByGeneration.remove(generation);
    if (existing == null) {
      _generation = generation;
      return const <String>{};
    }
    final Map<String, String> fingerprints =
        _fingerprintsByGeneration.remove(generation) ?? <String, String>{};
    _idsByGeneration[generation] = existing;
    _fingerprintsByGeneration[generation] = fingerprints;
    _generation = generation;
    return Set<String>.unmodifiable(existing);
  }

  /// 取某代际已记录 ID 的内容指纹（只读快照）。
  Map<String, String> fingerprintsFor(String generation) {
    final Set<String>? ids = _idsByGeneration.remove(generation);
    final Map<String, String>? existing =
        _fingerprintsByGeneration.remove(generation);
    if (ids == null || existing == null) {
      if (ids != null) _idsByGeneration[generation] = ids;
      if (existing != null) _fingerprintsByGeneration[generation] = existing;
      _generation = generation;
      return const <String, String>{};
    }
    _idsByGeneration[generation] = ids;
    _fingerprintsByGeneration[generation] = existing;
    _generation = generation;
    return Map<String, String>.unmodifiable(<String, String>{
      for (final MapEntry<String, String> entry in existing.entries)
        if (ids.contains(entry.key)) entry.key: entry.value,
    });
  }

  /// 记下某代际实际注入过的 ID。
  ///
  /// **调用点必须在注入之后**：`PartnerConversationRunner` 在
  /// `service.respond` 返回且 `result.ok` 时调用——失败的轮次不记，
  /// 否则用户重发同一句话时那条记忆会被当成「已注入」而不再出现。
  void record(
    String generation,
    Iterable<String> ids, {
    Map<String, String>? fingerprints,
  }) {
    final Set<String> target = _touchGeneration(generation);
    final Map<String, String> savedFingerprints =
        _fingerprintsByGeneration[generation]!;
    for (final String id in ids) {
      final String trimmed = id.trim();
      if (trimmed.isEmpty) continue;
      target.add(trimmed);
      final String? fingerprint = fingerprints?[trimmed] ?? fingerprints?[id];
      if (fingerprint != null && fingerprint.trim().isNotEmpty) {
        savedFingerprints[trimmed] = fingerprint;
      }
    }
    while (target.length > capacity) {
      final String evicted = target.first;
      target.remove(evicted);
      savedFingerprints.remove(evicted);
    }
    _evictGenerations();
  }

  /// 清空（滑出授权 / 显式换代 / 测试隔离用）。
  void clear() {
    _idsByGeneration.clear();
    _fingerprintsByGeneration.clear();
    _generation = null;
  }

  Set<String> _touchGeneration(String generation) {
    final Set<String> existing =
        _idsByGeneration.remove(generation) ?? <String>{};
    final Map<String, String> fingerprints =
        _fingerprintsByGeneration.remove(generation) ?? <String, String>{};
    _idsByGeneration[generation] = existing;
    _fingerprintsByGeneration[generation] = fingerprints;
    _generation = generation;
    _evictGenerations();
    return existing;
  }

  void _evictGenerations() {
    while (_idsByGeneration.length > maxGenerations) {
      final String oldest = _idsByGeneration.keys.first;
      _idsByGeneration.remove(oldest);
      _fingerprintsByGeneration.remove(oldest);
    }
  }
}

/// 装配期输入的生产端。**除净差基线外只读**：唯一会写盘的是净差观察器推进
/// `memory_baselines` 基线（那是「上一轮注入」的记忆，不推进就永远比对同一份
/// 基线）；心智对象本身在 `personas/` 下不会被本层写入。不改代际、不看时钟
/// （`now` 显式传入）。
class AssemblyInputsSource {
  AssemblyInputsSource({
    required this.store,
    required this.personaKey,
    GenerationInjectionLedger? ledger,
    Future<String?> Function()? activitySegmentReader,
    NetDiffObserver? diffObserver,
    this.candidateLimit = defaultCandidateLimit,
    Iterable<String>? sharedPersonaKeys,
  }) : _ledger = ledger ?? GenerationInjectionLedger(),
       // ignore: prefer_initializing_formals — 命名参数不能以下划线开头，私有字段只能这样赋
       _activitySegmentReader = activitySegmentReader,
       _sharedPersonaKeys = sharedPersonaKeys == null
           ? null
           : List<String>.unmodifiable(sharedPersonaKeys) {
    // 保留构造签名兼容：净差观察器（NetDiffObserver）仅服务后台巩固与审计，
    // 对话轮不再向提示词注入 `## 记忆变更` 噪音。
    diffObserver;
  }

  /// 心智读入口（唯一，自带路径 jail）。
  final MemoryStore store;

  final String personaKey;

  /// 候选池输出上限（读盘量仍随目录增长，见交付报告的「未验证」段）。
  static const int defaultCandidateLimit = 60;

  final int candidateLimit;

  final GenerationInjectionLedger _ledger;
  final Future<String?> Function()? _activitySegmentReader;
  final List<String>? _sharedPersonaKeys;
  final Map<String, Map<String, String>> _lastCandidateFingerprints =
      <String, Map<String, String>>{};

  /// 本实例的代际持有者（供需要跨 runner 共享的装配点复用）。
  GenerationInjectionLedger get ledger => _ledger;

  /// §4.5.3 的检索源表。
  ///
  /// 常驻源 `eager`（权重 90）+ 三个检索源 `routed`（各权重 5）。权重取的是
  /// 契约 §4.5.3 的「`working-context` 权重 90、其余权重 5」——本工程没有
  /// `working-context` 源，常驻段就是那个 90。
  static const List<RecallSource> defaultRecallSources = <RecallSource>[
    RecallSource(name: 'standing', mode: RecallMode.eager, weight: 90),
    RecallSource(name: 'episodes', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'impressions', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'beliefs', mode: RecallMode.routed, weight: 5),
  ];

  /// 读一次全部输入。**永不抛**：任何读盘/解析失败都退成空值并留稳定码
  /// （`03` §3.11.5 的同一条纪律：读失败不等于伙伴不可用）。
  ///
  /// **[TurnInputs.standingText] 恒为空串**：常驻段的唯一真源是
  /// `StandingProjection.standingText`（`04` §4.5.6），本层不再自拼；
  /// `RouterService` 在装配前用 `StandingSummary` 的结果填
  /// `AssemblyInput.standingText`。两处都产就是两套真源，谁赢取决于调用顺序。
  Future<TurnInputs> read({
    required DateTime now,
    required String request,
    required String generation,
  }) async {
    final List<RecallCandidate> candidates = await _readCandidates(
      request: request,
    );
    _rememberCandidateFingerprints(generation, candidates);
    final Set<String> indexIds = await _readIndexIds();
    final String? activity = await _readActivitySegment();
    return TurnInputs(
      standingText: '',
      recallCandidates: candidates,
      recallSources: defaultRecallSources,
      alreadyInjected: _ledger.snapshotFor(generation),
      alreadyInjectedFingerprints: _ledger.fingerprintsFor(generation),
      indexIds: indexIds,
      // 对话轮不再注入 `## 记忆变更`（W1：NetDiffObserver 仅服务后台巩固与审计）。
      diffNotice: null,
      activitySegment: activity,
      affinities: const <String, ObjectAffinity>{},
    );
  }

  /// 记录本轮实际注入的 ID（下一轮的 `alreadyInjected`）。
  void recordInjected({
    required String generation,
    required Iterable<String> ids,
  }) => _ledger.record(
    generation,
    ids,
    fingerprints: _lastCandidateFingerprints[generation],
  );

  void _rememberCandidateFingerprints(
    String generation,
    List<RecallCandidate> candidates,
  ) {
    final Map<String, String> fingerprints = <String, String>{
      for (final RecallCandidate candidate in candidates)
        if (candidate.contentFingerprint != null &&
            candidate.contentFingerprint!.trim().isNotEmpty)
          candidate.id: candidate.contentFingerprint!,
    };
    _lastCandidateFingerprints.remove(generation);
    _lastCandidateFingerprints[generation] = fingerprints;
    while (_lastCandidateFingerprints.length > _ledger.maxGenerations) {
      _lastCandidateFingerprints.remove(
        _lastCandidateFingerprints.keys.first,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 召回候选（§4.4.6 第 2 行）
  // ---------------------------------------------------------------------------

  /// 候选池的六个 L3 来源目录与各自的兜底 kind（`04` §4.1.1 / `V1.3-W5b`）。
  static const List<(MemoryArea, String)> _candidateAreas =
      <(MemoryArea, String)>[
        (MemoryArea.episodes, 'episode'),
        (MemoryArea.impressions, 'impression_relation'),
        (MemoryArea.beliefs, 'belief'),
        (MemoryArea.workContext, 'work_context'),
        (MemoryArea.environmentFacts, 'environment_fact'),
        (MemoryArea.actionExperience, 'action_experience'),
      ];

  /// 跨伙伴只读共享的两类客观 L3 目录（主观经历/印象/信念保持严格隔离）。
  static const List<(MemoryArea, String)> _sharedObjectiveAreas =
      <(MemoryArea, String)>[
        (MemoryArea.workContext, 'work_context'),
        (MemoryArea.environmentFacts, 'environment_fact'),
      ];

  Future<List<RecallCandidate>> _readCandidates({
    required String request,
  }) async {
    final List<RecallCandidate> out = <RecallCandidate>[];
    final Set<String> seenIds = <String>{};
    int skipped = 0;
    for (final (MemoryArea area, String fallbackKind) in _candidateAreas) {
      skipped += await _scanPersonaArea(
        ownerPersonaKey: personaKey,
        area: area,
        fallbackKind: fallbackKind,
        request: request,
        seenIds: seenIds,
        out: out,
      );
    }

    // 联合只读扫描其他已配置伙伴名下已转正的客观环境与工作上下文（不跨伙伴写盘）。
    final Iterable<String> allowed =
        _sharedPersonaKeys ?? store.jail.allowedPersonaKeys;
    final List<String> otherPersonas = allowed
        .where((String k) => k.isNotEmpty && k != personaKey)
        .toSet()
        .toList()
      ..sort();
    for (final String otherKey in otherPersonas) {
      for (final (MemoryArea area, String fallbackKind)
          in _sharedObjectiveAreas) {
        await _scanPersonaArea(
          ownerPersonaKey: otherKey,
          area: area,
          fallbackKind: fallbackKind,
          request: request,
          seenIds: seenIds,
          out: out,
        );
      }
    }

    // 确定性排序：相关度降序 → updatedAt 降序 → id 升序。
    out.sort((RecallCandidate a, RecallCandidate b) {
      final int byRelevance = b.relevance.compareTo(a.relevance);
      if (byRelevance != 0) return byRelevance;
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return a.id.compareTo(b.id);
    });
    if (out.length > candidateLimit) {
      out.removeRange(candidateLimit, out.length);
    }
    AppLogger.instance.d(
      '装配候选 persona=$personaKey kept=${out.length} skipped=$skipped',
      tag: LogTag.router,
    );
    return out;
  }

  Future<int> _scanPersonaArea({
    required String ownerPersonaKey,
    required MemoryArea area,
    required String fallbackKind,
    required String request,
    required Set<String> seenIds,
    required List<RecallCandidate> out,
  }) async {
    int skipped = 0;
    List<String> paths;
    try {
      paths = await store.listArea(ownerPersonaKey, area);
    } catch (_) {
      return 1;
    }
    for (final String path in paths) {
      try {
        final RecallCandidate? candidate = await _candidateOf(
          ownerPersonaKey: ownerPersonaKey,
          path: path,
          fallbackKind: fallbackKind,
          request: request,
        );
        if (candidate == null) {
          skipped += 1;
          continue;
        }
        if (!seenIds.add(candidate.id)) continue;
        out.add(candidate);
      } catch (_) {
        // 单个对象读坏不拖垮整池（fail-open，§4.2.4 读取侧口径）。
        skipped += 1;
      }
    }
    return skipped;
  }

  Future<RecallCandidate?> _candidateOf({
    required String ownerPersonaKey,
    required String path,
    required String fallbackKind,
    required String request,
  }) async {
    final String? raw = await store.readRaw(ownerPersonaKey, path);
    if (raw == null || raw.isEmpty) return null;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) return null;
    // §4.5.5 第 2 条：只召回 active。candidate 只在巩固内部可见，
    // stale / retracted / archived 不进检索段——把它们当记忆说出来是编造。
    if (doc.status != MemoryStatus.active) return null;

    final String id = _objectId(doc: doc, path: path);
    if (id.isEmpty) return null;

    final String summary = _summaryOf(doc);
    if (summary.isEmpty) return null;

    // **`updatedAt` 是硬要求**：召回的时间衰减（§4.5.2）与排序都以它为基准，
    // 缺它就等于让这一条在任何时点都同分。读不出时间就整条跳过，不拿 `now`
    // 顶替——那会让一条陈旧记忆永远新鲜。
    final DateTime? updatedAt =
        _parseTime(doc.updatedAt) ?? _parseTime(doc.occurredAt);
    if (updatedAt == null) return null;

    final String body = _trimTrailing(doc.body);
    return RecallCandidate(
      id: id,
      summary: summary,
      relevance: _relevanceOf(
        request: request,
        summary: summary,
        body: doc.body,
      ),
      updatedAt: updatedAt,
      salience: doc.salience ?? 0,
      kind: doc.type?.wire ?? fallbackKind,
      occurredAt: _parseTime(doc.occurredAt),
      sources: doc.sources ?? const <String>[],
      // **`fullText` 是链式召回的展开源**（§4.7.3 提升档）：没有正文的候选
      // 只能以 stub 出现。正文为空时给 `null` 而不是空串——`RecallEngine`
      // 对空串本来也不提升，但 `null` 把「这个对象没有正文」这件事说清楚了。
      fullText: body.isEmpty ? null : body,
      contentFingerprint: memoryDocumentFingerprint(doc),
    );
  }

  /// 对象 ID：front-matter 的 `id` 优先。
  ///
  /// **不能退回相对路径当 id**（`MemoryPortImpl` 那么做）：
  /// `indexIds` 来自 `MEMORY.md` 里渲染的对象 ID（`- [episode] 标题（ep-...）`），
  /// 两处 ID 形态不一致时「覆盖即隐藏」的剔除判据永远不成立。
  /// 只有 front-matter 缺 `id` 时才退到文件名（那本身就是坏对象）。
  String _objectId({required MemoryDocument doc, required String path}) {
    final String? declared = doc.id;
    if (declared != null && declared.trim().isNotEmpty) return declared.trim();
    final String name = path.split('/').last;
    return name.endsWith('.md')
        ? name.substring(0, name.length - 3)
        : name;
  }

  /// 摘要：front-matter 的 `summary` → 正文首个非标题行。
  static String _summaryOf(MemoryDocument doc) {
    final String? declared = doc.summary;
    if (declared != null && declared.trim().isNotEmpty) return declared.trim();
    for (final String line in doc.body.split('\n')) {
      final String text = line.trim();
      if (text.isEmpty || text.startsWith('#')) continue;
      return text;
    }
    return '';
  }

  /// 相关度打分。
  ///
  /// **这是占位口径，不是 §4.5.1 的全文检索**：本工程没有 FTS 索引
  /// （`grep fts` 零命中，检索段从未实现）。没有检索器时给出一个**确定性**的
  /// 关键词命中分，好过让全部候选同分（那样排序完全由时间衰减决定，
  /// 「刚更新但无关」会压掉「旧但正是这件事」）。缺口已在交付报告登记。
  static double _relevanceOf({
    required String request,
    required String summary,
    required String body,
  }) => keywordRelevanceScore(
    request: request,
    summary: summary,
    body: body,
  );

  // ---------------------------------------------------------------------------
  // 索引覆盖 ID（§4.4.6 第 5 行）
  // ---------------------------------------------------------------------------

  /// `MEMORY.md` 里一行索引项的 ID 形态：`- [月份主题]（ep-...）`。
  ///
  /// 取**行内最后一个**括号内容：标题里带括号时，前面的括号属于标题，
  /// ID 恒在行尾（`IndexRenderer._fit` 的 `- [head]（id）`——三层索引把
  /// ID 固定在行尾，正是为了让这条解析有一个稳定锚点）。
  static final RegExp _indexIdPattern = RegExp(r'[（(]([^（）()]{1,128})[）)]');

  Future<Set<String>> _readIndexIds() async {
    try {
      final String? raw = await store.readRaw(
        personaKey,
        MemoryArea.memoryIndex.segment,
      );
      if (raw == null || raw.isEmpty) return const <String>{};
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      final String body = doc?.body ?? raw;
      final Set<String> out = <String>{};
      for (final String line in body.split('\n')) {
        final String text = line.trim();
        if (!text.startsWith('- [')) continue;
        final List<RegExpMatch> matches = _indexIdPattern
            .allMatches(text)
            .toList(growable: false);
        if (matches.isEmpty) continue;
        final String id = matches.last.group(1)!.trim();
        if (id.isEmpty) continue;
        out.add(id);
      }
      return out;
    } catch (error) {
      AppLogger.instance.w(
        'MEMORY 索引读取失败 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return const <String>{};
    }
  }

  // ---------------------------------------------------------------------------
  // 活动锚点（§4.4.6 第 7 行）
  // ---------------------------------------------------------------------------

  /// 读当前 activity segment 的锚点文本。
  ///
  /// **必须由观察域给**（`ObservationSegmentInbox` 的队列只放 wellbeing 信号段，
  /// 不是「当前在做什么」的真源；真正的段在 `activity_segments` 表）。
  /// 读取器由装配点注入——`lib/router/` 不认识 `ObsDatabase`，把库引用进来
  /// 会让 Router 依赖观察存储层。没有注入时返回 `null`。
  Future<String?> _readActivitySegment() async {
    final Future<String?> Function()? reader = _activitySegmentReader;
    if (reader == null) return null;
    try {
      final String? value = await reader();
      if (value == null) return null;
      final String trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    } catch (error) {
      AppLogger.instance.w(
        'activity segment 读取失败 persona=$personaKey '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 原语
  // ---------------------------------------------------------------------------

  static DateTime? _parseTime(Object? value) {
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value.trim());
    return null;
  }

  /// 去尾部空白（Dart 核心库没有 `trimEnd`；`trimRight` 只在 `characters` 里）。
  static String _trimTrailing(String text) {
    int end = text.length;
    while (end > 0) {
      final String ch = text[end - 1];
      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        end--;
      } else {
        break;
      }
    }
    return text.substring(0, end);
  }
}
