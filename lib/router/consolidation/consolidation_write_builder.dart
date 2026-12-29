/// 巩固管线写入计划构造与 L0/L1 盘上基线读取协作者。
library;

import '../../core/logging/app_logger.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/memory_write_validator.dart';
import '../../partner/evidence_set_hash.dart';
import '../consolidation_schedule.dart';
import 'consolidation_gates_and_throttle.dart';
import 'consolidation_models.dart';

/// 负责构造常规修订与标 stale 写入计划，以及读取盘上 revision 与 L0 正文。
class ConsolidationWriteBuilder {
  const ConsolidationWriteBuilder({required this.store});

  final MemoryStore store;

  /// 构造单段写入计划（revision 单调 +1，校验摘要长度上限）。
  Future<PlannedConsolidationWrite?> buildWrite({
    required String personaKey,
    required ConsolidationCandidate candidate,
    required L1SectionState? current,
    required String targetObjectId,
    required String evidenceSetHash,
    required String? activeId,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
    required Future<int> Function(String personaKey, String objectId)
    diskRevisionFn,
    required String Function(EvidenceRef ref) sourceForFn,
  }) async {
    final String sectionKey = candidate.sectionKey;
    if (!NarrativeSection.isKnown(sectionKey)) return null;

    final String trimmedSummary = candidate.summary.trim();
    if (trimmedSummary.isEmpty ||
        trimmedSummary.runes.length > MemoryLimits.maxSummaryLength) {
      AppLogger.instance.w(
        '巩固候选摘要不合法，拒绝静默截断 section=$sectionKey '
        'chars=${trimmedSummary.runes.length}',
        tag: LogTag.router,
      );
      return null;
    }

    final int existingRevision =
        current != null && current.objectId == targetObjectId
        ? current.revision
        : await diskRevisionFn(personaKey, targetObjectId);
    final int nextRevision = existingRevision + 1;

    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': targetObjectId,
      'persona_key': personaKey,
      'type': kConsolidationWriteType.wire,
      'revision': nextRevision,
      'summary': trimmedSummary,
      'updated_at': now.toIso8601String(),
      'sources': <String>[
        for (final EvidenceRef ref in candidate.evidenceRefs) sourceForFn(ref),
      ],
      'confidence': null,
      'status': candidate.requestedStatus,
      'backing_mode': BackingMode.retiring.wire,
      'section_key': sectionKey,
      'evidence_refs': <Map<String, Object?>>[
        for (final EvidenceRef ref in candidate.evidenceRefs) ref.toJson(),
      ],
      'evidence_set_hash': evidenceSetHash,
      if (candidate.rollbackToRevision != null)
        'supersedes': '${candidate.rollbackToRevision}',
    };

    return PlannedConsolidationWrite(
      objectId: targetObjectId,
      relativePath: 'self_narrative/$targetObjectId.md',
      frontMatter: frontMatter,
      body: candidate.body,
      existingRevision: existingRevision,
      sectionKey: sectionKey,
      status: candidate.requestedStatus,
      evidenceSetHash: evidenceSetHash,
      supersedesSectionActive: activeId != null && activeId != targetObjectId,
      hasOtherActiveForSection: activeId != null && activeId != targetObjectId,
      note: 'consolidation',
    );
  }

  /// 构造标 stale 不改正文的写入计划。
  Future<PlannedConsolidationWrite?> buildStaleWrite({
    required String personaKey,
    required L1SectionState section,
    required DateTime now,
  }) async {
    final String? raw = await store.readRaw(personaKey, section.relativePath);
    if (raw == null) return null;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) return null;
    final Map<String, Object?> frontMatter = Map<String, Object?>.of(
      doc.frontMatter,
    );
    frontMatter['revision'] = (doc.revision ?? 0) + 1;
    frontMatter['status'] = MemoryStatus.stale.wire;
    frontMatter['updated_at'] = now.toIso8601String();
    return PlannedConsolidationWrite(
      objectId: section.objectId,
      relativePath: section.relativePath,
      frontMatter: frontMatter,
      body: doc.body,
      existingRevision: doc.revision ?? 0,
      sectionKey: section.sectionKey,
      status: MemoryStatus.stale.wire,
      evidenceSetHash: section.evidenceSetHash,
      supersedesSectionActive: false,
      hasOtherActiveForSection: false,
      note: 'stale_by_rule4',
    );
  }

  /// 对象当前盘上 revision（不存在为 0）。
  Future<int> diskRevision(String personaKey, String objectId) async {
    final String? raw = await store.readRaw(
      personaKey,
      'self_narrative/$objectId.md',
    );
    if (raw == null) return 0;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    return doc?.revision ?? 0;
  }

  /// 读盘上 SOUL.md 正文（供规则四身份一致性校验使用）。
  Future<String?> readL0Body(String personaKey) async {
    try {
      final String? raw = await store.readRaw(
        personaKey,
        MemoryArea.soul.segment,
      );
      if (raw == null || raw.isEmpty) return null;
      return MemoryDocument.tryParse(raw)?.body ?? raw;
    } catch (_) {
      return null;
    }
  }
}
