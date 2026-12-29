/// 巩固管线 L1 四道闸、规则二复核、规则五节流反振荡与规则四一致性校验。
library;

import '../../core/logging/app_logger.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/memory_write_validator.dart';
import '../../data/memory/person_table.dart';
import '../../partner/evidence_set_hash.dart';
import '../consolidation_schedule.dart';
import 'consolidation_evidence_checker.dart';
import 'consolidation_models.dart';

/// 巩固管线唯一落盘的对象类型（L1 自述段）。
const MemoryType kConsolidationWriteType = MemoryType.selfNarrative;

/// 一次计划中的写入（闸与校验器之间传递的中间形态）。
class PlannedConsolidationWrite {
  PlannedConsolidationWrite({
    required this.objectId,
    required this.relativePath,
    required this.frontMatter,
    required this.body,
    required this.existingRevision,
    required this.sectionKey,
    required this.status,
    required this.evidenceSetHash,
    required this.supersedesSectionActive,
    required this.hasOtherActiveForSection,
    required this.note,
  });

  final String objectId;
  final String relativePath;
  final Map<String, Object?> frontMatter;
  final String body;
  final int existingRevision;
  final String sectionKey;
  final String status;
  final String? evidenceSetHash;
  final bool supersedesSectionActive;
  final bool hasOtherActiveForSection;
  final String note;
}

/// 构造常规写入计划的回调签名。
typedef PlannedWriteBuilder =
    Future<PlannedConsolidationWrite?> Function({
      required String personaKey,
      required ConsolidationCandidate candidate,
      required L1SectionState? current,
      required String targetObjectId,
      required String evidenceSetHash,
      required String? activeId,
      required ConsolidationScheduleConfig cfg,
      required DateTime now,
    });

/// 构造标 stale 写入计划的回调签名。
typedef StaleWriteBuilder =
    Future<PlannedConsolidationWrite?> Function({
      required String personaKey,
      required L1SectionState section,
      required DateTime now,
    });

/// 规则五节流判定回调签名。
typedef ThrottleChecker =
    Future<ConsolidationRejection?> Function({
      required String personaKey,
      required ConsolidationCandidate candidate,
      required L1SectionState? current,
      required ConsolidationScheduleConfig cfg,
      required DateTime now,
    });

/// 目标对象 ID 解析回调签名。
typedef TargetObjectIdResolver =
    String Function(ConsolidationCandidate candidate, L1SectionState? current);

/// L1 四道闸与节流校验器。
class ConsolidationGatesEvaluator {
  ConsolidationGatesEvaluator({
    required this.revisionHistory,
    required this.readSections,
    this.personTable,
    this.personaKeyReader,
  });

  final NarrativeRevisionHistory revisionHistory;
  final Future<Map<String, L1SectionState>> Function(String personaKey)
  readSections;
  final PersonTable? personTable;
  final String Function()? personaKeyReader;

  /// 执行四道闸：规则二 → 规则三幂等 → 规则五节流反振荡 → 规则四一致性 → 规则六写入约束。
  Future<void> runGates({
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
    required ThrottleChecker checkThrottleFn,
    required TargetObjectIdResolver resolveTargetObjectIdFn,
    required PlannedWriteBuilder buildWriteFn,
    required StaleWriteBuilder buildStaleWriteFn,
  }) async {
    final Map<String, L1SectionState> sections = await readSections(personaKey);

    for (final ConsolidationCandidate candidate in candidates) {
      final String sectionKey = candidate.sectionKey;

      // ---- 闸一：规则二（证据引用非空且对象 ID 实存才允许 active）----
      gateCounts['rule2'] = (gateCounts['rule2'] ?? 0) + 1;
      final ConsolidationRejection? rule2Rejection = _checkRule2Gate(
        candidate: candidate,
        independence: independence,
        knownObjectIds: knownObjectIds,
      );
      if (rule2Rejection != null) {
        rejections.add(rule2Rejection);
        continue;
      }

      final L1SectionState? current = sections[sectionKey];
      final String evidenceSetHash = candidate.evidenceRefs.isEmpty
          ? ''
          : EvidenceSetHash.of(candidate.evidenceRefs);

      // ---- 规则三（幂等）：同一 (section_key, evidence_set_hash) 已有 active 则复用 ----
      if (current != null &&
          current.isActive &&
          candidate.l2Claims.isEmpty &&
          evidenceSetHash.isNotEmpty &&
          current.evidenceSetHash == evidenceSetHash) {
        reused.add(sectionKey);
        continue;
      }

      // ---- 闸二：规则五（节流 + 反振荡）----
      gateCounts['rule5'] = (gateCounts['rule5'] ?? 0) + 1;
      final ConsolidationRejection? throttle = await checkThrottleFn(
        personaKey: personaKey,
        candidate: candidate,
        current: current,
        cfg: cfg,
        now: now,
      );
      if (throttle != null) {
        rejections.add(throttle);
        continue;
      }

      // ---- 闸三：规则四（与 L2 / L0 一致性）----
      gateCounts['rule4'] = (gateCounts['rule4'] ?? 0) + 1;
      final ConsistencyOutcome consistency = await checkConsistency(
        candidate,
        l2,
        l0Body,
        cfg,
        personaKey: personaKey,
      );
      if (!consistency.ok) {
        if (current != null && current.isActive) {
          final PlannedConsolidationWrite? staleWrite = await buildStaleWriteFn(
            personaKey: personaKey,
            section: current,
            now: now,
          );
          if (staleWrite != null) planned.add(staleWrite);
        }
        rejections.add(
          ConsolidationRejection(
            stage: 'gate:rule4',
            reasonCode: consistency.reasonCode,
            sectionKey: sectionKey,
            detail: consistency.detail,
          ),
        );
        continue;
      }

      // ---- 闸四：规则六（追加 revision，status 闭集，每段至多一条 active）----
      gateCounts['rule6'] = (gateCounts['rule6'] ?? 0) + 1;
      final ({
        String? targetObjectId,
        String? activeId,
        ConsolidationRejection? rejection,
      })
      rule6 = _checkRule6Gate(
        candidate: candidate,
        current: current,
        resolveTargetObjectIdFn: resolveTargetObjectIdFn,
      );
      if (rule6.rejection != null) {
        rejections.add(rule6.rejection!);
        continue;
      }

      final PlannedConsolidationWrite? write = await buildWriteFn(
        personaKey: personaKey,
        candidate: candidate,
        current: current,
        targetObjectId: rule6.targetObjectId!,
        evidenceSetHash: evidenceSetHash,
        activeId: rule6.activeId,
        cfg: cfg,
        now: now,
      );
      if (write == null) {
        rejections.add(
          ConsolidationRejection(
            stage: 'gate:rule6',
            reasonCode: 'rule6_write_not_possible',
            sectionKey: sectionKey,
            detail: '',
          ),
        );
        continue;
      }
      planned.add(write);
    }
  }

  ConsolidationRejection? _checkRule2Gate({
    required ConsolidationCandidate candidate,
    required EvidenceIndependenceResult independence,
    required Set<String> knownObjectIds,
  }) {
    final String sectionKey = candidate.sectionKey;
    final bool wantsActive =
        candidate.requestedStatus == MemoryStatus.active.wire;
    if (wantsActive && candidate.evidenceRefs.isEmpty) {
      return ConsolidationRejection(
        stage: 'gate:rule2',
        reasonCode: 'rule2_evidence_refs_empty',
        sectionKey: sectionKey,
        detail: 'active 需要非空 evidence_refs',
      );
    }
    if (wantsActive && _allSourceless(candidate, independence)) {
      return ConsolidationRejection(
        stage: 'gate:rule2',
        reasonCode: 'rule2_sourceless_candidate',
        sectionKey: sectionKey,
        detail: '无来源的模型断言只能落 candidate',
      );
    }
    final String? missingRef = _firstMissingEvidenceRef(
      candidate.evidenceRefs,
      knownObjectIds,
    );
    if (wantsActive && missingRef != null) {
      return ConsolidationRejection(
        stage: 'gate:rule2',
        reasonCode: 'rule2_evidence_ref_missing',
        sectionKey: sectionKey,
        detail: '证据对象不存在: $missingRef',
      );
    }
    return null;
  }

  ({
    String? targetObjectId,
    String? activeId,
    ConsolidationRejection? rejection,
  })
  _checkRule6Gate({
    required ConsolidationCandidate candidate,
    required L1SectionState? current,
    required TargetObjectIdResolver resolveTargetObjectIdFn,
  }) {
    final String sectionKey = candidate.sectionKey;
    final MemoryStatus? requestedStatus = MemoryStatus.tryParse(
      candidate.requestedStatus,
    );
    if (requestedStatus == null) {
      return (
        targetObjectId: null,
        activeId: null,
        rejection: ConsolidationRejection(
          stage: 'gate:rule6',
          reasonCode: 'rule6_status_not_in_closed_set',
          sectionKey: sectionKey,
          detail: candidate.requestedStatus,
        ),
      );
    }
    final MemoryType candidateType = kConsolidationWriteType;
    final String? stateViolation = MemoryStateMatrix.violation(
      candidateType,
      requestedStatus,
    );
    if (stateViolation != null) {
      return (
        targetObjectId: null,
        activeId: null,
        rejection: ConsolidationRejection(
          stage: 'gate:rule6',
          reasonCode: 'rule6_state_not_allowed_for_type',
          sectionKey: sectionKey,
          detail: stateViolation,
        ),
      );
    }
    final String targetObjectId = resolveTargetObjectIdFn(candidate, current);
    final String? activeId = current != null && current.isActive
        ? current.objectId
        : null;
    if (activeId != null && activeId != targetObjectId) {
      return (
        targetObjectId: null,
        activeId: activeId,
        rejection: ConsolidationRejection(
          stage: 'gate:rule6',
          reasonCode: 'rule6_second_active_rejected',
          sectionKey: sectionKey,
          detail: '已有 active=$activeId',
        ),
      );
    }
    if (candidate.requestedStatus != MemoryStatus.active.wire &&
        activeId != null &&
        activeId == targetObjectId) {
      return (
        targetObjectId: null,
        activeId: activeId,
        rejection: ConsolidationRejection(
          stage: 'gate:rule6',
          reasonCode: 'rule6_target_conflict',
          sectionKey: sectionKey,
          detail: '不能覆盖 active 段对象',
        ),
      );
    }
    return (
      targetObjectId: targetObjectId,
      activeId: activeId,
      rejection: null,
    );
  }

  /// 闸二：规则五（频率上限 + 冷却期 + 幅度上限 + 反振荡）。
  Future<ConsolidationRejection?> checkThrottle({
    required String personaKey,
    required ConsolidationCandidate candidate,
    required L1SectionState? current,
    required ConsolidationScheduleConfig cfg,
    required DateTime now,
  }) async {
    if (current == null) return null;
    final List<NarrativeRevisionRecord> history = await revisionHistory
        .revisionsOf(personaKey, current.objectId);

    final DateTime windowStart = now.subtract(
      Duration(hours: cfg.revisionWindowHours),
    );
    final int revisionsInWindow = history
        .where(
          (NarrativeRevisionRecord r) =>
              r.updatedAt == null || !r.updatedAt!.isBefore(windowStart),
        )
        .length;
    if (revisionsInWindow >= cfg.maxRevisionsPerSectionPerWindow) {
      return ConsolidationRejection(
        stage: 'gate:rule5',
        reasonCode: 'rule5_frequency_limit',
        sectionKey: candidate.sectionKey,
        detail: 'revisionsInWindow=$revisionsInWindow',
      );
    }

    final NarrativeRevisionRecord? last = history.isEmpty ? null : history.last;
    final DateTime? lastAt = last?.updatedAt ?? current.updatedAt;
    if (lastAt != null) {
      final Duration since = now.difference(lastAt);
      if (since < Duration(hours: cfg.perSectionCooldownHours)) {
        return ConsolidationRejection(
          stage: 'gate:rule5',
          reasonCode: 'rule5_cooldown_not_met',
          sectionKey: candidate.sectionKey,
          detail: 'sinceHours=${since.inHours}',
        );
      }
    }

    final double editRatio = 1 - _similarity(candidate.body, current.body);
    AppLogger.instance.i(
      'L1 改幅校验 section=${candidate.sectionKey} '
      'editRatio=$editRatio limit=${cfg.maxEditRatioPerRevision}',
      tag: LogTag.router,
    );
    if (editRatio > cfg.maxEditRatioPerRevision) {
      return ConsolidationRejection(
        stage: 'gate:rule5',
        reasonCode: 'rule5_edit_ratio_exceeded',
        sectionKey: candidate.sectionKey,
        detail: 'editRatio=$editRatio',
      );
    }

    for (final NarrativeRevisionRecord record in history) {
      if (record.revision == current.revision) continue;
      final double similarity = _similarity(candidate.body, record.body);
      if (similarity >= cfg.oscillationSimilarityThreshold) {
        return ConsolidationRejection(
          stage: 'gate:rule5',
          reasonCode: 'rule5_oscillation_revert',
          sectionKey: candidate.sectionKey,
          detail: 'revertedToRevision=${record.revision}',
        );
      }
    }
    final double currentSimilarity = _similarity(candidate.body, current.body);
    if (currentSimilarity >= cfg.oscillationSimilarityThreshold) {
      return ConsolidationRejection(
        stage: 'gate:rule5',
        reasonCode: 'rule5_oscillation_similar',
        sectionKey: candidate.sectionKey,
        detail: 'similarity=$currentSimilarity',
      );
    }
    return null;
  }

  /// 闸三：规则四（与 L2 / L0 一致性）。
  Future<ConsistencyOutcome> checkConsistency(
    ConsolidationCandidate candidate,
    L2Snapshot l2,
    String? l0Body,
    ConsolidationScheduleConfig cfg, {
    String? personaKey,
  }) async {
    if (candidate.sectionKey == NarrativeSection.identity &&
        l0Body != null &&
        l0Body.isNotEmpty) {
      final String? tableName = await _readPersonTableRealName(personaKey);
      final String? l0Name = tableName ?? _extractL0Name(l0Body);
      final String? candidateName = _extractDeclaredName(candidate.body);
      if (l0Name != null &&
          candidateName != null &&
          l0Name != candidateName) {
        return ConsistencyOutcome(
          ok: false,
          reasonCode: 'rule4_l0_identity_conflict',
          detail: 'l0=$l0Name candidate=$candidateName',
        );
      }
    }
    if (candidate.l2Claims.isEmpty) {
      return const ConsistencyOutcome.ok();
    }
    if (l2.isInsufficient) {
      return const ConsistencyOutcome(
        ok: false,
        reasonCode: 'rule4_l2_insufficient_data',
        detail: 'sample_size 低于下界，须写 unknown',
      );
    }
    for (final MapEntry<String, double> claim in candidate.l2Claims.entries) {
      final double? actual = l2.values[claim.key];
      if (actual == null) {
        return ConsistencyOutcome(
          ok: false,
          reasonCode: 'rule4_l2_value_unknown',
          detail: claim.key,
        );
      }
      final double delta = (claim.value - actual).abs();
      if (delta > cfg.l2DriftTolerance) {
        return ConsistencyOutcome(
          ok: false,
          reasonCode: 'rule4_l2_drift',
          detail: '${claim.key}: claimed=${claim.value} actual=$actual',
        );
      }
    }
    return const ConsistencyOutcome.ok();
  }

  /// 规则二的落盘侧复核：`active` + `evidence_refs` 空 → 拒绝。
  String? rule2Refusal(PlannedConsolidationWrite plan) {
    final Object? status = plan.frontMatter['status'];
    if (status != MemoryStatus.active.wire) return null;
    final Object? refs = plan.frontMatter['evidence_refs'];
    if (refs is List && refs.isNotEmpty) return null;
    return 'rule2_evidence_refs_empty';
  }

  /// 证据引用在 `sources` 里的写法：`session_entry` 写成 `session:<id>`，其余裸 ID。
  static String sourceFor(EvidenceRef ref) =>
      ref.kind == 'session_entry' ? 'session:${ref.id}' : ref.id;

  /// 解析候选对应的目标对象 ID。
  String resolveTargetObjectId(
    ConsolidationCandidate candidate,
    L1SectionState? current,
  ) {
    if (candidate.objectId != null) return candidate.objectId!;
    if (candidate.supersedesObjectId != null) {
      return candidate.supersedesObjectId!;
    }
    if (current != null) return current.objectId;
    return 'sn_${candidate.sectionKey}';
  }

  bool _allSourceless(
    ConsolidationCandidate candidate,
    EvidenceIndependenceResult independence,
  ) {
    if (candidate.evidenceRefs.isEmpty) return true;
    final Set<String> sourceless = independence.sourcelessObjectIds.toSet();
    for (final EvidenceRef ref in candidate.evidenceRefs) {
      if (!sourceless.contains(ref.id)) return false;
    }
    return true;
  }

  static String? _firstMissingEvidenceRef(
    List<EvidenceRef> refs,
    Set<String> knownObjectIds,
  ) {
    for (final EvidenceRef ref in refs) {
      if (ref.kind == 'session_entry') continue;
      if (!knownObjectIds.contains(ref.id)) {
        return '${ref.kind}:${ref.id}';
      }
    }
    return null;
  }

  Future<String?> _readPersonTableRealName(String? personaKey) async {
    final PersonTable? table = personTable;
    final String? key = personaKey ?? personaKeyReader?.call();
    if (table == null || key == null || key.isEmpty) return null;
    try {
      final List<PersonRow> rows = <PersonRow>[];
      String? cursor;
      while (true) {
        final List<PersonRow> page = await table.list(key, cursor: cursor);
        if (page.isEmpty) break;
        rows.addAll(page);
        final String next = page.last.id;
        if (next == cursor) break;
        cursor = next;
        if (page.length < PersonTable.defaultLimit) break;
      }
      String? found;
      int distinct = 0;
      for (final PersonRow row in rows) {
        if (row.status != 'active') continue;
        final String? realName = row.realName?.trim();
        if (realName == null || realName.isEmpty) continue;
        if (found == null) {
          found = realName;
          distinct = 1;
        } else if (found != realName) {
          distinct++;
        }
      }
      if (distinct > 1) {
        AppLogger.instance.w(
          '身份校验·人物表存在多个真名 persona=$key distinct=$distinct 取首个',
          tag: LogTag.router,
        );
      }
      return found;
    } catch (error) {
      AppLogger.instance.w(
        '身份校验·人物表真名查询失败 type=${error.runtimeType} persona=$key',
        tag: LogTag.router,
      );
      return null;
    }
  }

  static final RegExp _l0NamePattern = RegExp(
    r'(?:名字|姓名|昵称|称呼)[：:]\s*([^\s，。；\n]{1,24})',
  );
  static final RegExp _selfNamePattern = RegExp(
    r'(?:^|[，。\s])(?:我叫|我是)([\u4e00-\u9fa5A-Za-z0-9_]{1,24})',
  );

  static String? _extractL0Name(String text) {
    final RegExpMatch? m = _l0NamePattern.firstMatch(text);
    return m?.group(1)?.trim();
  }

  static String? _extractDeclaredName(String text) {
    final RegExpMatch? m = _selfNamePattern.firstMatch(text);
    return m?.group(1)?.trim();
  }

  /// 两段正文的相似度（0..1，基于 code point 的编辑距离）。
  static double _similarity(String a, String b) {
    if (a == b) return 1;
    final List<int> x = a.runes.toList();
    final List<int> y = b.runes.toList();
    if (x.isEmpty || y.isEmpty) return 0;
    final List<int> previous = List<int>.filled(y.length + 1, 0);
    for (int j = 0; j <= y.length; j++) {
      previous[j] = j;
    }
    for (int i = 1; i <= x.length; i++) {
      final List<int> current = List<int>.filled(y.length + 1, 0);
      current[0] = i;
      for (int j = 1; j <= y.length; j++) {
        final int cost = x[i - 1] == y[j - 1] ? 0 : 1;
        final int delete = previous[j] + 1;
        final int insert = current[j - 1] + 1;
        final int replace = previous[j - 1] + cost;
        current[j] = delete < insert
            ? (delete < replace ? delete : replace)
            : (insert < replace ? insert : replace);
      }
      for (int j = 0; j <= y.length; j++) {
        previous[j] = current[j];
      }
    }
    final int distance = previous[y.length];
    final int longest = x.length > y.length ? x.length : y.length;
    final double ratio = distance / longest;
    return 1 - ratio;
  }
}
