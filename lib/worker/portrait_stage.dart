/// L4 画像阶段：把「同一轮巩固的 L3 证据」变成目标生活日的 `portrait/<date>.md`。
/// 顺序由 `consolidation_assembly.dart` 紧跟 `consolidator.run(...)` 之后保证；
/// L4 只读 L3 原始证据，不读 L1 正文；0 条新证据按 §3.9.3.1 结转（超 90 天停写）。
library;

import '../business/logical_day.dart';
import '../core/logging/app_logger.dart';
import '../data/memory/date_range.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../partner/self_state_computer.dart';
import '../router/consolidation.dart';
import 'portrait_generator.dart';

/// 结转链上限（§3.9.3.1：第 91 天记 `carried_stale`）。
const int kPortraitCarryMaxDays = 90;

/// 一轮 L4 阶段的读数（供审计与判据脚本读取，不做全局状态）。
class PortraitStageResult {
  const PortraitStageResult({
    this.snapshot,
    this.written = false,
    this.carried = false,
    this.reason = '',
    this.path = '',
    this.evidenceRefs = 0,
    this.unresolvedRefs = const <String>[],
    this.truncatedCells = const <String>[],
    this.failureCode,
  });

  final PortraitSnapshot? snapshot;

  /// 是否真的落盘（false 时 [reason] 说明为什么没写）。
  final bool written;

  /// 本次是否是结转快照。
  final bool carried;

  final String reason;

  /// 落盘相对路径（`portrait/YYYY-MM-DD.md`）。
  final String path;

  /// 写入的 `evidence_refs` 条数。
  final int evidenceRefs;

  /// 回查失败的引用（**非空即拒绝整份快照**，§5.4.3）。
  final List<String> unresolvedRefs;

  /// 因预算被截断的格（`05` §5.10 的 `truncatedCells`，渲染诊断透传）。
  final List<String> truncatedCells;

  /// 画像这一段的失败码：**null = 这一段没失败**，非 null = 画像内容不可用
  /// 或没写成，值是稳定小码（供界面分档说人话、供现场按码查因）。
  ///
  /// 为什么 `written` 不够（D116）：模型没接上时生成器返回空快照**照样落盘**，
  /// `written` 为 true，界面于是说「跑完一轮」。`reason` 语义不变（审计仍读它），
  /// 失败与否另立这一位，避免把审计文案与界面台词绑死。
  final String? failureCode;

  Map<String, Object?> toJson() => <String, Object?>{
    'written': written,
    'carried': carried,
    'reason': reason,
    'path': path,
    'revision': snapshot?.revision ?? 0,
    'evidenceRefs': evidenceRefs,
    'unresolvedRefs': unresolvedRefs,
    'truncatedCells': truncatedCells,
    'failureCode': failureCode,
  };
}

/// 生成器给的 reason 里哪些算「画像不可用」（D116）。
///
/// 降级六码是生成器在「没通道 / 没证据 / 解析不出」时自己写的读数；
/// 两个前缀是模型侧出错。其余（`written` / `generated` / 空串）说明这一份是
/// 真生成出来的，返回 null。纯函数，不依赖实例，便于单测钉死分档。
String? portraitFailureFromGeneration(String reason) {
  const Set<String> degraded = <String>{
    'no-model-channel',
    'no-evidence',
    'empty-response',
    'bad-json',
    'not-an-object',
    'no-cells',
    'empty-grid',
  };
  if (degraded.contains(reason)) return reason;
  if (reason.startsWith('model-error:')) return reason;
  if (reason.startsWith('model-unexpected:')) return reason;
  if (reason.startsWith('validation-failed:')) return reason;
  return null;
}

/// 结转路径给的 reason 里哪些算失败（D116）。
///
/// `empty-grid`（没有上一份、写八格全空 draft）与 `carried` / `carried_stale`
/// 都是**按设计发生**的结果，不是失败，返回 null。
String? portraitFailureFromCarryOver(String reason) {
  if (reason == 'bad-date-key') return reason;
  if (reason.startsWith('write-rejected:')) return reason;
  return null;
}

/// L4 画像阶段。
///
/// 依赖全部构造注入（不做全局单例）：`MemoryStore` 读正文、[PortraitStore] 写快照、
/// [PortraitGenerator] 产候选。审计落点可选，给 `Consolidator.auditSink` 时
/// 每轮会追加一条带 L4 快照路径的记录（§3.8.7）。
class PortraitStage {
  PortraitStage({
    required this.personaKey,
    required this.store,
    required this.portraitStore,
    required this.generator,
    this.auditSink,
    this.logicalDayBoundaryHour,
    Iterable<String>? personaKeys,
    DateTime Function()? clock,
    String Function()? activePersonaKeyReader,
  }) : _clock = clock ?? DateTime.now,
       _personaKeys = personaKeys == null
           ? null
           : List<String>.unmodifiable(personaKeys) {
    // 保留构造参数兼容：用户画像为跨伙伴共享域，切人或后台全人格调度时
    // 不再因活跃人格切换抛出 `portrait_persona_mismatch` 假阻断。
    activePersonaKeyReader;
  }

  final String personaKey;
  final MemoryStore store;
  final PortraitStore portraitStore;
  final PortraitGenerator generator;
  final ConsolidationAuditSink? auditSink;

  /// 本地生活日界起点小时（null 时自动读取 [LogicalDay.currentStartHour]）。
  final int? logicalDayBoundaryHour;
  final DateTime Function() _clock;
  final List<String>? _personaKeys;

  int get effectiveLogicalDayBoundaryHour =>
      logicalDayBoundaryHour ?? LogicalDay.currentStartHour;

  /// 参与跨伙伴 L3 原始证据溯源与回查的合法伙伴目录清单（确定性顺序）。
  List<String> _candidatePersonaKeys() {
    final Set<String> allowed = store.jail.allowedPersonaKeys;
    final List<String> out = <String>[];
    final Set<String> seen = <String>{};
    if (allowed.contains(personaKey) && seen.add(personaKey)) {
      out.add(personaKey);
    }
    final Iterable<String> configured = _personaKeys ?? allowed;
    final List<String> sorted = configured
        .where((String k) => k.isNotEmpty && allowed.contains(k))
        .toSet()
        .toList()
      ..sort();
    for (final String k in sorted) {
      if (seen.add(k)) out.add(k);
    }
    return out;
  }

  /// 跑一轮：证据非空就生成，空就结转。
  ///
  /// 共享画像落地于 `user/portrait/<YYYY-MM-DD>.md`（或单人格测试下的 persona 目录），
  /// 不因切换当前活跃伙伴而阻断。
  Future<PortraitStageResult> run({
    required List<ConsolidationEvidenceItem> evidence,
    DateTime? targetDay,
  }) async {
    final DateTime now = _clock();
    final DateTime logicalDate = targetDay != null
        ? LogicalDay.calendarDateOf(targetDay)
        : portraitLogicalDay(
            now,
            boundaryHour: effectiveLogicalDayBoundaryHour,
          );
    final String dateKey = portraitDateKey(logicalDate);

    // 严格只采信已转正 active 证据，拦截未核实 candidate / stale / retracted。
    final List<ConsolidationEvidenceItem> activeEvidence = evidence
        .where(
          (ConsolidationEvidenceItem e) => e.status == MemoryStatus.active.wire,
        )
        .toList(growable: false);

    final PortraitStageResult result = activeEvidence.isEmpty
        ? await _carryOver(
            dateKey: dateKey,
            logicalDate: logicalDate,
            now: now,
          )
        : await _generate(
            evidence: activeEvidence,
            dateKey: dateKey,
            logicalDate: logicalDate,
            now: now,
          );
    _audit(result, dateKey, now);
    return result;
  }

  Future<PortraitStageResult> _generate({
    required List<ConsolidationEvidenceItem> evidence,
    required String dateKey,
    required DateTime logicalDate,
    required DateTime now,
  }) async {
    final PortraitSnapshot? existing = await portraitStore.read(logicalDate);
    final ({PortraitSnapshot snapshot, bool exactDate})? latestValid =
        await portraitStore.resolveLatestActive(logicalDate);
    final PortraitSnapshot? baseline = (existing != null &&
            existing.status == MemoryStatus.active.wire &&
            !existing.isEmptyGrid)
        ? existing
        : latestValid?.snapshot;

    final List<PortraitEvidenceItem> items = <PortraitEvidenceItem>[];
    final List<L2Evidence> l2Inputs = <L2Evidence>[];
    final Set<String> seenRefKeys = <String>{};

    // 1) 本周期新增的跨伙伴 active L3 原始证据（每条带来源伙伴归属）。
    for (final ConsolidationEvidenceItem item in evidence) {
      final PortraitEvidenceRef ref = PortraitEvidenceRef(
        kind: item.kind,
        id: item.objectId,
        revision: item.revision,
      );
      if (!seenRefKeys.add(ref.toString())) continue;
      final ({String personaKey, String summary, String body}) meta =
          await _metaOf(
            item.objectId,
            item.type,
            item.kind,
            preferredPersonaKey: item.personaKey,
          );
      final String ownerPersona = meta.personaKey.isNotEmpty
          ? meta.personaKey
          : (item.personaKey ??
                (store.jail.allowedPersonaKeys.contains(personaKey)
                    ? personaKey
                    : ''));
      items.add(
        PortraitEvidenceItem(
          objectId: item.objectId,
          kind: item.kind,
          revision: item.revision,
          type: item.type ?? item.kind,
          body: meta.body,
          summary: meta.summary,
          occurredAt: item.occurredAt,
          salience: item.salience,
          independence: item.isModelRestatement
              ? 'restatement'
              : (item.sourceId == null ? 'sourceless' : 'independent'),
          personaKey: ownerPersona,
        ),
      );
      final String effectiveType = item.type ?? item.kind;
      if (effectiveType == 'episode' ||
          effectiveType == 'impression_relation' ||
          effectiveType == 'belief') {
        l2Inputs.add(
          L2Evidence(
            objectId: item.objectId,
            revision: item.revision,
            type: effectiveType,
            occurredAt: item.occurredAt ?? now,
            salience: item.salience,
            confidence: item.confidence,
            status: item.status,
          ),
        );
      }
    }

    // 2) 联合上一份有效 active 共享画像 evidence_refs 所指向的原始 L3 对象原文
    //    （严禁喂入旧画像摘要正文，仅按来源伙伴目录重新读取真实 active L3 原文）。
    if (baseline != null) {
      for (final PortraitEvidenceRef ref in baseline.evidenceRefs) {
        if (!seenRefKeys.add(ref.toString())) continue;
        final ({PortraitEvidenceItem item, L2Evidence? l2})? rawEvidence =
            await _loadRawActiveEvidenceFromRef(ref, fallbackNow: now);
        if (rawEvidence == null) continue;
        items.add(rawEvidence.item);
        if (rawEvidence.l2 != null) {
          l2Inputs.add(rawEvidence.l2!);
        }
      }
    }

    final SelfState computedL2 = SelfStateComputer(clock: () => now).compute(
      personaKey: personaKey,
      evidence: l2Inputs,
    );
    final L2State l2State = L2State(
      values: <String, double>{
        if (computedL2.relationshipDepth != null)
          'relationship_depth': computedL2.relationshipDepth!,
        if (computedL2.trust != null) 'trust': computedL2.trust!,
      },
      sampleSize: computedL2.sampleSize,
    );
    // **只喂原始 L3 证据池**：上一日 L4 正文绝不进这里（§3.8.8）；反振荡与有效基线承接在写入层执行。
    final EvidenceSet set = EvidenceSet(personaKey: personaKey, items: items);
    final PortraitSnapshot rawSnapshot = await generator.generate(
      set,
      l2State,
      targetDay: logicalDate,
    );
    final PortraitSnapshot snapshot = rawSnapshot.dateKey == dateKey
        ? rawSnapshot
        : PortraitSnapshot(
            personaKey: rawSnapshot.personaKey,
            dateKey: dateKey,
            periodStart: dateKey,
            periodEnd: dateKey,
            revision: rawSnapshot.revision,
            status: rawSnapshot.status,
            updatedAt: rawSnapshot.updatedAt,
            grid: rawSnapshot.grid,
            evidenceRefs: rawSnapshot.evidenceRefs,
            carried: rawSnapshot.carried,
            carriedFrom: rawSnapshot.carriedFrom,
            summary: rawSnapshot.summary,
            evidenceSetHash: rawSnapshot.evidenceSetHash,
          );
    final String genReasonRaw = generator.last?.reason ?? '';
    final bool isHardFailure =
        genReasonRaw == 'empty-response' ||
        genReasonRaw == 'bad-json' ||
        genReasonRaw == 'not-an-object' ||
        genReasonRaw == 'no-cells' ||
        genReasonRaw.startsWith('validation-failed:') ||
        genReasonRaw.startsWith('model-error:') ||
        genReasonRaw.startsWith('model-unexpected:');
    if (isHardFailure) {
      // 模型空返回 / 解析失败 / 校验失败 / 异常时严禁覆盖有效快照或推进冷却。
      final PortraitSnapshot? preserved = existing ?? latestValid?.snapshot;
      return PortraitStageResult(
        snapshot: preserved ?? snapshot,
        written: false,
        reason: genReasonRaw,
        path: portraitRelativePath(dateKey),
        evidenceRefs: (preserved ?? snapshot).evidenceRefs.length,
        truncatedCells: generator.last?.truncatedCells ?? const <String>[],
        failureCode:
            portraitFailureFromGeneration(genReasonRaw) ?? genReasonRaw,
      );
    }
    if (genReasonRaw == 'no-model-channel' && existing != null) {
      return PortraitStageResult(
        snapshot: existing,
        written: false,
        reason: genReasonRaw,
        path: portraitRelativePath(dateKey),
        evidenceRefs: existing.evidenceRefs.length,
        truncatedCells: generator.last?.truncatedCells ?? const <String>[],
        failureCode: genReasonRaw,
      );
    }

    // 承接前一份有效画像基线：
    // - 按陈述粒度合并增量产出与有效基线，避免新入 1 条无关变动整格冲掉稳定历史认知；
    // - 模型给出 empty-grid 但已有前一份有效画像时，结转保留前一份基线，避免有效画像倒退为空草稿。
    PortraitSnapshot snapshotToPersist = snapshot;
    if (genReasonRaw == 'empty-grid' && baseline != null) {
      final PortraitSnapshot carriedFromBaseline = PortraitSnapshot(
        personaKey: personaKey,
        dateKey: dateKey,
        periodStart: dateKey,
        periodEnd: dateKey,
        revision: 1,
        status: baseline.status,
        updatedAt: now.toUtc().toIso8601String(),
        grid: <String, List<PortraitStatement>>{
          for (final String cell in kPortraitCellOrder)
            cell: List<PortraitStatement>.of(
              baseline.grid[cell] ?? const <PortraitStatement>[],
            ),
        },
        evidenceRefs: baseline.evidenceRefs,
        carried: baseline.dateKey != dateKey,
        carriedFrom: baseline.dateKey == dateKey ? baseline.carriedFrom : baseline.dateKey,
        evidenceSetHash: baseline.evidenceSetHash,
      );
      if ((await _unresolvedRefs(carriedFromBaseline.evidenceRefs)).isEmpty) {
        snapshotToPersist = carriedFromBaseline;
      }
    } else if (baseline != null &&
        snapshot.status == MemoryStatus.active.wire &&
        !snapshot.isEmptyGrid) {
      snapshotToPersist = await _mergeWithValidBaseline(
        incoming: snapshot,
        baseline: baseline,
      );
    }

    // 逐条回查（§5.4.3）：任何一条 ref 查不回对象，整份快照拒绝落盘。
    final List<String> unresolved = await _unresolvedRefs(
      snapshotToPersist.evidenceRefs,
    );
    if (unresolved.isNotEmpty) {
      return PortraitStageResult(
        snapshot: snapshotToPersist,
        reason: 'evidence_ref_missing:${unresolved.first}',
        evidenceRefs: snapshotToPersist.evidenceRefs.length,
        unresolvedRefs: unresolved,
        truncatedCells: generator.last?.truncatedCells ?? const <String>[],
        failureCode: 'evidence_ref_missing',
      );
    }
    try {
      await portraitStore.write(logicalDate, snapshotToPersist);
    } on PortraitStoreException catch (error) {
      AppLogger.instance.w(
        'L4 画像写入被拒 code=${error.code} detail=${error.detail}',
        tag: LogTag.db,
      );
      return PortraitStageResult(
        snapshot: snapshotToPersist,
        reason: 'write-rejected:${error.code}',
        evidenceRefs: snapshotToPersist.evidenceRefs.length,
        unresolvedRefs: unresolved,
        truncatedCells: generator.last?.truncatedCells ?? const <String>[],
        failureCode: 'write-rejected:${error.code}',
      );
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        'L4 画像写入被拒 code=${error.code.name} detail=${error.detail}',
        tag: LogTag.db,
      );
      return PortraitStageResult(
        snapshot: snapshotToPersist,
        reason: 'write-rejected:${error.code.name}',
        evidenceRefs: snapshotToPersist.evidenceRefs.length,
        unresolvedRefs: unresolved,
        truncatedCells: generator.last?.truncatedCells ?? const <String>[],
        failureCode: 'write-rejected:${error.code.name}',
      );
    }
    final PortraitSnapshot? readback = await portraitStore.read(logicalDate);
    final bool landed = readback != null;
    final String genReason = landed
        ? (snapshotToPersist.carried
              ? 'carried'
              : (generator.last?.reason ?? 'written'))
        : 'readback-missing';
    return PortraitStageResult(
      snapshot: readback ?? snapshotToPersist,
      written: landed,
      carried: snapshotToPersist.carried,
      reason: genReason,
      path: portraitRelativePath(dateKey),
      evidenceRefs: snapshotToPersist.evidenceRefs.length,
      truncatedCells: generator.last?.truncatedCells ?? const <String>[],
      // 落盘成功也未必是「成了」：模型没接上时生成器返回空快照照样落盘，
      // 这一位把那种「写了但没法看」如实标出来（D116）。
      failureCode: landed
          ? (snapshotToPersist.carried
                ? null
                : portraitFailureFromGeneration(genReason))
          : 'readback-missing',
    );
  }

  /// 将新生成的增量格与前一份有效 active 画像基线按陈述粒度合并：
  /// - 若新产出某格留空，继承该格所有仍可回查的有效基线陈述；
  /// - 若新产出某格非空，保留未被新陈述覆写/修订的历史稳定基线陈述（在不突破
  ///   单格条数、单格字数与整段预算上限的前提下），防止单条新增整格冲掉历史稳定认知。
  Future<PortraitSnapshot> _mergeWithValidBaseline({
    required PortraitSnapshot incoming,
    required PortraitSnapshot baseline,
  }) async {
    final PortraitGrid mergedGrid = <String, List<PortraitStatement>>{
      for (final String cell in kPortraitCellOrder)
        cell: List<PortraitStatement>.of(
          incoming.grid[cell] ?? const <PortraitStatement>[],
        ),
    };
    bool inheritedAny = false;
    final List<PortraitEvidenceRef> mergedRefs = <PortraitEvidenceRef>[
      ...incoming.evidenceRefs,
    ];
    final Set<String> seenRefKeys = <String>{
      for (final PortraitEvidenceRef ref in mergedRefs) ref.toString(),
    };

    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> baseStatements =
          baseline.grid[cell] ?? const <PortraitStatement>[];
      if (baseStatements.isEmpty) continue;

      final List<PortraitStatement> validBase = <PortraitStatement>[];
      for (final PortraitStatement stmt in baseStatements) {
        if (stmt.evidenceRefs.isEmpty) continue;
        final List<String> missing = await _unresolvedRefs(stmt.evidenceRefs);
        if (missing.isEmpty) {
          validBase.add(stmt);
        }
      }
      if (validBase.isEmpty) continue;

      final List<PortraitStatement> incomingCell = mergedGrid[cell]!;
      if (incomingCell.isEmpty) {
        final List<PortraitStatement> accepted = <PortraitStatement>[];
        for (final PortraitStatement stmt in validBase) {
          if (accepted.length >= kPortraitMaxStatementsPerCell) break;
          final List<PortraitStatement> trial = <PortraitStatement>[
            ...accepted,
            stmt,
          ];
          mergedGrid[cell] = trial;
          if (PortraitBody.validateGrid(mergedGrid).ok) {
            accepted.add(stmt);
          } else {
            mergedGrid[cell] = List<PortraitStatement>.of(accepted);
          }
        }
        if (accepted.isNotEmpty) {
          mergedGrid[cell] = accepted;
          inheritedAny = true;
          for (final PortraitStatement stmt in accepted) {
            for (final PortraitEvidenceRef ref in stmt.evidenceRefs) {
              if (seenRefKeys.add(ref.toString())) {
                mergedRefs.add(ref);
              }
            }
          }
        }
        continue;
      }

      // 非空格按陈述粒度增量合并：未被新陈述修订的稳定基线陈述保留在前，
      // 严守单格条数、单格字数与总预算上限（不触发 portrait_grid_overflow）。
      final List<PortraitStatement> preservedBase = <PortraitStatement>[];
      for (final PortraitStatement baseStmt in validBase) {
        if (_isStatementSuperseded(baseStmt, incomingCell)) continue;
        final List<PortraitStatement> trial = <PortraitStatement>[
          ...preservedBase,
          baseStmt,
          ...incomingCell,
        ];
        if (trial.length > kPortraitMaxStatementsPerCell) break;
        final List<PortraitStatement> previous = mergedGrid[cell]!;
        mergedGrid[cell] = trial;
        if (PortraitBody.validateGrid(mergedGrid).ok) {
          preservedBase.add(baseStmt);
          inheritedAny = true;
          for (final PortraitEvidenceRef ref in baseStmt.evidenceRefs) {
            if (seenRefKeys.add(ref.toString())) {
              mergedRefs.add(ref);
            }
          }
        } else {
          mergedGrid[cell] = previous;
        }
      }
    }

    if (!inheritedAny) return incoming;
    return PortraitSnapshot(
      personaKey: incoming.personaKey,
      dateKey: incoming.dateKey,
      periodStart: incoming.periodStart,
      periodEnd: incoming.periodEnd,
      revision: incoming.revision,
      status: incoming.status,
      updatedAt: incoming.updatedAt,
      grid: mergedGrid,
      evidenceRefs: mergedRefs,
      carried: incoming.carried,
      carriedFrom: incoming.carriedFrom,
      summary: incoming.summary,
      evidenceSetHash: PortraitEvidenceSetHash.of(mergedRefs),
    );
  }

  /// 判断基线陈述是否已被新陈述覆盖或修订（共享同一底层证据 ID 或高重合文本）。
  static bool _isStatementSuperseded(
    PortraitStatement baseStmt,
    List<PortraitStatement> incomingCell,
  ) {
    final Set<String> baseRefIds = <String>{
      for (final PortraitEvidenceRef r in baseStmt.evidenceRefs) r.id,
    };
    final String baseNorm = _normalizeStatementText(baseStmt.text);
    for (final PortraitStatement inc in incomingCell) {
      for (final PortraitEvidenceRef r in inc.evidenceRefs) {
        if (baseRefIds.contains(r.id)) return true;
      }
      final String incNorm = _normalizeStatementText(inc.text);
      if (baseNorm.isEmpty || incNorm.isEmpty) continue;
      if (baseNorm == incNorm ||
          baseNorm.contains(incNorm) ||
          incNorm.contains(baseNorm)) {
        return true;
      }
      if (_bigramDice(baseNorm, incNorm) >= 0.45) return true;
    }
    return false;
  }

  static String _normalizeStatementText(String text) =>
      text.replaceAll(RegExp(r'[\s，。！？、；：,.!?;:「」“”"\-]+'), '').toLowerCase();

  static double _bigramDice(String a, String b) {
    final List<int> ra = a.runes.toList(growable: false);
    final List<int> rb = b.runes.toList(growable: false);
    if (ra.length < 2 || rb.length < 2) return a == b ? 1.0 : 0.0;
    final Set<String> setA = <String>{
      for (int i = 0; i < ra.length - 1; i++)
        String.fromCharCodes(<int>[ra[i], ra[i + 1]]),
    };
    final Set<String> setB = <String>{
      for (int i = 0; i < rb.length - 1; i++)
        String.fromCharCodes(<int>[rb[i], rb[i + 1]]),
    };
    if (setA.isEmpty || setB.isEmpty) return 0.0;
    int overlap = 0;
    for (final String gram in setA) {
      if (setB.contains(gram)) overlap += 1;
    }
    return (2.0 * overlap) / (setA.length + setB.length);
  }

  /// 结转：逐字复制上一份有效画像正文（§3.9.3.1）。
  Future<PortraitStageResult> _carryOver({
    required String dateKey,
    required DateTime logicalDate,
    required DateTime now,
  }) async {
    final DateTime? anchor = tryParsePortraitDateKey(dateKey);
    if (anchor == null) {
      return const PortraitStageResult(
        reason: 'bad-date-key',
        failureCode: 'bad-date-key',
      );
    }
    final DateTime from = anchor.subtract(const Duration(days: 400));
    // 「上一份」必须排除当天自己（G6-1）：`DateRange` 是左闭右开，上界取
    // `anchor` 时当天零点也在区间内，`days.last` 就可能正是今天这份 ——
    // 结转于是复制自己，`carriedFrom` 指向当天，结转链原地打转。这里只过滤
    // 本函数取到的日期，不改 `DateRange.contains` 的左闭右开语义（别处依赖它）。
    final Iterable<DateTime> listed = await portraitStore.list(
      DateRange(from, anchor),
    );
    final List<DateTime> days = <DateTime>[
      for (final DateTime day in listed)
        if (portraitDateKey(day) != dateKey) day,
    ];
    if (days.isEmpty) {
      // 没有上一份可结转：写一份八格全空的 draft（§5.8.5 允许）。
      final PortraitSnapshot empty = PortraitSnapshot(
        personaKey: personaKey,
        dateKey: dateKey,
        periodStart: dateKey,
        periodEnd: dateKey,
        revision: 1,
        status: 'draft',
        updatedAt: now.toUtc().toIso8601String(),
        grid: emptyPortraitGrid(),
        evidenceRefs: const <PortraitEvidenceRef>[],
      );
      try {
        await portraitStore.write(logicalDate, empty);
      } on PortraitStoreException catch (error) {
        return _rejected(error.code, error.detail);
      } on MemoryWriteException catch (error) {
        return _rejected(error.code.name, error.detail);
      } on Object catch (error) {
        return _rejected(error.runtimeType.toString(), '');
      }
      return PortraitStageResult(
        snapshot: empty,
        written: true,
        reason: 'empty-grid',
        path: portraitRelativePath(dateKey),
      );
    }

    // 优先承接最近一份有效 active 非空画像基线，避免被偶发空 draft 或 stale 截断传承。
    DateTime sourceDay = days.last;
    PortraitSnapshot? previous;
    for (int i = days.length - 1; i >= 0; i--) {
      final PortraitSnapshot? candidate = await portraitStore.read(days[i]);
      if (candidate != null &&
          candidate.status == MemoryStatus.active.wire &&
          !candidate.isEmptyGrid) {
        sourceDay = days[i];
        previous = candidate;
        break;
      }
    }
    previous ??= (await portraitStore.read(days.last))!;
    final int chain = await _carriedChainLength(sourceDay);
    if (chain >= kPortraitCarryMaxDays) {
      // 结转链到顶：不再复制，留给下一轮有证据时重建。
      return PortraitStageResult(
        snapshot: previous,
        reason: 'carried_stale',
        path: portraitRelativePath(dateKey),
      );
    }
    final PortraitSnapshot carried = PortraitSnapshot(
      personaKey: personaKey,
      dateKey: dateKey,
      periodStart: dateKey,
      periodEnd: dateKey,
      revision: 1,
      status: previous.status,
      updatedAt: now.toUtc().toIso8601String(),
      // **同一个 grid** → `PortraitBody.render` 逐字相同（判据要求）。
      grid: <String, List<PortraitStatement>>{
        for (final String cell in kPortraitCellOrder)
          cell: List<PortraitStatement>.of(
            previous.grid[cell] ?? const <PortraitStatement>[],
          ),
      },
      evidenceRefs: previous.evidenceRefs,
      carried: true,
      carriedFrom: previous.dateKey,
      evidenceSetHash: previous.evidenceSetHash,
    );
    try {
      await portraitStore.write(logicalDate, carried);
    } on PortraitStoreException catch (error) {
      return _rejected(error.code, error.detail);
    } on MemoryWriteException catch (error) {
      return _rejected(error.code.name, error.detail);
    } on Object catch (error) {
      return _rejected(error.runtimeType.toString(), '');
    }
    return PortraitStageResult(
      snapshot: carried,
      written: true,
      carried: true,
      reason: 'carried',
      path: portraitRelativePath(dateKey),
      evidenceRefs: carried.evidenceRefs.length,
    );
  }

  /// 写链拒收的读数：**必须带稳定码**，否则现场只看到笼统的
  /// `write-rejected`，拒因永远查不出来（这正是补跑断档查不到原因的那次教训）。
  PortraitStageResult _rejected(String code, String detail) {
    AppLogger.instance.w(
      'L4 画像写入被拒 code=$code detail=$detail',
      tag: LogTag.db,
    );
    return PortraitStageResult(
      reason: 'write-rejected:$code',
      failureCode: portraitFailureFromCarryOver('write-rejected:$code'),
    );
  }

  /// 从 [date] 往前数连续 `carried: true` 的快照天数（含自己）。
  Future<int> _carriedChainLength(DateTime date) async {
    int count = 0;
    DateTime cursor = date;
    while (count < kPortraitCarryMaxDays + 1) {
      final PortraitSnapshot? snapshot = await portraitStore.read(cursor);
      if (snapshot == null || !snapshot.carried) break;
      count += 1;
      cursor = cursor.subtract(const Duration(days: 1));
    }
    return count;
  }

  /// 跨全部已配置伙伴目录查找原始 L3 文件。
  Future<({String personaKey, String raw})?> _readRawAcrossPersonas(
    String relativePath, {
    String? preferredPersonaKey,
  }) async {
    final Set<String> allowed = store.jail.allowedPersonaKeys;
    final List<String> order = <String>[];
    final Set<String> seen = <String>{};
    if (preferredPersonaKey != null &&
        preferredPersonaKey.isNotEmpty &&
        allowed.contains(preferredPersonaKey) &&
        seen.add(preferredPersonaKey)) {
      order.add(preferredPersonaKey);
    }
    for (final String pk in _candidatePersonaKeys()) {
      if (seen.add(pk)) order.add(pk);
    }
    for (final String pk in order) {
      final String? raw = await store.readRaw(pk, relativePath);
      if (raw != null) return (personaKey: pk, raw: raw);
    }
    return null;
  }

  /// 从上一份有效共享画像的 `evidence_refs` 反查磁盘上的原始 active L3 文件正文片段。
  Future<({PortraitEvidenceItem item, L2Evidence? l2})?>
  _loadRawActiveEvidenceFromRef(
    PortraitEvidenceRef ref, {
    required DateTime fallbackNow,
  }) async {
    final MemoryType? type = MemoryType.tryParseIdPrefix(ref.id);
    if (type == null) return null;
    final MemoryArea? area = MemoryArea.areaOfType(type);
    if (area == null || !area.isDirectory) return null;
    final ({String personaKey, String raw})? found =
        await _readRawAcrossPersonas('${area.segment}/${ref.id}.md');
    if (found == null) return null;
    final MemoryDocument? doc = MemoryDocument.tryParse(found.raw);
    if (doc == null) return null;
    if (doc.status != MemoryStatus.active) return null;
    if (doc.revision != ref.revision) return null;

    final String body = doc.body;
    final String rawSummary = (doc.summary ?? '').trim();
    final String summary = rawSummary.isNotEmpty
        ? rawSummary
        : body.replaceAll(RegExp(r'\s+'), ' ').trim();
    final String clippedSummary = summary.length <= 120
        ? summary
        : '${summary.substring(0, 120)}…';
    final DateTime? occurredAt =
        DateTime.tryParse((doc.occurredAt ?? '').trim()) ??
        DateTime.tryParse((doc.updatedAt ?? '').trim());
    final String effectiveType = doc.type?.wire ?? type.wire;

    final PortraitEvidenceItem item = PortraitEvidenceItem(
      objectId: ref.id,
      kind: ref.kind,
      revision: ref.revision,
      type: effectiveType,
      body: body,
      summary: clippedSummary,
      occurredAt: occurredAt,
      salience: doc.salience ?? 0,
      independence: 'independent',
      personaKey: found.personaKey,
    );
    L2Evidence? l2;
    if (effectiveType == 'episode' ||
        effectiveType == 'impression_relation' ||
        effectiveType == 'belief') {
      l2 = L2Evidence(
        objectId: ref.id,
        revision: ref.revision,
        type: effectiveType,
        occurredAt: occurredAt ?? fallbackNow,
        salience: doc.salience ?? 0,
        confidence: doc.confidence,
        status: MemoryStatus.active.wire,
      );
    }
    return (item: item, l2: l2);
  }

  /// 跨全伙伴目录逐条把 ref 还原成对象（存在 + revision 一致 + 非撤回/归档），返回查不回的清单。
  Future<List<String>> _unresolvedRefs(
    List<PortraitEvidenceRef> refs,
  ) async {
    final List<String> out = <String>[];
    for (final PortraitEvidenceRef ref in refs) {
      final MemoryType? type = MemoryType.tryParseIdPrefix(ref.id);
      final MemoryArea? area = type == null ? null : MemoryArea.areaOfType(type);
      if (area == null) {
        out.add(ref.mark);
        continue;
      }
      final ({String personaKey, String raw})? found =
          await _readRawAcrossPersonas('${area.segment}/${ref.id}.md');
      if (found == null) {
        out.add(ref.mark);
        continue;
      }
      final MemoryDocument? doc = MemoryDocument.tryParse(found.raw);
      if (doc == null) {
        out.add(ref.mark);
        continue;
      }
      if (doc.status == MemoryStatus.retracted ||
          doc.status == MemoryStatus.archived) {
        out.add(ref.mark);
        continue;
      }
      final int? revision = doc.revision;
      if (revision == null || revision != ref.revision) out.add(ref.mark);
    }
    return out;
  }

  /// 跨全伙伴目录读一条证据的来源伙伴、摘要与正文（提示词要「摘要 + 正文片段 + 对象 ID」，§5.4.2/§5.6.4）。
  Future<({String personaKey, String summary, String body})> _metaOf(
    String objectId,
    String? typeWire,
    String? kind, {
    String? preferredPersonaKey,
  }) async {
    final MemoryType? type =
        MemoryType.tryParse(typeWire) ??
        MemoryType.tryParse(kind) ??
        MemoryType.tryParseIdPrefix(objectId);
    final MemoryArea? area = type == null ? null : MemoryArea.areaOfType(type);
    if (area == null) return (personaKey: '', summary: '', body: '');
    final ({String personaKey, String raw})? found =
        await _readRawAcrossPersonas(
          '${area.segment}/$objectId.md',
          preferredPersonaKey: preferredPersonaKey,
        );
    if (found == null) return (personaKey: '', summary: '', body: '');
    final MemoryDocument? doc = MemoryDocument.tryParse(found.raw);
    if (doc == null) return (personaKey: found.personaKey, summary: '', body: '');
    final String body = doc.body;
    final String rawSummary = (doc.summary ?? '').trim();
    final String summary = rawSummary.isNotEmpty
        ? rawSummary
        : body.replaceAll(RegExp(r'\s+'), ' ').trim();
    return (
      personaKey: found.personaKey,
      summary: summary.length <= 120 ? summary : '${summary.substring(0, 120)}…',
      body: body,
    );
  }

  /// 审计：每轮一条，**带 L4 快照路径**（§3.8.7）。
  void _audit(PortraitStageResult result, String dateKey, DateTime now) {
    final ConsolidationAuditSink? sink = auditSink;
    if (sink == null) return;
    sink.record(
      ConsolidationAuditRecord(
        at: now,
        personaKey: personaKey,
        objectId: result.snapshot?.objectId ?? '',
        revision: result.snapshot?.revision ?? 0,
        path: result.path,
        status: result.snapshot?.status ?? 'draft',
        sectionKey: 'portrait',
        evidenceSetHash: result.snapshot?.evidenceSetHash,
        note: 'L4 画像 ${result.reason}',
      ),
    );
  }
}

