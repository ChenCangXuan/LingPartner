/// 升级首次启动一次性幂等无损净化迁移（W2 根治落地）。
///
/// ## 职责边界与不变量
///
/// 1. **版本化幂等门**：通过 `partner_state_sanitizer_v1` 标记（优先写 SharedPreferences，
///    可选同步写 marker 文件）保证同一版本仅执行一次，重复调用零改动；
/// 2. **100% 无损**：绝不物理删文件、绝不碰 `SOUL.md`、绝不碰 `session_history`、
///    绝不碰笔记与干净客观 L3 记忆；
/// 3. **净化脏 `self_narrative/*.md`**：扫描全部已配置伙伴目录，对命中单次工程排障
///    污染特征词的 `active` 段，经合法 `MemoryStore.write` 追加 `revision + 1` 并置
///    `status: retracted`（`MemoryStatus` 闭集内合法退役态），保留完整历史版本；
/// 4. **净化最新 `user/portrait/*.md`**：仅检查最新一份 `active` 画像（不篡改跨日历史
///    快照），摘除命中污染特征词的陈述并重算 `evidence_refs` / `evidence_set_hash`，
///    经合法写链追加 `revision + 1`（若全部清空则降为干净 `draft`）；
/// 5. **解锁存量候选并重算 `self_state.md`**：遍历全部已配置伙伴运行新版
///    [CandidatePromoter] 与 [recomputeAndPersistSelfState]，恢复被 349 条死锁拖空的
///    L2 关系与基调状态；
/// 6. **独立版本化 W3 压缩块无损恢复门**：通过独立幂等键 [acpBlockRecoveryVersionKey]
///    （`acp_block_recovery_v1`）执行 [AcpBlockRecovery.recoverStore]，即使设备已跑过
///    `partner_state_sanitizer_v1`，升级后也会自动执行一次历史错折块无损恢复且不重复
///    破坏已完成的 W2 净化结果；保留 [onPostSanitizeSteps] 扩展钩子。
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_logger.dart';
import '../../data/db/acp_compression_store.dart';
import '../../data/memory/candidate_promoter.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_errors.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/portrait_store.dart';
import '../../data/memory/portrait_types.dart';
import '../../router/acp_kernel/acp_block_recovery.dart';
import '../../worker/consolidation_assembly.dart';

/// 净化迁移扩展步骤上下文（预留给 W3 压缩块恢复等后续无损迁移挂载）。
class PartnerSanitizeContext {
  const PartnerSanitizeContext({
    required this.store,
    required this.personaKeys,
    required this.now,
    this.prefs,
  });

  final MemoryStore store;
  final List<String> personaKeys;
  final DateTime now;
  final SharedPreferences? prefs;
}

/// 净化迁移扩展步骤签名（顺序执行，单步异常不中断主链）。
typedef PartnerSanitizeExtensionStep =
    Future<void> Function(PartnerSanitizeContext context);

/// 一次升级净化迁移的统计读数（不含隐私正文或文件路径）。
class PartnerStateSanitizeReport {
  const PartnerStateSanitizeReport({
    this.skipped = false,
    this.retiredNarratives = 0,
    this.sanitizedPortraits = 0,
    this.removedPortraitStatements = 0,
    this.promotedCandidates = 0,
    this.recomputedSelfStates = 0,
    this.extensionStepsRun = 0,
    this.recoveredAcpGenerations = 0,
    this.retiredAcpBlocks = 0,
    this.reactivatedAcpBlocks = 0,
    this.errors = const <String>[],
  });

  final bool skipped;
  final int retiredNarratives;
  final int sanitizedPortraits;
  final int removedPortraitStatements;
  final int promotedCandidates;
  final int recomputedSelfStates;
  final int extensionStepsRun;
  final int recoveredAcpGenerations;
  final int retiredAcpBlocks;
  final int reactivatedAcpBlocks;
  final List<String> errors;

  bool get ok => errors.isEmpty;

  @override
  String toString() =>
      'PartnerStateSanitizeReport(skipped=$skipped '
      'retiredNarratives=$retiredNarratives '
      'sanitizedPortraits=$sanitizedPortraits '
      'removedPortraitStatements=$removedPortraitStatements '
      'promotedCandidates=$promotedCandidates '
      'recomputedSelfStates=$recomputedSelfStates '
      'extensionStepsRun=$extensionStepsRun '
      'recoveredAcpGenerations=$recoveredAcpGenerations '
      'retiredAcpBlocks=$retiredAcpBlocks '
      'reactivatedAcpBlocks=$reactivatedAcpBlocks '
      'errors=${errors.length})';
}

/// 伙伴状态一次性幂等无损净化迁移器。
class PartnerStateSanitizer {
  PartnerStateSanitizer({
    required this.store,
    required Iterable<String> personaKeys,
    this.prefs,
    this.markerFile,
    this.acpCompressionStore,
    this.acpRecoveryMarkerFile,
    this.portraitStore,
    DateTime Function()? clock,
    this.onPostSanitizeSteps = const <PartnerSanitizeExtensionStep>[],
  }) : personaKeys = List<String>.unmodifiable(
         personaKeys.where((String k) => k.trim().isNotEmpty).toSet().toList()
           ..sort(),
       ),
       _clock = clock ?? DateTime.now;

  /// W2 主净化版本化幂等键（SharedPreferences 与 marker 文件共用）。
  static const String versionKey = 'partner_state_sanitizer_v1';

  /// W3 压缩块无损恢复独立版本化幂等键（确保已跑过 W2 净化的升级设备也能补跑一次恢复）。
  static const String acpBlockRecoveryVersionKey = 'acp_block_recovery_v1';

  final MemoryStore store;
  final List<String> personaKeys;
  final SharedPreferences? prefs;
  final File? markerFile;
  final AcpCompressionStore? acpCompressionStore;
  final File? acpRecoveryMarkerFile;
  final PortraitStore? portraitStore;
  final DateTime Function() _clock;

  /// 预留给后续波次（如 W3 压缩块恢复）的无损迁移扩展钩子。
  final List<PartnerSanitizeExtensionStep> onPostSanitizeSteps;

  /// 已确认的单次排障/临时任务分工污染特征（L1 自述段与 L4 画像共用核心规则）。
  static final List<RegExp> _pollutionPatterns = <RegExp>[
    RegExp(r'只[写记]现象'),
    RegExp(r'判断权交给电脑端'),
    RegExp(r'归因(?:和判断权)?交给电脑端'),
    RegExp(r'研判交给电脑端'),
    RegExp(r'电脑端做归因'),
    RegExp(r'伙伴[写记]现象'),
    RegExp(r'看不到\s*UI', caseSensitive: false),
    RegExp(r'看不到手机'),
    RegExp(r'看不到自己的渲染结果'),
    RegExp(r'权限受限无法操作界面'),
    RegExp(r'W3\s*十项', caseSensitive: false),
    RegExp(r'十项问题统合整改'),
    RegExp(r'排查记录'),
    RegExp(r'\bperson_delete\b', caseSensitive: false),
    RegExp(r'流量日志\s*401'),
    RegExp(r'三个新文件没接线'),
    RegExp(r'观察者与记录者'),
  ];

  /// 检测一段自述正文或摘要是否命中工程排障/单次任务污染模式。
  static bool isPollutedSelfNarrativeText(String text) {
    if (text.trim().isEmpty) return false;
    for (final RegExp pattern in _pollutionPatterns) {
      if (pattern.hasMatch(text)) return true;
    }
    if (text.contains('完全不够格') &&
        (text.contains('全能助手') || text.contains('看不到状态'))) {
      return true;
    }
    return false;
  }

  /// 检测单条画像陈述是否命中工程排障/单次任务污染模式。
  static bool isPollutedPortraitStatement(String text) =>
      isPollutedSelfNarrativeText(text);

  /// 幂等执行全部净化与独立版本化压缩块恢复步骤；全部版本均已执行过时直接跳过。
  Future<PartnerStateSanitizeReport> runOnce() async {
    final bool mainDone = await _isAlreadyDone();
    final bool acpRecoveryNeeded =
        acpCompressionStore != null && !(await _isAcpRecoveryAlreadyDone());
    if (mainDone && !acpRecoveryNeeded) {
      return const PartnerStateSanitizeReport(skipped: true);
    }

    final DateTime now = _clock();
    int retiredNarratives = 0;
    int sanitizedPortraits = 0;
    int removedPortraitStatements = 0;
    int promotedCandidates = 0;
    int recomputedSelfStates = 0;
    int extensionStepsRun = 0;
    int recoveredAcpGenerations = 0;
    int retiredAcpBlocks = 0;
    int reactivatedAcpBlocks = 0;
    final List<String> mainErrors = <String>[];
    final List<String> recoveryErrors = <String>[];

    if (!mainDone) {
      // 1) 净化各伙伴被污染的 L1 self_narrative/*.md（合法追加 revision + 1 置 retracted）。
      for (final String pk in personaKeys) {
        if (!store.jail.allowedPersonaKeys.contains(pk)) continue;
        final ({int retired, List<String> stepErrors}) res =
            await _sanitizeSelfNarratives(pk, now);
        retiredNarratives += res.retired;
        mainErrors.addAll(res.stepErrors);
      }

      // 2) 净化最新一份 active 画像（只动最新一份，绝不篡改跨日历史快照）。
      final ({int portraits, int removed, List<String> stepErrors}) portraitRes =
          await _sanitizeLatestPortrait(now);
      sanitizedPortraits += portraitRes.portraits;
      removedPortraitStatements += portraitRes.removed;
      mainErrors.addAll(portraitRes.stepErrors);

      // 3) 对全部已配置伙伴运行新版候选晋升并立刻重算持久化 L2 self_state.md。
      for (final String pk in personaKeys) {
        if (!store.jail.allowedPersonaKeys.contains(pk)) continue;
        try {
          final CandidatePromotionResult promoted = await CandidatePromoter(
            store: store,
            clock: _clock,
          ).promote(pk);
          promotedCandidates += promoted.promoted;
        } on Object catch (error) {
          AppLogger.instance.w(
            '伙伴净化候选晋升失败 persona=$pk ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
          mainErrors.add('promote_failed');
        }
        try {
          final bool persisted = await recomputeAndPersistSelfState(
            store: store,
            personaKey: pk,
            clock: _clock,
          );
          if (persisted) recomputedSelfStates += 1;
        } on Object catch (error) {
          AppLogger.instance.w(
            '伙伴净化状态重算失败 persona=$pk ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
          mainErrors.add('self_state_failed');
        }
      }

      // 4) 执行预留的后续波次扩展迁移步骤。
      final PartnerSanitizeContext context = PartnerSanitizeContext(
        store: store,
        personaKeys: personaKeys,
        now: now,
        prefs: prefs,
      );
      for (final PartnerSanitizeExtensionStep step in onPostSanitizeSteps) {
        try {
          await step(context);
          extensionStepsRun += 1;
        } on Object catch (error) {
          AppLogger.instance.w(
            '伙伴净化扩展迁移失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
          mainErrors.add('extension_failed');
        }
      }

      // 仅在全部 W2 核心步骤无异常时写入 v1 幂等标记，避免半途失败后永久跳过。
      if (mainErrors.isEmpty) {
        await _markDone();
      }
    }

    // 5) W3 独立幂等步：无损恢复历史错折压缩块（即使已跑过 W2 v1 净化也能独立补跑一次）。
    if (acpRecoveryNeeded) {
      try {
        final AcpStoreRecoveryReport recovery =
            await AcpBlockRecovery.recoverStore(
              store: acpCompressionStore!,
              personaKeys: personaKeys,
              now: now,
            );
        recoveredAcpGenerations = recovery.recoveredGenerations;
        retiredAcpBlocks = recovery.retiredBlocks;
        reactivatedAcpBlocks = recovery.reactivatedBlocks;
        await _markAcpRecoveryDone();
      } on Object catch (error) {
        AppLogger.instance.w(
          '伙伴净化压缩块无损恢复失败 ${AppLogger.summarizeError(error)}',
          tag: LogTag.db,
        );
        recoveryErrors.add('acp_block_recovery_failed');
      }
    }

    final List<String> allErrors = <String>[...mainErrors, ...recoveryErrors];
    final PartnerStateSanitizeReport report = PartnerStateSanitizeReport(
      skipped: false,
      retiredNarratives: retiredNarratives,
      sanitizedPortraits: sanitizedPortraits,
      removedPortraitStatements: removedPortraitStatements,
      promotedCandidates: promotedCandidates,
      recomputedSelfStates: recomputedSelfStates,
      extensionStepsRun: extensionStepsRun,
      recoveredAcpGenerations: recoveredAcpGenerations,
      retiredAcpBlocks: retiredAcpBlocks,
      reactivatedAcpBlocks: reactivatedAcpBlocks,
      errors: List<String>.unmodifiable(allErrors),
    );
    AppLogger.instance.i(
      '伙伴状态无损净化完成 $report',
      tag: LogTag.db,
    );
    return report;
  }

  File? get _effectiveAcpRecoveryMarkerFile {
    if (acpRecoveryMarkerFile != null) return acpRecoveryMarkerFile;
    final File? base = markerFile;
    if (base == null) return null;
    return File(p.join(base.parent.path, 'acp_block_recovery.marker'));
  }

  Future<bool> _isAcpRecoveryAlreadyDone() async {
    if (prefs?.getBool(acpBlockRecoveryVersionKey) == true) return true;
    final File? file = _effectiveAcpRecoveryMarkerFile;
    if (file != null) {
      try {
        if (await file.exists()) {
          final String content = (await file.readAsString()).trim();
          if (content == acpBlockRecoveryVersionKey) return true;
        }
      } on Object {
        return false;
      }
    }
    return false;
  }

  Future<void> _markAcpRecoveryDone() async {
    try {
      await prefs?.setBool(acpBlockRecoveryVersionKey, true);
    } on Object {
      // prefs 写失败时由 marker 文件兜底，不阻断启动。
    }
    final File? file = _effectiveAcpRecoveryMarkerFile;
    if (file != null) {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(acpBlockRecoveryVersionKey, flush: true);
      } on Object {
        // 标记文件写失败不阻断启动。
      }
    }
  }

  Future<bool> _isAlreadyDone() async {
    if (prefs?.getBool(versionKey) == true) return true;
    final File? file = markerFile;
    if (file != null) {
      try {
        if (await file.exists()) {
          final String content = (await file.readAsString()).trim();
          if (content == versionKey) return true;
        }
      } on Object {
        return false;
      }
    }
    return false;
  }

  Future<void> _markDone() async {
    try {
      await prefs?.setBool(versionKey, true);
    } on Object {
      // prefs 写失败时由 markerFile 兜底，不阻断启动。
    }
    final File? file = markerFile;
    if (file != null) {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(versionKey, flush: true);
      } on Object {
        // 标记文件写失败不阻断启动。
      }
    }
  }

  Future<({int retired, List<String> stepErrors})> _sanitizeSelfNarratives(
    String personaKey,
    DateTime now,
  ) async {
    int retired = 0;
    final List<String> stepErrors = <String>[];
    final List<String> paths;
    try {
      paths = await store.listArea(personaKey, MemoryArea.selfNarrative);
    } on Object catch (error) {
      AppLogger.instance.w(
        '伙伴净化列举自述段失败 persona=$personaKey ${AppLogger.summarizeError(error)}',
        tag: LogTag.db,
      );
      return (retired: 0, stepErrors: const <String>['list_l1_failed']);
    }

    final Set<String> knownIds = <String>{};
    try {
      for (final MemoryObjectBrief brief in await store.listObjects(
        personaKey,
      )) {
        if (brief.objectId.isNotEmpty) knownIds.add(brief.objectId);
      }
    } on Object {
      // 枚举失败仍继续按单文件自身引用播种。
    }

    for (final String path in paths) {
      try {
        final String? raw = await store.readRaw(personaKey, path);
        if (raw == null) continue;
        final MemoryDocument? doc = MemoryDocument.tryParse(raw);
        if (doc == null) continue;
        if (doc.status != MemoryStatus.active) continue;

        final String combined = '${doc.summary ?? ''}\n${doc.body}';
        if (!isPollutedSelfNarrativeText(combined)) continue;

        final int currentRev = doc.revision ?? 0;
        if (currentRev < 1) continue;

        final Map<String, Object?> frontMatter = Map<String, Object?>.of(
          doc.frontMatter,
        );
        // `MemoryStatus` 闭集不含 `retired`，`retracted` 是校验器认可的合法退役态，
        // 写入后立刻退出 active 投影与提示词注入，同时经 revision+1 保留历史版本。
        frontMatter['status'] = MemoryStatus.retracted.wire;
        frontMatter['revision'] = currentRev + 1;
        frontMatter['updated_at'] = now.toUtc().toIso8601String();

        await store.write(
          personaKey: personaKey,
          relativePath: path,
          frontMatter: frontMatter,
          body: doc.body,
          existingRevision: currentRev,
          extra: _contextForRewrite(doc, knownIds),
          actorKind: 'system_sanitizer',
          note: 'sanitize_polluted_self_narrative_retired',
        );
        retired += 1;
      } on MemoryWriteException catch (error) {
        stepErrors.add('retire_l1:${error.code.wire}');
      } on Object catch (error) {
        AppLogger.instance.w(
          '伙伴净化退役自述段失败 persona=$personaKey ${AppLogger.summarizeError(error)}',
          tag: LogTag.db,
        );
        stepErrors.add('retire_l1_failed');
      }
    }
    return (retired: retired, stepErrors: stepErrors);
  }

  Future<({int portraits, int removed, List<String> stepErrors})>
  _sanitizeLatestPortrait(DateTime now) async {
    final List<String> stepErrors = <String>[];
    final String defaultKey = store.hasSharedUserRoot
        ? kSharedPortraitPersonaKey
        : (personaKeys.isNotEmpty ? personaKeys.first : '');
    if (defaultKey.isEmpty) {
      return (portraits: 0, removed: 0, stepErrors: stepErrors);
    }

    final PortraitStore reader =
        portraitStore ??
        PortraitStore(personaKey: defaultKey, store: store, clock: _clock);
    final ({PortraitSnapshot snapshot, bool exactDate})? latest;
    try {
      latest = await reader.resolveLatestActive(now);
    } on Object catch (error) {
      AppLogger.instance.w(
        '伙伴净化读取最新画像失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.db,
      );
      return (
        portraits: 0,
        removed: 0,
        stepErrors: const <String>['read_portrait_failed'],
      );
    }
    if (latest == null) {
      return (portraits: 0, removed: 0, stepErrors: stepErrors);
    }

    final PortraitSnapshot current = latest.snapshot;
    final DateTime? targetDate = tryParsePortraitDateKey(current.dateKey);
    if (targetDate == null) {
      return (portraits: 0, removed: 0, stepErrors: stepErrors);
    }

    int removedCount = 0;
    final PortraitGrid cleanedGrid = emptyPortraitGrid();
    final List<PortraitEvidenceRef> remainingRefs = <PortraitEvidenceRef>[];
    final Set<String> seenRefs = <String>{};

    for (final String cell in kPortraitCellOrder) {
      final List<PortraitStatement> kept = <PortraitStatement>[];
      for (final PortraitStatement stmt
          in current.grid[cell] ?? const <PortraitStatement>[]) {
        if (isPollutedPortraitStatement(stmt.text)) {
          removedCount += 1;
          continue;
        }
        kept.add(stmt);
        for (final PortraitEvidenceRef ref in stmt.evidenceRefs) {
          if (seenRefs.add(ref.toString())) {
            remainingRefs.add(ref);
          }
        }
      }
      cleanedGrid[cell] = kept;
    }

    if (removedCount == 0) {
      return (portraits: 0, removed: 0, stepErrors: stepErrors);
    }

    final bool allEmpty = kPortraitCellOrder.every(
      (String cell) => cleanedGrid[cell]!.isEmpty,
    );
    final String writePersonaKey = store.hasSharedUserRoot
        ? (current.personaKey.isNotEmpty
              ? current.personaKey
              : kSharedPortraitPersonaKey)
        : current.personaKey;
    final PortraitSnapshot cleanedSnapshot = PortraitSnapshot(
      personaKey: writePersonaKey,
      dateKey: current.dateKey,
      periodStart: current.periodStart,
      periodEnd: current.periodEnd,
      revision: current.revision,
      status: allEmpty ? 'draft' : 'active',
      updatedAt: now.toUtc().toIso8601String(),
      grid: cleanedGrid,
      evidenceRefs: allEmpty ? const <PortraitEvidenceRef>[] : remainingRefs,
      carried: current.carried,
      carriedFrom: current.carriedFrom,
      summary: current.summary,
      evidenceSetHash: allEmpty
          ? ''
          : PortraitEvidenceSetHash.of(remainingRefs),
    );

    try {
      final PortraitStore writer =
          (portraitStore != null && portraitStore!.personaKey == writePersonaKey)
          ? portraitStore!
          : PortraitStore(
              personaKey: writePersonaKey,
              store: store,
              clock: _clock,
            );
      await writer.write(
        targetDate,
        cleanedSnapshot,
        bypassOscillationGates: true,
      );
      return (portraits: 1, removed: removedCount, stepErrors: stepErrors);
    } on Object catch (error) {
      AppLogger.instance.w(
        '伙伴净化写回画像失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.db,
      );
      stepErrors.add('write_portrait_failed');
      return (portraits: 0, removed: 0, stepErrors: stepErrors);
    }
  }

  static MemoryValidationContextExtra _contextForRewrite(
    MemoryDocument doc,
    Set<String> knownObjectIds,
  ) {
    final Set<String> objectIds = <String>{...knownObjectIds};
    final Set<String> sessionIds = <String>{};
    final Set<String> causeIds = <String>{};
    final Set<String> taskIds = <String>{};
    final Set<String> recordIds = <String>{};
    final Set<String> filePaths = <String>{};

    final String? id = doc.id;
    if (id != null && id.isNotEmpty) objectIds.add(id);

    for (final String source in doc.sources ?? const <String>[]) {
      if (source.isEmpty) continue;
      final int colon = source.indexOf(':');
      if (colon <= 0) {
        objectIds.add(source);
        continue;
      }
      final String kind = source.substring(0, colon);
      final String rest = source.substring(colon + 1);
      if (rest.isEmpty) continue;
      switch (kind) {
        case 'session':
          sessionIds.add(rest);
          final int at = rest.lastIndexOf('@');
          if (at > 0) sessionIds.add(rest.substring(0, at));
        case 'event':
          causeIds.add(rest);
        case 'task':
          taskIds.add(rest);
        case 'record':
          recordIds.add(rest);
        case 'file':
          filePaths.add(rest);
        case 'day':
          break;
        default:
          objectIds.add(source);
      }
    }

    final Object? rawRefs = doc.frontMatter['evidence_refs'];
    if (rawRefs is List) {
      for (final Object? entry in rawRefs) {
        if (entry is Map) {
          final Object? refId = entry['id'];
          if (refId is String && refId.isNotEmpty) {
            objectIds.add(refId);
          }
        }
      }
    }

    return MemoryValidationContextExtra(
      knownObjectIds: objectIds,
      knownSessionIds: sessionIds,
      knownCauseIds: causeIds,
      knownTaskIds: taskIds,
      knownRecordIds: recordIds,
      knownFilePaths: filePaths,
    );
  }
}
