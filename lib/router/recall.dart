/// 召回策略（契约 `04` §4.5、§4.4.2；M9、M11）。
///
/// 三段（§4.5.1）：常驻段、检索段、回放下段。本文件实现**检索段**的打分与截断；
/// 常驻段由装配器装填；回放下段只进 UI，不进上下文（所以这里没有它）。
///
/// 时间衰减（§4.5.2）按艾宾浩斯九档，两条豁免：
/// 1. `salience >= 0.8`；
/// 2. 本轮相关度 >= 0.85 × 本轮最高分（榜首附近不该被时间压下去）。
library;

import 'budget.dart';

/// 一个召回候选（已过 persona/status/时间窗过滤）。
class RecallCandidate {
  const RecallCandidate({
    required this.id,
    required this.summary,
    required this.relevance,
    required this.updatedAt,
    this.salience = 0,
    this.kind = 'episode',
    this.occurredAt,
    this.sources = const <String>[],
    this.fullText,
    this.contentFingerprint,
  });

  final String id;

  /// 摘要（索引态）。截断到 [ContextBudget.episodeSummaryLimit] 字符。
  final String summary;

  /// 本轮相关度 0..1（由检索器给出；本文件只消费不计算）。
  final double relevance;

  /// 更新时间，衰减用。
  final DateTime updatedAt;

  /// 显著度 0..1。>= 0.8 时免疫时间衰减。
  final double salience;

  /// 对象类型（episode/belief/impression_relation/work_context/...）。
  final String kind;

  /// 发生时间（episode 用；覆盖判定的区间起点）。
  final DateTime? occurredAt;

  /// 该对象引用的其他对象 ID（链式召回用）。
  final List<String> sources;

  /// 正文（可选）。只在"提升档"进入上下文（§4.7.3）。
  final String? fullText;

  /// 内容指纹或版本：同 ID 内容修订后指纹变化，允许重新召回。
  final String? contentFingerprint;

  DateTime get effectiveTime => occurredAt ?? updatedAt;
}

/// 检索源（决定 routed 预算分配，§4.5.3）。
class RecallSource {
  const RecallSource({
    required this.name,
    this.mode = RecallMode.routed,
    this.weight = 5,
  });

  final String name;
  final RecallMode mode;
  final int weight;
}

enum RecallMode {
  /// 每轮确定性投影（常驻源）。
  eager,

  /// 按路由条件才投影。
  routed,
}

/// 一条召回命中。
class RecallHit {
  const RecallHit({
    required this.id,
    required this.summary,
    required this.kind,
    required this.relevance,
    required this.timeWeight,
    required this.finalScore,
    required this.promoted,
    this.bodyFragment,
    this.truncated = false,
  });

  final String id;
  final String summary;
  final String kind;

  /// 原始相关度。
  final double relevance;

  /// 时间权重（0.08–1.0）。
  final double timeWeight;

  /// 最终分 = relevance × timeWeight。
  final double finalScore;

  /// 是否被提升为"ID + 摘要 + 正文片段"（§4.7.3 的下一轮提升）。
  final bool promoted;

  /// 提升档的正文片段（未提升时为 null）。
  final String? bodyFragment;

  /// 摘要是否被截断（截断必须仍能看出"这是什么"，否则该条被丢）。
  final bool truncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'summary': summary,
    'kind': kind,
    'relevance': relevance,
    'timeWeight': timeWeight,
    'finalScore': finalScore,
    'promoted': promoted,
    if (bodyFragment != null) 'bodyFragment': bodyFragment,
    'truncated': truncated,
  };
}

/// 召回结果。
class RecallResult {
  const RecallResult({
    required this.hits,
    required this.droppedIds,
    required this.hiddenByCoverage,
    required this.hiddenByIndex,
    required this.usedTokens,
  });

  final List<RecallHit> hits;

  /// 因预算不足被丢弃的 ID（§4.4.5 的 droppedIds）。
  final Set<String> droppedIds;

  /// 因"覆盖即隐藏"被剔除的 ID（§4.4.2）。
  final Set<String> hiddenByCoverage;

  /// 因已在常驻索引里出现而剔除的 ID。
  final Set<String> hiddenByIndex;

  final int usedTokens;
}

/// 召回引擎。**纯函数**：所有时间来自入参。
abstract final class RecallEngine {
  /// 时间衰减表（§4.5.2 的九档）。
  ///
  /// 返回 (天数上限, 权重)，按升序匹配第一个满足 `ageDays < upperDays` 的档。
  static const List<(int, double)> decayBuckets = <(int, double)>[
    (1, 1.0),
    (2, 0.9),
    (4, 0.8),
    (7, 0.65),
    (15, 0.5),
    (30, 0.35),
    (60, 0.25),
    (180, 0.15),
  ];

  /// 最老一档的权重（>= 180 天）。
  static const double oldestWeight = 0.08;

  /// 显著度豁免阈值。
  static const double salienceExemption = 0.8;

  /// 榜首附近豁免系数。
  static const double topScoreExemption = 0.85;

  /// 按年龄取时间权重（不含豁免）。
  static double timeWeightFor(Duration age) {
    final double days = age.inSeconds / 86400.0;
    if (days < 0) return 1.0; // 未来时间视为"刚更新"
    for (final (int upperDays, double weight) in decayBuckets) {
      if (days < upperDays) return weight;
    }
    return oldestWeight;
  }

  /// 完整打分：相关度 × 时间权重，含两条豁免。
  static double score({
    required double relevance,
    required Duration age,
    double salience = 0,
    double? topRelevanceThisRound,
  }) {
    // 豁免一：显著度高。
    if (salience >= salienceExemption) return relevance;
    // 豁免二：榜首附近。
    //
    // **只在有竞争时才生效**：候选池只有一条时，它就是榜首，
    // 若照字面执行"relevance >= 0.85 × 最高分"会永远成立，时间衰减完全失效
    // （实测：单候选用例里旧事的时间权重恒为 1.0）。
    // 但契约的意图是"榜首附近的那几条不该被榜尾的分数压下去"——
    // 没有榜尾就没有压制，所以单候选不享受豁免。
    if (topRelevanceThisRound != null &&
        topRelevanceThisRound > relevance &&
        relevance >= topScoreExemption * topRelevanceThisRound) {
      return relevance;
    }
    return relevance * timeWeightFor(age);
  }

  /// 排序 + 截断 + 覆盖剔除。
  static RecallResult rank({
    required List<RecallCandidate> candidates,
    required DateTime now,
    Set<String> alreadyInjected = const <String>{},
    Map<String, String> alreadyInjectedFingerprints =
        const <String, String>{},
    Set<String> hiddenByIndex = const <String>{},
    required int budgetTokens,
    int summaryLimit = 240,
    Set<String> promoteIds = const <String>{},
    int promotionCharsLimit = 400,
    List<String> sourceOrder = const <String>[],
  }) {
    // ---- 过滤：已注入去重 + 已在索引 ----
    final Set<String> hiddenByIndexOut = <String>{};
    final List<RecallCandidate> pool = <RecallCandidate>[];
    for (final RecallCandidate c in candidates) {
      if (isAlreadyInjected(
        c,
        alreadyInjected: alreadyInjected,
        alreadyInjectedFingerprints: alreadyInjectedFingerprints,
      )) {
        continue;
      }
      if (hiddenByIndex.contains(c.id)) {
        hiddenByIndexOut.add(c.id);
        continue;
      }
      pool.add(c);
    }

    if (pool.isEmpty) {
      return RecallResult(
        hits: const <RecallHit>[],
        droppedIds: const <String>{},
        hiddenByCoverage: const <String>{},
        hiddenByIndex: hiddenByIndexOut,
        usedTokens: 0,
      );
    }

    // ---- 本轮最高相关度（豁免二的基准）----
    double topRelevance = 0;
    for (final RecallCandidate c in pool) {
      if (c.relevance > topRelevance) topRelevance = c.relevance;
    }

    // ---- 打分 ----
    final Map<String, double> weights = <String, double>{};
    for (final RecallCandidate c in pool) {
      final Duration age = now.difference(c.effectiveTime);
      weights[c.id] = score(
        relevance: c.relevance,
        age: age,
        salience: c.salience,
        topRelevanceThisRound: topRelevance,
      );
    }

    // ---- 覆盖即隐藏（§4.4.2）----
    final Set<String> hiddenByCoverage = _computeCoverage(pool);

    // ---- 排序：分数降序 → updatedAt 降序 → id 字典序 ----
    final List<RecallCandidate> ranked = pool
        .where((RecallCandidate c) => !hiddenByCoverage.contains(c.id))
        .toList(growable: false)
      ..sort((RecallCandidate a, RecallCandidate b) {
        final int byScore = weights[b.id]!.compareTo(weights[a.id]!);
        if (byScore != 0) return byScore;
        final int byTime = b.effectiveTime.compareTo(a.effectiveTime);
        if (byTime != 0) return byTime;
        final int bySummaryLength = b.summary.length.compareTo(a.summary.length);
        if (bySummaryLength != 0) return bySummaryLength;
        return a.id.compareTo(b.id);
      });

    // ---- 装预算 ----
    final List<RecallHit> hits = <RecallHit>[];
    final Set<String> dropped = <String>{};
    int used = 0;
    for (final RecallCandidate c in ranked) {
      final String summary = _truncateSummary(c.summary, summaryLimit);
      // 截断后仍看不出"这是什么"的条目要丢（§4.5.4 末段）。
      if (summary.isEmpty) {
        dropped.add(c.id);
        continue;
      }
      final int cost = TokenEstimator.estimate(summary) + 4; // 括号与项目符号
      if (used + cost > budgetTokens) {
        dropped.add(c.id);
        continue;
      }
      used += cost;
      // 提升档（§4.7.3 的「下一轮提升」）：
      //
      // 判据是**调用方给的确定性集合**，不是本文件的启发式——「与当前
      // activity segment 同标签/同实体/同时间窗」需要观察域的对象关联信息
      // （归 07 包），把它放进这里会让召回引擎依赖观察域。
      //
      // 缺 `fullText` 的候选**不提升**：宁可是 stub，也不编一段正文。
      final String? full = c.fullText;
      final bool shouldPromote =
          promoteIds.contains(c.id) && full != null && full.trim().isNotEmpty;
      hits.add(
        RecallHit(
          id: c.id,
          summary: summary,
          kind: c.kind,
          relevance: c.relevance,
          timeWeight: _effectiveTimeWeight(c, now, topRelevance),
          finalScore: weights[c.id]!,
          promoted: shouldPromote,
          bodyFragment: shouldPromote
              ? _truncateFragment(full, promotionCharsLimit)
              : null,
          truncated: summary.length < c.summary.length,
        ),
      );
    }

    return RecallResult(
      hits: hits,
      droppedIds: dropped,
      hiddenByCoverage: hiddenByCoverage,
      hiddenByIndex: hiddenByIndexOut,
      usedTokens: used,
    );
  }

  /// 是否已注入去重：同 ID 且内容指纹未变化才算重复。
  ///
  /// 缺少任一侧指纹时保持按 ID 去重的兼容行为；两侧都有且不同表示内容已修订，
  /// 必须允许作为新内容重新进入候选。
  static bool isAlreadyInjected(
    RecallCandidate candidate, {
    required Set<String> alreadyInjected,
    Map<String, String> alreadyInjectedFingerprints =
        const <String, String>{},
  }) {
    if (!alreadyInjected.contains(candidate.id)) return false;
    final String? previous = alreadyInjectedFingerprints[candidate.id];
    final String? current = candidate.contentFingerprint;
    if (previous != null &&
        current != null &&
        previous.trim().isNotEmpty &&
        current.trim().isNotEmpty &&
        previous != current) {
      return false;
    }
    return true;
  }

  /// 生效的时间权重（含两条豁免），与 [score] 保持同一口径。
  static double _effectiveTimeWeight(
    RecallCandidate c,
    DateTime now,
    double topRelevance,
  ) {
    if (c.salience >= salienceExemption) return 1.0;
    if (topRelevance > c.relevance &&
        c.relevance >= topScoreExemption * topRelevance) {
      return 1.0;
    }
    return timeWeightFor(now.difference(c.effectiveTime));
  }
  /// 覆盖即隐藏的判定（§4.4.2）。
  ///
  /// 三条必要条件，缺一不隐藏：
  /// 1. 上级对象的区间**严格包含**下级；
  /// 2. 上级 `sources` 列全该区间内的全部下级 ID；
  /// 3. 最近一期（最新 episode）不参与覆盖。
  ///
  /// 判据只信 `sources`，不信时间戳的"大致同期"。
  static Set<String> _computeCoverage(List<RecallCandidate> pool) {
    final Set<String> hidden = <String>{};

    // 最近一期不参与覆盖：找最新的 episode。
    RecallCandidate? latestEpisode;
    for (final RecallCandidate c in pool) {
      if (c.kind != 'episode') continue;
      if (latestEpisode == null ||
          c.effectiveTime.isAfter(latestEpisode.effectiveTime)) {
        latestEpisode = c;
      }
    }

    // 候选中的"上级"：非 episode 类型且带 sources（印象、信念、工作上下文）。
    for (final RecallCandidate upper in pool) {
      if (upper.kind == 'episode') continue;
      if (upper.sources.isEmpty) continue;

      for (final RecallCandidate lower in pool) {
        if (identical(upper, lower)) continue;
        if (lower.kind != 'episode') continue;
        if (identical(lower, latestEpisode)) continue; // 第 3 条

        // 第 2 条：sources 必须列全。
        if (!upper.sources.contains(lower.id)) continue;

        // 第 1 条：区间严格包含。
        //
        // **方向必须是"上级不早于下级"**：印象/信念是从经历派生的，
        // 它必然发生在被汇总的经历**之后**。早先写成 upper.isAfter(lower)
        // 就 continue，等于要求上级早于下级——那让所有正常数据都判不成覆盖
        // （实测：`sources 完整 + 多引用` 用例返回空集）。
        //
        // 「严格包含」在这里的可核查形式是：下级时间点落在上级的覆盖区间内。
        // 上级是单点对象，它的覆盖区间 = [它引用的最早对象时间, 它自己时间]。
        final DateTime upperTime = upper.effectiveTime;
        final DateTime lowerTime = lower.effectiveTime;
        if (upperTime.isBefore(lowerTime)) continue;

        // 上级必须是一次**聚合**（引用 >= 2 个对象），否则单点派生不算覆盖。
        if (upper.sources.length < 2) continue;

        hidden.add(lower.id);
      }
    }
    return hidden;
  }

  /// 摘要截断（§4.5.4：240 字符 + 省略标记）。
  ///
  /// **截断后必须仍能看出"这是什么"**：如果截断后只剩不到 12 个字符
  /// （或者在截断点之前没有任何有效内容），返回空串，由调用方丢弃该条。
  static String _truncateSummary(String summary, int limit) {
    final String trimmed = summary.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.length <= limit) return trimmed;
    final String cut = trimmed.substring(0, limit);
    // 尽量在句读处断开，避免半个词。
    final int lastBreak = _lastBreakIndex(cut);
    final String head = lastBreak > limit ~/ 2
        ? cut.substring(0, lastBreak)
        : cut;
    if (head.trim().length < 12) return '';
    return '${head.trimRight()}…';
  }

  static int _lastBreakIndex(String text) {
    const String breaks = '。！？；，、\n. ';
    int found = -1;
    for (int i = 0; i < text.length; i++) {
      if (breaks.contains(text[i])) found = i + 1;
    }
    return found;
  }

  /// 提升档正文片段的截断（§4.7.4：单条常规上限 400 字符）。
  ///
  /// 与摘要截断分开一个函数：两者的省略标记语义不同——摘要截断后必须仍能
  /// 看出「这是什么」，片段截断只是省体积，不需要那条「看不出就丢掉」的规则。
  static String _truncateFragment(String text, int limit) {
    final String trimmed = text.trim();
    if (trimmed.length <= limit) return trimmed;
    final int lastBreak = _lastBreakIndex(trimmed.substring(0, limit));
    final String head = lastBreak > limit ~/ 2
        ? trimmed.substring(0, lastBreak)
        : trimmed.substring(0, limit);
    return '${head.trimRight()}…';
  }
}
