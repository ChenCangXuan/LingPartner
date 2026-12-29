part of 'recall_service.dart';

/// 中英混合分词关键词相关度打分（中文双字词元 + 英文数字词元切分，按命中词元密度加权）。
///
/// 复用 `memory_store.dart::MemorySearchMatcher`，让 [MemoryRecallCandidateSource]、
/// [AssemblyInputsSource] 与 `MemoryPortImpl` 共享唯一相关度口径。
double keywordRelevanceScore({
  required String request,
  required String summary,
  required String body,
}) {
  const double base = 0.5;
  final MemorySearchMatch? match = MemorySearchMatcher.match(
    query: request,
    summary: summary,
    body: body,
  );
  if (match == null) return base;
  return match.score;
}

/// 从 `MemoryStore` 读取候选的朴素生产实现（episode 与 belief 两类）。
///
/// **朴素是明说的**：本实现只做「按目录枚举 + 解析 front-matter」，不做检索打分
/// ——`04` §4.11 明写「不做向量检索，走关键词 / 全文 + 时间与标签过滤」，而
/// 关键词检索器不在本波范围内。因此候选的相关度一律记 1.0，排序退化为
/// 「`updated_at` 降序 → ID 字典序」（`04` §4.8.3 的同分规则）。
///
/// **读不到就返回空并记原因，不许伪造**（`04` §4.5.5）：解析失败、字段缺失、
/// 读盘抛错都只留一条原因，不生成假对象。
class MemoryRecallCandidateSource implements RecallCandidateSource {
  MemoryRecallCandidateSource(this.store, {Iterable<String>? sharedPersonaKeys})
    : _sharedPersonaKeys = sharedPersonaKeys == null
          ? null
          : List<String>.unmodifiable(sharedPersonaKeys);

  /// 记忆仓储（只读用法）。
  final MemoryStore store;

  /// 可选的跨伙伴客观事实只读共享白名单；缺省取 `store.jail.allowedPersonaKeys`。
  final List<String>? _sharedPersonaKeys;

  /// 最近一次读取失败的原因（稳定码，不含路径与内容）。
  String? lastFailureReason;

  /// 覆盖全部六类 L3 记忆域（契约 `04` §4.1.1；`V1.3-W5b` 补全）。
  static const List<MemoryArea> areas = <MemoryArea>[
    MemoryArea.episodes,
    MemoryArea.impressions,
    MemoryArea.beliefs,
    MemoryArea.workContext,
    MemoryArea.environmentFacts,
    MemoryArea.actionExperience,
  ];

  /// 跨伙伴只读共享的两类客观 L3 记忆域（主观经历/印象/信念保持严格隔离）。
  static const List<MemoryArea> sharedObjectiveAreas = <MemoryArea>[
    MemoryArea.workContext,
    MemoryArea.environmentFacts,
  ];

  /// 允许跨伙伴只读共享的客观记忆类型闭集。
  static const Set<MemoryType> sharedObjectiveTypes = <MemoryType>{
    MemoryType.workContext,
    MemoryType.environmentFact,
  };

  @override
  Future<List<RecallCandidateEntry>> fetch(RecallQuery query) async {
    final List<RecallCandidateEntry> out = <RecallCandidateEntry>[];
    final Set<String> seenIds = <String>{};
    await _scanPersonaAreas(
      ownerPersonaKey: query.personaKey,
      scanAreas: areas,
      query: query,
      isCrossPersonaShared: false,
      seenIds: seenIds,
      out: out,
    );

    final Iterable<String> candidates =
        _sharedPersonaKeys ?? store.jail.allowedPersonaKeys;
    final List<String> otherPersonas =
        candidates
            .where((String k) => k.isNotEmpty && k != query.personaKey)
            .toSet()
            .toList()
          ..sort();
    for (final String otherKey in otherPersonas) {
      await _scanPersonaAreas(
        ownerPersonaKey: otherKey,
        scanAreas: sharedObjectiveAreas,
        query: query,
        isCrossPersonaShared: true,
        seenIds: seenIds,
        out: out,
      );
    }
    return out;
  }

  Future<void> _scanPersonaAreas({
    required String ownerPersonaKey,
    required List<MemoryArea> scanAreas,
    required RecallQuery query,
    required bool isCrossPersonaShared,
    required Set<String> seenIds,
    required List<RecallCandidateEntry> out,
  }) async {
    for (final MemoryArea area in scanAreas) {
      final List<String> paths;
      try {
        paths = await store.listArea(ownerPersonaKey, area);
      } catch (_) {
        if (!isCrossPersonaShared) {
          lastFailureReason = 'memory-read-failed:${area.segment}';
        }
        continue;
      }
      for (final String path in paths) {
        final String? raw;
        try {
          raw = await store.readRaw(ownerPersonaKey, path);
        } catch (_) {
          if (!isCrossPersonaShared) {
            lastFailureReason = 'memory-read-failed:${area.segment}';
          }
          continue;
        }
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) {
          if (!isCrossPersonaShared) {
            lastFailureReason = 'memory-invalid:${area.segment}';
          }
          continue;
        }
        final RecallCandidateEntry? entry = _entryOf(
          doc,
          ownerPersonaKey,
          request: query.request,
          isCrossPersonaShared: isCrossPersonaShared,
        );
        if (entry == null) {
          if (!isCrossPersonaShared) {
            lastFailureReason = 'memory-invalid:${area.segment}';
          }
          continue;
        }
        if (isCrossPersonaShared) {
          // 跨伙伴共享严格只采信已转正 active 客观事实，且不覆盖当前伙伴同 ID 对象。
          if (entry.status != MemoryStatus.active) continue;
          if (!sharedObjectiveTypes.contains(entry.type)) continue;
          if (seenIds.contains(entry.candidate.id)) continue;
        }
        seenIds.add(entry.candidate.id);
        out.add(entry);
      }
    }
  }

  RecallCandidateEntry? _entryOf(
    MemoryDocument doc,
    String personaKey, {
    required String request,
    bool isCrossPersonaShared = false,
  }) {
    final String? id = doc.id;
    final String? summary = doc.summary;
    final MemoryType? type = doc.type;
    final MemoryStatus? status = doc.status;
    final String? owner = doc.personaKey;
    if (id == null || id.isEmpty) return null;
    if (summary == null || summary.trim().isEmpty) return null;
    if (type == null || status == null || owner == null) return null;
    if (owner != personaKey) return null;
    final DateTime? updatedAt = DateTime.tryParse(doc.updatedAt ?? '');
    if (updatedAt == null) return null;
    return RecallCandidateEntry(
      candidate: RecallCandidate(
        id: id,
        summary: summary,
        relevance: keywordRelevanceScore(
          request: request,
          summary: summary,
          body: doc.body,
        ),
        updatedAt: updatedAt,
        salience: doc.salience ?? 0,
        kind: type.wire,
        occurredAt: DateTime.tryParse(doc.occurredAt ?? ''),
        sources: doc.sources ?? const <String>[],
        contentFingerprint: memoryDocumentFingerprint(doc),
      ),
      personaKey: owner,
      status: status,
      type: type,
      periodStart: DateTime.tryParse(doc.periodStart ?? ''),
      periodEnd: DateTime.tryParse(doc.periodEnd ?? ''),
      isCrossPersonaShared: isCrossPersonaShared,
    );
  }
}
