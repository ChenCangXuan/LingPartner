/// 回合后低水位后台无感自动压缩器（契约 `04` §4.7.1、§4.7.5、§4.7.7；纯 Dart 零 IO）。
///
/// 职责边界：
/// - 活跃未压缩原文超过 `kActiveRawSoftLimitTokens`（默认 28,000）时，在完整轮次边界切出
///   尾部保护区（`kRecentProtectedVerbatimTokens = 7000` 且至少 `6` 组完整轮次）之外的
///   旧轮次组，通过模型摘要（含失败容错与确定性降级兜底）生成不可变一级 `AcpBlock`；
/// - 严禁拆断任何 `tool_call` 与 `tool_result` 配对或推理块-回复对，严禁覆盖人格禁折区；
/// - 一级活跃 `AcpBlock` 累积满 `kTier2BlockMergeThreshold`（默认 8）块时，自动将最早
///   `kTier2BlockMergeCount`（默认 5）块归并升格为二级阶段摘要块，使摘要区呈对数级收敛。
library;

import 'dart:math' as math;

import 'acp_core.dart';
import 'acp_pairs.dart';
import 'acp_prompts.dart';
import 'acp_prune.dart';
import 'acp_refs.dart';
import 'acp_render_refs.dart';
import 'acp_search.dart';
import 'acp_types.dart';
import 'acp_user_anchor_guard.dart';

/// 一组不可拆分的原子交互轮次（闭区间 `[startIndex, endIndex]`）。
///
/// 边界保证：任何 `tool_call`/`tool_result` 配对与推理块-助手连发均完整落于组内，
/// 不跨组劈开。
class AcpTurnGroup {
  const AcpTurnGroup({
    required this.startIndex,
    required this.endIndex,
    required this.tokens,
  });

  final int startIndex;
  final int endIndex;
  final int tokens;

  int get messageCount => endIndex - startIndex + 1;
}

/// 后台摘要模型的结构化输入。
class AcpSummaryRequest {
  const AcpSummaryRequest({
    required this.isTier2Merge,
    required this.targetMessages,
    required this.sourceBlocks,
    required this.startSeq,
    required this.endSeq,
    required this.sourceTokens,
    required this.targetMaxTokens,
    required this.systemPrompt,
    required this.userPrompt,
  });

  final bool isTier2Merge;
  final List<AcpMessage> targetMessages;
  final List<AcpBlock> sourceBlocks;
  final int? startSeq;
  final int? endSeq;
  final int sourceTokens;
  final int targetMaxTokens;
  final String systemPrompt;
  final String userPrompt;
}

/// 异步摘要生成端口（生产接模型客户端，单测可注入桩或留空走确定性兜底）。
typedef AcpSummaryGenerator = Future<String?> Function(
  AcpSummaryRequest request,
);

/// 单次自动压缩 pass 默认最多连续生成的 Tier-1 块数上限（多批追赶收敛）。
const int kDefaultMaxBlocksPerPass = 4;

/// 单个 Tier-1 压缩块的目标源原文 token 上限（避免单块吞下数万字导致摘要失真）。
const int kMaxTier1BlockSourceTokens = 16000;

/// 一次回合后自动压缩的执行结果。
class PostTurnAutoCompressResult {
  const PostTurnAutoCompressResult({
    required this.state,
    required this.visibleMessages,
    required this.compressed,
    required this.reason,
    required this.activeRawTokensBefore,
    required this.activeRawTokensAfter,
    required this.netFreedTokens,
    this.createdTier1Block,
    this.createdTier2Block,
    this.createdTier1Blocks = const <AcpBlock>[],
    this.createdTier2Blocks = const <AcpBlock>[],
    this.compressedStartSeq,
    this.compressedEndSeq,
    this.usedFallbackSummary = false,
  });

  final AcpState state;
  final List<AcpMessage> visibleMessages;
  final bool compressed;
  final String reason;
  final int activeRawTokensBefore;
  final int activeRawTokensAfter;
  final int netFreedTokens;
  final AcpBlock? createdTier1Block;
  final AcpBlock? createdTier2Block;

  /// 本次多批追赶收敛新建的全部一级块（按时间升序；向后兼容保留 [createdTier1Block]）。
  final List<AcpBlock> createdTier1Blocks;

  /// 本次自动归并新建的全部二级块（向后兼容保留 [createdTier2Block]）。
  final List<AcpBlock> createdTier2Blocks;
  final int? compressedStartSeq;
  final int? compressedEndSeq;
  final bool usedFallbackSummary;
}

/// 按完整轮次与工具/推理配对完整性切分活跃未压缩消息。
///
/// 跳过摘要块锚点与人格禁折消息；任何跨边界的 `toolCall`/`toolResult` 或
/// `reasoning`/`assistant` 连续体都会触发相邻轮次组合并，确保绝不劈开半对。
List<AcpTurnGroup> partitionAtomicTurnGroups(
  List<AcpMessage> messages,
  AcpConfig config,
  TokenCounter countTokens,
) {
  if (messages.isEmpty) return const <AcpTurnGroup>[];
  final Map<String, List<int>> extremes = buildToolPairExtremes(messages);

  bool isRawCompressible(AcpMessage m) =>
      !isSummaryMessageId(m.id) && !config.nonCompressibleKinds.contains(m.kind);

  final List<List<int>> rawSpans = <List<int>>[];
  int? curStart;
  int? curEnd;

  void flush() {
    if (curStart != null && curEnd != null) {
      rawSpans.add(<int>[curStart!, curEnd!]);
      curStart = null;
      curEnd = null;
    }
  }

  for (int i = 0; i < messages.length; i++) {
    final AcpMessage msg = messages[i];
    if (!isRawCompressible(msg)) {
      flush();
      continue;
    }
    if (msg.kind == AcpMessageKind.user && curStart != null) {
      flush();
    }
    curStart ??= i;
    curEnd = i;
  }
  flush();

  if (rawSpans.isEmpty) return const <AcpTurnGroup>[];

  // 将每个轮次组按工具配对与推理连发向不动点扩张，避免跨组拆断工具调用对。
  final List<List<int>> expanded = <List<int>>[];
  for (final List<int> span in rawSpans) {
    AcpRange range = AcpRange(startIndex: span[0], endIndex: span[1]);
    range = adjustBoundariesForToolPairs(
      range,
      messages,
      extremes: extremes,
    );
    range = adjustBoundariesForReasoningPairs(range, messages);
    bool touchesBlocked = false;
    for (int k = range.startIndex; k <= range.endIndex; k++) {
      if (!isRawCompressible(messages[k])) {
        touchesBlocked = true;
        break;
      }
    }
    if (touchesBlocked) {
      expanded.add(span);
    } else {
      expanded.add(<int>[range.startIndex, range.endIndex]);
    }
  }

  // 合并发生重叠的区间（例如插话消息落在一对工具调用与结果之间）。
  expanded.sort((List<int> a, List<int> b) => a[0].compareTo(b[0]));
  final List<List<int>> merged = <List<int>>[];
  for (final List<int> span in expanded) {
    if (merged.isEmpty || span[0] > merged.last[1]) {
      merged.add(<int>[span[0], span[1]]);
    } else if (span[1] > merged.last[1]) {
      merged.last[1] = span[1];
    }
  }

  return <AcpTurnGroup>[
    for (final List<int> span in merged)
      AcpTurnGroup(
        startIndex: span[0],
        endIndex: span[1],
        tokens: _sumTokens(messages, span[0], span[1], countTokens),
      ),
  ];
}

int _sumTokens(
  List<AcpMessage> messages,
  int startIndex,
  int endIndex,
  TokenCounter countTokens,
) {
  int total = 0;
  for (int i = startIndex; i <= endIndex && i < messages.length; i++) {
    total += countTokens(messages[i].text);
  }
  return total;
}

/// 回合后后台无感自动压缩器。
class PostTurnAutoCompressor {
  const PostTurnAutoCompressor({
    this.config = const AcpConfig(),
    required this.countTokens,
    this.summarizer,
    this.allowDeterministicFallback = true,
    this.maxBlocksPerPass = kDefaultMaxBlocksPerPass,
    this.maxTier1BlockSourceTokens = kMaxTier1BlockSourceTokens,
  });

  final AcpConfig config;
  final TokenCounter countTokens;
  final AcpSummaryGenerator? summarizer;
  final bool allowDeterministicFallback;
  final int maxBlocksPerPass;
  final int maxTier1BlockSourceTokens;

  /// 检查当前代际活跃原文水位并在必要时执行多批追赶一级压缩与二级块归并。
  Future<PostTurnAutoCompressResult> run({
    required List<AcpMessage> visibleMessages,
    required AcpState state,
    required AcpUsage usage,
    required int estimateOnlyRounds,
    int? observedRealPromptTokens,
    int systemPromptTokens = 0,
    bool Function(int startSeq, int endSeq)? hasFullBackup,
    int? maxBlocksPerPass,
  }) async {
    if (visibleMessages.isEmpty) {
      return PostTurnAutoCompressResult(
        state: state,
        visibleMessages: visibleMessages,
        compressed: false,
        reason: 'empty-messages',
        activeRawTokensBefore: 0,
        activeRawTokensAfter: 0,
        netFreedTokens: 0,
      );
    }

    final int effectiveMaxBlocks = math.max(
      1,
      maxBlocksPerPass ?? this.maxBlocksPerPass,
    );
    final AcpSyncResult synced = syncBlocks(visibleMessages, state);
    final AcpRenderResult initialRendered = renderVisibleRefs(
      messages: visibleMessages,
      state: synced.state,
      countTokens: countTokens,
    );
    List<AcpMessage> workingMessages = initialRendered.messages;
    AcpState workingState = initialRendered.state;

    final int activeRawBefore = _countActiveRawTokens(workingMessages);
    final int activeSummaryTokens = _countSummaryTokens(workingMessages);
    final bool hasRealUsage =
        usage.isRealSample &&
        (usage.total > 0 || (observedRealPromptTokens ?? 0) > 0);
    final bool estimatePromoted =
        estimateOnlyRounds >= config.maxEstimateHoldRounds;
    final int realPrompt = observedRealPromptTokens ?? usage.promptTokens;
    final int realActiveRaw = hasRealUsage
        ? math.max(0, realPrompt - systemPromptTokens - activeSummaryTokens)
        : 0;
    final int emergencyThreshold = math.min(
      config.activeHardEmergencyTokens,
      (config.usableWindow * 0.85).round(),
    );

    final List<AcpBlock> createdTier1Blocks = <AcpBlock>[];
    final List<AcpBlock> createdTier2Blocks = <AcpBlock>[];
    int? compressedStartSeq;
    int? compressedEndSeq;
    bool usedFallback = false;
    bool summarizerFailedThisPass = false;
    int netFreed = 0;
    int totalCompressedSourceTokens = 0;
    String tier1Status = 'below-soft-limit';

    // ---- 阶段一：低水位（28k）或硬应急（64k / 小窗 85%）多批追赶一级自动压缩 ----
    for (int pass = 0; pass < effectiveMaxBlocks; pass++) {
      final int currentActiveRaw = _countActiveRawTokens(workingMessages);
      final int estimatedRemainingReal = hasRealUsage
          ? math.max(0, realActiveRaw - totalCompressedSourceTokens)
          : 0;
      final int effectiveRawTokens = hasRealUsage
          ? math.max(currentActiveRaw, estimatedRemainingReal)
          : currentActiveRaw;
      if (effectiveRawTokens <= config.activeRawSoftLimitTokens) {
        break;
      }
      final bool isHardEmergency =
          currentActiveRaw >= emergencyThreshold ||
          (hasRealUsage && estimatedRemainingReal >= emergencyThreshold);
      if (pass == 0 && !hasRealUsage && !estimatePromoted && !isHardEmergency) {
        tier1Status = 'estimate-hold';
        break;
      }

      final ({
        AcpState state,
        List<AcpMessage> messages,
        AcpBlock? block,
        int? startSeq,
        int? endSeq,
        bool usedFallback,
        bool summarizerThrew,
        int freed,
        int sourceTokens,
        String status,
      }) tier1 = await _compressTier1(
        workingMessages: workingMessages,
        workingState: workingState,
        isHardEmergency: isHardEmergency,
        hasFullBackup: hasFullBackup,
        bypassSummarizer: summarizerFailedThisPass,
      );
      if (tier1.summarizerThrew) {
        summarizerFailedThisPass = true;
      }
      if (tier1.block == null) {
        if (createdTier1Blocks.isEmpty) {
          tier1Status = tier1.status;
          compressedStartSeq ??= tier1.startSeq;
          compressedEndSeq ??= tier1.endSeq;
        }
        break;
      }

      workingState = tier1.state;
      workingMessages = tier1.messages;
      createdTier1Blocks.add(tier1.block!);
      if (tier1.startSeq != null &&
          (compressedStartSeq == null || tier1.startSeq! < compressedStartSeq)) {
        compressedStartSeq = tier1.startSeq;
      }
      if (tier1.endSeq != null &&
          (compressedEndSeq == null || tier1.endSeq! > compressedEndSeq)) {
        compressedEndSeq = tier1.endSeq;
      }
      usedFallback = usedFallback || tier1.usedFallback;
      netFreed += tier1.freed;
      totalCompressedSourceTokens += tier1.sourceTokens;
      tier1Status = tier1.status;
    }

    // ---- 阶段二：一级活跃块满 8 块时自动将最早连续 5 块归并为二级摘要块 ----
    for (int mergePass = 0; mergePass < effectiveMaxBlocks; mergePass++) {
      final ({
        AcpState state,
        List<AcpMessage> messages,
        AcpBlock? block,
        bool usedFallback,
        bool summarizerThrew,
        int freed,
      }) tier2 = await _maybeMergeTier2(
        workingMessages: workingMessages,
        workingState: workingState,
        bypassSummarizer: summarizerFailedThisPass,
      );
      if (tier2.summarizerThrew) {
        summarizerFailedThisPass = true;
      }
      if (tier2.block == null) break;
      workingState = tier2.state;
      workingMessages = tier2.messages;
      createdTier2Blocks.add(tier2.block!);
      usedFallback = usedFallback || tier2.usedFallback;
      netFreed += tier2.freed;
    }

    final int activeRawAfter = _countActiveRawTokens(workingMessages);
    final AcpBlock? firstTier1 =
        createdTier1Blocks.isEmpty ? null : createdTier1Blocks.first;
    final AcpBlock? firstTier2 =
        createdTier2Blocks.isEmpty ? null : createdTier2Blocks.first;
    final bool didCompress = firstTier1 != null || firstTier2 != null;
    final String finalReason = switch ((firstTier1 != null, firstTier2 != null)) {
      (true, true) => 'compressed-with-tier2-merge',
      (true, false) => 'compressed',
      (false, true) => 'tier2-merged',
      (false, false) => tier1Status,
    };

    return PostTurnAutoCompressResult(
      state: workingState,
      visibleMessages: workingMessages,
      compressed: didCompress,
      reason: finalReason,
      activeRawTokensBefore: activeRawBefore,
      activeRawTokensAfter: activeRawAfter,
      netFreedTokens: netFreed,
      createdTier1Block: firstTier1,
      createdTier2Block: firstTier2,
      createdTier1Blocks: List<AcpBlock>.unmodifiable(createdTier1Blocks),
      createdTier2Blocks: List<AcpBlock>.unmodifiable(createdTier2Blocks),
      compressedStartSeq: compressedStartSeq,
      compressedEndSeq: compressedEndSeq,
      usedFallbackSummary: usedFallback,
    );
  }

  Future<({
    AcpState state,
    List<AcpMessage> messages,
    AcpBlock? block,
    int? startSeq,
    int? endSeq,
    bool usedFallback,
    bool summarizerThrew,
    int freed,
    int sourceTokens,
    String status,
  })> _compressTier1({
    required List<AcpMessage> workingMessages,
    required AcpState workingState,
    required bool isHardEmergency,
    bool Function(int startSeq, int endSeq)? hasFullBackup,
    bool bypassSummarizer = false,
  }) async {
    final List<AcpTurnGroup> groups = partitionAtomicTurnGroups(
      workingMessages,
      config,
      countTokens,
    );
    if (groups.isEmpty) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: null,
        endSeq: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
        sourceTokens: 0,
        status: 'no-compressible-span',
      );
    }

    // 从尾部向前划定原样保留区：同时满足 >= 6 组完整轮次与 >= 7,000 tokens。
    int protectedGroupCount = 0;
    int protectedTokens = 0;
    int protectedFirstGroupIdx = groups.length;
    for (int g = groups.length - 1; g >= 0; g--) {
      protectedFirstGroupIdx = g;
      protectedGroupCount += 1;
      protectedTokens += groups[g].tokens;
      if (protectedGroupCount >= config.recentProtectedMinTurnGroups &&
          protectedTokens >= config.recentProtectedVerbatimTokens) {
        break;
      }
    }

    int cutEndGroup = protectedFirstGroupIdx - 1;
    if (cutEndGroup < 0) {
      if (isHardEmergency && groups.length >= 2) {
        // 硬应急兜底（>= 64k）：至少保留最后一个完整用户/助手轮次组原样不动。
        protectedFirstGroupIdx = groups.length - 1;
        cutEndGroup = groups.length - 2;
      } else {
        return (
          state: workingState,
          messages: workingMessages,
          block: null,
          startSeq: null,
          endSeq: null,
          usedFallback: false,
          summarizerThrew: false,
          freed: 0,
          sourceTokens: 0,
          status: 'tail-protected',
        );
      }
    }

    // 确认切出区间严格连续、不含摘要锚点或人格禁折消息、且不越入尾部保护区。
    final int protectedStartIndex = groups[protectedFirstGroupIdx].startIndex;
    final int cutStartIndex = groups.first.startIndex;
    int selectedEndGroup = cutEndGroup;
    while (selectedEndGroup >= 0) {
      final int candidateEnd = groups[selectedEndGroup].endIndex;
      bool hasNonRaw = false;
      for (int i = cutStartIndex; i <= candidateEnd; i++) {
        final AcpMessage m = workingMessages[i];
        if (isSummaryMessageId(m.id) ||
            config.nonCompressibleKinds.contains(m.kind)) {
          hasNonRaw = true;
          break;
        }
      }
      if (!hasNonRaw && candidateEnd < protectedStartIndex) {
        break;
      }
      selectedEndGroup -= 1;
    }
    if (selectedEndGroup < 0) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: null,
        endSeq: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
        sourceTokens: 0,
        status: 'tail-protected',
      );
    }

    // 按单块源原文上限（默认 16k tokens）从最早完整轮次起做有界切片，
    // 确保大积压历史能被拆成多个清晰、信息保真的一级块，单组超限时仍允许该单组独立成块。
    int chunkEndGroup = 0;
    if (maxTier1BlockSourceTokens > 0) {
      int chunkTokens = groups[0].tokens;
      while (chunkEndGroup + 1 <= selectedEndGroup &&
          chunkTokens + groups[chunkEndGroup + 1].tokens <=
              maxTier1BlockSourceTokens) {
        chunkEndGroup += 1;
        chunkTokens += groups[chunkEndGroup].tokens;
      }
    } else {
      chunkEndGroup = selectedEndGroup;
    }

    final Map<String, List<int>> extremes = buildToolPairExtremes(workingMessages);
    AcpRange cutRange = AcpRange(
      startIndex: cutStartIndex,
      endIndex: groups[chunkEndGroup].endIndex,
    );
    cutRange = adjustBoundariesForToolPairs(
      cutRange,
      workingMessages,
      extremes: extremes,
    );
    cutRange = adjustBoundariesForReasoningPairs(cutRange, workingMessages);

    if (cutRange.endIndex >= protectedStartIndex) {
      // 扩张后撞到尾部保护区：回退到前一组，仍装不下则放弃本次压缩以守住配对不变量。
      if (chunkEndGroup == 0) {
        return (
          state: workingState,
          messages: workingMessages,
          block: null,
          startSeq: null,
          endSeq: null,
          usedFallback: false,
          summarizerThrew: false,
          freed: 0,
          sourceTokens: 0,
          status: 'tail-protected',
        );
      }
      cutRange = AcpRange(
        startIndex: cutStartIndex,
        endIndex: groups[chunkEndGroup - 1].endIndex,
      );
      cutRange = adjustBoundariesForToolPairs(
        cutRange,
        workingMessages,
        extremes: extremes,
      );
      cutRange = adjustBoundariesForReasoningPairs(cutRange, workingMessages);
      if (cutRange.endIndex >= protectedStartIndex) {
        return (
          state: workingState,
          messages: workingMessages,
          block: null,
          startSeq: null,
          endSeq: null,
          usedFallback: false,
          summarizerThrew: false,
          freed: 0,
          sourceTokens: 0,
          status: 'tail-protected',
        );
      }
    }

    final List<AcpMessage> spanMessages = workingMessages.sublist(
      cutRange.startIndex,
      cutRange.endIndex + 1,
    );
    final ({int? startSeq, int? endSeq}) seqBounds = _seqBoundsOf(spanMessages);
    if (hasFullBackup != null &&
        seqBounds.startSeq != null &&
        seqBounds.endSeq != null &&
        !hasFullBackup(seqBounds.startSeq!, seqBounds.endSeq!)) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: seqBounds.startSeq,
        endSeq: seqBounds.endSeq,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
        sourceTokens: 0,
        status: 'backup-missing',
      );
    }

    final String? startRef = workingState.refs.refForRaw(spanMessages.first.id);
    final String? endRef = workingState.refs.refForRaw(spanMessages.last.id);
    if (startRef == null ||
        endRef == null ||
        startRef == kBlockedRef ||
        endRef == kBlockedRef) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: seqBounds.startSeq,
        endSeq: seqBounds.endSeq,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
        sourceTokens: 0,
        status: 'no-compressible-span',
      );
    }

    final int sourceTokens = _sumTokens(
      workingMessages,
      cutRange.startIndex,
      cutRange.endIndex,
      countTokens,
    );
    if (sourceTokens <= 1) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: seqBounds.startSeq,
        endSeq: seqBounds.endSeq,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
        sourceTokens: 0,
        status: 'refused:NO_NET_SHRINK',
      );
    }

    final int targetMaxTokens = math.max(
      1,
      math.min(sourceTokens - 1, math.min(math.max(120, sourceTokens ~/ 4), 800)),
    );

    final ({String? summary, bool usedFallback, bool summarizerThrew}) generated =
        await _generateSummary(
          AcpSummaryRequest(
            isTier2Merge: false,
            targetMessages: spanMessages,
            sourceBlocks: const <AcpBlock>[],
            startSeq: seqBounds.startSeq,
            endSeq: seqBounds.endSeq,
            sourceTokens: sourceTokens,
            targetMaxTokens: targetMaxTokens,
            systemPrompt: buildSovereignCompressPrompt(),
            userPrompt: _buildTier1SummaryPrompt(
              spanMessages,
              startSeq: seqBounds.startSeq,
              endSeq: seqBounds.endSeq,
              targetMaxTokens: targetMaxTokens,
            ),
          ),
          bypassSummarizer: bypassSummarizer,
          fallbackBuilder: () => buildDeterministicStructuredSummary(
            spanMessages,
            startSeq: seqBounds.startSeq,
            endSeq: seqBounds.endSeq,
            maxTokens: targetMaxTokens,
            countTokens: countTokens,
          ),
        );

    final String? summary = generated.summary;
    if (summary == null || summary.trim().isEmpty) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: seqBounds.startSeq,
        endSeq: seqBounds.endSeq,
        usedFallback: generated.usedFallback,
        summarizerThrew: generated.summarizerThrew,
        freed: 0,
        sourceTokens: 0,
        status: 'refused:SUMMARY_FAILED',
      );
    }

    final int preserveCount = workingMessages.length - protectedStartIndex;
    final AcpConfig applyCfg = AcpConfig(
      contextWindow: config.contextWindow,
      outputReserve: config.outputReserve,
      headroom: config.headroom,
      preserveRecentMessages: preserveCount,
      tier2Trigger: config.tier2Trigger,
      tier3Trigger: config.tier3Trigger,
      emergencyThresholdPct: config.emergencyThresholdPct,
      requireUsageSampleForPressure: config.requireUsageSampleForPressure,
      maxEstimateHoldRounds: config.maxEstimateHoldRounds,
      minPressureBenefitTokens: config.minPressureBenefitTokens,
      activeRawSoftLimitTokens: config.activeRawSoftLimitTokens,
      recentProtectedVerbatimTokens: config.recentProtectedVerbatimTokens,
      recentProtectedMinTurnGroups: config.recentProtectedMinTurnGroups,
      activeHardEmergencyTokens: config.activeHardEmergencyTokens,
      tier2BlockMergeThreshold: config.tier2BlockMergeThreshold,
      tier2BlockMergeCount: config.tier2BlockMergeCount,
      protectFirstUser: false,
      nonCompressibleKinds: config.nonCompressibleKinds,
    );

    final String topic = _deriveTopic(
      spanMessages,
      startSeq: seqBounds.startSeq,
      endSeq: seqBounds.endSeq,
    );

    final AcpApplyResult applied = applyCompression(
      AcpApplyInput(
        rawArgs: <String, Object?>{
          'startId': startRef,
          'endId': endRef,
          'topic': topic,
          'content': summary,
        },
        messages: workingMessages,
        state: workingState,
        config: applyCfg,
        countTokens: countTokens,
      ),
    );
    if (!applied.applied || applied.block == null) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        startSeq: seqBounds.startSeq,
        endSeq: seqBounds.endSeq,
        usedFallback: generated.usedFallback,
        summarizerThrew: generated.summarizerThrew,
        freed: 0,
        sourceTokens: 0,
        status: 'refused:${applied.refusalCode ?? 'FAILED_COMPRESS'}',
      );
    }

    final AcpBlock block = applied.block!;
    final List<AcpMessage> updatedMessages = _replaceAnchorEnvelope(
      applied.messages,
      block,
      seqStart: seqBounds.startSeq,
      seqEnd: seqBounds.endSeq,
    );
    final int summaryTokens = countTokens(block.summary);
    final int freed = math.max(0, block.compressedTokens - summaryTokens);

    return (
      state: applied.state,
      messages: updatedMessages,
      block: block,
      startSeq: seqBounds.startSeq,
      endSeq: seqBounds.endSeq,
      usedFallback: generated.usedFallback,
      summarizerThrew: generated.summarizerThrew,
      freed: freed,
      sourceTokens: block.compressedTokens,
      status: 'compressed',
    );
  }

  Future<({
    AcpState state,
    List<AcpMessage> messages,
    AcpBlock? block,
    bool usedFallback,
    bool summarizerThrew,
    int freed,
  })> _maybeMergeTier2({
    required List<AcpMessage> workingMessages,
    required AcpState workingState,
    bool bypassSummarizer = false,
  }) async {
    final List<({int index, AcpBlock block})> activeTier1 =
        <({int index, AcpBlock block})>[];
    for (int i = 0; i < workingMessages.length; i++) {
      final AcpMessage m = workingMessages[i];
      if (!isSummaryMessageId(m.id)) continue;
      final String blockId = m.id.substring('summary:'.length);
      final AcpBlock? block = blockById(workingState, blockId);
      if (block != null && block.active && !block.retired && block.tier == 1) {
        activeTier1.add((index: i, block: block));
      }
    }
    if (activeTier1.length < config.tier2BlockMergeThreshold) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
      );
    }

    final int mergeCount = math.min(
      config.tier2BlockMergeCount,
      activeTier1.length,
    );
    if (mergeCount < 2) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
      );
    }

    // 定位最早一组在可见流中严格相邻且全为 Tier-1 块的连续窗口，严禁夹带任何原文或高阶块。
    List<({int index, AcpBlock block})>? targets;
    for (int start = 0; start <= activeTier1.length - mergeCount; start++) {
      final List<({int index, AcpBlock block})> window = activeTier1.sublist(
        start,
        start + mergeCount,
      );
      if (window.last.index - window.first.index + 1 == mergeCount) {
        targets = window;
        break;
      }
    }
    if (targets == null) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
      );
    }

    final int firstIdx = targets.first.index;
    final int lastIdx = targets.last.index;
    final List<AcpBlock> sourceBlocks = <AcpBlock>[
      for (final ({int index, AcpBlock block}) item in targets) item.block,
    ];
    int sourceTokens = 0;
    for (int k = 0; k < sourceBlocks.length; k++) {
      final int anchorTok = countTokens(workingMessages[firstIdx + k].text);
      final int summaryTok = countTokens(sourceBlocks[k].summary);
      sourceTokens += anchorTok > summaryTok ? anchorTok : summaryTok;
    }
    if (sourceTokens <= 1) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: false,
        summarizerThrew: false,
        freed: 0,
      );
    }

    final ({int? startSeq, int? endSeq}) mergedSeqs = _seqBoundsOfBlocks(
      sourceBlocks,
    );
    final int targetMaxTokens = math.max(
      1,
      math.min(sourceTokens - 1, math.min(math.max(120, sourceTokens ~/ 2), 900)),
    );

    // Tier-2 归并严格只输入待合并子块（sourceBlocks）的 blockId、seqStart..seqEnd 与
    // 原始 summary 正文，targetMessages 强制置空，彻底杜绝跨区间原始对话串味。
    final ({String? summary, bool usedFallback, bool summarizerThrew}) generated =
        await _generateSummary(
          AcpSummaryRequest(
            isTier2Merge: true,
            targetMessages: const <AcpMessage>[],
            sourceBlocks: sourceBlocks,
            startSeq: mergedSeqs.startSeq,
            endSeq: mergedSeqs.endSeq,
            sourceTokens: sourceTokens,
            targetMaxTokens: targetMaxTokens,
            systemPrompt: '${buildSovereignCompressPrompt()}\n\n$kTier2DistillRules',
            userPrompt: _buildTier2SummaryPrompt(
              sourceBlocks,
              startSeq: mergedSeqs.startSeq,
              endSeq: mergedSeqs.endSeq,
              targetMaxTokens: targetMaxTokens,
            ),
          ),
          bypassSummarizer: bypassSummarizer,
          fallbackBuilder: () => buildDeterministicTier2Summary(
            sourceBlocks,
            startSeq: mergedSeqs.startSeq,
            endSeq: mergedSeqs.endSeq,
            maxTokens: targetMaxTokens,
            countTokens: countTokens,
          ),
        );

    final String? tier2Summary = generated.summary;
    if (tier2Summary == null || tier2Summary.trim().isEmpty) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: generated.usedFallback,
        summarizerThrew: generated.summarizerThrew,
        freed: 0,
      );
    }

    final int preserveAfterMerge = workingMessages.length - (lastIdx + 1);
    final AcpConfig mergeCfg = AcpConfig(
      contextWindow: config.contextWindow,
      outputReserve: config.outputReserve,
      headroom: config.headroom,
      preserveRecentMessages: preserveAfterMerge,
      tier2Trigger: config.tier2Trigger,
      tier3Trigger: config.tier3Trigger,
      emergencyThresholdPct: config.emergencyThresholdPct,
      requireUsageSampleForPressure: config.requireUsageSampleForPressure,
      maxEstimateHoldRounds: config.maxEstimateHoldRounds,
      minPressureBenefitTokens: config.minPressureBenefitTokens,
      activeRawSoftLimitTokens: config.activeRawSoftLimitTokens,
      recentProtectedVerbatimTokens: config.recentProtectedVerbatimTokens,
      recentProtectedMinTurnGroups: config.recentProtectedMinTurnGroups,
      activeHardEmergencyTokens: config.activeHardEmergencyTokens,
      tier2BlockMergeThreshold: config.tier2BlockMergeThreshold,
      tier2BlockMergeCount: config.tier2BlockMergeCount,
      protectFirstUser: false,
      nonCompressibleKinds: config.nonCompressibleKinds,
    );

    final String topic = mergedSeqs.startSeq != null && mergedSeqs.endSeq != null
        ? '阶段归并摘要（seq ${mergedSeqs.startSeq}..${mergedSeqs.endSeq}）'
        : '阶段归并摘要（${sourceBlocks.first.blockId}..${sourceBlocks.last.blockId}）';

    final AcpApplyResult merged = applyCompression(
      AcpApplyInput(
        rawArgs: <String, Object?>{
          'startId': sourceBlocks.first.blockId,
          'endId': sourceBlocks.last.blockId,
          'topic': topic,
          'content': tier2Summary,
        },
        messages: workingMessages,
        state: workingState,
        config: mergeCfg,
        countTokens: countTokens,
      ),
    );
    if (!merged.applied || merged.block == null) {
      return (
        state: workingState,
        messages: workingMessages,
        block: null,
        usedFallback: generated.usedFallback,
        summarizerThrew: generated.summarizerThrew,
        freed: 0,
      );
    }

    final AcpBlock tier2Block = merged.block!;
    final List<AcpMessage> updatedMessages = _replaceAnchorEnvelope(
      merged.messages,
      tier2Block,
      seqStart: mergedSeqs.startSeq,
      seqEnd: mergedSeqs.endSeq,
    );
    final int freed = math.max(
      0,
      tier2Block.compressedTokens - countTokens(tier2Block.summary),
    );
    return (
      state: merged.state,
      messages: updatedMessages,
      block: tier2Block,
      usedFallback: generated.usedFallback,
      summarizerThrew: generated.summarizerThrew,
      freed: freed,
    );
  }

  Future<({String? summary, bool usedFallback, bool summarizerThrew})>
  _generateSummary(
    AcpSummaryRequest request, {
    required String Function() fallbackBuilder,
    bool bypassSummarizer = false,
  }) async {
    bool threw = false;
    final AcpSummaryGenerator? fn = bypassSummarizer ? null : summarizer;
    if (fn != null) {
      try {
        final String? raw = await fn(request);
        if (raw != null) {
          final String cleaned = scrubLoneSurrogates(raw).trim();
          if (cleaned.isNotEmpty && countTokens(cleaned) < request.sourceTokens) {
            return (
              summary: _guardTier1Summary(request, cleaned),
              usedFallback: false,
              summarizerThrew: false,
            );
          }
          if (cleaned.isNotEmpty) {
            final String clamped = _clampToTokenBudget(
              cleaned,
              request.targetMaxTokens,
              countTokens,
            );
            if (clamped.isNotEmpty &&
                countTokens(clamped) < request.sourceTokens) {
              return (
                summary: _guardTier1Summary(request, clamped),
                usedFallback: false,
                summarizerThrew: false,
              );
            }
          }
        }
      } catch (_) {
        // 模型摘要失败或超时：转入确定性结构化降级兜底（若允许），并在本次 pass 熔断重复请求。
        threw = true;
      }
    }
    if (!allowDeterministicFallback) {
      return (summary: null, usedFallback: false, summarizerThrew: threw);
    }
    final String fallback = fallbackBuilder();
    if (fallback.isEmpty || countTokens(fallback) >= request.sourceTokens) {
      return (summary: null, usedFallback: true, summarizerThrew: threw);
    }
    return (
      summary: _guardTier1Summary(request, fallback),
      usedFallback: true,
      summarizerThrew: threw,
    );
  }

  String _guardTier1Summary(AcpSummaryRequest request, String candidate) {
    if (request.isTier2Merge) return candidate;
    return appendMissingUserAnchors(
      summary: candidate,
      sourceMessages: request.targetMessages,
      countTokens: countTokens,
      maxFinalTokens: request.sourceTokens,
    );
  }

  int _countActiveRawTokens(List<AcpMessage> messages) {
    int total = 0;
    for (final AcpMessage m in messages) {
      if (isSummaryMessageId(m.id)) continue;
      if (config.nonCompressibleKinds.contains(m.kind)) continue;
      total += countTokens(m.text);
    }
    return total;
  }

  int _countSummaryTokens(List<AcpMessage> messages) {
    int total = 0;
    for (final AcpMessage m in messages) {
      if (!isSummaryMessageId(m.id)) continue;
      total += countTokens(m.text);
    }
    return total;
  }

  static List<AcpMessage> _replaceAnchorEnvelope(
    List<AcpMessage> messages,
    AcpBlock block, {
    int? seqStart,
    int? seqEnd,
  }) {
    final String carrierId = summaryMessageId(block.blockId);
    final String envelope = renderCompressedBlockEnvelope(
      block,
      seqStart: seqStart,
      seqEnd: seqEnd,
    );
    return <AcpMessage>[
      for (final AcpMessage m in messages)
        m.id == carrierId ? m.copyWith(kind: AcpMessageKind.user, text: envelope) : m,
    ];
  }

  static ({int? startSeq, int? endSeq}) _seqBoundsOf(List<AcpMessage> msgs) {
    int? minSeq;
    int? maxSeq;
    for (final AcpMessage m in msgs) {
      final int? seq = m.ledgerSeq ?? _parseSeqFromId(m.id);
      if (seq == null) continue;
      if (minSeq == null || seq < minSeq) minSeq = seq;
      if (maxSeq == null || seq > maxSeq) maxSeq = seq;
    }
    return (startSeq: minSeq, endSeq: maxSeq);
  }

  static ({int? startSeq, int? endSeq}) _seqBoundsOfBlocks(
    List<AcpBlock> blocks,
  ) {
    int? minSeq;
    int? maxSeq;
    for (final AcpBlock b in blocks) {
      for (final String id in b.effectiveMessageIds) {
        final int? seq = _parseSeqFromId(id);
        if (seq == null) continue;
        if (minSeq == null || seq < minSeq) minSeq = seq;
        if (maxSeq == null || seq > maxSeq) maxSeq = seq;
      }
    }
    return (startSeq: minSeq, endSeq: maxSeq);
  }

  static int? _parseSeqFromId(String id) {
    if (!id.startsWith('entry:')) return null;
    return int.tryParse(id.substring('entry:'.length));
  }

  static String _stripRefPrefix(String text) {
    final Match? m = RegExp(
      r'^m\d{5,7}(?:\s+\d{2}:\d{2}:\d{2})?\s+',
    ).firstMatch(text);
    return m == null ? text : text.substring(m.end);
  }

  static String _deriveTopic(
    List<AcpMessage> messages, {
    int? startSeq,
    int? endSeq,
  }) {
    for (final AcpMessage m in messages) {
      if (m.kind != AcpMessageKind.user) continue;
      final String body = _stripRefPrefix(m.text)
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (body.isEmpty) continue;
      final String clipped = clampPrefix(body, 36);
      return clipped.length < body.length ? '$clipped…' : clipped;
    }
    if (startSeq != null && endSeq != null) {
      return '历史片段 seq $startSeq..$endSeq';
    }
    return '历史对话阶段摘要';
  }

  static String _buildTier1SummaryPrompt(
    List<AcpMessage> messages, {
    int? startSeq,
    int? endSeq,
    required int targetMaxTokens,
  }) {
    final StringBuffer out = StringBuffer()
      ..writeln(
        '请将以下历史对话区间'
        '${startSeq != null && endSeq != null ? '（seq $startSeq..$endSeq）' : ''}'
        '压缩为一份简体中文结构化工作摘要（目标不超过 $targetMaxTokens tokens）。',
      )
      ..writeln(
        '必须保留：人名、专名、文件路径、精确数字与日期、已做决策、工具执行结论、未结事项与起止 seq 坐标；不要编造内容。',
      )
      ..writeln();
    for (final AcpMessage m in messages) {
      final String body = _stripRefPrefix(m.text).trim();
      final String seqTag = m.ledgerSeq != null ? 'seq:${m.ledgerSeq}' : m.id;
      final String snippet = m.kind == AcpMessageKind.user
          ? _sampleHeadAndTail(
              body,
              maxChars: 3200,
              headChars: 1800,
              tailChars: 1200,
              separator: '\n...(中略)...\n',
            )
          : clampPrefix(body, 800);
      out.writeln('[$seqTag][${m.role}] $snippet');
    }
    return out.toString().trimRight();
  }

  /// 按 UTF-16 安全边界做头尾采样，避免超长用户消息尾部拍板指令被整段截断。
  static String _sampleHeadAndTail(
    String text, {
    required int maxChars,
    required int headChars,
    required int tailChars,
    required String separator,
  }) {
    final String cleaned = scrubLoneSurrogates(text);
    if (cleaned.length <= maxChars) return cleaned;
    final String head = clampPrefix(cleaned, headChars);
    final String tail = _clampSuffix(cleaned, tailChars);
    return '$head$separator$tail';
  }

  static String _clampSuffix(String cleaned, int maxLength) {
    if (cleaned.length <= maxLength) return cleaned;
    int start = cleaned.length - maxLength;
    if (start > 0 && start < cleaned.length) {
      final int code = cleaned.codeUnitAt(start);
      if (code >= 0xDC00 && code <= 0xDFFF) {
        start++;
      }
    }
    return cleaned.substring(start);
  }

  static String _buildTier2SummaryPrompt(
    List<AcpBlock> blocks, {
    int? startSeq,
    int? endSeq,
    required int targetMaxTokens,
  }) {
    final StringBuffer out = StringBuffer()
      ..writeln(
        '请将以下 ${blocks.length} 个连续一级摘要块'
        '${startSeq != null && endSeq != null ? '（覆盖 seq $startSeq..$endSeq）' : ''}'
        '归并升格为一份更紧凑的简体中文二级阶段摘要（目标不超过 $targetMaxTokens tokens）。',
      )
      ..writeln(
        '严格仅依据下方子块原始摘要正文归并，严禁混入区间外近期对话或外部推测；保留全部人名、专名、路径、数字、日期、决策、未结事项与各子块 seq 坐标。',
      )
      ..writeln();
    for (final AcpBlock b in blocks) {
      final ({int? startSeq, int? endSeq}) bounds = _seqBoundsOfBlocks(
        <AcpBlock>[b],
      );
      final String seqTag =
          (bounds.startSeq != null && bounds.endSeq != null)
              ? ' | seq ${bounds.startSeq}..${bounds.endSeq}'
              : '';
      final String topicText =
          (b.topic != null && b.topic!.trim().isNotEmpty)
              ? ' ${b.topic!.trim()}'
              : '';
      out.writeln('[${b.blockId}$seqTag]$topicText\n${b.summary}\n');
    }
    return out.toString().trimRight();
  }

  /// 确定性结构化一级摘要兜底：保留角色、起止 seq、硬事实与关键路径/数字。
  static String buildDeterministicStructuredSummary(
    List<AcpMessage> messages, {
    int? startSeq,
    int? endSeq,
    required int maxTokens,
    required TokenCounter countTokens,
  }) {
    if (messages.isEmpty || maxTokens <= 0) return '';
    final StringBuffer buf = StringBuffer();
    final String spanLabel =
        (startSeq != null && endSeq != null)
            ? 'seq $startSeq..$endSeq'
            : '${messages.length} 条消息';
    buf.writeln('区间摘要（$spanLabel，共 ${messages.length} 条）：');

    final RegExp keyFactRx = RegExp(
      r'必须|不要|禁止|决定|方案|确认|答应|承诺|约定|路径|文件|[A-Za-z]:\\|/[A-Za-z0-9_./-]+|\d{2,}',
    );
    final List<String> lines = <String>[];
    for (final AcpMessage m in messages) {
      final String raw = _stripRefPrefix(m.text)
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (raw.isEmpty) continue;
      final String roleLabel = switch (m.kind) {
        AcpMessageKind.user => '用户',
        AcpMessageKind.assistant => '助手',
        AcpMessageKind.toolCall => '工具调用',
        AcpMessageKind.toolResult => '工具结果',
        _ => m.role,
      };
      final String seqPart = m.ledgerSeq != null ? '#${m.ledgerSeq} ' : '';
      final bool isHighSignal =
          m.kind == AcpMessageKind.user || keyFactRx.hasMatch(raw);
      if (isHighSignal || lines.length < 6) {
        final String excerpt = m.kind == AcpMessageKind.user
            ? _sampleHeadAndTail(
                raw,
                maxChars: 200,
                headChars: 110,
                tailChars: 80,
                separator: ' ... ',
              )
            : clampPrefix(raw, 72);
        lines.add('- $seqPart[$roleLabel] $excerpt');
      }
      if (lines.length >= 16) break;
    }
    if (lines.isEmpty) {
      buf.write('历史对话已归档，可按需经 search_context 与 decompress 原样展开。');
    } else {
      for (final String line in lines) {
        buf.writeln(line);
      }
      buf.write('原文完整留存于 session_history，可按 seq 无损展开。');
    }
    return _clampToTokenBudget(buf.toString().trim(), maxTokens, countTokens);
  }

  /// 确定性二级阶段摘要归并兜底：整合多块要点并严格收敛 token 体积。
  static String buildDeterministicTier2Summary(
    List<AcpBlock> blocks, {
    int? startSeq,
    int? endSeq,
    required int maxTokens,
    required TokenCounter countTokens,
  }) {
    if (blocks.isEmpty || maxTokens <= 0) return '';
    final String spanLabel =
        (startSeq != null && endSeq != null)
            ? 'seq $startSeq..$endSeq'
            : '${blocks.first.blockId}..${blocks.last.blockId}';
    final StringBuffer buf = StringBuffer()
      ..writeln('二级阶段归并（合入 ${blocks.length} 块 | $spanLabel）：');
    final int perBlockChars = math.max(36, (maxTokens ~/ blocks.length) * 2);
    for (final AcpBlock b in blocks) {
      final String compact = b.summary.replaceAll(RegExp(r'\s+'), ' ').trim();
      final String title =
          (b.topic != null && b.topic!.trim().isNotEmpty)
              ? '${b.topic!.trim()}：'
              : '';
      buf.writeln('- ${b.blockId} $title${clampPrefix(compact, perBlockChars)}');
    }
    return _clampToTokenBudget(buf.toString().trim(), maxTokens, countTokens);
  }

  static String _clampToTokenBudget(
    String text,
    int maxTokens,
    TokenCounter countTokens,
  ) {
    final String cleaned = scrubLoneSurrogates(text).trim();
    if (cleaned.isEmpty || maxTokens <= 0) return '';
    if (countTokens(cleaned) <= maxTokens) return cleaned;
    int low = 0;
    int high = cleaned.length;
    while (low < high) {
      final int mid = (low + high + 1) >> 1;
      final String candidate = clampPrefix(cleaned, mid);
      if (countTokens(candidate) <= maxTokens) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return clampPrefix(cleaned, low).trimRight();
  }
}
