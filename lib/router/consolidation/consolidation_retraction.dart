/// 巩固管线读侧扫描、派生撤回、重试判定与水位缺口重算。
library;

import 'package:path/path.dart' as p;

import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_errors.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../partner/persona_renderer.dart';
import '../watermark.dart';
import 'consolidation_evidence_checker.dart';
import 'consolidation_models.dart';

/// 落盘写入回调签名（由门面转发至 [MemoryStore.write]）。
typedef MemoryDocumentWriter =
    Future<MemoryWriteResult> Function({
      required String personaKey,
      required String relativePath,
      required Map<String, Object?> frontMatter,
      required String body,
      required int existingRevision,
      bool supersedesSectionActive,
      MemoryValidationContextExtra? extra,
      required String actorKind,
      String note,
    });

/// 段索引提交回调签名（由门面转发至 `NarrativeSectionIndex.commit`）。
typedef SectionIndexCommitter =
    void Function({
      required String personaKey,
      required String sectionKey,
      required String objectId,
      required String status,
    });

/// 校验器已知 ID 集合。
class ConsolidationKnownIds {
  ConsolidationKnownIds({required this.objectIds});

  final Set<String> objectIds;
  final Set<String> sessionIds = <String>{};
  final Set<String> causeIds = <String>{};
  final Set<String> taskIds = <String>{};
  final Set<String> recordIds = <String>{};
  final Set<String> filePaths = <String>{};

  static String sessionBaseId(String raw) {
    final int at = raw.lastIndexOf('@');
    if (at <= 0 || at >= raw.length - 1) return raw;
    return raw.substring(0, at);
  }

  void absorbEvidenceRefs(Object? raw) {
    if (raw is! List) return;
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final Object? kind = item['kind'];
      final Object? id = item['id'];
      if (id is! String || id.isEmpty) continue;
      if (kind == 'session_entry') {
        sessionIds.add(id);
        sessionIds.add(sessionBaseId(id));
      }
    }
  }
}

/// 巩固读侧、撤回传播、重试与缺口重算协作者。
class ConsolidationRetractionService {
  ConsolidationRetractionService({
    required this.store,
    required this.watermarkStore,
    required this.nowProvider,
    required this.writeDocument,
    required this.commitSection,
  });

  final MemoryStore store;
  final WatermarkStore watermarkStore;
  final DateTime Function() nowProvider;
  final MemoryDocumentWriter writeDocument;
  final SectionIndexCommitter commitSection;

  /// 读出某个 persona 全部 L1 段（按段键索引，active 优先）。
  Future<Map<String, L1SectionState>> readSections(String personaKey) async {
    final Map<String, L1SectionState> out = <String, L1SectionState>{};
    final List<String> paths = await store.listArea(
      personaKey,
      MemoryArea.selfNarrative,
    );
    for (final String path in paths) {
      final String? raw = await store.readRaw(personaKey, path);
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue;
      final String? sectionKey = doc.sectionKey;
      if (sectionKey == null) continue;
      final L1SectionState state = L1SectionState(
        sectionKey: sectionKey,
        objectId: doc.id ?? p.basenameWithoutExtension(path),
        revision: doc.revision ?? 0,
        status: doc.status?.wire ?? MemoryStatus.candidate.wire,
        body: doc.body,
        evidenceSetHash: doc.evidenceSetHash,
        updatedAt: DateTime.tryParse(doc.updatedAt ?? ''),
        relativePath: path,
      );
      final L1SectionState? existing = out[sectionKey];
      if (existing == null) {
        out[sectionKey] = state;
      } else if (state.isActive && !existing.isActive) {
        out[sectionKey] = state;
      } else if (state.isActive == existing.isActive &&
          state.objectId.compareTo(existing.objectId) < 0) {
        out[sectionKey] = state;
      }
    }
    return out;
  }

  /// 当前 active 的 L1 段（供渲染器与装配器使用）。
  Future<List<NarrativeSegment>> readActiveSegments(String personaKey) async {
    final Map<String, L1SectionState> sections = await readSections(personaKey);
    final List<NarrativeSegment> out = <NarrativeSegment>[];
    for (final L1SectionState state in sections.values) {
      if (!state.isActive) continue;
      out.add(
        NarrativeSegment(
          sectionKey: state.sectionKey,
          body: state.body,
          status: state.status,
        ),
      );
    }
    out.sort(
      (NarrativeSegment a, NarrativeSegment b) =>
          a.sectionKey.compareTo(b.sectionKey),
    );
    return out;
  }

  /// 扫描除 journal 与 portrait 之外的全部目录对象当前 revision。
  Future<Map<String, int>> currentRevisions(String personaKey) async {
    final Map<String, int> out = <String, int>{};
    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      if (area == MemoryArea.journal) continue;
      if (area == MemoryArea.portrait) continue;
      final List<String> paths = await store.listArea(personaKey, area);
      for (final String path in paths) {
        final String? raw = await store.readRaw(personaKey, path);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) continue;
        final String? id = doc.id;
        if (id == null) continue;
        out[id] = doc.revision ?? 0;
      }
    }
    return out;
  }

  /// 扫描该 persona 现存对象 ID 集合（排除 journal 与 portrait）。
  Future<Set<String>> knownObjectIds(String personaKey) async {
    final Set<String> out = <String>{};
    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      if (area == MemoryArea.journal) continue;
      if (area == MemoryArea.portrait) continue;
      final List<String> paths = await store.listArea(personaKey, area);
      for (final String path in paths) {
        final String? raw = await store.readRaw(personaKey, path);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        final String? id = doc?.id;
        if (id != null) out.add(id);
      }
    }
    return out;
  }

  /// 检测快照里的源是否在期间发生变化。
  Future<List<String>> changedSources(ConsolidationSnapshot snapshot) async {
    final List<String> changed = <String>[];
    final Map<String, int> current = await currentRevisions(
      snapshot.personaKey,
    );
    for (final ConsolidationEvidenceItem item in snapshot.items) {
      final int? now = current[item.objectId];
      if (now != null && now != item.revision) {
        changed.add(item.objectId);
      }
    }
    return changed;
  }

  /// 失败重试：同一快照窗口；若源在期间变化则触发撤回并作废。
  Future<ConsolidationRunResult> retry(
    ConsolidationRunResult failed, {
    required Future<ConsolidationRunResult> Function(
      ConsolidationRequest request,
    )
    runPipeline,
    required Future<RetractionResult> Function({
      required String personaKey,
      required String sourceObjectId,
    })
    retractSource,
  }) async {
    final List<String> changed = await changedSources(failed.snapshot);
    if (changed.isNotEmpty) {
      for (final String sourceId in changed) {
        await retractSource(
          personaKey: failed.snapshot.personaKey,
          sourceObjectId: sourceId,
        );
      }
      return ConsolidationRunResult(
        success: false,
        reasonCode: 'retry_invalidated_source_changed',
        steps: <ConsolidationStepLog>[
          ConsolidationStepLog(
            step: ConsolidationStep.promote,
            passed: false,
            reasonCode: 'promote_skipped',
            counts: <String, int>{},
          ),
        ],
        writes: const <ConsolidationWriteRecord>[],
        rejections: <ConsolidationRejection>[
          for (final String sourceId in changed)
            ConsolidationRejection(
              stage: 'retry',
              reasonCode: 'source_changed',
              sectionKey: '',
              detail: sourceId,
            ),
        ],
        audit: const <ConsolidationAuditRecord>[],
        snapshot: failed.snapshot,
        reused: const <String>[],
      );
    }
    return runPipeline(
      ConsolidationRequest(
        personaKey: failed.snapshot.personaKey,
        evidence: failed.snapshot.items,
        snapshot: failed.snapshot,
      ),
    );
  }

  /// 撤回一个源对象，向下传播 `stale`（正文一字不改）。
  Future<RetractionResult> retract({
    required String personaKey,
    required String sourceObjectId,
  }) async {
    final List<String> staleMarked = <String>[];
    final List<String> exited = <String>[];
    final List<ConsolidationRejection> rejections = <ConsolidationRejection>[];

    for (final MemoryArea area in MemoryArea.values) {
      if (!area.isDirectory) continue;
      if (area == MemoryArea.journal) continue;
      if (area == MemoryArea.portrait) continue;
      final List<String> paths = await store.listArea(personaKey, area);
      for (final String path in paths) {
        final String? raw = await store.readRaw(personaKey, path);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) continue;
        final String? id = doc.id;
        if (id == null || id == sourceObjectId) continue;
        final List<String> sources = doc.sources ?? const <String>[];
        if (!sources.contains(sourceObjectId)) continue;
        final String status = doc.status?.wire ?? MemoryStatus.active.wire;
        if (status == MemoryStatus.stale.wire ||
            status == MemoryStatus.retracted.wire) {
          continue;
        }
        final Map<String, Object?> frontMatter = Map<String, Object?>.of(
          doc.frontMatter,
        );
        frontMatter['revision'] = (doc.revision ?? 0) + 1;
        frontMatter['status'] = MemoryStatus.stale.wire;
        frontMatter['updated_at'] = nowProvider().toIso8601String();
        try {
          await writeDocument(
            personaKey: personaKey,
            relativePath: path,
            frontMatter: frontMatter,
            body: doc.body,
            existingRevision: doc.revision ?? 0,
            extra: MemoryValidationContextExtra(
              knownObjectIds: await knownObjectIds(personaKey),
              knownSessionIds: <String>{
                for (final String s in sources)
                  if (s.startsWith('session:')) ...<String>[
                    s.substring('session:'.length),
                    ConsolidationKnownIds.sessionBaseId(
                      s.substring('session:'.length),
                    ),
                  ],
              },
            ),
            actorKind: 'consolidation',
            note: 'stale_by_retraction:$sourceObjectId',
          );
          staleMarked.add(id);
          if (status == MemoryStatus.active.wire) {
            exited.add(id);
            final String? sectionKey = doc.sectionKey;
            if (sectionKey != null) {
              commitSection(
                personaKey: personaKey,
                sectionKey: sectionKey,
                objectId: id,
                status: MemoryStatus.stale.wire,
              );
            }
          }
        } on MemoryWriteException catch (error) {
          rejections.add(
            ConsolidationRejection(
              stage: 'retract',
              reasonCode: error.code.wire,
              sectionKey: doc.sectionKey ?? '',
              detail: error.detail,
            ),
          );
        }
      }
    }

    staleMarked.sort();
    exited.sort();
    return RetractionResult(
      staleMarked: staleMarked,
      exitedActiveProjection: exited,
      rejections: rejections,
    );
  }

  /// 按当前库状态重算缺口（中断后重算缺口，不续跑）。
  Future<List<WatermarkGap>> recomputeGaps(String personaKey) async {
    final Map<String, int> current = await currentRevisions(personaKey);
    return watermarkStore.computeGapsFrom(personaKey, <WatermarkEntry>[
      for (final MapEntry<String, int> entry in current.entries)
        WatermarkEntry(objectId: entry.key, revision: entry.value),
    ]);
  }
}
