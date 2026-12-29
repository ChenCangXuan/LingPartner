/// 巩固管线对外数据模型、步骤枚举与端口抽象。
///
/// 由 `lib/router/consolidation.dart` 重新 `export`。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../partner/evidence_set_hash.dart';
import '../../partner/self_state_computer.dart';
import '../consolidation_schedule.dart';
import 'consolidation_evidence_checker.dart';

/// 管线的步骤。枚举顺序就是管线顺序。
enum ConsolidationStep {
  /// 候选提升（candidate → active）。
  promote('promote'),

  /// 证据独立性校验。
  evidenceIndependence('evidence_independence'),

  /// 候选生成。
  candidates('candidates'),

  /// L1 四道闸。
  gates('gates'),

  /// 校验器。
  validator('validator'),

  /// 落盘。
  persist('persist'),

  /// 审计记账。
  audit('audit'),

  /// 推进水位。
  watermark('watermark');

  const ConsolidationStep(this.wire);

  /// 稳定字符串码。
  final String wire;
}

/// 管线的固定步骤序列。
const List<ConsolidationStep> consolidationStepOrder = <ConsolidationStep>[
  ConsolidationStep.promote,
  ConsolidationStep.evidenceIndependence,
  ConsolidationStep.candidates,
  ConsolidationStep.gates,
  ConsolidationStep.validator,
  ConsolidationStep.persist,
  ConsolidationStep.audit,
  ConsolidationStep.watermark,
];

/// 一步的顺序日志。
class ConsolidationStepLog {
  const ConsolidationStepLog({
    required this.step,
    required this.passed,
    required this.reasonCode,
    required this.counts,
  });

  final ConsolidationStep step;
  final bool passed;
  final String reasonCode;
  final Map<String, int> counts;

  Map<String, Object?> toJson() => <String, Object?>{
    'step': step.wire,
    'passed': passed,
    'reasonCode': reasonCode,
    'counts': counts,
  };
}

/// L2 快照（规则四的比对基准）。
class L2Snapshot {
  const L2Snapshot({required this.values, required this.sampleSize});

  /// 空的 L2 快照（数据不足）。
  static const L2Snapshot empty = L2Snapshot(
    values: <String, double>{},
    sampleSize: 0,
  );

  final Map<String, double> values;
  final int sampleSize;

  /// 样本不足（数据不足必须写 unknown，不许编造）。
  bool get isInsufficient => sampleSize < SelfStateComputer.minSampleSize;

  double? get relationshipDepth => values['relationship_depth'];

  double? get trust => values['trust'];
}

/// L2 快照来源（注入，便于测试）。
abstract class L2SnapshotSource {
  Future<L2Snapshot> read(
    String personaKey,
    List<ConsolidationEvidenceItem> evidence,
  );
}

/// L1 段的当前状态（从库里读出）。
class L1SectionState {
  const L1SectionState({
    required this.sectionKey,
    required this.objectId,
    required this.revision,
    required this.status,
    required this.body,
    this.evidenceSetHash,
    this.updatedAt,
    this.relativePath = '',
  });

  final String sectionKey;
  final String objectId;
  final int revision;
  final String status;
  final String body;
  final String? evidenceSetHash;
  final DateTime? updatedAt;
  final String relativePath;

  bool get isActive => status == MemoryStatus.active.wire;
}

/// 一段的历史 revision（供规则五的频率与反振荡判定）。
class NarrativeRevisionRecord {
  const NarrativeRevisionRecord({
    required this.revision,
    required this.body,
    required this.status,
    this.updatedAt,
  });

  final int revision;
  final String body;
  final String status;
  final DateTime? updatedAt;
}

/// 段历史来源（注入，便于测试）。
abstract class NarrativeRevisionHistory {
  Future<List<NarrativeRevisionRecord>> revisionsOf(
    String personaKey,
    String objectId,
  );
}

/// 从 journal 快照目录读历史（`journal/revisions/<objectId>/<rev>.md`）。
class FileNarrativeRevisionHistory implements NarrativeRevisionHistory {
  FileNarrativeRevisionHistory({required this.store});

  final MemoryStore store;

  @override
  Future<List<NarrativeRevisionRecord>> revisionsOf(
    String personaKey,
    String objectId,
  ) async {
    final String safeId = objectId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final Directory dir = Directory(
      p.join(store.personasRoot, personaKey, 'journal', 'revisions', safeId),
    );
    if (!dir.existsSync()) return const <NarrativeRevisionRecord>[];
    final List<NarrativeRevisionRecord> out = <NarrativeRevisionRecord>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String raw = await entity.readAsString();
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue;
      out.add(
        NarrativeRevisionRecord(
          revision: doc.revision ?? 0,
          body: doc.body,
          status: doc.status?.wire ?? MemoryStatus.active.wire,
          updatedAt: DateTime.tryParse(doc.updatedAt ?? ''),
        ),
      );
    }
    out.sort(
      (NarrativeRevisionRecord a, NarrativeRevisionRecord b) =>
          a.revision.compareTo(b.revision),
    );
    return out;
  }
}

/// 候选生成请求。
class ConsolidationCandidateRequest {
  const ConsolidationCandidateRequest({
    required this.personaKey,
    required this.independence,
    required this.sections,
    required this.l2,
    required this.config,
    required this.now,
  });

  final String personaKey;
  final EvidenceIndependenceResult independence;
  final Map<String, L1SectionState> sections;
  final L2Snapshot l2;
  final ConsolidationScheduleConfig config;
  final DateTime now;
}

/// 一条候选（L1 修订或候选对象）。
class ConsolidationCandidate {
  const ConsolidationCandidate({
    required this.sectionKey,
    required this.body,
    required this.summary,
    this.evidenceRefs = const <EvidenceRef>[],
    this.l2Claims = const <String, double>{},
    this.requestedStatus = 'active',
    this.objectId,
    this.supersedesObjectId,
    this.rollbackToRevision,
  });

  final String sectionKey;
  final String body;
  final String summary;
  final List<EvidenceRef> evidenceRefs;
  final Map<String, double> l2Claims;
  final String requestedStatus;
  final String? objectId;
  final String? supersedesObjectId;
  final int? rollbackToRevision;
}

/// 候选生成器端口。
abstract class CandidateGenerator {
  Future<List<ConsolidationCandidate>> generate(
    ConsolidationCandidateRequest request,
  );
}

/// 空候选生成器（无模型通道时的诚实占位）。
class EmptyCandidateGenerator implements CandidateGenerator {
  const EmptyCandidateGenerator();

  @override
  Future<List<ConsolidationCandidate>> generate(
    ConsolidationCandidateRequest request,
  ) async => const <ConsolidationCandidate>[];
}

/// 审计记录。
class ConsolidationAuditRecord {
  const ConsolidationAuditRecord({
    required this.at,
    required this.personaKey,
    required this.objectId,
    required this.revision,
    required this.path,
    required this.status,
    required this.sectionKey,
    this.evidenceSetHash,
    this.note = '',
  });

  final DateTime at;
  final String personaKey;
  final String objectId;
  final int revision;
  final String path;
  final String status;
  final String sectionKey;
  final String? evidenceSetHash;
  final String note;

  Map<String, Object?> toJson() => <String, Object?>{
    'at': at.toIso8601String(),
    'personaKey': personaKey,
    'objectId': objectId,
    'revision': revision,
    'path': path,
    'status': status,
    'sectionKey': sectionKey,
    'evidenceSetHash': evidenceSetHash,
    'note': note,
  };
}

/// 审计落点（注入）。
abstract class ConsolidationAuditSink {
  void record(ConsolidationAuditRecord record);
}

/// 内存审计落点（默认与测试）。
class InMemoryConsolidationAuditSink implements ConsolidationAuditSink {
  final List<ConsolidationAuditRecord> records = <ConsolidationAuditRecord>[];

  @override
  void record(ConsolidationAuditRecord record) => records.add(record);
}

/// 一次写入的记录。
class ConsolidationWriteRecord {
  const ConsolidationWriteRecord({
    required this.objectId,
    required this.revision,
    required this.path,
    required this.status,
    required this.sectionKey,
    this.evidenceSetHash,
  });

  final String objectId;
  final int revision;
  final String path;
  final String status;
  final String sectionKey;
  final String? evidenceSetHash;
}

/// 一次拒绝的记录（拒绝原因必须留痕）。
class ConsolidationRejection {
  const ConsolidationRejection({
    required this.stage,
    required this.reasonCode,
    required this.sectionKey,
    this.detail = '',
  });

  final String stage;
  final String reasonCode;
  final String sectionKey;
  final String detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'stage': stage,
    'reasonCode': reasonCode,
    'sectionKey': sectionKey,
    'detail': detail,
  };
}

/// 输入快照（失败重试复用同一批 sources）。
class ConsolidationSnapshot {
  const ConsolidationSnapshot({required this.personaKey, required this.items});

  final String personaKey;
  final List<ConsolidationEvidenceItem> items;

  /// 按对象 ID 索引的 revision（用于检测源在重试期间是否变化）。
  Map<String, int> get revisionsById => <String, int>{
    for (final ConsolidationEvidenceItem item in items)
      item.objectId: item.revision,
  };
}

/// 一次巩固请求。
class ConsolidationRequest {
  const ConsolidationRequest({
    required this.personaKey,
    required this.evidence,
    this.snapshot,
  });

  final String personaKey;
  final List<ConsolidationEvidenceItem> evidence;
  final ConsolidationSnapshot? snapshot;
}

/// 一次巩固的结果。
class ConsolidationRunResult {
  const ConsolidationRunResult({
    required this.success,
    required this.reasonCode,
    required this.steps,
    required this.writes,
    required this.rejections,
    required this.audit,
    required this.snapshot,
    required this.reused,
    this.watermarkAdvanced = 0,
    this.promotedCount = 0,
    this.error,
  });

  final bool success;
  final String reasonCode;
  final List<ConsolidationStepLog> steps;
  final List<ConsolidationWriteRecord> writes;
  final List<ConsolidationRejection> rejections;
  final List<ConsolidationAuditRecord> audit;
  final ConsolidationSnapshot snapshot;
  final List<String> reused;
  final int watermarkAdvanced;
  final int promotedCount;
  final Object? error;

  /// 某段被拒绝的原因码（空 = 没有拒绝）。
  String reasonFor(String sectionKey) {
    for (final ConsolidationRejection r in rejections) {
      if (r.sectionKey == sectionKey) return r.reasonCode;
    }
    return '';
  }
}

/// 撤回传播的结果。
class RetractionResult {
  const RetractionResult({
    required this.staleMarked,
    required this.exitedActiveProjection,
    required this.rejections,
  });

  final List<String> staleMarked;
  final List<String> exitedActiveProjection;
  final List<ConsolidationRejection> rejections;
}

/// 规则四的比对结论。
class ConsistencyOutcome {
  const ConsistencyOutcome({
    required this.ok,
    this.reasonCode = 'consistent',
    this.detail = '',
  });

  const ConsistencyOutcome.ok()
    : ok = true,
      reasonCode = 'consistent',
      detail = '';

  final bool ok;
  final String reasonCode;
  final String detail;
}
