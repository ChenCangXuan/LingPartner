/// 情境召回服务（契约 `04` §4.8、§4.5.4、§4.10；M3B W2-U1）。
///
/// 三条硬纪律（写在本文件顶部，因为下面的每个决定都由它们推出来）：
/// 1. **入口六道过滤顺序固定**（`04` §4.8.1），顺序不可调换；
/// 2. **打分排序一律复用** `lib/router/recall.dart::RecallEngine`，本文件不发明权重；
/// 3. **展开只读**（`04` §4.8.2 第 3 条）：读记忆不写文件、不改既有命中对象。
library;

import 'package:flutter/material.dart' show DateTimeRange;

import '../data/memory/memory_document.dart';
import '../data/memory/memory_content_fingerprint.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import 'chain_recall.dart';
import 'recall.dart';
import 'recall_source_allocator.dart';
import 'standing_budget.dart';

part 'recall_memory_source.dart';

/// 单条召回摘要的字符上限（契约 `04` §4.10 的「情境召回单条」口径）。
///
/// 这是唯一真源 `lib/router/standing_budget.dart::StandingBudget.itemChars` 的**别名**：
/// 这里不写数字，改口径只改那一处。
///
/// **为什么不复用 `lib/router/budget.dart::ContextBudget.episodeSummaryLimit`**：
/// 那是 `04` §4.8.3 的截断上界，比 §4.10 的硬上限宽；取 §4.10 的值同时满足两条
/// （严格更小），是实施计划 §1 裁定 J1 的落点。
///
/// 取值本身是常量，但它经 `RecallBudget` 的 getter 暴露，而 getter 不能进 const
/// 表达式，故只能是 `final`（同值同语义，只差「能否用于 const 上下文」）。
final int kRecallItemSummaryChars = RecallBudget.defaults.itemChars;

/// 截断后必须保留的最少有效字符数（`04` §4.8.3「截断后必须仍能看出这是什么」）。
///
/// 保留不足这个长度的截断结果等于没写「这是什么」，按 `04` §4.8.3 丢该条并记审计。
const int kRecallItemMinKeptChars = 40;

/// 展开跳的类型前缀（`04` §4.8.2：下一跳必须**内联 id + summary**）。
///
/// 内联进来的下一跳在 `RecallItem.type` 上带这个前缀，用来把「本轮检索命中的对象」
/// 与「顺着引用图走出来的下一跳对象」区分开——两者的来源不同，审计时不能混看。
const String kRecallExpandedTypePrefix = 'expanded:';

/// 一条召回结果（契约 `04` §4.5.4「id + summary + type + 时间 + 命中片段」的
/// 投影形态）。
///
/// **只带摘要，不带正文**（`04` §4.5.4「返回摘要不返回全文」）：类型上**没有**
/// 正文 / 全文 / body / fullText 字段，正文只在展开时才取（`04` §4.8.2）。
class RecallItem {
  const RecallItem({
    required this.id,
    required this.summary,
    required this.type,
    required this.score,
    this.promoted = false,
    this.bodyFragment,
  });

  /// 对象 ID（`04` §4.8.3「每条命中必须带 id」）。
  final String id;

  /// 摘要（已截断到 [kRecallItemSummaryChars] 字符内）。
  final String summary;

  /// 对象类型（`MemoryType` 的 wire 值；内联的下一跳带 [kRecallExpandedTypePrefix] 前缀）。
  final String type;

  /// 最终分 = 相关度 × 时间权重（来自 `lib/router/recall.dart::RecallEngine`）。
  final double score;

  /// 是否被提升（`04` §4.5.3 / §4.8.2：提升档的命中要带正文段）。
  ///
  /// 由 [RecallQuery.promoteIds] 驱动，值来自 `RecallHit.promoted`；
  /// 装配器据此决定是否追加 `┃ 正文` 段（`lib/router/context_assembler.dart`）。
  final bool promoted;

  /// 正文片段（仅提升档、且取得到正文时非空；`04` §4.8.2）。
  ///
  /// 普通召回**不带正文**——值为 null 时装配器只渲染 `- [id] summary`。
  final String? bodyFragment;

  @override
  String toString() => 'RecallItem($id, $type, $score, promoted=$promoted)';
}

/// 字符口径的召回预算（契约 `04` §4.10）——`StandingBudget` 的**只读视图**。
///
/// 字符预算只有一个真源：`lib/router/standing_budget.dart::StandingBudget`
/// （常驻 / 召回 / 单条三个构造参数与派生合计都在那边声明）。本类不保留任何数字
/// 默认值，三个 getter 一律读自传入的预算对象，因此不可能出现「两份数字各写一遍、
/// 调了其中一个另一个不跟着变」的状态。
///
/// **字符口径不是 token 口径**：`lib/router/budget.dart::ContextBudget` 是 token 预算，
/// 两者并存不互改（实施计划 §1 裁定 J5）。
///
/// 本类含 getter，**不得再出现在 const 表达式里作为可变构造**；`defaults` 本身是
/// static const，可直接作默认参数。走重定向 const 工厂而非普通 const 构造器，
/// 是因为 const 构造器不许有函数体，且 `04` §4.10 的接口表就写作
/// `factory RecallBudget.from(StandingBudget budget)`。
class RecallBudget {
  const RecallBudget._(this._budget);

  /// 以唯一真源为输入构造只读视图。
  const factory RecallBudget.from(StandingBudget budget) = RecallBudget._;

  /// 默认口径：与 `StandingBudget` 的默认值逐项一致。
  static const RecallBudget defaults = RecallBudget.from(StandingBudget());

  final StandingBudget _budget;

  /// 单条摘要上限（字符），读自 `StandingBudget.itemChars`。
  int get itemChars => _budget.itemChars;

  /// 情境召回总上限（字符），读自 `StandingBudget.recallChars`。
  int get recallChars => _budget.recallChars;

  /// 常驻摘要 + 情境召回合计上限（字符），读自 `StandingBudget.totalChars`（派生值）。
  int get totalChars => _budget.totalChars;

  @override
  String toString() =>
      'RecallBudget(item: $itemChars, recall: $recallChars, total: $totalChars)';
}

/// 一次召回请求（契约 `04` §4.5.2 入参表 + `04` §4.8.1 六道过滤的入参）。
class RecallQuery {
  const RecallQuery({
    required this.personaKey,
    required this.generation,
    required this.request,
    required this.now,
    required this.tokenBudget,
    this.sources = const <RecallSource>[],
    this.budget = RecallBudget.defaults,
    this.alreadyInjected = const <String>{},
    this.injectedFingerprints = const <String, String>{},
    this.explicitFollowUp = false,
    this.followUpIds = const <String>{},
    this.hiddenIds = const <String>{},
    this.promoteIds = const <String>{},
    this.types,
    this.timeWindow,
    this.depth = 0,
  });

  /// 目标伙伴（`04` §4.8.1 第 1 道过滤：只查当前 `persona_key`）。
  final String personaKey;

  /// 会话代际 ID（`04` §4.5.2 入参；`04` §4.8.1 第 6 道过滤只在本代际内生效）。
  final String generation;

  /// 本轮请求文本（`04` §4.5.2 入参）。
  final String request;

  /// 当前时间（显式传入以便重放；`04` §4.5.2 入参）。
  final DateTime now;

  /// **token** 口径的检索段预算（`04` §4.5.6）。
  ///
  /// 由 `lib/router/router_service.dart::RouterService` 用 `ContextBudget`
  /// （`standingTokensLimit` / `recallTokensLimit`）算一次后**显式传入**。
  /// 这里**不给默认值**：给默认值就是第二套真源，调用方漏传就会被静默补成
  /// 一个和实际可用 token 无关的数。
  ///
  /// 与 [budget]（`RecallBudget`，字符口径：1,200 / 2,000 / 200）是**两套**：
  /// 字符预算只用于裁剪注入文本长度，token 预算只用于按 token 计量的排序截断，
  /// 二者不得互相赋值（`04` §4.5.6）。
  final int tokenBudget;

  /// 召回源清单（分源分配的**生产入口**，`04` §4.5.3）。
  ///
  /// 空 = 单次全量 rank（单源场景的既有行为）；非空 = 由
  /// `lib/router/recall_source_allocator.dart::RecallSourceAllocator` 按
  /// eager / routed 分份额后分别 rank 再合并。
  final List<RecallSource> sources;

  /// 字符口径预算。
  final RecallBudget budget;

  /// 本代际已注入的 ID（`04` §4.8.1 第 6 道过滤）。
  final Set<String> alreadyInjected;

  final Map<String, String> injectedFingerprints;
  final bool explicitFollowUp;
  final Set<String> followUpIds;

  /// 已被常驻层覆盖而剔除的 ID（`04` §4.8.1 第 5 道过滤）。
  final Set<String> hiddenIds;

  /// 本轮判定为「提升档」的 ID 集合（`04` §4.5.3、§4.8.2）。
  ///
  /// 由 `lib/router/router_service.dart::RouterService` 用
  /// `lib/router/recall.dart::NextRoundPromoter` 算好后**显式传入**；
  /// 召回侧只透传给打分引擎，不理解关联规则。空 = 无提升档。
  final Set<String> promoteIds;

  /// 请求指名的类型（wire 值）。空 / null = 不限类型。
  final Set<String>? types;

  /// 请求带时间语义时的窗口（`04` §4.8.1 第 3 道过滤）。null = 不限。
  final DateTimeRange? timeWindow;

  /// 本代际**已用掉**的跳数（`04` §4.8.2 第 2 条：跳数在同一展开请求序列内
  /// 累积，不因新请求清零）。
  final int depth;

  /// 壳侧「原样重发」入口（`04` §4.8.2 第 2 条）。
  ///
  /// 跳数**累积不清零**（`04` §4.8.2 第 2 条）：本代际已用掉的跳数由
  /// [hopsUsed] 累加进来，重发不清零——否则「再来一次」就是绕过 2 跳硬上限的
  /// 免费入口。除 [depth] 外所有字段逐字沿用——重发不是「重新提问」，改掉
  /// request / generation / 时间窗会让「同一条请求」这句话失去可核查性。
  /// [hopsUsed] 为负按 0 处理。
  ///
  /// **装配点在 `lib/router/router_service.dart::RouterService.redeliverLastRecall`**：
  /// 它存着上一轮实际用掉的跳数快照（[RecallService.lastHopsUsed] 每轮会被清零，
  /// 现读永远是 0）。
  factory RecallQuery.forRedelivery(RecallQuery rejected, {int hopsUsed = 0}) {
    final int accumulated = hopsUsed < 0 ? 0 : hopsUsed;
    return RecallQuery(
      personaKey: rejected.personaKey,
      generation: rejected.generation,
      request: rejected.request,
      now: rejected.now,
      tokenBudget: rejected.tokenBudget,
      sources: rejected.sources,
      budget: rejected.budget,
      alreadyInjected: rejected.alreadyInjected,
      injectedFingerprints: rejected.injectedFingerprints,
      explicitFollowUp: rejected.explicitFollowUp,
      followUpIds: rejected.followUpIds,
      hiddenIds: rejected.hiddenIds,
      promoteIds: rejected.promoteIds,
      types: rejected.types,
      timeWindow: rejected.timeWindow,
      depth: rejected.depth + accumulated,
    );
  }
}

/// 召回候选（召回服务视角）。
///
/// **为什么不是直接用 `lib/router/recall.dart::RecallCandidate`**：那个类没有
/// `persona_key` 与 `status` 字段，而 `04` §4.8.1 的第 ①② 道过滤必须在服务内
/// 可判、可测。本类**内嵌**一个 `RecallCandidate`（打分引擎的输入）并补齐这两个
/// 字段与 episode 的覆盖区间。
///
/// 名字不叫 `RecallCandidate` 是为了不和 `lib/router/recall.dart` 的同名类冲突
/// （同一个文件里两个同名类会让既有调用点编译不过）。
class RecallCandidateEntry {
  const RecallCandidateEntry({
    required this.candidate,
    required this.personaKey,
    required this.status,
    required this.type,
    this.periodStart,
    this.periodEnd,
    this.isCrossPersonaShared = false,
  });

  /// 打分引擎的输入（`lib/router/recall.dart::RecallCandidate`）。
  final RecallCandidate candidate;

  /// 所属伙伴（`04` §4.2.2 身份字段 `persona_key`）。
  final String personaKey;

  /// 生命周期状态（`04` §4.2.2）。
  final MemoryStatus status;

  /// 对象类型（`04` §4.2.2）。
  final MemoryType type;

  /// episode 的覆盖区间起点（`period.start`，`04` §4.1.3）。
  final DateTime? periodStart;

  /// episode 的覆盖区间终点（`period.end`，左闭右开）。
  final DateTime? periodEnd;

  /// 是否来自其他已配置伙伴名下只读共享的客观事实（`environment_fact` / `work_context`）。
  ///
  /// 主观经历、印象与信念（`episode` / `impression_relation` / `belief` / `action_experience`）
  /// 恒按伙伴隔离，绝不跨人格放行。
  final bool isCrossPersonaShared;

  /// 本候选参与时间窗判定的时间点。
  DateTime? get windowTime =>
      periodStart ?? candidate.occurredAt ?? candidate.updatedAt;
}

/// 召回候选来源（测试用假实现，生产用 [MemoryRecallCandidateSource]）。
abstract class RecallCandidateSource {
  /// 取本轮候选（**只读**；实现方不得写盘）。
  Future<List<RecallCandidateEntry>> fetch(RecallQuery query);
}

/// 一跳展开的记录（`04` §4.8.2「每一步都必须留痕」的轻量形态）。
class RecallExpansion {
  const RecallExpansion({
    required this.from,
    required this.to,
    required this.hop,
    required this.outcome,
    required this.reason,
  });

  /// 从哪个对象过来（种子为 `-`）。
  final String from;

  /// 走到哪个对象。
  final String to;

  /// 第几跳（种子算第 1 跳）。
  final int hop;

  /// 判定结果（`lib/router/chain_recall.dart::ExpansionOutcome` 的 wire 值）。
  final String outcome;

  /// 稳定原因码（`expanded` / `hop_limit:<n>` / `cycle:<via>` / `not_found`）。
  final String reason;

  @override
  String toString() => 'RecallExpansion($from → $to, hop $hop, $reason)';
}

/// 情境召回服务（契约 `04` §4.8）。
///
/// **服务实例按轮持有**：审计字段（[lastRefusalCode] / [lastDroppedIds] /
/// [lastExpansions]）挂在实例上，每次 [recall] 开头清零。
class RecallService {
  RecallService({required this.source});

  /// 候选来源（只读）。
  final RecallCandidateSource source;

  /// 本轮拒绝码（无拒绝为 null）。
  ///
  /// 契约 `04` §4.8.5 的拒绝码风格是 `memory-unknown-commit` / `memory-invalid`；
  /// 本服务的两个自有码是 `hop_limit:2`（跳数硬上限，`04` §4.8.2）与
  /// `recall-unavailable`（检索失败降级，`04` §4.5.5）。
  String? lastRefusalCode;

  /// 本轮被丢掉的候选 ID（按丢弃先后）。
  final List<String> lastDroppedIds = <String>[];

  /// 本轮被丢掉的原因（ID → 稳定原因码）。
  final Map<String, String> lastDropReasons = <String, String>{};

  /// 上一轮成功非空结果的稳定顺序。
  List<String> _lastVisibleOrder = const <String>[];

  /// 本轮展开的每一步（from → to、跳数、判定与原因）。
  final List<RecallExpansion> lastExpansions = <RecallExpansion>[];

  /// 本轮因跳数上限 / 取不到而未展开的 ID → 原因码。
  final Map<String, String> lastRefusedIds = <String, String>{};

  /// 本轮实际用掉的跳数。
  int lastHopsUsed = 0;

  /// 上一次处理的代际（`04` §4.8.1 第 6 道过滤只在本代际内生效）。
  String? _lastGeneration;

  /// 上一次成功、非空结果对应的已注入集合（`04` §4.8.1 第 6 道过滤）。
  ///
  /// 仅在「直接重问」时复用：本轮请求给出的 [alreadyInjected] 与上一轮
  /// 快照相同，或在其基础上新增了注入项，才能恢复上一轮可见 ID。
  Set<String>? _lastInjectedOnSuccess;

  /// 上一轮成功且非空的可见结果快照。
  ///
  /// 新调用一开始就清空；只有仍为最新调用且结果非空时才重新发布。
  _RecallReuseSnapshot? _reuseSnapshot;

  /// 调用序号，防止较早发起的异步结果覆盖较新的结果。
  int _callSerial = 0;

  /// 检索本轮候选并返回可注入的召回项。
  ///
  /// 顺序固定（`04` §4.8.1 六道过滤 → `04` §4.8.3 排序截断 → `04` §4.8.2 展开）。
  Future<List<RecallItem>> recall(RecallQuery query) async {
    final int callSerial = ++_callSerial;
    final _RecallAudit audit = _RecallAudit();
    _resetAudit();

    // ---- 代际切换检测（`04` §4.8.1 第 6 道过滤只在本代际内生效）----
    final String? previousGeneration = _lastGeneration;
    final bool generationChanged =
        previousGeneration != null && previousGeneration != query.generation;
    final _RecallReuseSnapshot? storedSnapshot = _reuseSnapshot;
    final Set<String> previousVisibleIds =
        storedSnapshot?.visibleIds ?? const <String>{};
    final List<String> previousOrder =
        List<String>.of(_lastVisibleOrder, growable: false);
    final String? previousTopId = previousVisibleIds.isEmpty
        ? null
        : previousOrder.isEmpty
            ? previousVisibleIds.first
            : previousOrder.firstWhere(
                previousVisibleIds.contains,
                orElse: () => previousVisibleIds.first,
              );
    final bool hasVisibleSnapshot =
        !generationChanged &&
        storedSnapshot != null &&
        _lastInjectedOnSuccess != null &&
        storedSnapshot.personaKey == query.personaKey &&
        storedSnapshot.generation == query.generation &&
        storedSnapshot.request == query.request &&
        query.alreadyInjected.containsAll(_lastInjectedOnSuccess!);
    final bool reuseTop =
        hasVisibleSnapshot &&
        previousTopId != null &&
        (query.depth > 0 || query.alreadyInjected.contains(previousTopId));
    final String? reusableTopId = previousTopId;
    final Set<String> reusableIds = reuseTop && reusableTopId != null
        ? <String>{reusableTopId}
        : <String>{};
    final bool reusePreviousOrder = reuseTop;
    Set<String> effectiveInjected = generationChanged
        ? <String>{}
        : Set<String>.of(query.alreadyInjected);
    if (hasVisibleSnapshot && !reuseTop && query.depth == 0) {
      effectiveInjected = Set<String>.of(previousVisibleIds);
    }
    effectiveInjected.removeAll(reusableIds);
    final Set<String> previouslyInjected = Set<String>.of(effectiveInjected);
    final Set<String> explicitFollowUpIds = query.explicitFollowUp
        ? <String>{...query.followUpIds, ...previousVisibleIds}
        : const <String>{};

    void clearReuseState() {
      if (!_isCurrentCall(callSerial)) return;
      _lastInjectedOnSuccess = null;
      _reuseSnapshot = null;
      _lastVisibleOrder = const <String>[];
    }

    // ---- 跳数硬上限（`04` §4.8.2 第 2 条）----
    // 本代际已经走过 2 跳就不再走：模型不能自己要第 3 跳，要更深就再发一次
    // 展开请求——但跳数在**同一展开请求序列内累积，不因新请求清零**：壳侧重发
    // 时把上一轮用掉的跳数累加进 depth，累积到 2 就仍然被拒。
    // 否则「再来一次」就是绕过上限的免费入口。
    if (query.depth >= ChainRecall.defaultMaxHops) {
      audit.refusalCode = 'hop_limit:${ChainRecall.defaultMaxHops}';
      _commitAudit(callSerial, audit);
      clearReuseState();
      return const <RecallItem>[];
    }

    // ---- 取候选（`04` §4.5.5：检索失败只降级这一层，不假装没有相关记忆）----
    final List<RecallCandidateEntry> fetched;
    try {
      fetched = await source.fetch(query);
    } catch (_) {
      audit.refusalCode = 'recall-unavailable';
      _commitAudit(callSerial, audit);
      clearReuseState();
      return const <RecallItem>[];
    }

    // ---- 六道过滤（顺序固定，`04` §4.8.1）----
    final List<RecallCandidateEntry> pool = <RecallCandidateEntry>[];
    for (final RecallCandidateEntry entry in fetched) {
      final String? reason = _rejectionReason(
        entry,
        query,
        generationChanged: generationChanged,
        effectiveInjected: effectiveInjected,
        reusableIds: reusableIds,
        explicitFollowUpIds: explicitFollowUpIds,
      );
      if (reason != null) {
        _drop(audit, entry.candidate.id, reason);
        continue;
      }
      pool.add(entry);
    }

    // ---- 截断到单条上限（`04` §4.10 单条 200 / `04` §4.8.3 截断规则）----
    // 先截断再排序：排序引擎拿到的是**已合规**的摘要，引擎自身的截断不会二次
    // 生效（它只在摘要超过上限时才裁）。
    final List<RecallCandidate> engineCandidates = <RecallCandidate>[];
    final Map<String, RecallCandidateEntry> byId =
        <String, RecallCandidateEntry>{};
    // 已截断的摘要：展开时链上对象也用这份，避免链内再截一次（链内截断是
    // 按 `ContextBudget.episodeSummaryLimit` 的硬切，会切在词中间）。
    final Map<String, String> summaries = <String, String>{};
    for (final RecallCandidateEntry entry in pool) {
      final String? summary = _truncateSummary(
        entry.candidate.summary,
        query.budget.itemChars,
      );
      if (summary == null) {
        _drop(audit, entry.candidate.id, 'summary-not-identifiable');
        continue;
      }
      final RecallCandidate trimmed = RecallCandidate(
        id: entry.candidate.id,
        summary: summary,
        relevance: entry.candidate.relevance,
        updatedAt: entry.candidate.updatedAt,
        salience: entry.candidate.salience,
        kind: entry.candidate.kind,
        occurredAt: entry.candidate.occurredAt,
        sources: entry.candidate.sources,
        contentFingerprint: entry.candidate.contentFingerprint,
      );
      engineCandidates.add(trimmed);
      byId[entry.candidate.id] = entry;
      summaries[entry.candidate.id] = summary;
    }

    // ---- 打分与排序（`04` §4.8.3；一律复用 `lib/router/recall.dart::RecallEngine`）----
    //
    // `budgetTokens` 是 **token** 口径（`ContextBudget` 那一套，由 query 显式带来）；
    // `summaryLimit` 是 **字符** 口径（`StandingBudget.itemChars`）。两套各管一段，
    // 不互相赋值（`04` §4.5.6）。
    //
    // `query.sources` 为空 = 单次全量 rank；非空 = 走分源分配（`04` §4.5.3），
    // 行为与原先"装配层分源"等价，但归属召回侧（装配层不召回、只消费）。
    final Set<String> alreadyInjectedForRanking = Set<String>.of(effectiveInjected)
      ..removeAll(pool.map((RecallCandidateEntry entry) => entry.candidate.id));
    final RecallResult ranked = query.sources.isEmpty
        ? RecallEngine.rank(
            candidates: engineCandidates,
            now: query.now,
            budgetTokens: query.tokenBudget,
            summaryLimit: query.budget.itemChars,
            alreadyInjected: alreadyInjectedForRanking,
            alreadyInjectedFingerprints: query.injectedFingerprints,
            promoteIds: query.promoteIds,
          )
        : const RecallSourceAllocator().rank(
            sources: query.sources,
            candidates: engineCandidates,
            now: query.now,
            budgetTokens: query.tokenBudget,
            summaryLimit: query.budget.itemChars,
            alreadyInjected: alreadyInjectedForRanking,
            alreadyInjectedFingerprints: query.injectedFingerprints,
            hiddenByIndex: query.hiddenIds,
            promoteIds: query.promoteIds,
          );

    for (final String id in ranked.hiddenByCoverage) {
      _drop(audit, id, 'covered-by-aggregate');
    }
    for (final String id in ranked.droppedIds) {
      _drop(audit, id, 'budget-exhausted');
    }

    final List<RecallItem> items = <RecallItem>[];
    for (final RecallHit hit in ranked.hits) {
      final RecallCandidateEntry? entry = byId[hit.id];
      items.add(
        RecallItem(
          id: hit.id,
          summary: hit.summary,
          type: entry?.type.wire ?? hit.kind,
          score: hit.finalScore,
          promoted: hit.promoted,
          bodyFragment: hit.bodyFragment,
        ),
      );
    }

    // ---- 链式展开（`04` §4.8.2：内联下一跳的 id + summary）----
    items.addAll(_expand(query, items, byId, summaries, audit));

    // ---- 总字符自查（`04` §4.10：召回合计 ≤ 2000 字符）----
    // 超了按分数从低到高丢（`04` §4.10「先压常驻摘要，再丢最低分召回项」）。
    _enforceTotalChars(items, query.budget.recallChars, audit);

    if (reusePreviousOrder) {
      final Map<String, int> order = <String, int>{
        for (int index = 0; index < previousOrder.length; index++)
          previousOrder[index]: index,
      };
      items.sort((RecallItem a, RecallItem b) {
        final int? aIndex = order[a.id];
        final int? bIndex = order[b.id];
        if (aIndex == null || bIndex == null || aIndex == bIndex) return 0;
        return aIndex.compareTo(bIndex);
      });
    }

    if (_isCurrentCall(callSerial)) {
      _lastGeneration = query.generation;
      _lastInjectedOnSuccess = null;
      _reuseSnapshot = null;
      _lastVisibleOrder = const <String>[];
      if (items.isNotEmpty) {
        _reuseSnapshot = _RecallReuseSnapshot(
          personaKey: query.personaKey,
          generation: query.generation,
          request: query.request,
          visibleIds: Set<String>.unmodifiable(
            items.map((RecallItem item) => item.id),
          ),
        );
        _lastInjectedOnSuccess = Set<String>.unmodifiable(previouslyInjected);
        _lastVisibleOrder = items
            .map((RecallItem item) => item.id)
            .toList(growable: false);
      }
    }
    _commitAudit(callSerial, audit);
    return List<RecallItem>.unmodifiable(items);
  }

  /// 六道过滤的判据（顺序固定，`04` §4.8.1）。
  ///
  /// 返回 null = 通过；返回非 null = 该道过滤拦下，原因码即返回值。
  String? _rejectionReason(
    RecallCandidateEntry entry,
    RecallQuery query, {
    required bool generationChanged,
    required Set<String> effectiveInjected,
    required Set<String> reusableIds,
    required Set<String> explicitFollowUpIds,
  }) {
    // ① persona：主观记忆严格按当前 persona_key 隔离；
    //    仅跨伙伴只读共享的客观事实（environment_fact / work_context）允许跨人格通过。
    final bool allowCrossPersonaObjective =
        entry.isCrossPersonaShared &&
        MemoryRecallCandidateSource.sharedObjectiveTypes.contains(entry.type);
    if (entry.personaKey != query.personaKey && !allowCrossPersonaObjective) {
      return 'persona-mismatch';
    }

    // ② status：只留 active；candidate / stale / retracted / archived 不进检索。
    if (entry.status != MemoryStatus.active) return 'status-not-active';

    // ③ 时间窗：请求带时间语义时按 period / updated_at 收窄；不带时不限。
    if (query.timeWindow != null && !_withinWindow(entry, query.timeWindow!)) {
      return 'outside-time-window';
    }

    // ④ 类型 / 标签：请求指名类型时只查该类型；self_state 永不进检索
    //    （用类型枚举断言，不做字符串比较）。
    if (entry.type == MemoryType.selfState) return 'self-state-never-retrieved';
    final Set<String>? types = query.types;
    if (types != null && types.isNotEmpty && !types.contains(entry.type.wire)) {
      return 'type-not-requested';
    }

    // ⑤ 覆盖剔除：已在常驻层被覆盖的 ID 一条不返回。
    if (query.hiddenIds.contains(entry.candidate.id)) {
      return 'covered-by-standing';
    }

    // ⑥ 已注入去重：只在本代际内生效，新代际重置。
    if (_alreadyInjected(entry.candidate.id, query,
      effectiveInjected: effectiveInjected,
      reusableIds: reusableIds,
      explicitFollowUpIds: explicitFollowUpIds,
      contentFingerprint: entry.candidate.contentFingerprint)) {
      return 'already-injected';
    }

    return null;
  }

  bool _alreadyInjected(
    String id,
    RecallQuery query, {
    required Set<String> effectiveInjected,
    required Set<String> reusableIds,
    required Set<String> explicitFollowUpIds,
    String? contentFingerprint,
  }) {
    if (reusableIds.contains(id)) return false;
    if (!effectiveInjected.contains(id)) return false;
    if (query.explicitFollowUp && explicitFollowUpIds.contains(id)) return false;
    final String? previous = query.injectedFingerprints[id];
    if (previous != null &&
        contentFingerprint != null &&
        previous != contentFingerprint) {
      return false;
    }
    return true;
  }

  bool _withinWindow(RecallCandidateEntry entry, DateTimeRange window) {
    final DateTime? start = entry.periodStart;
    final DateTime? end = entry.periodEnd;
    if (start != null && end != null) {
      // 区间按**重叠**判定：覆盖期与请求窗口有交集即命中（episode 是「一段时间」
      // 的经历，不是「一个时刻」）。
      return !start.isAfter(window.end) && !end.isBefore(window.start);
    }
    final DateTime? point = entry.windowTime;
    if (point == null) return false;
    return !point.isBefore(window.start) && !point.isAfter(window.end);
  }

  /// 摘要截断（`04` §4.8.3 截断规则 + `04` §4.10 单条 200）。
  ///
  /// 三条硬要求：
  /// 1. 不许切在 ID / 数字 / 词中间（切点落在标识符与数字串之外）；
  /// 2. 必须带省略标记；
  /// 3. 剩余有效字符 ≥ [kRecallItemMinKeptChars]，做不到就丢该条并记审计。
  ///
  /// 返回 null = 该条没法在保住「这是什么」的前提下截断，调用方丢它。
  String? _truncateSummary(String raw, int limit) {
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.length <= limit) return trimmed;

    // 留一格给省略标记，截断后的总长不超过 limit。
    int cut = limit - 1;
    if (cut < 0) return null;

    // 尽量断在句读处（读起来完整）；断点太靠前就放弃，回落到硬上限附近。
    const String breaks = '。！？；，、\n. ';
    int lastBreak = -1;
    for (int i = 0; i < cut; i++) {
      if (breaks.contains(trimmed[i])) lastBreak = i + 1;
    }
    if (lastBreak > cut ~/ 2) cut = lastBreak;

    // 不许切在 ID / 数字 / 词中间：切点若落在「标识符与数字连写」的一段内部，
    // 往前退到这一段的起点。
    while (cut > 0 &&
        _isTokenChar(trimmed[cut - 1]) &&
        _isTokenChar(trimmed[cut])) {
      cut--;
    }

    final String head = trimmed.substring(0, cut).trimRight();
    if (head.length < kRecallItemMinKeptChars) return null;
    return '$head…';
  }

  static bool _isTokenChar(String ch) {
    final int code = ch.codeUnitAt(0);
    final bool asciiLetterOrDigit =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A);
    return asciiLetterOrDigit || ch == '-' || ch == '_';
  }

  /// 链式展开（`04` §4.8.2）。
  ///
  /// - 跳数硬上限 2（`ChainRecall.defaultMaxHops`）；本代际已走的跳数由
  ///   [RecallQuery.depth] 给出，壳侧重发时把它**累加**进来、不清零
  ///   （`04` §4.8.2 第 2 条：跳数在同一展开请求序列内累积）；
  /// - **内联下一跳的 id + summary**，不许只给 ID；
  /// - 展开只读：不写盘、不改既有命中对象；
  /// - 不产生环：由 `lib/router/chain_recall.dart::ChainRecall` 的已访问集合保证。
  List<RecallItem> _expand(
    RecallQuery query,
    List<RecallItem> topItems,
    Map<String, RecallCandidateEntry> byId,
    Map<String, String> summaries,
    _RecallAudit audit,
  ) {
    final int maxHops = ChainRecall.defaultMaxHops - query.depth;
    if (maxHops < 1) return const <RecallItem>[];

    // 解析器只认「过了前五道过滤」的候选：被覆盖 / 不活跃 / 越窗的对象不参与展开。
    final Map<String, ChainObject> resolvable = <String, ChainObject>{
      for (final MapEntry<String, RecallCandidateEntry> e in byId.entries)
        e.key: ChainObject(
          id: e.key,
          summary: summaries[e.key] ?? e.value.candidate.summary,
          // 展开只取 id + summary 注入（`04` §4.8.2 第 1 条），正文不进上下文，
          // 因此这里不取正文，也不编正文。
          body: '',
          kind: e.value.type.wire,
          inlineIds: e.value.candidate.sources,
          occurredAt: e.value.candidate.occurredAt,
          updatedAt: e.value.candidate.updatedAt,
          salience: e.value.candidate.salience,
        ),
    };

    // maxHops 随壳侧给的 depth 收缩（`04` §4.8.2 第 2 条：跳数在同一展开请求
    // 序列内累积、不因新请求清零，所以重发时 depth 只增不减，可用跳数只减不增）。
    final ChainRecallResult result = ChainRecall(maxHops: maxHops).expand(
      seedIds: topItems.map((RecallItem i) => i.id).toList(growable: false),
      resolver: resolverFromIndex(resolvable),
    );

    // 链上对象的分数：沿用它所挂靠的那一跳的分数（`04` §4.8.3 的排序口径）。
    // `ChainRecall` 给链上新对象 1.0（「被引用即本轮相关」），直接用会让展开项
    // 排在所有检索命中之前，也让「超预算先丢最低分」丢错对象。
    final Map<String, double> scoresById = <String, double>{
      for (final RecallItem item in topItems) item.id: item.score,
    };

    audit.hopsUsed = result.hopsUsed;
    for (final ExpansionStep step in result.steps) {
      audit.expansions.add(
        RecallExpansion(
          from: step.viaId ?? '-',
          to: step.id,
          hop: step.hop,
          outcome: step.outcome.wire,
          reason: step.reason,
        ),
      );
    }
    audit.refusedIds.addAll(result.refusedIds);

    final Set<String> already = topItems.map((RecallItem i) => i.id).toSet();
    final List<RecallItem> expanded = <RecallItem>[];
    for (final RecallHit hit in result.hits) {
      if (already.contains(hit.id)) continue; // 种子本身已在返回列表里
      final String? summary = _truncateSummary(
        hit.summary,
        query.budget.itemChars,
      );
      if (summary == null) {
        _drop(audit, hit.id, 'summary-not-identifiable');
        continue;
      }
      final RecallCandidateEntry? entry = byId[hit.id];
      final double score =
          scoresById[hit.id] ??
          scoresById[_parentOf(hit.id, result)] ??
          hit.finalScore;
      expanded.add(
        RecallItem(
          id: hit.id,
          summary: summary,
          type: '$kRecallExpandedTypePrefix${entry?.type.wire ?? hit.kind}',
          score: score,
          promoted: hit.promoted,
          bodyFragment: hit.bodyFragment,
        ),
      );
    }
    return expanded;
  }

  /// 链上对象挂在哪一跳下面（取 `ExpansionStep.viaId`）。
  ///
  /// 取不到（不是链上展开出来的对象）返回 null。
  static String? _parentOf(String id, ChainRecallResult result) {
    for (final ExpansionStep step in result.steps) {
      if (step.id == id) return step.viaId;
    }
    return null;
  }

  /// 召回总字符自查（`04` §4.10：召回合计 ≤ 2000 字符）。
  ///
  /// 超了**按分数从低到高丢**（`04` §4.10「先压常驻摘要，再丢最低分召回项」）：
  /// 每次丢当前分数最低的一条（同分取靠后的一条），而不是无条件丢列表末尾——
  /// 列表尾部的展开跳分数未必最低。
  void _enforceTotalChars(
    List<RecallItem> items,
    int limit,
    _RecallAudit audit,
  ) {
    int used = 0;
    for (final RecallItem item in items) {
      used += item.summary.length;
    }
    while (used > limit && items.isNotEmpty) {
      int worst = 0;
      for (int i = 1; i < items.length; i++) {
        if (items[i].score <= items[worst].score) worst = i;
      }
      final RecallItem dropped = items.removeAt(worst);
      used -= dropped.summary.length;
      _drop(audit, dropped.id, 'recall-budget-exhausted');
    }
  }

  void _drop(_RecallAudit audit, String id, String reason) {
    if (audit.dropReasons.containsKey(id)) return;
    audit.dropReasons[id] = reason;
    audit.droppedIds.add(id);
  }

  bool _isCurrentCall(int callSerial) => callSerial == _callSerial;

  void _commitAudit(int callSerial, _RecallAudit audit) {
    if (!_isCurrentCall(callSerial)) return;
    lastRefusalCode = audit.refusalCode;
    lastDroppedIds
      ..clear()
      ..addAll(audit.droppedIds);
    lastDropReasons
      ..clear()
      ..addAll(audit.dropReasons);
    lastExpansions
      ..clear()
      ..addAll(audit.expansions);
    lastRefusedIds
      ..clear()
      ..addAll(audit.refusedIds);
    lastHopsUsed = audit.hopsUsed;
  }

  void _resetAudit() {
    lastRefusalCode = null;
    lastDroppedIds.clear();
    lastDropReasons.clear();
    lastExpansions.clear();
    lastRefusedIds.clear();
    lastHopsUsed = 0;
  }
}

class _RecallReuseSnapshot {
  const _RecallReuseSnapshot({
    required this.personaKey,
    required this.generation,
    required this.request,
    required this.visibleIds,
  });

  final String personaKey;
  final String generation;
  final String request;
  final Set<String> visibleIds;
}

class _RecallAudit {
  String? refusalCode;
  final List<String> droppedIds = <String>[];
  final Map<String, String> dropReasons = <String, String>{};
  final List<RecallExpansion> expansions = <RecallExpansion>[];
  final Map<String, String> refusedIds = <String, String>{};
  int hopsUsed = 0;
}
