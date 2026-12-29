/// 链式召回与 Inline & Spill（契约 `04` §4.7.3、§4.7.4；M13）。
///
/// 三个构件（§4.7.3，缺一不可）在本文件里的落点：
/// 1. **对象唯一 ID** → [ChainObject.id] / [SpillItem.id]（引用一律用 ID，不用路径）；
/// 2. **内联关联 ID** → [ChainObject.inlineIds]（episode 内联它引用的任务/记录/
///    其他 episode；印象内联它派生的 episode）；
/// 3. **按需展开** → [ChainRecall.expand]（顺着内联 ID 逐跳取回）。
///
/// 展开通道只有三条，本文件实现其中两条**确定性**通道：
/// - 下一轮提升（[NextRoundPromoter]，壳侧规则，不问模型）；
/// - 链式追加（[ChainRecallResult.nextRoundSeeds]，展开后把下一跳 ID 交给下一轮）。
/// 第三条「回放下段」是用户操作，只进面板不进上下文，所以这里没有它。
///
/// **不假设模型能主动读文件**：本文件所有产出都是已装进上下文的文本，
/// 而不是「让模型自己去查」的指针。凡需要模型自己去找的设计在本工程不成立。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'budget.dart';
import 'recall.dart';

// ---------------------------------------------------------------------------
// 一、Inline & Spill（§4.7.4 的数值参照）
// ---------------------------------------------------------------------------

/// 一条待投影的消息 / 对象。
class SpillItem {
  const SpillItem({required this.id, required this.text, this.kind = 'message'});

  final String id;
  final String text;
  final String kind;
}

/// 投影形态：完整档（截断后的正文）或 stub 档（ID + 短摘要）。
enum SpillMode {
  full('full'),
  stub('stub');

  const SpillMode(this.wire);

  final String wire;
}

/// 一条投影后的段。
class SpillSegment {
  const SpillSegment({
    required this.id,
    required this.mode,
    required this.rendered,
    required this.originalChars,
    required this.emittedChars,
    required this.truncated,
    this.pairLimitApplied,
  });

  final String id;
  final SpillMode mode;

  /// 实际注入文本（一行）。截断时末尾一定带 `chars` 标记。
  final String rendered;

  /// 原文长度（§4.7.4「截断标记带 chars 字段说明原文长度」的取值来源）。
  final int originalChars;

  /// 本次实际输出的正文字符数（不含标记）。
  final int emittedChars;
  final bool truncated;

  /// 相邻两条上限生效时的配对额度（未生效为 null）。
  final int? pairLimitApplied;

  bool get isStub => mode == SpillMode.stub;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'mode': mode.wire,
    'rendered': rendered,
    'chars': originalChars,
    'emitted': emittedChars,
    'truncated': truncated,
    if (pairLimitApplied != null) 'pairLimit': pairLimitApplied,
  };
}

/// 一次投影的结果。
class InlineSpillResult {
  const InlineSpillResult({
    required this.segments,
    required this.triggerIndex,
    required this.fullIds,
    required this.stubIds,
  });

  final List<SpillSegment> segments;
  final int triggerIndex;

  /// 取到完整档的 ID（顺序与输入一致）。
  final List<String> fullIds;

  /// 只取到 stub 的 ID（**按 id 可展开**，就是链式召回的入口）。
  final List<String> stubIds;

  int get totalChars =>
      segments.fold(0, (int sum, SpillSegment s) => sum + s.rendered.length);

  String get text => segments.map((SpillSegment s) => s.rendered).join('\n');

  /// 某条是否被截断（可核查：截断必须留痕）。
  bool wasTruncated(String id) => segments
      .where((SpillSegment s) => s.id == id)
      .any((SpillSegment s) => s.truncated);

  Map<String, Object?> toJson() => <String, Object?>{
    'triggerIndex': triggerIndex,
    'totalChars': totalChars,
    'fullIds': fullIds,
    'stubIds': stubIds,
    'segments': segments.map((SpillSegment s) => s.toJson()).toList(),
  };
}

/// Inline & Spill 投影器（§4.7.4 的量级参照）。
///
/// 对应关系（契约写明「不是照抄值」）：
/// - 首尾完整消息（首 5 + 触发点前后各 5）→ [headFull] / [aroundTriggerFull]；
/// - 单条常规上限 400 → [singleLimit]；
/// - 相邻两条上限 1,200 → [adjacentPairLimit]；
/// - 其余 50 字符 stub + id，按 id 展开 → [stubLimit] + [SpillMode.stub]；
/// - 截断标记带 `chars` → [SpillSegment.rendered] 末尾的 `[truncated chars=N]`。
class InlineSpill {
  const InlineSpill({
    this.headFull = 5,
    this.aroundTriggerFull = 5,
    this.singleLimit = 400,
    this.adjacentPairLimit = 1200,
    this.stubLimit = 50,
    this.summaryLimit = 240,
  });

  final int headFull;
  final int aroundTriggerFull;
  final int singleLimit;
  final int adjacentPairLimit;
  final int stubLimit;

  /// stub 的摘要上限（与 [ContextBudget.episodeSummaryLimit] 同量级）。
  final int summaryLimit;

  /// 投影。
  ///
  /// [triggerIndex] 为 null 时只保首 [headFull] 条完整（无触发点 = 纯历史投影）。
  /// 相邻两条的配对额度**只在两条都落在完整档时生效**：stub 只占 50 字符，
  /// 给它配额度没有任何约束意义。
  InlineSpillResult render(
    List<SpillItem> items, {
    int? triggerIndex,
  }) {
    final Set<int> fullIndexes = <int>{};
    for (int i = 0; i < items.length && i < headFull; i++) {
      fullIndexes.add(i);
    }
    if (triggerIndex != null && triggerIndex >= 0 && triggerIndex < items.length) {
      final int from = (triggerIndex - aroundTriggerFull).clamp(0, items.length - 1);
      final int to = (triggerIndex + aroundTriggerFull).clamp(0, items.length - 1);
      for (int i = from; i <= to; i++) {
        fullIndexes.add(i);
      }
    }

    final List<SpillSegment> segments = <SpillSegment>[];
    final List<String> fullIds = <String>[];
    final List<String> stubIds = <String>[];

    for (int i = 0; i < items.length; i++) {
      final SpillItem item = items[i];
      if (!fullIndexes.contains(i)) {
        segments.add(_stubOf(item));
        stubIds.add(item.id);
        continue;
      }
      // 相邻两条上限：前一条也是完整档时，本条只剩配对额度减去前条用量。
      int limit = singleLimit;
      int? pairApplied;
      final bool previousWasFull =
          i > 0 && fullIndexes.contains(i - 1) && !segments[i - 1].isStub;
      if (previousWasFull) {
        final int used = segments[i - 1].emittedChars;
        pairApplied = (adjacentPairLimit - used).clamp(0, singleLimit);
        limit = pairApplied;
      }
      if (limit <= 0) {
        // 配对额度吃满：本条退化成 stub，而不是挤掉前一条已定的字节
        // （前一条已经渲染完，回头改它会让「同一输入两次投影逐字节相同」变难证明）。
        segments.add(_stubOf(item));
        stubIds.add(item.id);
        continue;
      }
      final SpillSegment segment = _fullOf(item, limit, pairApplied);
      segments.add(segment);
      fullIds.add(item.id);
    }

    return InlineSpillResult(
      segments: List<SpillSegment>.unmodifiable(segments),
      triggerIndex: triggerIndex ?? -1,
      fullIds: List<String>.unmodifiable(fullIds),
      stubIds: List<String>.unmodifiable(stubIds),
    );
  }

  SpillSegment _fullOf(SpillItem item, int limit, int? pairApplied) {
    final bool over = item.text.length > limit;
    return SpillSegment(
      id: item.id,
      mode: SpillMode.full,
      rendered: '- [${item.id}] ${_clip(item.text, limit)}',
      originalChars: item.text.length,
      emittedChars: item.text.length <= limit ? item.text.length : limit,
      truncated: over,
      pairLimitApplied: pairApplied,
    );
  }

  SpillSegment _stubOf(SpillItem item) {
    final int limit = stubLimit;
    final bool over = item.text.length > limit;
    // stub 一定带 id：§4.7.4「其余消息 50 字符 stub + id，按 id 展开」。
    return SpillSegment(
      id: item.id,
      mode: SpillMode.stub,
      rendered: '- [${item.id}] ${_clip(item.text, limit)}',
      originalChars: item.text.length,
      emittedChars: item.text.length <= limit ? item.text.length : limit,
      truncated: over,
    );
  }

  static String _clip(String text, int limit) {
    if (limit <= 0) return '';
    if (text.length <= limit) return text;
    return '${text.substring(0, limit)}… [truncated chars=${text.length}]';
  }
}

// ---------------------------------------------------------------------------
// 二、可展开对象与取回通道
// ---------------------------------------------------------------------------

/// 一个可展开对象（链式召回的第二、三构件的载体）。
class ChainObject {
  const ChainObject({
    required this.id,
    required this.summary,
    required this.body,
    this.kind = 'episode',
    this.inlineIds = const <String>[],
    this.occurredAt,
    this.updatedAt,
    this.salience = 0,
  });

  final String id;
  final String summary;

  /// 正文（展开后才进入上下文）。
  final String body;
  final String kind;

  /// 内联的下一跳 ID。
  final List<String> inlineIds;

  final DateTime? occurredAt;
  final DateTime? updatedAt;
  final double salience;

  DateTime? get effectiveTime => occurredAt ?? updatedAt;

  /// 从 front-matter 形态构造（episode / 印象都是这个形状）。
  factory ChainObject.fromParts({
    required String id,
    required String summary,
    required String body,
    String kind = 'episode',
    List<String> sources = const <String>[],
    List<String> evidenceRefs = const <String>[],
    DateTime? occurredAt,
    DateTime? updatedAt,
    double salience = 0,
  }) => ChainObject(
    id: id,
    summary: summary,
    body: body,
    kind: kind,
    // 印象的 evidence_refs 与 episode 的 sources 同为「内联关联 ID」，合并成一条链。
    inlineIds: <String>{...sources, ...evidenceRefs}.toList(growable: false),
    occurredAt: occurredAt,
    updatedAt: updatedAt,
    salience: salience,
  );
}

/// 按 ID 取回对象；取不到返回 null（记 `unresolved`，不猜内容）。
typedef ChainResolver = ChainObject? Function(String id);

/// 用一张表当 resolver（测试与常驻投影用）。
ChainResolver resolverFromIndex(Map<String, ChainObject> index) =>
    (String id) => index[id];

/// 一次展开的判定结果。
enum ExpansionOutcome {
  expanded('expanded'),
  hopLimitReached('hop_limit_reached'),
  alreadyVisited('already_visited'),
  unresolved('unresolved');

  const ExpansionOutcome(this.wire);

  final String wire;
}

/// 一跳的一步记录（**每一步都必须留痕**，否则「跳数上限生效」无法断言）。
class ExpansionStep {
  const ExpansionStep({
    required this.hop,
    required this.id,
    required this.outcome,
    required this.reason,
    this.viaId,
    this.fragmentChars,
  });

  final int hop;
  final String id;
  final ExpansionOutcome outcome;

  /// 稳定原因码：`expanded` / `hop_limit:<max>` / `cycle:<viaId>` / `not_found`。
  final String reason;

  /// 从哪个对象的内联 ID 过来的（种子为 null）。
  final String? viaId;

  /// 展开后的正文片段长度（未展开为 null）。
  final int? fragmentChars;

  Map<String, Object?> toJson() => <String, Object?>{
    'hop': hop,
    'id': id,
    'outcome': outcome.wire,
    'reason': reason,
    if (viaId != null) 'via': viaId,
    if (fragmentChars != null) 'fragmentChars': fragmentChars,
  };
}

/// 展开前 / 展开后的对照（M13「展开命中可核查」的证据形态）。
class ExpansionRecord {
  const ExpansionRecord({
    required this.id,
    required this.kind,
    required this.hop,
    required this.viaId,
    required this.summaryBefore,
    required this.fragmentBefore,
    required this.fragmentAfter,
    required this.originalBodyChars,
    required this.inlineIdsAdded,
  });

  final String id;
  final String kind;
  final int hop;
  final String? viaId;

  /// 展开前：ID + summary。
  final String summaryBefore;

  /// 展开前的正文片段（stub 形态为 null，这正是「展开前」的判据）。
  final String? fragmentBefore;

  /// 展开后的正文片段。
  final String fragmentAfter;

  /// 正文原始长度（可核查截断）。
  final int originalBodyChars;

  /// 链式追加进下一轮候选的 ID。
  final List<String> inlineIdsAdded;

  bool get changed => fragmentBefore != fragmentAfter;

  String render() {
    final String? before = fragmentBefore;
    final String beforeText = before == null
        ? 'stub(${summaryBefore.length} chars)'
        : 'fragment(${before.length} chars)';
    final String via = viaId == null ? '' : ' via=$viaId';
    final String next = inlineIdsAdded.isEmpty
        ? '-'
        : inlineIdsAdded.join(',');
    return '- [$id] hop=$hop$via before=$beforeText '
        'after=fragment(${fragmentAfter.length} chars) body=$originalBodyChars '
        'next=$next';
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind,
    'hop': hop,
    if (viaId != null) 'via': viaId,
    'before': <String, Object?>{
      'summary': summaryBefore,
      'fragment': fragmentBefore,
    },
    'after': <String, Object?>{
      'fragment': fragmentAfter,
      'originalBodyChars': originalBodyChars,
    },
    'inlineIdsAdded': inlineIdsAdded,
  };
}

/// 一次链式展开的完整结果。
class ChainRecallResult {
  const ChainRecallResult({
    required this.hits,
    required this.records,
    required this.steps,
    required this.nextRoundSeeds,
    required this.refusedIds,
    required this.hopsUsed,
    required this.maxHops,
    required this.visited,
  });

  /// 展开后的召回命中（`promoted=true` 且带 `bodyFragment`）。
  final List<RecallHit> hits;

  /// 展开前/后对照。
  final List<ExpansionRecord> records;

  /// 每一步的判定（含被拒的步）。
  final List<ExpansionStep> steps;

  /// 链式追加：交给下一轮的候选 ID（未展开的下一跳 + 被跳数上限拒掉的 ID）。
  final List<String> nextRoundSeeds;

  /// 因跳数上限或取不到而未展开的 ID → 原因码。
  final Map<String, String> refusedIds;

  final int hopsUsed;
  final int maxHops;
  final Set<String> visited;

  /// 可核查的对照文本（展开前 | 展开后）。
  String diffText() {
    final StringBuffer out = StringBuffer('链式展开：上限 $maxHops 跳，实际 $hopsUsed 跳\n');
    out.writeln('| id | hop | via | before | after | 下一跳 |');
    for (final ExpansionRecord r in records) {
      out.writeln(r.render());
    }
    if (refusedIds.isNotEmpty) {
      out.writeln('未展开：');
      for (final MapEntry<String, String> e in refusedIds.entries) {
        out.writeln('- ${e.key} → ${e.value}');
      }
    }
    return out.toString();
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'maxHops': maxHops,
    'hopsUsed': hopsUsed,
    'visited': visited.toList(),
    'steps': steps.map((ExpansionStep s) => s.toJson()).toList(),
    'records': records.map((ExpansionRecord r) => r.toJson()).toList(),
    'nextRoundSeeds': nextRoundSeeds,
    'refused': refusedIds,
    'hits': hits.map((RecallHit h) => h.toJson()).toList(),
  };

  /// 结果指纹：同一输入两次展开必须得到同一指纹（确定性判据）。
  String digest() =>
      sha256.convert(utf8.encode(jsonEncode(toJson()))).toString().substring(0, 16);
}

/// 链式展开器（§4.7.3 第 3 构件 + 「链式追加」通道）。
///
/// 三条硬规则及其可断言形态：
/// 1. **最多 2 跳**（[maxHops]，待标定）：第 3 跳不展开，记
///    `ExpansionOutcome.hopLimitReached` 并把 ID 交给下一轮；
/// 2. **同一 ID 不重复展开**（防环）：已访问再遇到记 `alreadyVisited`；
/// 3. **取不到不猜**：resolver 返回 null 记 `unresolved`，不编造正文。
class ChainRecall {
  const ChainRecall({
    this.maxHops = defaultMaxHops,
    this.budget = const ContextBudget(),
  });

  /// 默认跳数上限（§4.7.3 表「最多 2 跳，待标定」）。
  static const int defaultMaxHops = 2;

  final int maxHops;
  final ContextBudget budget;

  /// 从 [seedIds] 起逐跳展开。
  ///
  /// 种子本身算第 1 跳（「展开一个当前对象」就是第一跳），因此
  /// `maxHops=2` 的语义是：种子 + 种子内联 ID 可展开，再往下要被拒。
  ///
  /// [existingHits] 用来继承已有命中的分数与摘要；链上新出现的对象
  /// **不重算时间衰减**——内联引用是显式关联，比向量相关度更硬，
  /// 给它 1.0 是「被引用即本轮相关」的表达，不是打分放水。
  ChainRecallResult expand({
    required List<String> seedIds,
    required ChainResolver resolver,
    List<RecallHit> existingHits = const <RecallHit>[],
    int? fragmentLimit,
  }) {
    final int limit = fragmentLimit ?? budget.promotionCharsLimit;
    final Map<String, RecallHit> byId = <String, RecallHit>{
      for (final RecallHit h in existingHits) h.id: h,
    };

    final List<ExpansionStep> steps = <ExpansionStep>[];
    final List<ExpansionRecord> records = <ExpansionRecord>[];
    final List<RecallHit> hits = <RecallHit>[];
    final Map<String, String> refused = <String, String>{};
    final List<String> nextRound = <String>[];
    final Set<String> visited = <String>{};
    int hopsUsed = 0;

    // BFS：(id, via, hop)。
    final List<_QueueItem> queue = <_QueueItem>[
      for (final String id in seedIds) _QueueItem(id, null, 1),
    ];
    final Set<String> queued = <String>{...seedIds};

    for (int head = 0; head < queue.length; head++) {
      final _QueueItem item = queue[head];

      if (item.hop > maxHops) {
        // 跳数超限：停止并记原因，且把 ID 交给下一轮（不是丢弃）。
        final String reason = 'hop_limit:$maxHops';
        steps.add(
          ExpansionStep(
            hop: item.hop,
            id: item.id,
            outcome: ExpansionOutcome.hopLimitReached,
            reason: reason,
            viaId: item.viaId,
          ),
        );
        refused.putIfAbsent(item.id, () => reason);
        if (!nextRound.contains(item.id)) nextRound.add(item.id);
        continue;
      }

      if (visited.contains(item.id)) {
        // 防环：同一 ID 不重复展开。这一步**不进 refusedIds**——
        // 它不是「没展开成」，而是「已经展开过」，混在一起会让
        // refusedIds 不再等于「未展开集合」。
        final String reason = 'cycle:${item.viaId ?? '-'}';
        steps.add(
          ExpansionStep(
            hop: item.hop,
            id: item.id,
            outcome: ExpansionOutcome.alreadyVisited,
            reason: reason,
            viaId: item.viaId,
          ),
        );
        continue;
      }

      final ChainObject? object = resolver(item.id);
      if (object == null) {
        const String reason = 'not_found';
        visited.add(item.id);
        steps.add(
          ExpansionStep(
            hop: item.hop,
            id: item.id,
            outcome: ExpansionOutcome.unresolved,
            reason: reason,
            viaId: item.viaId,
          ),
        );
        refused.putIfAbsent(item.id, () => reason);
        // 取不到不等于不存在：交给下一轮再试一次，本轮不编造内容。
        if (!nextRound.contains(item.id)) nextRound.add(item.id);
        continue;
      }

      visited.add(item.id);
      if (item.hop > hopsUsed) hopsUsed = item.hop;

      final RecallHit? base = byId[item.id];
      final String summary = _clipSummary(
        base?.summary ?? object.summary,
        budget.episodeSummaryLimit,
      );
      final String fragment = _clipFragment(object.body, limit);
      final String? before = base?.bodyFragment;

      hits.add(
        RecallHit(
          id: object.id,
          summary: summary,
          kind: object.kind,
          relevance: base?.relevance ?? 1.0,
          timeWeight: base?.timeWeight ?? 1.0,
          finalScore: base?.finalScore ?? 1.0,
          promoted: true,
          bodyFragment: fragment,
          truncated: object.body.length > limit || (base?.truncated ?? false),
        ),
      );
      records.add(
        ExpansionRecord(
          id: object.id,
          kind: object.kind,
          hop: item.hop,
          viaId: item.viaId,
          summaryBefore: summary,
          fragmentBefore: before,
          fragmentAfter: fragment,
          originalBodyChars: object.body.length,
          inlineIdsAdded: <String>[
            for (final String next in object.inlineIds)
              if (next != object.id && !visited.contains(next) && !queued.contains(next))
                next,
          ],
        ),
      );
      steps.add(
        ExpansionStep(
          hop: item.hop,
          id: object.id,
          outcome: ExpansionOutcome.expanded,
          reason: 'expanded',
          viaId: item.viaId,
          fragmentChars: fragment.length,
        ),
      );

      // 链式追加：展开一个对象后，把它内联的下一跳 ID 加入队列（下一轮候选）。
      for (final String next in object.inlineIds) {
        if (next.isEmpty || next == object.id) continue;
        if (visited.contains(next)) {
          steps.add(
            ExpansionStep(
              hop: item.hop + 1,
              id: next,
              outcome: ExpansionOutcome.alreadyVisited,
              reason: 'cycle:${object.id}',
              viaId: object.id,
            ),
          );
          continue;
        }
        if (queued.contains(next)) continue;
        queued.add(next);
        queue.add(_QueueItem(next, object.id, item.hop + 1));
      }
    }

    // 队列里因上限未处理的 ID 也要交给下一轮。
    for (final _QueueItem item in queue) {
      if (!visited.contains(item.id) && !nextRound.contains(item.id)) {
        nextRound.add(item.id);
      }
    }

    return ChainRecallResult(
      hits: List<RecallHit>.unmodifiable(hits),
      records: List<ExpansionRecord>.unmodifiable(records),
      steps: List<ExpansionStep>.unmodifiable(steps),
      nextRoundSeeds: List<String>.unmodifiable(nextRound),
      refusedIds: Map<String, String>.unmodifiable(refused),
      hopsUsed: hopsUsed,
      maxHops: maxHops,
      visited: Set<String>.unmodifiable(visited),
    );
  }

  static String _clipSummary(String summary, int limit) {
    final String trimmed = summary.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.length <= limit) return trimmed;
    return '${trimmed.substring(0, limit)}…';
  }
}

/// 正文片段裁剪：超限裁到 [limit] 并带 `chars` 说明**原文**长度（§4.7.4）。
///
/// 单点实现，让「提升档片段」与「链式展开片段」用同一条截断规则——
/// 两处各写一遍必然漂移，而 M13 的对照断言正好靠这条规则成立。
String _clipFragment(String body, int limit) {
  if (limit <= 0) return '';
  if (body.length <= limit) return body;
  return '${body.substring(0, limit).trimRight()}… [truncated chars=${body.length}]';
}

class _QueueItem {
  const _QueueItem(this.id, this.viaId, this.hop);

  final String id;
  final String? viaId;
  final int hop;
}

// ---------------------------------------------------------------------------
// 三、stub ↔ 提升档 转换 与「下一轮提升」的确定性规则
// ---------------------------------------------------------------------------

/// 召回命中在两种形态之间的转换。契约里「ID + summary」与
/// 「ID + 摘要 + 正文片段」是同一对象的两个档位，转换必须由代码显式做，
/// 不能让装配器同时挂两份正文。
abstract final class RecallForm {
  /// 降档：回到「ID + summary」（stub 常驻形态）。
  static RecallHit toStub(RecallHit hit) => RecallHit(
    id: hit.id,
    summary: hit.summary,
    kind: hit.kind,
    relevance: hit.relevance,
    timeWeight: hit.timeWeight,
    finalScore: hit.finalScore,
    promoted: false,
    truncated: hit.truncated,
  );

  /// 升档：附带正文片段（片段上限由调用方给，通常取
  /// [ContextBudget.promotionCharsLimit]）。
  static RecallHit toPromoted(RecallHit hit, String body, int fragmentLimit) {
    final String fragment = _clipFragment(body, fragmentLimit);
    return RecallHit(
      id: hit.id,
      summary: hit.summary,
      kind: hit.kind,
      relevance: hit.relevance,
      timeWeight: hit.timeWeight,
      finalScore: hit.finalScore,
      promoted: true,
      bodyFragment: fragment,
      truncated: hit.truncated || body.length > fragmentLimit,
    );
  }

  /// 用**已裁好**的片段升档。
  ///
  /// 与 [toPromoted] 的分工：那个吃原文并负责裁，这个吃片段。
  /// 把片段再交给 `toPromoted` 会二次截断——片段末尾已经带着
  /// `[truncated chars=原文长度]`，再裁一次会把那个长度改成片段长度，
  /// §4.7.4 要求的「说明原文长度」就此失真。
  static RecallHit promoteWithFragment(
    RecallHit hit,
    String fragment, {
    bool truncated = false,
  }) => RecallHit(
    id: hit.id,
    summary: hit.summary,
    kind: hit.kind,
    relevance: hit.relevance,
    timeWeight: hit.timeWeight,
    finalScore: hit.finalScore,
    promoted: true,
    bodyFragment: fragment,
    truncated: hit.truncated || truncated,
  );

  /// 一行注入文本。提升档把片段另起一行缩进，保证「常驻段」与「正文」
  /// 在文本形态上也能被区分与裁减。
  static String renderLine(RecallHit hit) {
    final StringBuffer out = StringBuffer('- [${hit.id}] ${hit.summary}');
    final String? body = hit.bodyFragment;
    if (hit.promoted && body != null && body.isNotEmpty) {
      out.write('\n  ┃ $body');
    }
    return out.toString();
  }

  /// 整块注入文本（装配器可直接用）。
  static String renderBlock(List<RecallHit> hits, {String title = '相关记忆'}) {
    if (hits.isEmpty) return '';
    final StringBuffer buffer = StringBuffer('## $title\n');
    for (final RecallHit hit in hits) {
      buffer.writeln(renderLine(hit));
    }
    return buffer.toString().trimRight();
  }

  static int countPromoted(List<RecallHit> hits) => hits
      .where((RecallHit h) => h.promoted)
      .length;
}

/// 一个对象与当前活动段的关联特征。
///
/// 为什么要单独一张表而不是往 [RecallCandidate] 上加字段：那个类已冻结，
/// 且标签/实体属于「观察域的活动段投影」，不是记忆对象自身的属性。
class ObjectAffinity {
  const ObjectAffinity({
    required this.id,
    this.tags = const <String>[],
    this.entities = const <String>[],
    this.occurredAt,
    this.updatedAt,
  });

  final String id;
  final List<String> tags;
  final List<String> entities;
  final DateTime? occurredAt;
  final DateTime? updatedAt;

  DateTime? get effectiveTime => occurredAt ?? updatedAt;
}

/// 当前活动段的投影（提升规则的比对基准）。
class PromotionContext {
  const PromotionContext({
    required this.now,
    this.activitySegment,
    this.tags = const <String>[],
    this.entities = const <String>[],
    this.timeWindow = const Duration(days: 7),
  });

  final DateTime now;
  final String? activitySegment;
  final List<String> tags;
  final List<String> entities;

  /// 「同时间窗」的窗口宽度（待标定，默认 7 天）。
  final Duration timeWindow;
}

/// 一条提升判定。
class PromotionDecision {
  const PromotionDecision({
    required this.id,
    required this.promoted,
    required this.matchedBy,
    this.fragmentLimit,
    this.bodyFragment,
    this.originalBodyChars,
  });

  final String id;
  final bool promoted;

  /// 命中的规则码（可多选）：`same_tag` / `same_entity` / `same_time_window`。
  final List<String> matchedBy;
  final int? fragmentLimit;

  /// 提升档的正文片段（未提升为 null）。
  final String? bodyFragment;

  /// 正文原文长度（与 [bodyFragment] 的 `chars` 标记同源，供对照断言）。
  final int? originalBodyChars;

  bool get notPromoted => !promoted;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'promoted': promoted,
    'matchedBy': matchedBy,
    if (fragmentLimit != null) 'fragmentLimit': fragmentLimit,
    if (bodyFragment != null) 'bodyFragment': bodyFragment,
    if (originalBodyChars != null) 'originalBodyChars': originalBodyChars,
  };
}

/// 「下一轮提升」的确定性规则（§4.7.3 表第 1 行，触发者是**壳侧**，不是模型）。
///
/// 判据闭集，任一命中即提升：与当前 activity segment **同标签 / 同实体 / 同时间窗**。
/// 三条都是集合运算，不看语义、不问模型、不读文件——这样「下一轮装配为什么
/// 把它提上来了」永远可以用一条 matchedBy 解释出来。
class NextRoundPromoter {
  const NextRoundPromoter({
    this.budget = const ContextBudget(),
    this.affinities = const <String, ObjectAffinity>{},
  });

  final ContextBudget budget;
  final Map<String, ObjectAffinity> affinities;

  static const String sameTag = 'same_tag';
  static const String sameEntity = 'same_entity';
  static const String sameTimeWindow = 'same_time_window';

  /// 判定一条命中是否提升（不取正文，纯规则）。
  List<String> matchRules(
    PromotionContext context,
    ObjectAffinity? affinity,
  ) {
    if (affinity == null) return const <String>[];
    final List<String> matched = <String>[];
    if (_intersects(context.tags, affinity.tags) ||
        (context.activitySegment != null &&
            context.activitySegment!.isNotEmpty &&
            (affinity.tags.contains(context.activitySegment) ||
                affinity.entities.contains(context.activitySegment)))) {
      matched.add(sameTag);
    }
    if (_intersects(context.entities, affinity.entities)) {
      matched.add(sameEntity);
    }
    final DateTime? at = affinity.effectiveTime;
    if (at != null) {
      final Duration age = context.now.difference(at);
      // 时间窗是「最近」而非「区间内」：未来时间不提升（数据异常不该换来一次注入）。
      if (!age.isNegative && age <= context.timeWindow) {
        matched.add(sameTimeWindow);
      }
    }
    return matched;
  }

  PromotionDecision decide({
    required PromotionContext context,
    required RecallHit hit,
    required ChainResolver resolver,
  }) {
    final List<String> matched = matchRules(context, affinities[hit.id]);
    if (matched.isEmpty) {
      return PromotionDecision(
        id: hit.id,
        promoted: false,
        matchedBy: const <String>[],
        fragmentLimit: budget.promotionCharsLimit,
      );
    }
    final ChainObject? object = resolver(hit.id);
    if (object == null) {
      // 规则命中但正文取不到：**不**提升（也不编造片段），保持 stub。
      return PromotionDecision(
        id: hit.id,
        promoted: false,
        matchedBy: matched,
        fragmentLimit: budget.promotionCharsLimit,
      );
    }
    return PromotionDecision(
      id: hit.id,
      promoted: true,
      matchedBy: matched,
      fragmentLimit: budget.promotionCharsLimit,
      bodyFragment: _clipFragment(object.body, budget.promotionCharsLimit),
      originalBodyChars: object.body.length,
    );
  }

  /// 整批判定（顺序与输入一致，确定性）。
  List<PromotionDecision> decideAll({
    required PromotionContext context,
    required List<RecallHit> hits,
    required ChainResolver resolver,
  }) => [
    for (final RecallHit hit in hits)
      decide(context: context, hit: hit, resolver: resolver),
  ];

  /// 把判定应用到命中表上，产出下一轮装配实际要注入的 hits。
  List<RecallHit> apply({
    required PromotionContext context,
    required List<RecallHit> hits,
    required ChainResolver resolver,
  }) {
    final List<PromotionDecision> decisions = decideAll(
      context: context,
      hits: hits,
      resolver: resolver,
    );
    final List<RecallHit> out = <RecallHit>[];
    for (int i = 0; i < hits.length; i++) {
      final RecallHit hit = hits[i];
      final PromotionDecision decision = decisions[i];
      final String? fragment = decision.bodyFragment;
      final int limit = decision.fragmentLimit ?? budget.promotionCharsLimit;
      out.add(
        decision.promoted && fragment != null
            ? RecallForm.promoteWithFragment(
                hit,
                fragment,
                truncated: (decision.originalBodyChars ?? fragment.length) > limit,
              )
            : RecallForm.toStub(hit),
      );
    }
    return List<RecallHit>.unmodifiable(out);
  }

  static bool _intersects(List<String> a, List<String> b) {
    if (a.isEmpty || b.isEmpty) return false;
    final Set<String> set = a.toSet();
    for (final String value in b) {
      if (value.isNotEmpty && set.contains(value)) return true;
    }
    return false;
  }
}
