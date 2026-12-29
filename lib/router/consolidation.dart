/// 巩固管线门面（L1 的唯一写入通道）。
///
/// 职责划分：
/// - 证据模型、独立性校验与置信度调整见 `consolidation/consolidation_evidence_checker.dart`（本文件重新 `export`）；
/// - 对外步骤、输入输出与端口模型见 `consolidation/consolidation_models.dart`（本文件重新 `export`）；
/// - L1 四道闸与节流反振荡见 `consolidation/consolidation_gates_and_throttle.dart`；
/// - 八步顺序执行与写入构造见 `consolidation/consolidation_run_executor.dart`；
/// - 读侧扫描、派生撤回与缺口重算见 `consolidation/consolidation_retraction.dart`。
///
/// 热路径没有这条管线的入口，对话轮内无法获取 L1 写入句柄。
library;

import '../data/memory/candidate_promoter.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_write_validator.dart';
import '../data/memory/person_table.dart';
import '../partner/evidence_set_hash.dart';
import '../partner/persona_renderer.dart';
import '../partner/self_state_computer.dart';
import '../partner/write_permissions.dart';
import 'consolidation/consolidation_evidence_checker.dart';
import 'consolidation/consolidation_gates_and_throttle.dart';
import 'consolidation/consolidation_models.dart';
import 'consolidation/consolidation_retraction.dart';
import 'consolidation/consolidation_run_executor.dart';
import 'consolidation_schedule.dart';
import 'watermark.dart';

export 'consolidation/consolidation_evidence_checker.dart';
export 'consolidation/consolidation_models.dart';

/// 巩固时钟（注入，便于测试与重放）。
abstract class ConsolidationClock {
  DateTime now();
}

/// 固定时钟（测试）。
class FixedConsolidationClock implements ConsolidationClock {
  FixedConsolidationClock(this._now);

  final DateTime _now;

  @override
  DateTime now() => _now;
}

/// 系统时钟。
class SystemConsolidationClock implements ConsolidationClock {
  @override
  DateTime now() => DateTime.now();
}

/// 由 L3 证据确定性重算 L2 的默认实现（`lib/partner/self_state_computer.dart`）。
class ComputedL2SnapshotSource implements L2SnapshotSource {
  ComputedL2SnapshotSource({required this.clock});

  final ConsolidationClock clock;

  @override
  Future<L2Snapshot> read(
    String personaKey,
    List<ConsolidationEvidenceItem> evidence,
  ) async {
    final List<L2Evidence> inputs = <L2Evidence>[];
    for (final ConsolidationEvidenceItem item in evidence) {
      final String? type = item.type;
      if (type == null) continue;
      if (type != 'episode' &&
          type != 'impression_relation' &&
          type != 'belief') {
        continue;
      }
      inputs.add(
        L2Evidence(
          objectId: item.objectId,
          revision: item.revision,
          type: type,
          occurredAt: item.occurredAt ?? clock.now(),
          salience: item.salience,
          confidence: item.confidence,
          status: item.status,
        ),
      );
    }
    final SelfState state = SelfStateComputer(
      clock: clock.now,
    ).compute(personaKey: personaKey, evidence: inputs);
    return L2Snapshot(
      values: <String, double>{
        if (state.relationshipDepth != null)
          'relationship_depth': state.relationshipDepth!,
        if (state.trust != null) 'trust': state.trust!,
      },
      sampleSize: state.sampleSize,
    );
  }
}

/// 巩固管线（唯一的 L1 写入通道）。
class Consolidator {
  Consolidator({
    required this.store,
    required this.sectionIndex,
    required this.candidateGenerator,
    required this.clock,
    required this.configReader,
    WatermarkStore? watermarkStore,
    NarrativeRevisionHistory? revisionHistory,
    L2SnapshotSource? l2Source,
    ConsolidationAuditSink? auditSink,
    this.promoter,
    this.personTable,
    this.personaKeyReader,
  }) : watermarkStore =
           watermarkStore ?? WatermarkStore(kv: InMemoryWatermarkKv()),
       revisionHistory =
           revisionHistory ?? FileNarrativeRevisionHistory(store: store),
       l2Source = l2Source ?? ComputedL2SnapshotSource(clock: clock),
       auditSink = auditSink ?? InMemoryConsolidationAuditSink();

  /// 心智写入器（唯一写入口）。
  final MemoryStore store;

  /// L1 段状态表（结构层强制 active 唯一）。
  final NarrativeSectionIndex sectionIndex;

  /// 候选生成器。
  final CandidateGenerator candidateGenerator;

  /// 时钟。
  final ConsolidationClock clock;

  /// 配置读取端口。
  final ConsolidationConfigReader configReader;

  /// 水位仓库。
  final WatermarkStore watermarkStore;

  /// 段历史来源。
  final NarrativeRevisionHistory revisionHistory;

  /// L2 快照来源。
  final L2SnapshotSource l2Source;

  /// 审计落点。
  final ConsolidationAuditSink auditSink;

  /// 候选提升器（可选注入）。
  final CandidatePromoter? promoter;

  /// 人物表（可空；不给则退回从 L0 正文正则取名）。
  final PersonTable? personTable;

  /// 当前伙伴的 persona key 读取器（可空）。
  final String Function()? personaKeyReader;

  late final ConsolidationRetractionService _retraction =
      ConsolidationRetractionService(
        store: store,
        watermarkStore: watermarkStore,
        nowProvider: clock.now,
        writeDocument: _writeMemoryDocument,
        commitSection: _commitSectionIndex,
      );

  late final ConsolidationGatesEvaluator _gates = ConsolidationGatesEvaluator(
    revisionHistory: revisionHistory,
    readSections: readSections,
    personTable: personTable,
    personaKeyReader: personaKeyReader,
  );

  late final ConsolidationRunExecutor _executor = ConsolidationRunExecutor(
    store: store,
    candidateGenerator: candidateGenerator,
    nowProvider: clock.now,
    configProvider: () => config,
    watermarkStore: watermarkStore,
    l2Source: l2Source,
    auditSink: auditSink,
    retraction: _retraction,
    runGatesFn: _runGates,
    rule2RefusalFn: _rule2Refusal,
    validateWriteFn: _validatePlannedWrite,
    writeDocumentFn: _writeMemoryDocument,
    commitSectionFn: _commitSectionIndex,
    promoter: promoter,
  );

  /// 当前生效的配置。
  ConsolidationScheduleConfig get config => configReader.read();

  /// 读取单条输入证据的事件因标识（同一 `causeId` 在独立性校验中只计一次）。
  static String? causeId(ConsolidationEvidenceItem item) => item.causeId;

  /// 跑一次巩固。任何一步失败都不推进水位，并保留本批快照供 [retry] 复用。
  Future<ConsolidationRunResult> run(ConsolidationRequest request) =>
      _executor.execute(request);

  /// 失败重试（同一快照窗口；源变化时作废并向下传播撤回）。
  Future<ConsolidationRunResult> retry(ConsolidationRunResult failed) =>
      _retraction.retry(failed, runPipeline: run, retractSource: retract);

  /// 检测快照里的源是否在期间发生变化。
  Future<List<String>> changedSources(ConsolidationSnapshot snapshot) =>
      _retraction.changedSources(snapshot);

  /// 读出某个 persona 全部 L1 段（按段键索引，active 优先）。
  Future<Map<String, L1SectionState>> readSections(String personaKey) =>
      _retraction.readSections(personaKey);

  /// 当前 active 的 L1 段（供渲染器与装配器使用）。
  Future<List<NarrativeSegment>> readActiveSegments(String personaKey) =>
      _retraction.readActiveSegments(personaKey);

  /// 撤回一个源对象，向下传播 `stale`（正文一字不改）。
  Future<RetractionResult> retract({
    required String personaKey,
    required String sourceObjectId,
  }) =>
      _retraction.retract(personaKey: personaKey, sourceObjectId: sourceObjectId);

  /// 按当前库状态重算缺口（中断后重算缺口，不续跑）。
  Future<List<WatermarkGap>> recomputeGaps(String personaKey) =>
      _retraction.recomputeGaps(personaKey);

  Future<void> _runGates({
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
  }) => _gates.runGates(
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
    checkThrottleFn: _checkThrottle,
    resolveTargetObjectIdFn: _resolveTargetObjectId,
    buildWriteFn: _buildWrite,
    buildStaleWriteFn: _executor.buildStaleWrite,
  );

  Future<ConsolidationRejection?> _checkThrottle({
    required String personaKey,
    required ConsolidationCandidate candidate,
    required L1SectionState? current,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
  }) => _gates.checkThrottle(
    personaKey: personaKey,
    candidate: candidate,
    current: current,
    cfg: cfg,
    now: now,
  );

  String? _rule2Refusal(PlannedConsolidationWrite plan) =>
      _gates.rule2Refusal(plan);

  static String _sourceFor(EvidenceRef ref) =>
      ConsolidationGatesEvaluator.sourceFor(ref);

  String _resolveTargetObjectId(
    ConsolidationCandidate candidate,
    L1SectionState? current,
  ) => _gates.resolveTargetObjectId(candidate, current);

  Future<PlannedConsolidationWrite?> _buildWrite({
    required String personaKey,
    required ConsolidationCandidate candidate,
    required L1SectionState? current,
    required String targetObjectId,
    required String evidenceSetHash,
    required String? activeId,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
  }) => _executor.buildWrite(
    personaKey: personaKey,
    candidate: candidate,
    current: current,
    targetObjectId: targetObjectId,
    evidenceSetHash: evidenceSetHash,
    activeId: activeId,
    cfg: cfg,
    now: now,
    diskRevisionFn: _diskRevision,
    sourceForFn: _sourceFor,
  );

  Future<int> _diskRevision(String personaKey, String objectId) =>
      _executor.diskRevision(personaKey, objectId);

  Future<void> _validatePlannedWrite(
    MemoryWriteRequest request, {
    required MemoryValidationContext context,
    required MemoryPathJail jail,
  }) => MemoryWriteValidator.validate(request, context: context, jail: jail);

  Future<MemoryWriteResult> _writeMemoryDocument({
    required String personaKey,
    required String relativePath,
    required Map<String, Object?> frontMatter,
    required String body,
    required int existingRevision,
    bool supersedesSectionActive = false,
    MemoryValidationContextExtra? extra,
    required String actorKind,
    String note = '',
  }) => store.write(
    personaKey: personaKey,
    relativePath: relativePath,
    frontMatter: frontMatter,
    body: body,
    existingRevision: existingRevision,
    supersedesSectionActive: supersedesSectionActive,
    extra: extra,
    actorKind: actorKind,
    note: note,
  );

  void _commitSectionIndex({
    required String personaKey,
    required String sectionKey,
    required String objectId,
    required String status,
  }) => sectionIndex.commit(
    personaKey: personaKey,
    sectionKey: sectionKey,
    objectId: objectId,
    status: status,
  );
}
