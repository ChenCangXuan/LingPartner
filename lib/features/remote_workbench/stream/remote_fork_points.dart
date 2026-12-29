/// 远控对话流的分支切点判定：只在电脑真正允许分支的轮末给出入口。
///
/// 规则与桌面端 `TurnTailNodeView` 一致：需要这一轮已正常结束、这条是本轮最后
/// 一段有正文的回复，且其后没有影响分支的可见内容。切点取 `turn/end` 序号。
library;

import 'package:dsh_client/dsh_client.dart';

/// 这条助手消息所在的轮次能不能分支：只有「本轮最后一段有正文的回复 + 轮已正常结束」
/// 才返回 `turn/end` 序号，其余一律 null。
int? remoteForkSeqFor(
  ChatTranscript transcript,
  AssistantChatItem item,
  TurnTrace? turn,
) {
  final int? seq = item.seq;
  if (item.streaming || seq == null || turn == null) return null;
  final int? endSeq = turn.endSeq;
  if (endSeq == null) return null;
  if (item.text.trim().isEmpty) return null;
  final int? point = forkPointAfterReply(transcript.eventsFrom(seq), seq);
  return point == endSeq ? endSeq : null;
}

/// 纯查询版「这条序号属于哪一轮」：不改任何游标，供预扫描用。
TurnTrace? remoteOwnerTurnOf(List<TurnTrace> turns, int seq) {
  for (final TurnTrace t in turns) {
    if (t.startSeq > seq) continue;
    final int? end = t.endSeq;
    if (end == null || seq <= end) return t;
  }
  return null;
}

/// 每轮最后一段有正文的回复的序号：只有它能作为分支入口，中间说明不给。
Map<int, int> remoteLastAssistantSeqOfTurn(
  List<ChatItem> items,
  List<TurnTrace> turns,
) {
  final Map<int, int> last = <int, int>{};
  for (final ChatItem item in items) {
    if (item is! AssistantChatItem) continue;
    final int? seq = item.seq;
    if (seq == null || item.text.trim().isEmpty) continue;
    final TurnTrace? owner = remoteOwnerTurnOf(turns, seq);
    if (owner == null) continue;
    last[owner.turn] = seq;
  }
  return last;
}
