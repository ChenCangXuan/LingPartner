/// 召回分源预算分配（契约 `04` §4.5.3、§4.5.6）。
///
/// 分源分配原先长在装配器里（`context_assembler.dart::PartnerContextAssembler._rankBySource`），
/// 但装配层**不召回、只消费**（`04` §4.5.6）。分配属于召回侧：它决定的是
/// "每个源拿多少预算、各源分别跑一次 `RecallEngine.rank`"，这正是召回的职责。
/// 迁到此处后，装配器只接收 `RecallResult` 的成品，不再参与分源。
///
/// ## 分配规则（契约原文）
///
/// | 源 | 模式 | 份额 |
/// |---|---|---|
/// | 常驻源 | `eager` | 投影预算的 90% |
/// | 其余源 | `routed` | 剩余 10%，按源数均分 |
///
/// 多源情形按角色权重分配（`working-context` 权重 90、其余权重 5），
/// **取整余数给优先级更高的源**（即权重大的那个多拿余数）。
///
/// ## 三个必须守住的点
///
/// 1. **每个源至少 1 token**：份额算成 0 时该源永远进不来，而
///    "这类记忆一条都没有"与"预算给成 0"是两件事。
/// 2. **候选按 kind 归属到源**：`RecallCandidate.kind` 用 `MemoryType.wire` 的
///    单数（`episode` / `impression_relation` / `belief`），默认召回源名是复数
///    （`episodes` / `impressions` / `beliefs`），经映射表归属；归属不上的候选
///    （含 `work_context` / `environment_fact` / `action_experience` 与未知 kind）
///    **显式丢弃并计入 `droppedIds`**，不再静默塞进第一个 routed 源（§4.5.2）。
///    已注入（`alreadyInjected`）属「隐藏」记入 `hiddenByCoverage`，不进丢弃集。
/// 3. **合并后再截断一次总预算**：分源 rank 各自不超份额，但合计可能超总预算
///    （各源余数累加）。合并时按 `finalScore` 降序取到总量上限。
///
/// `budgetTokens` 是 **token** 口径（`ContextBudget` 那一套），不是字符预算；
/// `summaryLimit` 是字符口径（`StandingBudget.itemChars`）。两者互不赋值（§4.5.6）。
library;

import 'budget.dart';
import 'recall.dart';

/// §4.5.2：同一对象不能既被层级覆盖隐藏、又被预算丢弃。
void assertScanStateConsistent(Set<String> hiddenIds, Set<String> droppedIds) {
  final Set<String> overlap = hiddenIds.intersection(droppedIds);
  if (overlap.isNotEmpty) {
    throw StateError('scan_state_conflict:${overlap.length}');
  }
}

/// 候选 kind（`MemoryType.wire` 单数）→ 默认召回源名（覆盖全部 6 个 L3 分区）。
///
/// 只有在调用方传入的 `sources` 中存在对应源名时才路由命中；
/// 未在 `sources` 中声明或未知的 kind 仍显式丢弃并计入 `droppedIds`（§4.5.2）。
const Map<String, String> _kindToSourceName = <String, String>{
  'episode': 'episodes',
  'impression_relation': 'impressions',
  'belief': 'beliefs',
  'work_context': 'work_context',
  'environment_fact': 'environment_facts',
  'action_experience': 'action_experience',
};

/// 按来源分配预算后分别 rank，再合并。
class RecallSourceAllocator {
  const RecallSourceAllocator();

  /// 全量六域 L3 kind → 分区源名映射只读视图。
  static const Map<String, String> kindToSourceName = _kindToSourceName;

  /// 覆盖全部 6 个 L3 分区的标准召回源配额表（常驻 eager 90 + 六域 routed 各 5）。
  static const List<RecallSource> defaultSixDomainSources = <RecallSource>[
    RecallSource(name: 'standing', mode: RecallMode.eager, weight: 90),
    RecallSource(name: 'episodes', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'impressions', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'beliefs', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'work_context', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'environment_facts', mode: RecallMode.routed, weight: 5),
    RecallSource(name: 'action_experience', mode: RecallMode.routed, weight: 5),
  ];

  /// 分源 rank 并合并成一个结果。
  ///
  /// - [sources]：召回源清单（`mode` 决定进 eager pool 还是 routed pool）。
  /// - [candidates]：已过 persona / status / 时间窗等过滤的候选。
  /// - [now]：时间衰减的基准，显式传入（本类不看时钟）。
  /// - [budgetTokens]：**token** 预算总额，由调用方的 token 口径预算算出。
  /// - [summaryLimit]：单条摘要的**字符**上限。
  /// - [hiddenByIndex]：被索引遮蔽的 id，逐源透传给 `RecallEngine.rank`。
  /// - [promotionCharsLimit]：提升档正文片段的字符上限。
  RecallResult rank({
    required List<RecallSource> sources,
    required List<RecallCandidate> candidates,
    required DateTime now,
    required int budgetTokens,
    required int summaryLimit,
    Set<String> alreadyInjected = const <String>{},
    Map<String, String> alreadyInjectedFingerprints =
        const <String, String>{},
    Set<String> hiddenByIndex = const <String>{},
    Set<String> promoteIds = const <String>{},
    int promotionCharsLimit = 400,
  }) {
    // ---- 分份额 ----
    final List<RecallSource> eager = <RecallSource>[
      for (final RecallSource s in sources)
        if (s.mode == RecallMode.eager) s,
    ];
    final List<RecallSource> routed = <RecallSource>[
      for (final RecallSource s in sources)
        if (s.mode == RecallMode.routed) s,
    ];
    final int eagerShare = eager.isEmpty
        ? 0
        : (budgetTokens * 9) ~/ 10;
    final int routedPool = budgetTokens - eagerShare;

    // ---- 分源归属先算清，空源不占用 routedPool 配额 ----
    final List<RecallHit> merged = <RecallHit>[];
    final Set<String> dropped = <String>{};
    final Set<String> hiddenByCoverage = <String>{};
    final Set<String> hiddenIds = <String>{};

    final Set<String> allSourceNames = <String>{
      for (final RecallSource s in sources) s.name,
    };
    final Set<String> eagerNames = <String>{
      for (final RecallSource s in eager) s.name,
    };

    // 一个候选只归属一个源：先看映射表（全量六域标准分区名），再看是否直接用
    // kind 作源名（兼容既有单数命名的源）。两者都不命中即「未归类」。
    String? targetSourceName(String kind) {
      final String? mapped = _kindToSourceName[kind];
      if (mapped != null && allSourceNames.contains(mapped)) return mapped;
      if (allSourceNames.contains(kind)) return kind;
      return null;
    }

    // alreadyInjected 是常驻层已承载的「隐藏」，不是「丢弃」（§4.5.2 / §4.8.1）。
    // 先记入 hiddenByCoverage 并从所有源的候选列表里剔除，
    // 否则它们会被误记成 dropped，破坏「隐藏与丢弃不相交」。
    for (final RecallCandidate c in candidates) {
      if (RecallEngine.isAlreadyInjected(
        c,
        alreadyInjected: alreadyInjected,
        alreadyInjectedFingerprints: alreadyInjectedFingerprints,
      )) {
        hiddenByCoverage.add(c.id);
      }
    }

    // 在任何源动手之前一次算清未归类集合：显式丢弃，且不再被任何源采样。
    final Map<String, String> targetByCandidateId = <String, String>{};
    final Map<String, List<RecallCandidate>> candidatesBySource =
        <String, List<RecallCandidate>>{};
    for (final RecallCandidate c in candidates) {
      if (RecallEngine.isAlreadyInjected(
        c,
        alreadyInjected: alreadyInjected,
        alreadyInjectedFingerprints: alreadyInjectedFingerprints,
      )) {
        continue;
      }
      final String? target = targetSourceName(c.kind);
      if (target == null) {
        dropped.add(c.id);
      } else {
        targetByCandidateId[c.id] = target;
        candidatesBySource
            .putIfAbsent(target, () => <RecallCandidate>[])
            .add(c);
      }
    }

    // 按 weight 分配 routedPool，仅在「有候选的 routed 源」间分摊，避免空源白占预算；
    // 余数给权重最大的源。
    final List<int> activeRoutedIndices = <int>[
      for (int i = 0; i < routed.length; i++)
        if ((candidatesBySource[routed[i].name]?.isNotEmpty ?? false)) i,
    ];
    final List<int> routedShare = List<int>.filled(routed.length, 0);
    if (activeRoutedIndices.isNotEmpty && routedPool > 0) {
      final int totalWeight = activeRoutedIndices.fold<int>(
        0,
        (int a, int idx) => a + (routed[idx].weight <= 0 ? 1 : routed[idx].weight),
      );
      int assigned = 0;
      for (final int idx in activeRoutedIndices) {
        final int w = routed[idx].weight <= 0 ? 1 : routed[idx].weight;
        // 至少 1：份额算成 0 会让该源永远进不来。
        final int share = (routedPool * w) ~/ totalWeight;
        routedShare[idx] = share < 1 ? 1 : share;
        assigned += routedShare[idx];
      }
      // 余数（可能为负，因为上面抬到了 1）按权重从大到小调平。
      int remainder = routedPool - assigned;
      final List<int> order = List<int>.of(activeRoutedIndices)
        ..sort((int a, int b) => routed[b].weight.compareTo(routed[a].weight));
      int k = 0;
      while (remainder != 0) {
        final int idx = order[k % order.length];
        if (remainder > 0) {
          routedShare[idx] += 1;
          remainder -= 1;
        } else if (routedShare[idx] > 1) {
          routedShare[idx] -= 1;
          remainder += 1;
        }
        k++;
        // 全部都已到 1 且仍为负：放弃调平（预算实在太小）。
        if (k > order.length * 4) break;
      }
    }

    RecallResult rankOne(List<RecallCandidate> cands, int budget) {
      if (cands.isEmpty || budget <= 0) {
        return const RecallResult(
          hits: <RecallHit>[],
          droppedIds: <String>{},
          hiddenByCoverage: <String>{},
          hiddenByIndex: <String>{},
          usedTokens: 0,
        );
      }
      return RecallEngine.rank(
        candidates: cands,
        now: now,
        alreadyInjected: alreadyInjected,
        alreadyInjectedFingerprints: alreadyInjectedFingerprints,
        hiddenByIndex: hiddenByIndex,
        budgetTokens: budget,
        summaryLimit: summaryLimit,
        promoteIds: promoteIds,
        promotionCharsLimit: promotionCharsLimit,
      );
    }

    void absorb(RecallResult r) {
      merged.addAll(r.hits);
      dropped.addAll(r.droppedIds);
      hiddenByCoverage.addAll(r.hiddenByCoverage);
      hiddenIds.addAll(r.hiddenByIndex);
    }

    // eager 源：契约说"常驻源"拿 90%，但它的内容由常驻层承载；
    // 这里仍跑一次是为了让 eager 源的候选也能进检索段（两条通道都可用）。
    if (eager.isNotEmpty) {
      final List<RecallCandidate> cands = <RecallCandidate>[
        for (final RecallCandidate c in candidates)
          if (eagerNames.contains(targetByCandidateId[c.id])) c,
      ];
      absorb(rankOne(cands, eagerShare));
    }

    // routed 源：每个候选只进映射命中的那一个源；未归类的已在上面显式丢弃。
    for (int i = 0; i < routed.length; i++) {
      final List<RecallCandidate> cands =
          candidatesBySource[routed[i].name] ?? const <RecallCandidate>[];
      absorb(rankOne(cands, routedShare[i]));
    }

    // ---- 合并后按总分降序，再按总预算截断 ----
    //
    // 分源各自不超份额，但合计可能超总预算（各源余数累加）。
    // 同分时按 ID 字典序（§4.5.4 的确定性要求）。
    merged.sort((RecallHit a, RecallHit b) {
      final int byScore = b.finalScore.compareTo(a.finalScore);
      if (byScore != 0) return byScore;
      final int byId = a.id.compareTo(b.id);
      return byId;
    });

    // 去重（同一 ID 可能被两个源同时选中）。
    final Set<String> seen = <String>{};
    final List<RecallHit> unique = <RecallHit>[];
    for (final RecallHit h in merged) {
      if (seen.add(h.id)) unique.add(h);
    }

    // 按总预算截断：逐条累加，超了就丢并记 droppedIds。
    int used = 0;
    final List<RecallHit> kept = <RecallHit>[];
    for (final RecallHit h in unique) {
      // 与 RecallEngine 同口径（§4.5.6）：括号与项目符号
      final int cost = TokenEstimator.estimate(h.summary) + 4;
      if (used + cost > budgetTokens && kept.isNotEmpty) {
        dropped.add(h.id);
        continue;
      }
      kept.add(h);
      used += cost;
    }

    assertScanStateConsistent(hiddenByCoverage.union(hiddenIds), dropped);

    return RecallResult(
      hits: kept,
      droppedIds: dropped,
      hiddenByCoverage: hiddenByCoverage,
      hiddenByIndex: hiddenIds,
      usedTokens: used,
    );
  }
}
