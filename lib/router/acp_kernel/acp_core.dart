/// 压缩核入口：同步、应用、解压与一轮纯函数流水线（纯 Dart 零 IO）。
library;

import 'acp_types.dart';
import 'acp_pairs.dart';
import 'acp_boundaries.dart';
import 'acp_prune.dart';
import 'acp_render_refs.dart';
import 'acp_parse_args.dart';
import 'acp_recommend.dart';
import 'acp_decompress.dart';
import 'acp_prompts.dart';

/// 初始空工作态。计数器从 1 起，不读时钟。
AcpState createInitialState() => AcpState();

/// 分配下一个块号并推进计数器。
String allocateBlockId(AcpState state) {
  final id = 'b${state.nextBlockId.toString()}';
  state.nextBlockId = state.nextBlockId + 1;
  return id;
}

/// 查找块。
AcpBlock? blockById(AcpState state, String blockId) =>
    state.blocks.where((block) => block.blockId == blockId).cast<AcpBlock?>().firstOrNull;

/// 活跃块列表。
List<AcpBlock> activeBlocks(AcpState state) =>
    state.blocks.where((block) => block.active).toList();

/// 摘要锚点仍对应活跃块时，视为仍在线的可见表示。
bool isLiveCheckpointCarrier(AcpState state, AcpMessage message) {
  if (!message.id.startsWith('summary:')) return false;
  final blockId = message.id.substring('summary:'.length);
  return blockById(state, blockId)?.active == true;
}

/// 同步结果。
class AcpSyncResult {
  const AcpSyncResult({
    required this.state,
    required this.deactivated,
  });
  final AcpState state;
  final List<String> deactivated;
}

/// 同步可见消息与块状态：已退役块恒不活跃且不消费子块，已消费块转为非活跃，孤岛摘要不复活。
AcpSyncResult syncBlocks(List<AcpMessage> messages, AcpState state) {
  final copied = state.copy();
  final present = messages.map((m) => baseIdOf(m.id)).toSet();
  final consumed = <String>{};
  for (final block in copied.blocks) {
    if (block.retired) continue;
    for (final consumedId in block.directBlockIds) {
      consumed.add(consumedId);
    }
  }
  final deactivated = <String>[];
  for (final block in copied.blocks) {
    if (block.retired) {
      block.active = false;
      continue;
    }
    if (consumed.contains(block.blockId)) {
      block.active = false;
      continue;
    }
    if (block.expanded) {
      block.active = true;
      continue;
    }
    final stillPresent = block.effectiveMessageIds.any(present.contains) ||
        present.contains(summaryMessageId(block.blockId));
    if (!stillPresent) {
      block.active = false;
      deactivated.add(block.blockId);
    } else {
      block.active = true;
    }
  }
  final liveRefs = messages
      .map((message) => copied.refs.refForRaw(message.id))
      .whereType<String>()
      .toSet();
  copied.tokenSnapshot.removeWhere((ref, _) => !liveRefs.contains(ref));
  return AcpSyncResult(state: copied, deactivated: deactivated);
}

/// 应用压缩的输入。rawArgs 允许七形态中的任一种。
class AcpApplyInput {
  const AcpApplyInput({
    required this.rawArgs,
    required this.messages,
    required this.state,
    required this.config,
    required this.countTokens,
    this.extraProtectedIds = const <String>{},
    this.timestampMs,
  });

  final Object? rawArgs;
  final List<AcpMessage> messages;
  final AcpState state;
  final AcpConfig config;
  final TokenCounter countTokens;
  final Set<String> extraProtectedIds;
  final int? timestampMs;
}

/// 应用结果。拒绝时 refusalCode 非空且状态不变。
class AcpApplyResult {
  const AcpApplyResult({
    required this.messages,
    required this.state,
    required this.block,
    required this.refusalCode,
    required this.reason,
    required this.foldedIds,
  });

  final List<AcpMessage> messages;
  final AcpState state;
  final AcpBlock? block;
  final String? refusalCode;
  final String reason;
  final Set<String> foldedIds;

  bool get applied => refusalCode == null && block != null;
}

AcpApplyResult _refused(AcpApplyInput input, String code, String reason) =>
    AcpApplyResult(
      messages: input.messages,
      state: input.state,
      block: null,
      refusalCode: code,
      reason: reason,
      foldedIds: const <String>{},
    );

/// 一次压缩应用：解析 → 边界 → 禁折 → 完整性 → 覆盖 → 净收缩 → 落块。
AcpApplyResult applyCompression(AcpApplyInput input) {
  AcpParsedCompressInput parsed;
  try {
    parsed = parseCompressArgs(input.rawArgs);
  } on AcpRefusal catch (error) {
    return _refused(input, error.code, error.message);
  }
  if (parsed.content.trim().isEmpty) {
    return _refused(input, 'FAILED_COMPRESS', 'compress content is empty');
  }
  AcpResolvedRange resolved;
  try {
    resolved = resolveBoundariesWithMessages(
      startRef: parsed.startRef,
      endRef: parsed.endRef,
      messages: input.messages,
      state: input.state,
    );
    rejectProtectedCoverage(
      AcpRange(startIndex: resolved.startIndex, endIndex: resolved.endIndex),
      input.messages,
      input.config,
      extraProtectedIds: input.extraProtectedIds,
    );
  } on AcpRefusal catch (error) {
    return _refused(input, error.code, error.message);
  }
  var range = AcpRange(
    startIndex: resolved.startIndex,
    endIndex: resolved.endIndex,
    startRef: parsed.startRef,
    endRef: parsed.endRef,
  );
  final shared = buildProjectionShared(input.messages);
  range = adjustBoundariesForToolPairs(range, input.messages,
      extremes: shared.toolPairExtremes);
  range = adjustBoundariesForReasoningPairs(range, input.messages);
  try {
    rejectProtectedCoverage(range, input.messages, input.config,
        extraProtectedIds: input.extraProtectedIds);
  } on AcpRefusal catch (error) {
    return _refused(input, error.code, error.message);
  }
  final covered = coveredMessageIds(input.state);
  if (range.messageIdsRange(input.messages).any(covered.contains)) {
    return _refused(input, 'COVERAGE_REGRESSION',
        'range overlaps an already covered message');
  }
  final rangeIds = range.messageIdsRange(input.messages);
  final withdrawals = computeIntegrityWithdrawals(
    input.messages,
    rangeIds.toSet(),
    invisibleIds: <String>{
      for (final block in input.state.blocks)
        if (block.active) ...block.effectiveMessageIds,
    },
  );
  final selectedIds = rangeIds
      .where((id) => !withdrawals.withdrawn.contains(id))
      .toList();
  if (selectedIds.isEmpty) {
    return _refused(input, 'INTEGRITY_WITHDRAWN',
        'integrity gate withdrew every candidate');
  }
  final nestedBlockIds = <String>[];
  final directMessageIds = <String>[];
  final effectiveMessageIds = <String>[];
  var maxNestedTier = 0;
  var sourceTokens = 0;
  for (final message in input.messages) {
    if (!selectedIds.contains(message.id)) continue;
    if (isSummaryMessageId(message.id)) {
      final bId = message.id.substring('summary:'.length);
      final child = blockById(input.state, bId);
      if (child != null && child.active) {
        nestedBlockIds.add(bId);
        if (child.tier > maxNestedTier) maxNestedTier = child.tier;
        for (final effId in child.effectiveMessageIds) {
          if (!effectiveMessageIds.contains(effId)) {
            effectiveMessageIds.add(effId);
          }
        }
        final anchorTokens = input.countTokens(message.text);
        final summaryToks = input.countTokens(child.summary);
        sourceTokens += anchorTokens > summaryToks ? anchorTokens : summaryToks;
        continue;
      }
    }
    directMessageIds.add(message.id);
    if (!effectiveMessageIds.contains(message.id)) {
      effectiveMessageIds.add(message.id);
    }
    sourceTokens += input.countTokens(message.text);
  }
  final foldedIds = selectedIds.toSet();
  final summaryTokens = input.countTokens(parsed.content);
  if (summaryTokens >= sourceTokens) {
    return _refused(input, 'NO_NET_SHRINK',
        'summary is not strictly smaller than folded content');
  }
  final nextState = input.state.copy();
  final blockId = allocateBlockId(nextState);
  final block = AcpBlock(
    blockId: blockId,
    tier: nestedBlockIds.isEmpty ? 1 : maxNestedTier + 1,
    summary: parsed.content,
    topic: parsed.topic.isEmpty ? null : parsed.topic,
    directMessageIds: directMessageIds,
    effectiveMessageIds: effectiveMessageIds,
    directBlockIds: nestedBlockIds,
    compressedTokens: sourceTokens,
  );
  final keptMessages = <AcpMessage>[];
  var anchorInserted = false;
  for (var i = 0; i < input.messages.length; i++) {
    final message = input.messages[i];
    final keptInTurn = !foldedIds.contains(message.id) ||
        withdrawals.withdrawn.contains(message.id);
    if (keptInTurn) {
      keptMessages.add(message);
      continue;
    }
    if (!anchorInserted) {
      keptMessages.add(AcpMessage(
        id: summaryMessageId(blockId),
        kind: AcpMessageKind.user,
        text: '$kSummaryHeader $blockId',
      ));
      anchorInserted = true;
    }
  }
  final foldState = nextState.copy();
  for (final b in foldState.blocks) {
    if (nestedBlockIds.contains(b.blockId)) {
      b.active = false;
    }
  }
  foldState.tokenSnapshot.removeWhere((ref, _) {
    final rawId = foldState.refs.rawForRef(ref);
    return rawId != null && foldedIds.contains(rawId);
  });
  foldState.blocks.add(block);
  final rendered = renderVisibleRefs(
    messages: keptMessages,
    state: foldState,
    countTokens: input.countTokens,
  );
  return AcpApplyResult(
    messages: rendered.messages,
    state: rendered.state,
    block: block,
    refusalCode: null,
    reason: 'applied',
    foldedIds: foldedIds,
  );
}

/// 从输入区间得到实际消息身份集合。
extension AcpRangeMessageIds on AcpRange {
  List<String> messageIdsRange(List<AcpMessage> messages) {
    final ids = <String>[];
    for (var i = startIndex; i <= endIndex && i < messages.length; i++) {
      ids.add(messages[i].id);
    }
    return ids;
  }
}

/// 只读解压：返回原文预览，不修改工作态。
AcpRestoredContent? decompressBlock(
  AcpState state,
  Object? blockArg, {
  List<AcpMessage> originals = const <AcpMessage>[],
}) {
  final blockId = parseBlockIdArg(blockArg);
  if (blockId == null) return null;
  return collectBlockContent(state, blockId, originals: originals);
}

/// 一轮纯函数流水线：同步、渲染、推荐、轻推判定。
class AcpTurnResult {
  const AcpTurnResult({
    required this.messages,
    required this.state,
    required this.units,
    required this.nudge,
    required this.deactivated,
  });
  final List<AcpMessage> messages;
  final AcpState state;
  final List<AcpRecommendedUnit> units;
  final AcpNudgeDecision nudge;
  final List<String> deactivated;
}

AcpTurnResult runAcpTurn({
  required List<AcpMessage> messages,
  required AcpState state,
  required AcpConfig config,
  required AcpUsage usage,
  required TokenCounter countTokens,
  Set<String> extraProtectedIds = const <String>{},
}) {
  final synced = syncBlocks(messages, state);
  final rendered = renderVisibleRefs(
    messages: synced.state.blocks.isEmpty ? messages : messages,
    state: synced.state,
    countTokens: countTokens,
  );
  final units = screenRecommendedUnits(
    messages: rendered.messages,
    state: rendered.state,
    config: config,
    countTokens: countTokens,
    extraProtectedIds: extraProtectedIds,
  );
  var used = 0;
  for (final message in rendered.messages) {
    used += countTokens(message.text);
  }
  final benefit = units.fold<int>(0, (sum, unit) => sum + unit.tokens);
  return AcpTurnResult(
    messages: rendered.messages,
    state: rendered.state,
    units: units,
    nudge: decideNudge(
      usedTokens: used,
      config: config,
      usage: usage,
      benefitTokens: benefit,
    ),
    deactivated: synced.deactivated,
  );
}

/// 覆盖一致性断言：新块之间不得重复覆盖同一消息。
bool hasCoverageConflict(AcpState state) {
  final seen = <String>{};
  for (final block in state.blocks) {
    if (!block.active) continue;
    for (final id in block.effectiveMessageIds) {
      if (!seen.add(id)) return true;
    }
  }
  return false;
}

/// 合并块覆盖：保留原有 coverage，新块只登记尚未被覆盖的身份。
AcpState mergeBlockCoverage(
  AcpState state,
  String newBlockId,
  Iterable<String> messageIds,
) {
  final next = state.copy();
  final block = blockById(next, newBlockId);
  if (block == null) return next;
  final existing = <String>{};
  for (final active in next.blocks) {
    if (active.blockId == newBlockId || !active.active) continue;
    existing.addAll(active.effectiveMessageIds);
  }
  for (final id in messageIds) {
    if (!existing.contains(id) && !block.effectiveMessageIds.contains(id)) {
      block.effectiveMessageIds.add(id);
    }
  }
  return next;
}

/// 呈现给上层的提示词，单一真源来自 acp_prompts。
String buildPromptForTurn(AcpConfig config) =>
    withDisclaimer('${buildSovereignCompressPrompt()}\n${config.validate().join('\n')}');
