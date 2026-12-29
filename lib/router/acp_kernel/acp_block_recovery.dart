/// 历史错折压缩块无损恢复工具（W3 根治落地）。
///
/// ## 背景与目标
///
/// 旧版前台盲编号压缩催促会把早期的完整一级摘要块（如 `b1`/`b3`/`b5`）以小扇出
/// 滚雪球形式套娃覆写成高层错折块（如 `b2`/`b4`/`b6`，每层仅合并 1–2 块且正文误写
/// 为最近几分钟对话），同时底层完好的一级摘要块仍静默保存在 `acp_compression_state`
/// 表中，且全部原始对话完好留存在 `session_history` 表中。
///
/// 本模块提供确定性纯函数 [AcpBlockRecovery.recoverCorruptedBlocks] 与异步扫库入口
/// [AcpBlockRecovery.recoverStore]：
/// 1. 仅针对满足明确污染判据的高层活跃块（`active && !retired && tier >= 2`）执行退役；
/// 2. 重新激活其下完好且互不重叠的底层 Tier-1 叶子块；
/// 3. 对正常 5 块归并的合法 Tier-2 块或无压缩块的干净状态保持 100% 零改动（no-op）；
/// 4. 绝不删除或改写 `session_history` 原始记录，绝不回收历史 `mNNNNN` 引用序号。
library;

import '../../core/logging/app_logger.dart';
import '../../core/partner/persona_keys.dart';
import '../../data/db/acp_compression_store.dart';
import 'acp_prompts.dart';
import 'acp_prune.dart';
import 'acp_render_refs.dart';
import 'acp_types.dart';

/// 单代际压缩块恢复结果。
class AcpBlockRecoveryResult {
  const AcpBlockRecoveryResult({
    required this.recovered,
    required this.state,
    this.retiredBlockIds = const <String>[],
    this.reactivatedBlockIds = const <String>[],
    this.reasons = const <String>[],
  });

  final bool recovered;
  final AcpStoredGenerationState state;
  final List<String> retiredBlockIds;
  final List<String> reactivatedBlockIds;
  final List<String> reasons;
}

/// 跨人格扫库恢复汇总报告（仅含统计计数，不含隐私正文）。
class AcpStoreRecoveryReport {
  const AcpStoreRecoveryReport({
    this.scannedPersonas = 0,
    this.scannedGenerations = 0,
    this.recoveredGenerations = 0,
    this.retiredBlocks = 0,
    this.reactivatedBlocks = 0,
  });

  final int scannedPersonas;
  final int scannedGenerations;
  final int recoveredGenerations;
  final int retiredBlocks;
  final int reactivatedBlocks;

  bool get changed => recoveredGenerations > 0;

  @override
  String toString() =>
      'AcpStoreRecoveryReport(personas=$scannedPersonas '
      'generations=$scannedGenerations '
      'recovered=$recoveredGenerations '
      'retired=$retiredBlocks '
      'reactivated=$reactivatedBlocks)';
}

class _SubtreeInspection {
  const _SubtreeInspection({
    required this.valid,
    required this.highChainIds,
    required this.leafTier1Blocks,
    required this.hasIntermediateHighBlock,
  });

  final bool valid;
  final List<String> highChainIds;
  final List<AcpStoredBlock> leafTier1Blocks;
  final bool hasIntermediateHighBlock;
}

/// 历史错折压缩块确定性无损恢复器。
abstract final class AcpBlockRecovery {
  /// 滚雪球低扇出判据的最小覆盖跨度下限（seq 跨度）。
  static const int minSnowballSeqSpan = 50;

  /// 极短失真摘要判据的最小覆盖原始消息条数下限。
  static const int minDistortedMessageCount = 100;

  /// 极短失真摘要判据的纯摘要字数上限。
  static const int maxDistortedSummaryChars = 80;

  static final RegExp _explicitSeqMentionRx = RegExp(
    r'\bseq\s*[:：#]?\s*(\d{1,7})\b',
    caseSensitive: false,
  );

  static final RegExp _refMentionRx = RegExp(
    r'\bm0*(\d{5,7})\b',
    caseSensitive: false,
  );

  /// 确定性纯函数：扫描单代际快照，退役疑似前台盲折污染的高层块并重激活完好一级叶子块。
  ///
  /// 对健康代际（合法 `tier2BlockMergeCount` 块归并、纯 Tier-1 块、或空块态）恒返回
  /// `recovered == false` 与原快照（100% no-op）。
  static AcpBlockRecoveryResult recoverCorruptedBlocks(
    AcpStoredGenerationState stored,
  ) {
    if (stored.blocks.isEmpty) {
      return AcpBlockRecoveryResult(recovered: false, state: stored);
    }

    final Map<String, AcpStoredBlock> byId = <String, AcpStoredBlock>{
      for (final AcpStoredBlock b in stored.blocks) b.blockId: b,
    };

    final Set<String> toRetire = <String>{};
    final Set<String> toReactivate = <String>{};
    final List<String> reasons = <String>[];

    // 先收集全部当前活跃、未退役的高层块候选。
    final List<AcpStoredBlock> highCandidates = stored.blocks
        .where((AcpStoredBlock b) => b.active && !b.retired && b.tier >= 2)
        .toList(growable: false);

    if (highCandidates.isEmpty) {
      return AcpBlockRecoveryResult(recovered: false, state: stored);
    }

    for (final AcpStoredBlock root in highCandidates) {
      final _SubtreeInspection inspection = _inspectSubtree(root, byId);
      if (!inspection.valid || inspection.leafTier1Blocks.isEmpty) {
        continue;
      }

      // 校验底层 Tier-1 叶子块两两区间与消息集合互不重叠。
      if (_hasOverlapAmong(inspection.leafTier1Blocks)) {
        continue;
      }

      // 检查是否命中明确的盲折污染特征（判据 a 或 判据 b）。
      final String? corruptionReason = _detectCorruptionReason(
        root: root,
        leaves: inspection.leafTier1Blocks,
        hasIntermediateHighBlock: inspection.hasIntermediateHighBlock,
      );
      if (corruptionReason == null) {
        continue;
      }

      // 保守校验：待重激活的叶子块不得与本代际其他「将保留为活跃」的块覆盖冲突，
      // 也不得被另一个未退役的健康高层块消费。
      final Set<String> chainSet = inspection.highChainIds.toSet();
      final bool conflictsWithHealthyActive = _conflictsWithOtherBlocks(
        leaves: inspection.leafTier1Blocks,
        allBlocks: stored.blocks,
        excludingIds: <String>{...toRetire, ...chainSet},
      );
      if (conflictsWithHealthyActive) {
        continue;
      }

      toRetire.addAll(inspection.highChainIds);
      for (final AcpStoredBlock leaf in inspection.leafTier1Blocks) {
        toReactivate.add(leaf.blockId);
      }
      reasons.add('${root.blockId}:$corruptionReason');
    }

    if (toRetire.isEmpty || toReactivate.isEmpty) {
      return AcpBlockRecoveryResult(recovered: false, state: stored);
    }

    // 二次保险：若某块同时出现在退役集与重激活集，说明图结构异常，保守放弃改动。
    if (toRetire.intersection(toReactivate).isNotEmpty) {
      return AcpBlockRecoveryResult(recovered: false, state: stored);
    }

    final List<AcpStoredBlock> updatedBlocks = <AcpStoredBlock>[
      for (final AcpStoredBlock block in stored.blocks)
        if (toRetire.contains(block.blockId))
          block.copyWith(active: false, retired: true, expanded: false)
        else if (toReactivate.contains(block.blockId))
          block.copyWith(active: true, retired: false, expanded: false)
        else
          block,
    ];

    // 清理已退役块的残余 tokenSnapshot，保留 byRaw/byRef 与计数器不回收编号。
    final Map<String, int> nextTokenSnapshot = Map<String, int>.of(
      stored.tokenSnapshot,
    );
    for (final String retiredId in toRetire) {
      final String summaryId = summaryMessageId(retiredId);
      final String? allocatedRef = stored.byRaw[summaryId];
      nextTokenSnapshot.remove(retiredId);
      nextTokenSnapshot.remove(summaryId);
      if (allocatedRef != null) {
        nextTokenSnapshot.remove(allocatedRef);
      }
    }

    final AcpStoredGenerationState nextState = stored.copyWith(
      blocks: updatedBlocks,
      tokenSnapshot: nextTokenSnapshot,
    );

    final List<String> retiredSorted = toRetire.toList()..sort();
    final List<String> reactivatedSorted = toReactivate.toList()..sort();
    return AcpBlockRecoveryResult(
      recovered: true,
      state: nextState,
      retiredBlockIds: List<String>.unmodifiable(retiredSorted),
      reactivatedBlockIds: List<String>.unmodifiable(reactivatedSorted),
      reasons: List<String>.unmodifiable(reasons),
    );
  }

  /// 扫描 [AcpCompressionStore] 指定人格的全部代际并无损写回修复后的压缩态。
  ///
  /// 绝不触碰 `session_history` 原文表；对健康代际零写盘。
  static Future<AcpStoreRecoveryReport> recoverStore({
    required AcpCompressionStore store,
    Iterable<String>? personaKeys,
    DateTime? now,
  }) async {
    final List<String> targets =
        (personaKeys ?? PartnerPersonaKeys.productionPersonas)
            .where((String k) => k.trim().isNotEmpty)
            .toSet()
            .toList()
          ..sort();

    int scannedGenerations = 0;
    int recoveredGenerations = 0;
    int retiredBlocks = 0;
    int reactivatedBlocks = 0;

    for (final String pk in targets) {
      final List<AcpStoredGenerationState> generations = await store
          .loadAllGenerations(pk);
      for (final AcpStoredGenerationState snapshot in generations) {
        scannedGenerations += 1;
        final AcpBlockRecoveryResult res = recoverCorruptedBlocks(snapshot);
        if (!res.recovered) continue;
        await store.saveGeneration(pk, res.state, now: now);
        recoveredGenerations += 1;
        retiredBlocks += res.retiredBlockIds.length;
        reactivatedBlocks += res.reactivatedBlockIds.length;
        AppLogger.instance.i(
          'acp-block-recovery persona=$pk gen=${snapshot.generationId} '
          'retired=${res.retiredBlockIds.join(',')} '
          'reactivated=${res.reactivatedBlockIds.join(',')} '
          'reasons=${res.reasons.join(';')}',
          tag: LogTag.router,
        );
      }
    }

    return AcpStoreRecoveryReport(
      scannedPersonas: targets.length,
      scannedGenerations: scannedGenerations,
      recoveredGenerations: recoveredGenerations,
      retiredBlocks: retiredBlocks,
      reactivatedBlocks: reactivatedBlocks,
    );
  }

  static _SubtreeInspection _inspectSubtree(
    AcpStoredBlock root,
    Map<String, AcpStoredBlock> byId,
  ) {
    if (root.directBlockIds.isEmpty) {
      return const _SubtreeInspection(
        valid: false,
        highChainIds: <String>[],
        leafTier1Blocks: <AcpStoredBlock>[],
        hasIntermediateHighBlock: false,
      );
    }

    final Set<String> visiting = <String>{};
    final Set<String> visited = <String>{};
    final List<String> highChain = <String>[];
    final List<AcpStoredBlock> leaves = <AcpStoredBlock>[];
    bool hasIntermediateHigh = false;
    bool valid = true;

    void dfs(AcpStoredBlock node, {required bool isRoot}) {
      if (!valid) return;
      if (visiting.contains(node.blockId)) {
        valid = false;
        return;
      }
      if (visited.contains(node.blockId)) {
        return;
      }
      visiting.add(node.blockId);

      if (node.retired) {
        valid = false;
        visiting.remove(node.blockId);
        return;
      }

      if (node.tier == 1) {
        if (node.directBlockIds.isNotEmpty) {
          valid = false;
        } else {
          leaves.add(node);
        }
        visiting.remove(node.blockId);
        visited.add(node.blockId);
        return;
      }

      // 高层块必须有子块指针，否则无法追溯到底层 Tier-1 完好块。
      if (node.directBlockIds.isEmpty) {
        valid = false;
        visiting.remove(node.blockId);
        return;
      }

      highChain.add(node.blockId);
      if (!isRoot) {
        hasIntermediateHigh = true;
      }

      for (final String childId in node.directBlockIds) {
        final AcpStoredBlock? child = byId[childId];
        if (child == null) {
          valid = false;
          break;
        }
        dfs(child, isRoot: false);
        if (!valid) break;
      }

      visiting.remove(node.blockId);
      visited.add(node.blockId);
    }

    dfs(root, isRoot: true);
    leaves.sort((AcpStoredBlock a, AcpStoredBlock b) {
      final int cmp = a.seqStart.compareTo(b.seqStart);
      return cmp != 0 ? cmp : a.blockId.compareTo(b.blockId);
    });
    return _SubtreeInspection(
      valid: valid,
      highChainIds: highChain,
      leafTier1Blocks: leaves,
      hasIntermediateHighBlock: hasIntermediateHigh,
    );
  }

  static String? _detectCorruptionReason({
    required AcpStoredBlock root,
    required List<AcpStoredBlock> leaves,
    required bool hasIntermediateHighBlock,
  }) {
    final int spanSeq = _seqSpanOf(root, leaves);
    final int coveredCount = root.effectiveMessageIds.isNotEmpty
        ? root.effectiveMessageIds.length
        : spanSeq;

    // 判据 (a)：未达合法 Tier-2 归并门槛（< 5 块）却滚雪球合并大跨度多块或单块套娃重包。
    final bool belowMergeThreshold =
        root.directBlockIds.length < AcpDefaults.tier2BlockMergeCount;
    if (belowMergeThreshold) {
      if (leaves.length >= 2 && spanSeq >= minSnowballSeqSpan) {
        return 'low-fanout-snowball(fanout=${root.directBlockIds.length},leaves=${leaves.length},span=$spanSeq)';
      }
      if (hasIntermediateHighBlock && leaves.length >= 2) {
        return 'nested-low-fanout-chain(tier=${root.tier},fanout=${root.directBlockIds.length},leaves=${leaves.length})';
      }
      final bool hasDirectRawMessages = root.directMessageIds.any(
        (String id) => !isSummaryMessageId(id),
      );
      if (root.directBlockIds.length == 1 &&
          !hasDirectRawMessages &&
          spanSeq >= minSnowballSeqSpan) {
        return 'single-child-rewrap(span=$spanSeq)';
      }
    }

    // 判据 (b)：大跨度高层块摘要明显过短失真，或正文夹带超出自身 seqEnd 的越界序号。
    final String summary = _extractSummaryText(root);
    if (coveredCount >= minDistortedMessageCount &&
        summary.length < maxDistortedSummaryChars) {
      return 'distorted-short-summary(covered=$coveredCount,chars=${summary.length})';
    }

    if (root.seqEnd > 0 && summary.isNotEmpty) {
      for (final RegExpMatch m in _explicitSeqMentionRx.allMatches(summary)) {
        final int? mentionedSeq = int.tryParse(m.group(1)!);
        if (mentionedSeq != null && mentionedSeq > root.seqEnd) {
          return 'out-of-range-seq-in-summary(seqEnd=${root.seqEnd},mentioned=$mentionedSeq)';
        }
      }
      if (coveredCount >= minDistortedMessageCount && belowMergeThreshold) {
        for (final RegExpMatch m in _refMentionRx.allMatches(summary)) {
          final int? refNum = int.tryParse(m.group(1)!);
          if (refNum != null && refNum > root.seqEnd) {
            return 'out-of-range-ref-in-summary(seqEnd=${root.seqEnd},refNum=$refNum)';
          }
        }
      }
    }

    return null;
  }

  static int _seqSpanOf(AcpStoredBlock root, List<AcpStoredBlock> leaves) {
    int? minSeq;
    int? maxSeq;
    if (root.seqStart > 0 && root.seqEnd >= root.seqStart) {
      minSeq = root.seqStart;
      maxSeq = root.seqEnd;
    }
    for (final AcpStoredBlock leaf in leaves) {
      if (leaf.seqStart > 0 && (minSeq == null || leaf.seqStart < minSeq)) {
        minSeq = leaf.seqStart;
      }
      if (leaf.seqEnd > 0 && (maxSeq == null || leaf.seqEnd > maxSeq)) {
        maxSeq = leaf.seqEnd;
      }
    }
    if (minSeq == null || maxSeq == null || maxSeq < minSeq) {
      return root.effectiveMessageIds.length;
    }
    return maxSeq - minSeq + 1;
  }

  static bool _hasOverlapAmong(List<AcpStoredBlock> blocks) {
    final Set<String> seenMsgIds = <String>{};
    for (final AcpStoredBlock b in blocks) {
      for (final String msgId in b.effectiveMessageIds) {
        if (!seenMsgIds.add(msgId)) return true;
      }
    }
    final List<AcpStoredBlock> withBounds = blocks
        .where((AcpStoredBlock b) => b.seqStart > 0 && b.seqEnd >= b.seqStart)
        .toList()
      ..sort((AcpStoredBlock a, AcpStoredBlock b) {
        final int cmp = a.seqStart.compareTo(b.seqStart);
        return cmp != 0 ? cmp : a.seqEnd.compareTo(b.seqEnd);
      });
    for (int i = 1; i < withBounds.length; i++) {
      if (withBounds[i].seqStart <= withBounds[i - 1].seqEnd) {
        return true;
      }
    }
    return false;
  }

  static bool _conflictsWithOtherBlocks({
    required List<AcpStoredBlock> leaves,
    required List<AcpStoredBlock> allBlocks,
    required Set<String> excludingIds,
  }) {
    final Set<String> leafIds = <String>{
      for (final AcpStoredBlock l in leaves) l.blockId,
    };
    final Set<String> leafMsgIds = <String>{
      for (final AcpStoredBlock l in leaves) ...l.effectiveMessageIds,
    };

    for (final AcpStoredBlock other in allBlocks) {
      if (excludingIds.contains(other.blockId)) continue;
      if (leafIds.contains(other.blockId)) continue;
      if (other.retired) continue;

      // 若有其他未退役父块仍引用任一待重激活叶子，则不能单独释放该叶子。
      for (final String childId in other.directBlockIds) {
        if (leafIds.contains(childId)) return true;
      }

      if (!other.active) continue;
      for (final String msgId in other.effectiveMessageIds) {
        if (leafMsgIds.contains(msgId)) return true;
      }
    }
    return false;
  }

  static String _extractSummaryText(AcpStoredBlock block) {
    final String? prev = block.previousSummary;
    if (prev != null && prev.trim().isNotEmpty) {
      return prev.trim();
    }
    String body = block.compressedBody.trim();
    if (body.isEmpty) return '';
    final Match? envelopeHeader = RegExp(
      '^\\[历史对话摘要块 #${RegExp.escape(block.blockId)}(?: \\| seq \\d+\\.\\.\\d+)?\\]\\n',
    ).firstMatch(body);
    if (envelopeHeader != null) {
      body = body.substring(envelopeHeader.end);
    }
    final String fullDisclaimer = <String>[
      ...kAcpDisclaimerLines,
      kAcpAntiShorthandReminder,
    ].join('\n');
    final String baseDisclaimer = kAcpDisclaimerLines.join('\n');
    if (body.startsWith('$fullDisclaimer\n\n')) {
      body = body.substring(fullDisclaimer.length + 2);
    } else if (body.startsWith('$baseDisclaimer\n\n')) {
      body = body.substring(baseDisclaimer.length + 2);
    }
    if (block.topic != null && block.topic!.trim().isNotEmpty) {
      final String topicLine = '主题：${block.topic!.trim()}\n';
      if (body.startsWith(topicLine)) {
        body = body.substring(topicLine.length);
      }
    }
    return body.trim();
  }
}
