/// 折叠、覆盖区间与孤儿清理（纯 Dart 零 IO）。
library;

import 'acp_types.dart';

const String kSummaryHeader = '## Compressed summary';

/// 摘要锚点消息的合成身份。
String summaryMessageId(String blockId) => 'summary:$blockId';

bool isSummaryMessageId(String id) => id.startsWith('summary:');

/// 子消息身份归一到基础身份。
String baseIdOf(String id) {
  final at = id.lastIndexOf('@');
  return at > 0 ? id.substring(0, at) : id;
}

/// 判定摘要锚点消息（兼容历史 system 锚点与现行 user 用户态信封锚点）。
bool isRenderedSummaryMessage(AcpMessage message) =>
    (message.kind == AcpMessageKind.user ||
        message.kind == AcpMessageKind.system) &&
    isSummaryMessageId(message.id);

/// 收集活跃块的覆盖身份。
Set<String> coveredMessageIds(AcpState state) {
  final covered = <String>{};
  for (final block in state.blocks) {
    if (!block.active) continue;
    covered.addAll(block.effectiveMessageIds);
  }
  return covered;
}

/// 按账本序号聚合覆盖区间，用于消息序号域的防复活判断。
List<AcpSeqInterval> coveredSeqIntervals(
  AcpState state,
  List<AcpMessage> messages,
) {
  final indexById = <String, int>{};
  for (var i = 0; i < messages.length; i++) {
    indexById[messages[i].id] = i;
  }
  final intervals = <AcpSeqInterval>[];
  for (final block in state.blocks) {
    if (!block.active) continue;
    final indices = block.effectiveMessageIds
        .map((id) => indexById[id])
        .whereType<int>()
        .toList()..sort();
    if (indices.isEmpty) continue;
    final firstSeq = messages[indices.first].ledgerSeq;
    final lastSeq = messages[indices.last].ledgerSeq;
    if (firstSeq != null && lastSeq != null) {
      intervals.add(AcpSeqInterval(firstSeq, lastSeq));
    }
  }
  return intervals;
}

/// 账本序号是否已被某个活跃块覆盖。
bool isCoveredBySeq(int seq, List<AcpSeqInterval> intervals) =>
    intervals.any((interval) => interval.contains(seq));

/// 折叠结果。
class AcpFoldResult {
  const AcpFoldResult({
    required this.messages,
    required this.state,
    required this.foldedIds,
    required this.reason,
  });

  final List<AcpMessage> messages;
  final AcpState state;
  final Set<String> foldedIds;
  final String reason;
}

/// 把一段消息替换为摘要锚点。工具对与推理完整性由调用方先行校验。
AcpFoldResult foldMessages({
  required List<AcpMessage> messages,
  required AcpState state,
  required int startIndex,
  required int endIndex,
  required String blockId,
}) {
  if (startIndex < 0 || endIndex >= messages.length || startIndex > endIndex) {
    throw AcpRefusal('FOLD_RANGE_INVALID', 'fold range is outside the message array');
  }
  final folded = <String>{};
  for (var i = startIndex; i <= endIndex; i++) {
    folded.add(messages[i].id);
  }
  final anchor = AcpMessage(
    id: summaryMessageId(blockId),
    kind: AcpMessageKind.user,
    text: '$kSummaryHeader $blockId',
  );
  final next = <AcpMessage>[];
  for (var i = 0; i < messages.length; i++) {
    if (i == startIndex) next.add(anchor);
    if (i < startIndex || i > endIndex) next.add(messages[i]);
  }
  final copiedState = state.copy();
  copiedState.tokenSnapshot.removeWhere((ref, _) =>
      folded.contains(copiedState.refs.rawForRef(ref) ?? ''));
  return AcpFoldResult(
    messages: next,
    state: copiedState,
    foldedIds: folded,
    reason: 'folded',
  );
}

/// 孤儿清理：找不到工具调用根、且三轮内无人认领的失败调用不改写中段。
List<AcpMessage> sweepOrphans(
  List<AcpMessage> messages, {
  required Set<String> failedCallIds,
  int quietTurns = 0,
}) {
  if (quietTurns < 3) return messages;
  final result = <AcpMessage>[];
  for (final message in messages) {
    if (message.kind == AcpMessageKind.toolCall &&
        failedCallIds.contains(message.toolCallId)) {
      continue;
    }
    result.add(message);
  }
  return result;
}

/// 冻结检查：区间未被块覆盖且在近期保护窗口外。
bool isFoldableRange(
  AcpRange range,
  List<AcpMessage> messages,
  AcpState state, {
  int preserveRecentMessages = 0,
}) {
  final covered = coveredMessageIds(state);
  for (var i = range.startIndex; i <= range.endIndex && i < messages.length; i++) {
    if (covered.contains(messages[i].id)) return false;
  }
  return range.endIndex < messages.length - preserveRecentMessages;
}
