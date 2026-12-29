/// 巩固管线主流程执行器。
///
/// 将单轮 `run` 按固定顺序拆分为八个清晰步骤：
/// `promote → evidenceIndependence → candidates → gates → validator → persist → audit → watermark`。
library;

import '../../data/memory/candidate_promoter.dart';
import '../../data/memory/memory_errors.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_write_validator.dart';
import '../../partner/evidence_set_hash.dart';
import '../consolidation_schedule.dart';
import '../watermark.dart';
import 'consolidation_evidence_checker.dart';
import 'consolidation_gates_and_throttle.dart';
import 'consolidation_models.dart';
import 'consolidation_retraction.dart';
import 'consolidation_write_builder.dart';

/// 四道闸调用回调签名。
typedef GatesRunner =
    Future<void> Function({
      required String personaKey,
      required List<ConsolidationCandidate> candidates,
      required EvidenceIndependenceResult independence,
      required L2Snapshot l2,
      required String? l0Body,
      required Set<String> knownObjectIds,
      required ConsolidationScheduleConfig cfg,
      required DateTime now,
      required List<PlannedConsolidationWrite> planned,
      required List<ConsolidationRejection> rejections,
      required List<String> reused,
      required Map<String, int> gateCounts,
    });

/// 写前校验回调签名（由门面转发至 [MemoryWriteValidator.validate]）。
typedef PlannedWriteValidator =
    Future<void> Function(
      MemoryWriteRequest request, {
      required MemoryValidationContext context,
      required MemoryPathJail jail,
    });

/// 巩固管线 8 步顺序执行器。
class ConsolidationRunExecutor {
  ConsolidationRunExecutor({
    required this.store,
    required this.candidateGenerator,
    required this.nowProvider,
    required this.configProvider,
    required this.watermarkStore,
    required this.l2Source,
    required this.auditSink,
    required this.retraction,
    required this.runGatesFn,
    required this.rule2RefusalFn,
    required this.validateWriteFn,
    required this.writeDocumentFn,
    required this.commitSectionFn,
    this.promoter,
  }) : _writeBuilder = ConsolidationWriteBuilder(store: store);

  final MemoryStore store;
  final CandidateGenerator candidateGenerator;
  final DateTime Function() nowProvider;
  final ConsolidationScheduleConfig Function() configProvider;
  final WatermarkStore watermarkStore;
  final L2SnapshotSource l2Source;
  final ConsolidationAuditSink auditSink;
  final ConsolidationRetractionService retraction;
  final GatesRunner runGatesFn;
  final String? Function(PlannedConsolidationWrite plan) rule2RefusalFn;
  final PlannedWriteValidator validateWriteFn;
  final MemoryDocumentWriter writeDocumentFn;
  final SectionIndexCommitter commitSectionFn;
  final CandidatePromoter? promoter;
  final ConsolidationWriteBuilder _writeBuilder;

  /// 执行完整一轮巩固管线。
  Future<ConsolidationRunResult> execute(ConsolidationRequest request) async {
    final ConsolidationScheduleConfig cfg = configProvider();
    final DateTime now = nowProvider();
    final List<ConsolidationStepLog> steps = <ConsolidationStepLog>[];
    final List<ConsolidationRejection> rejections = <ConsolidationRejection>[];
    final List<ConsolidationWriteRecord> writes = <ConsolidationWriteRecord>[];
    final List<ConsolidationAuditRecord> audit = <ConsolidationAuditRecord>[];
    final List<String> reused = <String>[];

    final ConsolidationSnapshot snapshot =
        request.snapshot ??
        ConsolidationSnapshot(
          personaKey: request.personaKey,
          items: List<ConsolidationEvidenceItem>.of(request.evidence),
        );

    final int promotedCount = await _stepPromote(request.personaKey, steps);
    final ({EvidenceIndependenceResult independence, bool evidenceOk})
    evidenceStage = _stepEvidenceIndependence(snapshot, steps);

    final ({
      List<ConsolidationCandidate> candidates,
      L2Snapshot l2,
      Object? fatal,
    })
    candidateStage = await _stepGenerateCandidates(
      personaKey: request.personaKey,
      evidenceOk: evidenceStage.evidenceOk,
      independence: evidenceStage.independence,
      cfg: cfg,
      now: now,
      steps: steps,
    );
    Object? fatal = candidateStage.fatal;

    final ConsolidationKnownIds known = ConsolidationKnownIds(
      objectIds: await retraction.knownObjectIds(request.personaKey),
    );
    final List<PlannedConsolidationWrite> planned =
        <PlannedConsolidationWrite>[];
    fatal = await _stepRunGates(
      personaKey: request.personaKey,
      fatal: fatal,
      candidates: candidateStage.candidates,
      independence: evidenceStage.independence,
      l2: candidateStage.l2,
      knownObjectIds: known.objectIds,
      cfg: cfg,
      now: now,
      planned: planned,
      rejections: rejections,
      reused: reused,
      steps: steps,
    );

    final List<PlannedConsolidationWrite> validated =
        <PlannedConsolidationWrite>[];
    fatal = await _stepValidate(
      personaKey: request.personaKey,
      fatal: fatal,
      planned: planned,
      known: known,
      validated: validated,
      rejections: rejections,
      steps: steps,
    );

    fatal = await _stepPersist(
      personaKey: request.personaKey,
      fatal: fatal,
      validated: validated,
      known: known,
      writes: writes,
      rejections: rejections,
      steps: steps,
    );

    _stepAudit(
      personaKey: request.personaKey,
      now: now,
      fatal: fatal,
      writes: writes,
      audit: audit,
      steps: steps,
    );

    final int advanced = await _stepAdvanceWatermark(
      personaKey: request.personaKey,
      fatal: fatal,
      writes: writes,
      independence: evidenceStage.independence,
      steps: steps,
    );

    return ConsolidationRunResult(
      success: fatal == null,
      reasonCode: fatal != null
          ? 'consolidation_failed'
          : (writes.isEmpty ? 'nothing_to_write' : 'consolidated'),
      steps: steps,
      writes: writes,
      rejections: rejections,
      audit: audit,
      snapshot: snapshot,
      reused: reused,
      watermarkAdvanced: advanced,
      promotedCount: promotedCount,
      error: fatal,
    );
  }

  /// 构造单段写入计划。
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
  }) => _writeBuilder.buildWrite(
    personaKey: personaKey,
    candidate: candidate,
    current: current,
    targetObjectId: targetObjectId,
    evidenceSetHash: evidenceSetHash,
    activeId: activeId,
    cfg: cfg,
    now: now,
    diskRevisionFn: diskRevisionFn,
    sourceForFn: sourceForFn,
  );

  /// 构造标 stale 不改正文的写入计划。
  Future<PlannedConsolidationWrite?> buildStaleWrite({
    required String personaKey,
    required L1SectionState section,
    required DateTime now,
  }) => _writeBuilder.buildStaleWrite(
    personaKey: personaKey,
    section: section,
    now: now,
  );

  /// 对象当前盘上 revision（不存在为 0）。
  Future<int> diskRevision(String personaKey, String objectId) =>
      _writeBuilder.diskRevision(personaKey, objectId);

  Future<int> _stepPromote(
    String personaKey,
    List<ConsolidationStepLog> steps,
  ) async {
    if (promoter == null) {
      steps.add(
        ConsolidationStepLog(
          step: ConsolidationStep.promote,
          passed: false,
          reasonCode: 'promote_skipped',
          counts: <String, int>{'promoted': 0, 'failed': 0, 'skipped': 0},
        ),
      );
      return 0;
    }
    try {
      final CandidatePromotionResult promotion = await promoter!.promote(
        personaKey,
      );
      steps.add(
        ConsolidationStepLog(
          step: ConsolidationStep.promote,
          passed: promotion.failed == 0,
          reasonCode: promotion.failed == 0 ? '' : 'promote_failed',
          counts: <String, int>{
            'promoted': promotion.promoted,
            'failed': promotion.failed,
            'skipped': promotion.skipped,
          },
        ),
      );
      return promotion.promoted;
    } catch (_) {
      steps.add(
        ConsolidationStepLog(
          step: ConsolidationStep.promote,
          passed: false,
          reasonCode: 'promote_failed',
          counts: <String, int>{'promoted': 0, 'failed': 0, 'skipped': 0},
        ),
      );
      return 0;
    }
  }

  ({EvidenceIndependenceResult independence, bool evidenceOk})
  _stepEvidenceIndependence(
    ConsolidationSnapshot snapshot,
    List<ConsolidationStepLog> steps,
  ) {
    final EvidenceIndependenceResult independence =
        EvidenceIndependence.analyze(snapshot.items);
    final bool evidenceOk = independence.independentCount > 0;
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.evidenceIndependence,
        passed: evidenceOk,
        reasonCode: evidenceOk
            ? 'independent_evidence'
            : 'no_independent_evidence',
        counts: <String, int>{
          'input': snapshot.items.length,
          'independent': independence.independentCount,
          'duplicates': independence.duplicateCount,
          'restatements': independence.restatementCount,
          'sources': independence.sourceCount,
          'sourceless': independence.sourcelessObjectIds.length,
        },
      ),
    );
    return (independence: independence, evidenceOk: evidenceOk);
  }

  Future<
    ({List<ConsolidationCandidate> candidates, L2Snapshot l2, Object? fatal})
  >
  _stepGenerateCandidates({
    required String personaKey,
    required bool evidenceOk,
    required EvidenceIndependenceResult independence,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
    required List<ConsolidationStepLog> steps,
  }) async {
    List<ConsolidationCandidate> candidates = const <ConsolidationCandidate>[];
    Object? fatal;
    L2Snapshot l2 = L2Snapshot.empty;
    if (evidenceOk) {
      try {
        final Map<String, L1SectionState> sections = await retraction
            .readSections(personaKey);
        l2 = await l2Source.read(personaKey, independence.independent);
        candidates = await candidateGenerator.generate(
          ConsolidationCandidateRequest(
            personaKey: personaKey,
            independence: independence,
            sections: sections,
            l2: l2,
            config: cfg,
            now: now,
          ),
        );
      } catch (error) {
        fatal = error;
      }
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.candidates,
        passed: fatal == null && candidates.isNotEmpty,
        reasonCode: fatal != null
            ? 'candidate_generation_failed'
            : (candidates.isEmpty ? 'no_candidates' : 'candidates_ready'),
        counts: <String, int>{'candidates': candidates.length},
      ),
    );
    return (candidates: candidates, l2: l2, fatal: fatal);
  }

  Future<Object?> _stepRunGates({
    required String personaKey,
    required Object? fatal,
    required List<ConsolidationCandidate> candidates,
    required EvidenceIndependenceResult independence,
    required L2Snapshot l2,
    required Set<String> knownObjectIds,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
    required List<PlannedConsolidationWrite> planned,
    required List<ConsolidationRejection> rejections,
    required List<String> reused,
    required List<ConsolidationStepLog> steps,
  }) async {
    Object? currentFatal = fatal;
    final String? l0Body = await _writeBuilder.readL0Body(personaKey);
    final Map<String, int> gateCounts = <String, int>{
      'rule2': 0,
      'rule5': 0,
      'rule4': 0,
      'rule6': 0,
    };
    if (currentFatal == null && candidates.isNotEmpty) {
      try {
        await runGatesFn(
          personaKey: personaKey,
          candidates: candidates,
          independence: independence,
          l2: l2,
          l0Body: l0Body,
          knownObjectIds: knownObjectIds,
          cfg: cfg,
          now: now,
          planned: planned,
          rejections: rejections,
          reused: reused,
          gateCounts: gateCounts,
        );
      } catch (error) {
        currentFatal = error;
      }
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.gates,
        passed: currentFatal == null,
        reasonCode: currentFatal != null
            ? 'gate_evaluation_failed'
            : (planned.isEmpty && rejections.isEmpty
                  ? 'no_gated_candidate'
                  : 'gates_done'),
        counts: <String, int>{
          'rule2_evaluated': gateCounts['rule2'] ?? 0,
          'rule5_evaluated': gateCounts['rule5'] ?? 0,
          'rule4_evaluated': gateCounts['rule4'] ?? 0,
          'rule6_evaluated': gateCounts['rule6'] ?? 0,
          'planned': planned.length,
          'rejected': rejections.length,
          'reused': reused.length,
        },
      ),
    );
    return currentFatal;
  }

  Future<Object?> _stepValidate({
    required String personaKey,
    required Object? fatal,
    required List<PlannedConsolidationWrite> planned,
    required ConsolidationKnownIds known,
    required List<PlannedConsolidationWrite> validated,
    required List<ConsolidationRejection> rejections,
    required List<ConsolidationStepLog> steps,
  }) async {
    Object? currentFatal = fatal;
    if (currentFatal == null) {
      try {
        for (final PlannedConsolidationWrite plan in planned) {
          known.absorbEvidenceRefs(plan.frontMatter['evidence_refs']);
          final String? refusal = rule2RefusalFn(plan);
          if (refusal != null) {
            rejections.add(
              ConsolidationRejection(
                stage: 'validator',
                reasonCode: refusal,
                sectionKey: plan.sectionKey,
                detail: 'active 需要非空 evidence_refs',
              ),
            );
            continue;
          }
          try {
            await validateWriteFn(
              MemoryWriteRequest(
                personaKey: personaKey,
                relativePath: plan.relativePath,
                frontMatter: plan.frontMatter,
                body: plan.body,
                supersedesSectionActive: plan.supersedesSectionActive,
              ),
              context: MemoryValidationContext(
                existingRevision: plan.existingRevision,
                hasOtherActiveForSection: plan.hasOtherActiveForSection,
                knownObjectIds: known.objectIds,
                knownSessionIds: known.sessionIds,
                knownCauseIds: known.causeIds,
                knownTaskIds: known.taskIds,
                knownRecordIds: known.recordIds,
                knownFilePaths: known.filePaths,
              ),
              jail: store.jail,
            );
            validated.add(plan);
          } on MemoryWriteException catch (error) {
            rejections.add(
              ConsolidationRejection(
                stage: 'validator',
                reasonCode: error.code.wire,
                sectionKey: plan.sectionKey,
                detail: error.detail,
              ),
            );
          }
        }
      } catch (error) {
        currentFatal = error;
      }
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.validator,
        passed: currentFatal == null,
        reasonCode: currentFatal != null
            ? 'validator_failed'
            : (validated.length == planned.length
                  ? 'validated'
                  : 'some_rejected'),
        counts: <String, int>{
          'planned': planned.length,
          'validated': validated.length,
          'rejected': rejections.length,
        },
      ),
    );
    return currentFatal;
  }

  Future<Object?> _stepPersist({
    required String personaKey,
    required Object? fatal,
    required List<PlannedConsolidationWrite> validated,
    required ConsolidationKnownIds known,
    required List<ConsolidationWriteRecord> writes,
    required List<ConsolidationRejection> rejections,
    required List<ConsolidationStepLog> steps,
  }) async {
    Object? currentFatal = fatal;
    if (currentFatal == null) {
      for (final PlannedConsolidationWrite plan in validated) {
        try {
          final MemoryWriteResult result = await writeDocumentFn(
            personaKey: personaKey,
            relativePath: plan.relativePath,
            frontMatter: plan.frontMatter,
            body: plan.body,
            existingRevision: plan.existingRevision,
            supersedesSectionActive: plan.supersedesSectionActive,
            extra: MemoryValidationContextExtra(
              hasOtherActiveForSection: plan.hasOtherActiveForSection,
              knownObjectIds: known.objectIds,
              knownSessionIds: known.sessionIds,
              knownCauseIds: known.causeIds,
              knownTaskIds: known.taskIds,
              knownRecordIds: known.recordIds,
              knownFilePaths: known.filePaths,
            ),
            actorKind: 'consolidation',
            note: plan.note,
          );
          writes.add(
            ConsolidationWriteRecord(
              objectId: plan.objectId,
              revision: result.revision,
              path: result.path,
              status: plan.status,
              sectionKey: plan.sectionKey,
              evidenceSetHash: plan.evidenceSetHash,
            ),
          );
          commitSectionFn(
            personaKey: personaKey,
            sectionKey: plan.sectionKey,
            objectId: plan.objectId,
            status: plan.status,
          );
        } on MemoryWriteException catch (error) {
          rejections.add(
            ConsolidationRejection(
              stage: 'persist',
              reasonCode: error.code.wire,
              sectionKey: plan.sectionKey,
              detail: error.detail,
            ),
          );
        } catch (error) {
          currentFatal = error;
          break;
        }
      }
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.persist,
        passed: currentFatal == null,
        reasonCode: currentFatal != null
            ? 'persist_failed'
            : (writes.isEmpty ? 'nothing_written' : 'written'),
        counts: <String, int>{
          'written': writes.length,
          'rejected': rejections.length,
        },
      ),
    );
    return currentFatal;
  }

  void _stepAudit({
    required String personaKey,
    required DateTime now,
    required Object? fatal,
    required List<ConsolidationWriteRecord> writes,
    required List<ConsolidationAuditRecord> audit,
    required List<ConsolidationStepLog> steps,
  }) {
    for (final ConsolidationWriteRecord write in writes) {
      final ConsolidationAuditRecord record = ConsolidationAuditRecord(
        at: now,
        personaKey: personaKey,
        objectId: write.objectId,
        revision: write.revision,
        path: write.path,
        status: write.status,
        sectionKey: write.sectionKey,
        evidenceSetHash: write.evidenceSetHash,
        note: 'consolidation',
      );
      audit.add(record);
      auditSink.record(record);
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.audit,
        passed: fatal == null,
        reasonCode: fatal == null ? 'audited' : 'audit_skipped_after_failure',
        counts: <String, int>{'records': audit.length},
      ),
    );
  }

  Future<int> _stepAdvanceWatermark({
    required String personaKey,
    required Object? fatal,
    required List<ConsolidationWriteRecord> writes,
    required EvidenceIndependenceResult independence,
    required List<ConsolidationStepLog> steps,
  }) async {
    int advanced = 0;
    if (fatal == null && writes.isNotEmpty) {
      final List<WatermarkEntry> entries = <WatermarkEntry>[];
      for (final ConsolidationWriteRecord write in writes) {
        entries.add(
          WatermarkEntry(objectId: write.objectId, revision: write.revision),
        );
      }
      for (final ConsolidationEvidenceItem item in independence.independent) {
        entries.add(
          WatermarkEntry(objectId: item.objectId, revision: item.revision),
        );
      }
      advanced = await watermarkStore.advance(personaKey, entries);
    }
    steps.add(
      ConsolidationStepLog(
        step: ConsolidationStep.watermark,
        passed: fatal == null,
        reasonCode: fatal == null
            ? (advanced > 0 ? 'watermark_advanced' : 'watermark_unchanged')
            : 'watermark_not_advanced_on_failure',
        counts: <String, int>{'advanced': advanced},
      ),
    );
    return advanced;
  }
}
