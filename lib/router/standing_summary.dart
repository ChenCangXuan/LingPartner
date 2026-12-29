// 常驻摘要装配器：StandingSummary.assemble → StandingProjection（M3B / W3-U1 / A 块）。
// 契约依据：04 §4.5.1 三段构成与三纪律、§4.5.2 入出参与 hidden/dropped 分离及缓存键、
// §4.5.3 覆盖四前提、§4.5.4 情境召回、§4.5.5 降级表、§4.10 字符预算、
// §4.4.5 人格层永不进折叠、§4.6 人物表。
// 引用一律 §章号 或 路径::类名.成员；注释与文档禁止写行号。
// 人格层永不进折叠（§4.4.5）：本文件不引入分段摘要模块，也不把
// kind == 'self_state' 的对象放进三段。
// 装配器与 RecallService 的分工：装配器只用 lib/router/recall.dart::RecallEngine 的同步打分，
// 展开由 Router 侧 RecallService 负责；装配器不依赖异步服务。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../data/memory/person_table.dart';
import 'recall.dart';
import 'recall_service.dart';
import 'standing_budget.dart';

// export 保住既有 `import 'standing_summary.dart'` 的取用名；import 供本文件自己用。
export 'standing_budget.dart';

const String _nl = '\n';

/// §4.6.3 一级注入取 5–8 人的下限；仍受 §4.10 字符上限再裁。
const int kStandingPersonLimit = 5;

// §4.10 是字符口径；与 lib/router/budget.dart::BudgetReport 的 token 口径不是一回事，不混用。
// 字符预算的唯一真源是 `lib/router/standing_budget.dart::StandingBudget`：
// 本文件只 import 并 export 它（export 保住既有 import 的取用名，import 供本文件
// 自己用——Dart 的 export 不把名字带进本库作用域），不再自带第二份数字。
// `lib/router/recall_service.dart::RecallBudget` 由它派生（`RecallBudget.from`），
// 禁止另传常驻 / 召回 / 合计三个数；三个上限数字也只在那边声明一次。

/// §4.5.1 第三纪律 / I5：唯一被持久化的东西，值语义可进 Set。
class SourceRevision {
  const SourceRevision({required this.objectId, required this.revision});

  final String objectId;
  final int revision;

  @override
  bool operator ==(Object other) =>
      other is SourceRevision &&
      other.objectId == objectId &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(objectId, revision);

  Map<String, Object?> toJson() => <String, Object?>{
        'objectId': objectId,
        'revision': revision,
      };
}

/// 人物来源的确定性 revision（§4.5.1 第三纪律；A-6 修点）。
///
/// ## 算法
///
/// FNV-1a 32 位哈希，按「长度加权编码」依次喂入 `name` / `relation` /
/// `mentionCount`：每个字段先混入自身长度、再逐 UTF-16 code unit 混入。
/// 长度前缀让字段边界不可互换（`("ab","c")` 与 `("a","bc")` 不会撞成同一串），
/// 三个字段任一变化必然改变输入序列。结果取低 31 位保证为正，0 映射为 1——
/// 0 在本工程是「缺失」的哨兵值（与 `lib/partner/persona_panel.dart` 对
/// `EvidenceRef.revision` 的口径一致），不能用来表示「第 0 版」。
///
/// 纯函数：同一行算两次必然相等，不读系统时钟、不读任何外部状态。
///
/// ## 为什么不用 `updatedAt.microsecondsSinceEpoch`
///
/// 读 `updatedAt` 本身**不引入时钟依赖**（它是行里已存的数据），所以理由不在
/// 「会读到当前时间」，而在它的语义不够：
///
/// 1. 它只保证「写入时顺手刷新了时间」，**不保证**三个业务字段变了号就跟变。
///    批量导入、整改脚本、直接改库都可以不动 `updatedAt`——那时 revision 原地
///    不动，§4.5.2 的缓存键 `hash(revisions)` 就把一次真实变更吃掉了，而契约
///    要求「任一来源变更、撤回或删除即失效」；
/// 2. 它是毫秒级时间戳，同一毫秒内的两次静默更新会得到同一个号；
/// 3. 它回答的是「这一行什么时候写的」，而 revision 要回答「这一行的内容是哪一版」
///    ——合并（`merged`）与回填场景下两者并不等价。
///
/// W2-3 条目 11 已把这段预告兑现：人物表有真 revision 列（每次写单调递增），
/// 正常数据直接读那一列；FNV-1a 只保留为真列取 0（缺失哨兵）时的确定性兜底。
int personRowRevision(PersonRow row) {
  if (row.revision > 0) return row.revision;
  int hash = 0x811c9dc5;
  for (final String field in <String>[
    row.name,
    row.relation,
    row.mentionCount.toString(),
  ]) {
    hash = _fnv1aMix(hash, field.length);
    for (final int unit in field.codeUnits) {
      hash = _fnv1aMix(hash, unit);
    }
  }
  final int positive = hash & 0x7fffffff;
  return positive == 0 ? 1 : positive;
}

int _fnv1aMix(int hash, int value) {
  final int mixed = hash ^ (value & 0xffff);
  return (mixed * 0x01000193) & 0xffffffff;
}

/// §4.5.1 kind ∈ {work_context, environment_fact, belief}；self_state 属人格层，
/// 一律拒绝（§4.4.5）。环境事实由常驻摘要承载（§4.8.1）。
class StandingFocus {
  const StandingFocus({
    required this.id,
    required this.revision,
    required this.text,
    required this.kind,
  });

  final String id;
  final int revision;
  final String text;
  final String kind;
}

class StandingEpisode {
  const StandingEpisode({
    required this.id,
    required this.revision,
    required this.text,
    required this.periodStart,
    required this.periodEnd,
    required this.sources,
  });

  final String id;
  final int revision;
  final String text;

  /// §4.5.3 覆盖判定的 period.start / period.end；只信 sources，不信时间戳。
  final DateTime periodStart;
  final DateTime periodEnd;
  final List<String> sources;
}

/// §4.5.2 无可变字段、无上一轮残留；generation 取 String 与 RecallQuery.generation 对齐。
class StandingInput {
  const StandingInput({
    required this.personaKey,
    required this.generation,
    required this.request,
    required this.now,
    required this.tokenBudget,
    this.budget = const StandingBudget(),
    required this.alreadyInjected,
    this.injectedFingerprints = const <String, String>{},
    required this.persons,
    this.ownPersons,
    required this.focuses,
    required this.episodes,
    required this.recallCandidates,
  });

  final String personaKey;
  final String generation;
  final String request;
  final DateTime now;

  /// **token** 口径的检索段预算（`04` §4.5.6）。
  ///
  /// 由调用方用 `lib/router/budget.dart::ContextBudget` 算一次后**显式传入**；
  /// 这里不给默认值——默认值就是第二套真源。
  ///
  /// 与 [budget]（`StandingBudget`，字符口径 1,200 / 2,000 / 200）是**两套**：
  /// 字符预算只用于裁剪注入文本长度，token 预算只用于按 token 计量的排序截断，
  /// 二者不得互相赋值。
  final int tokenBudget;

  final StandingBudget budget;
  final Set<String> alreadyInjected;
  final Map<String, String> injectedFingerprints;
  final List<PersonRow> persons;

  /// Non-null only when persons may contain the authorized shared projection.
  final List<PersonRow>? ownPersons;
  final List<StandingFocus> focuses;
  final List<StandingEpisode> episodes;
  final List<RecallCandidate> recallCandidates;
}

/// §4.5.2 新建，不复用 lib/router/budget.dart::BudgetReport（token 口径、三处共用）。
class StandingBudgetReport {
  const StandingBudgetReport({
    required this.standingChars,
    required this.recallChars,
    required this.totalChars,
    required this.standingLimit,
    required this.recallLimit,
    required this.totalLimit,
    required this.standingCompressed,
    required this.recallTruncated,
    required this.notes,
  });

  final int standingChars;
  final int recallChars;
  final int totalChars;
  final int standingLimit;
  final int recallLimit;
  final int totalLimit;
  final bool standingCompressed;
  final bool recallTruncated;
  final List<String> notes;

  Map<String, Object?> toJson() => <String, Object?>{
        'standingChars': standingChars,
        'recallChars': recallChars,
        'totalChars': totalChars,
        'standingLimit': standingLimit,
        'recallLimit': recallLimit,
        'totalLimit': totalLimit,
        'standingCompressed': standingCompressed,
        'recallTruncated': recallTruncated,
        'notes': notes,
      };
}

class StandingProjection {
  const StandingProjection({
    required this.standingText,
    required this.standingSources,
    required this.recallItems,
    required this.hiddenIds,
    required this.droppedIds,
    required this.budgetReport,
  });

  final String standingText;

  /// 按 objectId 字典序升序（确定性），是唯一被持久化的东西。
  final List<SourceRevision> standingSources;
  final List<RecallItem> recallItems;
  final Set<String> hiddenIds;
  final Set<String> droppedIds;
  final StandingBudgetReport budgetReport;
}

/// 常驻层的一行。整行丢弃时连 ID 一起跨过，不切半句、不切 ID。
class _StandingLine {
  const _StandingLine({
    required this.section,
    required this.text,
    required this.priority,
    required this.sources,
    required this.ids,
  });

  final String section;
  final String text;

  /// 段优先级：必要经历 0 < 持续焦点 1 < 当前关系 2。
  final int priority;
  final List<SourceRevision> sources;
  final Set<String> ids;
}

/// §4.5.2 缓存：键为 `(persona_key, 投影层, invalidation_version, hash(revisions))`。
///
/// 任一来源写入/更新/遗忘时，[ProjectionInvalidation.invalidate] 推进版本号，
/// 使同输入不会命中过期投影（V1.3-W5b）。
class StandingSummaryCache {
  StandingSummaryCache({this.maxEntries = 32});

  final int maxEntries;
  final Map<String, StandingProjection> _entries =
      <String, StandingProjection>{};

  int hits = 0;
  int misses = 0;

  int get length => _entries.length;

  StandingProjection? get(String key) => _entries[key];

  void put(String key, StandingProjection value) {
    if (_entries.length >= maxEntries && !_entries.containsKey(key)) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = value;
  }

  void clear() => _entries.clear();
}

/// §4.5.2：支持可注入的有写即失效缓存（默认不持缓存，不写盘、不读系统时钟）。
class StandingSummary {
  const StandingSummary({
    this.cache,
    this.invalidation,
    this.cacheLayer = 'standing',
  });

  final StandingSummaryCache? cache;
  final ProjectionInvalidation? invalidation;
  final String cacheLayer;

  StandingProjection assemble(StandingInput input) {
    _assertNoSelfState(input);
    final StandingSummaryCache? activeCache = cache;
    final String? cacheKey = activeCache == null
        ? null
        : _buildCacheKey(input, cacheLayer, invalidation);
    if (activeCache != null && cacheKey != null) {
      final StandingProjection? cached = activeCache.get(cacheKey);
      if (cached != null) {
        activeCache.hits += 1;
        return cached;
      }
      activeCache.misses += 1;
    }
    final StandingProjection built = _assembleUncached(input);
    if (activeCache != null && cacheKey != null) {
      activeCache.put(cacheKey, built);
    }
    return built;
  }

  static String _buildCacheKey(
    StandingInput input,
    String layer,
    ProjectionInvalidation? invalidation,
  ) {
    final int version =
        invalidation?.version(personaKey: input.personaKey, layer: layer) ?? 0;
    final StringBuffer raw = StringBuffer()
      ..write(input.personaKey)
      ..write('|')
      ..write(layer)
      ..write('|')
      ..write(version)
      ..write('|')
      ..write(input.budget.standingChars)
      ..write(':')
      ..write(input.budget.recallChars)
      ..write(':')
      ..write(input.budget.totalChars)
      ..write(':')
      ..write(input.tokenBudget)
      ..write('|');
    // A consolidated row may retain its primary id and revision. Treat the
    // owner-only and shared projections as different even in that case.
    if (input.ownPersons != null) raw.write('shared-persons|');
    final List<PersonRow> persons = List<PersonRow>.of(input.persons)
      ..sort((PersonRow a, PersonRow b) => a.id.compareTo(b.id));
    for (final PersonRow p in persons) {
      raw
        ..write('p:')
        ..write(p.id)
        ..write('@')
        ..write(personRowRevision(p))
        ..write(':')
        ..write(p.status)
        ..write(';');
    }
    final List<StandingFocus> focuses = List<StandingFocus>.of(input.focuses)
      ..sort((StandingFocus a, StandingFocus b) => a.id.compareTo(b.id));
    for (final StandingFocus f in focuses) {
      raw
        ..write('f:')
        ..write(f.id)
        ..write('@')
        ..write(f.revision)
        ..write(';');
    }
    final List<StandingEpisode> episodes = List<StandingEpisode>.of(
      input.episodes,
    )..sort((StandingEpisode a, StandingEpisode b) => a.id.compareTo(b.id));
    for (final StandingEpisode e in episodes) {
      raw
        ..write('e:')
        ..write(e.id)
        ..write('@')
        ..write(e.revision)
        ..write(';');
    }
    final List<RecallCandidate> candidates = List<RecallCandidate>.of(
      input.recallCandidates,
    )..sort((RecallCandidate a, RecallCandidate b) => a.id.compareTo(b.id));
    for (final RecallCandidate c in candidates) {
      raw
        ..write('c:')
        ..write(c.id)
        ..write('@')
        ..write(c.updatedAt.millisecondsSinceEpoch)
        ..write(':')
        ..write(c.relevance)
        ..write(';');
    }
    final List<String> injected = input.alreadyInjected.toList()..sort();
    raw.write(injected.join(','));
    final String digest = sha256.convert(utf8.encode(raw.toString())).toString();
    return '${input.personaKey}::$layer::$version::$digest';
  }

  StandingProjection _assembleUncached(StandingInput input) {
    final StandingBudget budget = input.budget;
    final List<String> notes = <String>[];
    // 常驻上限不得大于合计上限，否则合计硬判据不可能成立。
    final int standingCap = budget.standingChars <= budget.totalChars
        ? budget.standingChars
        : budget.totalChars;

    // ---- 三段构成（§4.5.1）：一段一行，段内并列只写来自事实源的 ID ----
    final List<_StandingLine> lines = <_StandingLine>[];

    // 人物行只能来自 PersonTable 的 PersonRow；status 不是 active 的不进；
    // 按 PersonRow.compare(a,b,now) 排序取前 N。不许从别处编关系句（§4.6.2）。
    final List<PersonRow> persons = <PersonRow>[
      for (final PersonRow row in input.persons)
        if (row.status == 'active') row,
    ]..sort((PersonRow a, PersonRow b) => PersonRow.compare(a, b, input.now));
    final List<PersonRow> topPersons = persons.length > kStandingPersonLimit
        ? persons.sublist(0, kStandingPersonLimit)
        : persons;
    if (topPersons.isNotEmpty) {
      final List<SourceRevision> src = <SourceRevision>[];
      final Set<String> ids = <String>{};
      final StringBuffer names = StringBuffer();
      for (final PersonRow row in topPersons) {
        if (names.isNotEmpty) names.write('、');
        final String name = row.name;
        final String relation = row.relation;
        final int count = row.mentionCount;
        names.write('$name（$relation，提及 $count 次）');
        ids.add(row.id);
        // 人物表没有 revision 列，但来源集合要能对「这一行内容变了」敏感：
        // 用 [personRowRevision] 从 name / relation / mentionCount 算确定性版本号。
        src.add(SourceRevision(objectId: row.id, revision: personRowRevision(row)));
      }
      final List<String> sortedIds = ids.toList()..sort();
      final String idList = sortedIds.join('、');
      lines.add(
        _StandingLine(
          section: '当前关系',
          text: '- 当前关系：[$idList] $names',
          priority: 2,
          sources: src,
          ids: ids,
        ),
      );
    }

    final List<StandingFocus> focuses = <StandingFocus>[
      for (final StandingFocus f in input.focuses)
        if (f.text.trim().isNotEmpty) f,
    ]..sort((StandingFocus a, StandingFocus b) => a.id.compareTo(b.id));
    final List<StandingFocus> topFocuses = focuses.length > 2
        ? focuses.sublist(0, 2)
        : focuses;
    if (topFocuses.isNotEmpty) {
      final List<SourceRevision> src = <SourceRevision>[];
      final Set<String> ids = <String>{};
      final StringBuffer bodies = StringBuffer();
      for (final StandingFocus f in topFocuses) {
        if (bodies.isNotEmpty) bodies.write('；');
        final String body = f.text;
        bodies.write(body);
        ids.add(f.id);
        src.add(SourceRevision(objectId: f.id, revision: f.revision));
      }
      final List<String> sortedIds = ids.toList()..sort();
      final String idList = sortedIds.join('、');
      lines.add(
        _StandingLine(
          section: '持续焦点',
          text: '- 持续焦点：[$idList] $bodies',
          priority: 1,
          sources: src,
          ids: ids,
        ),
      );
    }

    final List<StandingEpisode> episodes = <StandingEpisode>[
      for (final StandingEpisode e in input.episodes)
        if (e.text.trim().isNotEmpty) e,
    ]..sort((StandingEpisode a, StandingEpisode b) {
        final int byEnd = b.periodEnd.compareTo(a.periodEnd);
        if (byEnd != 0) return byEnd;
        return a.id.compareTo(b.id);
      });
    final List<StandingEpisode> topEpisodes = episodes.length > 2
        ? episodes.sublist(0, 2)
        : episodes;
    if (topEpisodes.isNotEmpty) {
      final List<SourceRevision> src = <SourceRevision>[];
      final Set<String> ids = <String>{};
      final StringBuffer bodies = StringBuffer();
      for (final StandingEpisode e in topEpisodes) {
        if (bodies.isNotEmpty) bodies.write('；');
        final String body = e.text;
        bodies.write(body);
        ids.add(e.id);
        src.add(SourceRevision(objectId: e.id, revision: e.revision));
      }
      final List<String> sortedIds = ids.toList()..sort();
      final String idList = sortedIds.join('、');
      lines.add(
        _StandingLine(
          section: '必要经历',
          text: '- 必要经历：[$idList] $bodies',
          priority: 0,
          sources: src,
          ids: ids,
        ),
      );
    }

    // 三段任一为空：该行整行不输出（不是写空串），并记一条降级说明（§4.5.5）。
    for (final String section in const <String>['当前关系', '持续焦点', '必要经历']) {
      if (!lines.any((_StandingLine l) => l.section == section)) {
        notes.add('§4.5.5 降级：常驻摘要为空→该块留空，$section 段整行不输出、不伪造');
      }
    }

    // ---- 先压常驻（§4.5.5 / §4.10）----
    // 按段优先级「必要经历 < 持续焦点 < 当前关系」整行丢弃，跨过整行，不切半句、不切 ID。
    bool standingCompressed = false;
    int standingChars = _joinLines(lines).length;
    if (standingChars > standingCap) {
      final List<_StandingLine> dropOrder = List<_StandingLine>.of(lines)
        ..sort((_StandingLine a, _StandingLine b) {
          final int p = a.priority.compareTo(b.priority);
          if (p != 0) return p;
          final int byLength = b.text.length.compareTo(a.text.length);
          if (byLength != 0) return byLength;
          return a.text.compareTo(b.text);
        });
      for (final _StandingLine candidate in dropOrder) {
        // 至少保留最高优先级的一行，留给「按整句边界截短」这一步。
        if (standingChars <= standingCap || lines.length <= 1) break;
        lines.remove(candidate);
        standingChars = _joinLines(lines).length;
        standingCompressed = true;
      }
      if (standingCompressed) {
        notes.add('§4.5.5：常驻摘要超限，先按段优先级整行丢弃（跨过整行，不切半句、不切 ID）');
      }
    }
    if (standingChars > standingCap && lines.length == 1) {
      final _StandingLine only = lines.single;
      final String shortened = _truncateAtSentence(only.text, standingCap);
      if (shortened.isEmpty) {
        lines.clear();
      } else {
        lines[0] = _StandingLine(
          section: only.section,
          text: shortened,
          priority: only.priority,
          sources: only.sources,
          ids: only.ids,
        );
      }
      standingChars = _joinLines(lines).length;
      standingCompressed = true;
      notes.add('§4.5.5：常驻摘要仍超，最长一行按整句边界截短并加省略标记；放不下整组 ID 则该块留空');
    }
    if (standingChars > standingCap) {
      lines.clear();
      standingChars = 0;
      standingCompressed = true;
      notes.add('§4.5.5：常驻预算容不下任何整行，该块留空、不伪造');
    }

    final String standingText = _joinLines(lines);
    standingChars = standingText.length;

    // ---- standing_sources（§4.5.1 第三纪律 / I5）：只记本次实际用到的对象 ----
    final Map<String, SourceRevision> usedSources = <String, SourceRevision>{};
    for (final _StandingLine l in lines) {
      for (final SourceRevision s in l.sources) {
        usedSources[s.objectId] = s;
      }
    }
    final List<SourceRevision> standingSources =
        List<SourceRevision>.unmodifiable(usedSources.values.toList()
          ..sort((SourceRevision a, SourceRevision b) =>
              a.objectId.compareTo(b.objectId)));

    // ---- hidden_ids（§4.5.3 覆盖四前提，缺一不覆盖）----
    final Set<String> usedEpisodeIds = <String>{
      for (final _StandingLine l in lines)
        if (l.section == '必要经历') ...l.ids,
    };
    final Set<String> candidateIds = <String>{
      for (final RecallCandidate c in input.recallCandidates) c.id,
    };
    final Set<String> hiddenIds =
        _coveredChildIds(input.episodes, usedEpisodeIds, candidateIds);

    // ---- 召回层（§4.5.4 / §4.8.1）：先六道过滤，再复用同步 RecallEngine.rank ----
    // 打分公式一律来自 lib/router/recall.dart::RecallEngine，装配器不发明权重。
    final List<RecallCandidate> filtered = <RecallCandidate>[];
    for (final RecallCandidate c in input.recallCandidates) {
      // ① persona：RecallCandidate 无 persona 字段，由 StandingInput 边界保证；
      //    候选只从 input.recallCandidates 进入，不读外部池、不读库。
      // ② status：RecallCandidate 无 status 字段，装配器只接收 active 候选；
      //    候选构造方负责过滤，装配器不猜、不编状态。
      // ③ 时间窗：本投影不设请求时间窗，不额外按时间戳剔除（覆盖只信 sources）。
      // ④ 类型：self_state / self_narrative 永不进检索（§4.4.5）。
      if (c.kind == 'self_state' || c.kind == 'self_narrative') continue;
      // ⑤ 覆盖剔除：已进常驻层的上级所覆盖的下级一条不返回。
      if (hiddenIds.contains(c.id)) continue;
      // ⑥ 已注入去重：只在本代际内生效，集合由 StandingInput 显式传入。
      if (RecallEngine.isAlreadyInjected(
        c,
        alreadyInjected: input.alreadyInjected,
        alreadyInjectedFingerprints: input.injectedFingerprints,
      )) {
        continue;
      }
      // hiddenIds 唯一依据是 §4.5.3 的 StandingEpisode.sources；
      // RecallEngine 自带候选池覆盖（§4.4.2）是不同口径，装配器不混用它，
      // 且不发明打分公式：候选原样交给 rank。
      filtered.add(c);
    }
    final RecallResult ranked = RecallEngine.rank(
      candidates: filtered,
      now: input.now,
      alreadyInjected: input.alreadyInjected,
      alreadyInjectedFingerprints: input.injectedFingerprints,
      budgetTokens: input.tokenBudget,
      summaryLimit: budget.itemChars,
    );
    final List<RecallItem> items = <RecallItem>[
      for (final RecallHit hit in ranked.hits)
        RecallItem(
          id: hit.id,
          summary: hit.summary,
          type: hit.kind,
          score: hit.finalScore,
        ),
    ];
    final Set<String> droppedIds = <String>{};
    // rank 内部按预算丢掉的项也记进 droppedIds；排除 hiddenIds 保证两集合不相交。
    for (final String id in ranked.droppedIds) {
      if (!hiddenIds.contains(id)) droppedIds.add(id);
    }
    bool recallTruncated = droppedIds.isNotEmpty;
    if (droppedIds.isNotEmpty) {
      // rank 已按分数降序装预算：被挡在预算外的即最低分项，记同一条裁减审计。
      notes.add('§4.5.5：总预算超限，先压常驻摘要、再按分数从低到高丢最低分召回项，各记一条审计');
    }

    // ---- 预算截断（§4.5.5）：按分数从低到高丢召回项，各记一条审计 ----
    int recallChars = _sumRecall(items);
    int totalChars = standingChars + recallChars;
    if (recallChars > budget.recallChars || totalChars > budget.totalChars) {
      final List<RecallItem> ascending = List<RecallItem>.of(items)
        ..sort((RecallItem a, RecallItem b) {
          final int byScore = a.score.compareTo(b.score);
          if (byScore != 0) return byScore;
          return a.id.compareTo(b.id);
        });
      for (final RecallItem low in ascending) {
        if (recallChars <= budget.recallChars &&
            totalChars <= budget.totalChars) {
          break;
        }
        final int at = items.indexWhere((RecallItem i) => i.id == low.id);
        if (at < 0) continue;
        items.removeAt(at);
        recallChars -= low.summary.length;
        totalChars = standingChars + recallChars;
        droppedIds.add(low.id);
        recallTruncated = true;
      }
      notes.add('§4.5.5：总预算超限，先压常驻摘要、再按分数从低到高丢最低分召回项，各记一条审计');
    }

    // 硬判据：常驻 + 召回不得超过 totalChars。
    assert(
      standingText.length + _sumRecall(items) <= budget.totalChars,
      '§4.10 硬判据：常驻 + 召回不得超过 totalChars',
    );

    final List<String> hiddenSorted = hiddenIds.toList()..sort();
    final List<String> droppedSorted = droppedIds.toList()..sort();
    final Set<String> hiddenOut = Set<String>.unmodifiable(hiddenSorted);
    final Set<String> droppedOut = Set<String>.unmodifiable(droppedSorted);
    // §4.5.2：hiddenIds 与 droppedIds 必须分开（断言 + 测试双重保证）。
    assert(
      hiddenOut.intersection(droppedOut).isEmpty,
      '§4.5.2 hiddenIds 与 droppedIds 交集必须为空',
    );

    return StandingProjection(
      standingText: standingText,
      standingSources: standingSources,
      recallItems: List<RecallItem>.unmodifiable(items),
      hiddenIds: hiddenOut,
      droppedIds: droppedOut,
      budgetReport: StandingBudgetReport(
        standingChars: standingChars,
        recallChars: recallChars,
        totalChars: totalChars,
        standingLimit: budget.standingChars,
        recallLimit: budget.recallChars,
        totalLimit: budget.totalChars,
        standingCompressed: standingCompressed,
        recallTruncated: recallTruncated,
        notes: List<String>.unmodifiable(notes),
      ),
    );
  }

  /// §4.5.3：区间严格包含 + 来源完整 + 最近一期例外 + 只向下单向。
  /// 只用 episode.sources 与 episode.periodStart / periodEnd；不读 updatedAt、
  /// 不读系统时钟、不读候选 occurredAt。本波只处理一层覆盖，多级链留缺口。
  static Set<String> _coveredChildIds(
    List<StandingEpisode> episodes,
    Set<String> usedParentIds,
    Set<String> candidateIds,
  ) {
    // 上级 = 常驻层实际用到、且 sources 非空（能声明下级）的对象。
    final List<StandingEpisode> parents = <StandingEpisode>[
      for (final StandingEpisode e in episodes)
        if (usedParentIds.contains(e.id) && e.sources.isNotEmpty) e,
    ]..sort((StandingEpisode a, StandingEpisode b) => a.id.compareTo(b.id));
    final Set<String> parentIds = <String>{
      for (final StandingEpisode e in parents) e.id,
    };
    // 只向下单向：任何带 sources 的对象都可能充当上级，永不被下级隐藏。
    final Set<String> upperIds = <String>{
      for (final StandingEpisode e in episodes)
        if (e.sources.isNotEmpty) e.id,
    };

    final Set<String> hidden = <String>{};
    for (final StandingEpisode parent in parents) {
      // 下级按 period 区间判定，独立于 sources；只向下单向：
      // 1) 排除其它上级，2) 区间完全相等不构成上下级（避免互藏）。
      final List<StandingEpisode> children = <StandingEpisode>[
        for (final StandingEpisode child in episodes)
          if (child.id != parent.id &&
              !parentIds.contains(child.id) &&
              !child.periodStart.isBefore(parent.periodStart) &&
              !child.periodEnd.isAfter(parent.periodEnd) &&
              (child.periodStart.isAfter(parent.periodStart) ||
                  child.periodEnd.isBefore(parent.periodEnd)))
            child,
      ];
      if (children.isEmpty) continue;
      // 来源完整：parent.sources 必须列全该区间内的全部下级 ID；只信 sources。
      final bool allListed =
          children.every((StandingEpisode c) => parent.sources.contains(c.id));
      if (!allListed) continue;
      // 最近一期例外：最新的一条下级不参与覆盖，保证当期仍可见。
      children.sort((StandingEpisode a, StandingEpisode b) {
        final int byEnd = b.periodEnd.compareTo(a.periodEnd);
        if (byEnd != 0) return byEnd;
        return a.id.compareTo(b.id);
      });
      for (int i = 1; i < children.length; i++) {
        if (parent.sources.contains(children[i].id)) hidden.add(children[i].id);
      }
    }
    // hidden_ids 是「从情境召回候选中剔除」的 ID：只保留真正在候选池里的下级。
    hidden.retainAll(candidateIds);
    // 只向下单向：上级对象本身永不因下级而被隐藏。
    hidden.removeAll(upperIds);
    return hidden;
  }

  /// 整句边界截短 + 省略标记；切点不落在行首 ID 列表内部。
  static String _truncateAtSentence(String text, int maxLen) {
    if (text.length <= maxLen) return text;
    if (maxLen < 8) return '';
    const String marker = '…';
    const String breaks = '。！？；，、';
    final int close = text.indexOf(']');
    final int idEnd = close >= 0 ? close + 1 : 0;
    // ID 列表本身都放不下：宁可整行留空，也不切半个 ID（§4.5.5）。
    if (idEnd + marker.length > maxLen) return '';
    int cut = -1;
    final int upper = maxLen - marker.length < text.length
        ? maxLen - marker.length
        : text.length;
    for (int i = idEnd; i < upper; i++) {
      if (breaks.contains(text[i])) cut = i + 1;
    }
    final int safe = cut >= idEnd ? cut : upper;
    return '${text.substring(0, safe).trimRight()}$marker';
  }

  static String _joinLines(List<_StandingLine> lines) =>
      lines.map((_StandingLine l) => l.text).join(_nl);

  static int _sumRecall(List<RecallItem> items) {
    int total = 0;
    for (final RecallItem item in items) {
      total += item.summary.length;
    }
    return total;
  }

  /// §4.4.5：人格层永不进折叠，self_state 进输入一律拒绝并给理由。
  static void _assertNoSelfState(StandingInput input) {
    const Set<String> focusKinds = <String>{
      'work_context',
      'environment_fact',
      'belief',
    };
    for (final StandingFocus f in input.focuses) {
      final String kind = f.kind;
      final String id = f.id;
      if (!focusKinds.contains(kind)) {
        throw ArgumentError(
          '§4.4.5 人格层永不进折叠：StandingFocus.kind 只能是 work_context / environment_fact / belief，收到 $kind（focus id=$id）',
        );
      }
    }
    for (final StandingEpisode e in input.episodes) {
      final String id = e.id;
      final bool isSelfState = id.startsWith('ss-') ||
          e.text.contains('self_state') ||
          e.sources.any((String s) => s.startsWith('ss-') || s == 'self_state');
      if (isSelfState) {
        throw ArgumentError(
          '§4.4.5 人格层永不进折叠：StandingEpisode 不得携带 self_state（episode id=$id）',
        );
      }
    }
  }
}

/// §4.5.2 持久化端口：只持久化来源与裁减审计，装配器纯函数不触碰它。
class TrimmingAudit {
  const TrimmingAudit({
    required this.hiddenIds,
    required this.droppedIds,
    required this.notes,
    required this.at,
  });

  final Set<String> hiddenIds;
  final Set<String> droppedIds;
  final List<String> notes;
  final DateTime at;
}

abstract class ProjectionLedger {
  Future<void> record({
    required String personaKey,
    required String layer,
    required List<SourceRevision> sources,
    required TrimmingAudit audit,
  });
}

/// 供验收读取的一条账本记录。
class ProjectionLedgerRecord {
  const ProjectionLedgerRecord({
    required this.personaKey,
    required this.layer,
    required this.sources,
    required this.audit,
  });

  final String personaKey;
  final String layer;
  final List<SourceRevision> sources;
  final TrimmingAudit audit;
}

class InMemoryProjectionLedger implements ProjectionLedger {
  InMemoryProjectionLedger();

  final List<ProjectionLedgerRecord> _records = <ProjectionLedgerRecord>[];

  List<ProjectionLedgerRecord> get records =>
      List<ProjectionLedgerRecord>.unmodifiable(_records);

  @override
  Future<void> record({
    required String personaKey,
    required String layer,
    required List<SourceRevision> sources,
    required TrimmingAudit audit,
  }) async {
    _records.add(
      ProjectionLedgerRecord(
        personaKey: personaKey,
        layer: layer,
        sources: List<SourceRevision>.unmodifiable(sources),
        audit: audit,
      ),
    );
  }
}

/// §4.5.2「任一来源变更、撤回或删除即失效」：本波只做失效入口 + 版本号计数，
/// 不做缓存本体（缓存键须含 hash(revisions)，见 StandingSummary 上方注释）。
class ProjectionInvalidation {
  ProjectionInvalidation();

  final Map<String, int> _versions = <String, int>{};

  int version({required String personaKey, required String layer}) =>
      _versions[_key(personaKey, layer)] ?? 0;

  int versionOf(String personaKey, String layer) =>
      _versions[_key(personaKey, layer)] ?? 0;

  Map<String, int> get versions => Map<String, int>.unmodifiable(_versions);

  void invalidate({required String personaKey, required String layer}) {
    final String key = _key(personaKey, layer);
    _versions[key] = (_versions[key] ?? 0) + 1;
  }

  static String _key(String personaKey, String layer) =>
      '$personaKey::$layer';
}
