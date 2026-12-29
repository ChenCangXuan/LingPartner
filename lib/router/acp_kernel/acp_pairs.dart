/// 工具调用-结果与推理块-回复对的边界保护（纯 Dart 零 IO）。
library;

import 'acp_types.dart';

/// 按 toolCallId 聚合的全局最小/最大位置；同一 id 的重复消息一并覆盖。
Map<String, List<int>> buildToolPairExtremes(List<AcpMessage> messages) {
  final extremes = <String, List<int>>{};
  for (var i = 0; i < messages.length; i++) {
    final id = messages[i].toolCallId;
    if (id == null) continue;
    final current = extremes[id];
    if (current == null) {
      extremes[id] = <int>[i, i];
    } else {
      if (i < current[0]) current[0] = i;
      if (i > current[1]) current[1] = i;
    }
  }
  return extremes;
}

/// 把工具对拉进区间，反复到不动点；compression 自家的工具对不参与扩张。
AcpRange adjustBoundariesForToolPairs(
  AcpRange range,
  List<AcpMessage> messages, {
  Map<String, List<int>>? extremes,
}) {
  final pairs = extremes ?? buildToolPairExtremes(messages);
  var start = range.startIndex;
  var end = range.endIndex;
  final settled = <String>{};
  var changed = true;
  while (changed && start <= end) {
    changed = false;
    for (var i = start; i <= end && i < messages.length; i++) {
      final message = messages[i];
      final callId = message.toolCallId;
      if (callId == null || settled.contains(callId)) continue;
      if (message.toolName == 'compress') continue;
      settled.add(callId);
      final pair = pairs[callId];
      if (pair == null) continue;
      if (pair[0] < start) { start = pair[0]; changed = true; }
      if (pair[1] > end) { end = pair[1]; changed = true; }
    }
  }
  return range.copyWith(startIndex: start, endIndex: end);
}

bool _isAssistantAct(AcpMessage message) {
  return message.kind == AcpMessageKind.assistant ||
      message.kind == AcpMessageKind.toolCall;
}

/// 把推理块与其后整段 assistant 动作、其前紧邻推理段一起纳入区间。
AcpRange adjustBoundariesForReasoningPairs(
  AcpRange range,
  List<AcpMessage> messages,
) {
  if (range.startIndex > range.endIndex) return range;
  var start = range.startIndex;
  var end = range.endIndex;
  for (var i = start; i <= end && i < messages.length; i++) {
    final message = messages[i];
    if (message.kind == AcpMessageKind.reasoning) {
      var j = i;
      while (j + 1 < messages.length &&
          messages[j + 1].kind == AcpMessageKind.reasoning) {
        j++;
      }
      if (j + 1 < messages.length &&
          messages[j + 1].kind == AcpMessageKind.assistant &&
          _isAssistantAct(messages[j + 1])) {
        var e = j + 1;
        while (e + 1 < messages.length && _isAssistantAct(messages[e + 1])) {
          e++;
        }
        if (e > end) end = e;
      }
    }
    if (_isAssistantAct(message)) {
      var k = i - 1;
      while (k >= 0 && _isAssistantAct(messages[k])) {
        k--;
      }
      var runStart = k + 1;
      while (runStart > 0 &&
          messages[runStart - 1].kind == AcpMessageKind.reasoning) {
        runStart--;
      }
      if (runStart < i && messages[runStart].kind == AcpMessageKind.reasoning &&
          runStart < start) {
        start = runStart;
      }
    }
  }
  return range.copyWith(startIndex: start, endIndex: end);
}

/// 由推理段、assistant 连发与配对工具结果构成的原子回合。
List<List<String>> computeTurnGroups(List<AcpMessage> messages) {
  final resultIdByCallId = <String, String>{};
  for (final message in messages) {
    if (message.kind == AcpMessageKind.toolResult &&
        message.toolCallId != null) {
      resultIdByCallId.putIfAbsent(message.toolCallId!, () => message.id);
    }
  }
  final grouped = <String>{};
  final groups = <List<String>>[];
  for (var i = 0; i < messages.length; i++) {
    final message = messages[i];
    if (grouped.contains(message.id)) continue;
    if (message.kind != AcpMessageKind.reasoning && !_isAssistantAct(message)) {
      continue;
    }
    var reasoningStart = i;
    if (message.kind == AcpMessageKind.reasoning) {
      while (reasoningStart > 0 &&
          messages[reasoningStart - 1].kind == AcpMessageKind.reasoning) {
        reasoningStart--;
      }
    } else {
      var s = i;
      while (s > 0 && _isAssistantAct(messages[s - 1])) {
        s--;
      }
      reasoningStart = s;
      while (reasoningStart > 0 &&
          messages[reasoningStart - 1].kind == AcpMessageKind.reasoning) {
        reasoningStart--;
      }
    }
    var burstStart = reasoningStart;
    while (burstStart < messages.length &&
        messages[burstStart].kind == AcpMessageKind.reasoning) {
      burstStart++;
    }
    if (burstStart >= messages.length || !_isAssistantAct(messages[burstStart])) {
      continue;
    }
    var burstEnd = burstStart;
    while (burstEnd + 1 < messages.length &&
        _isAssistantAct(messages[burstEnd + 1])) {
      burstEnd++;
    }
    final members = <String>{};
    for (var k = reasoningStart; k <= burstEnd; k++) {
      final member = messages[k];
      members.add(member.id);
      if (member.kind == AcpMessageKind.toolCall && member.toolCallId != null) {
        final resultId = resultIdByCallId[member.toolCallId!];
        if (resultId != null) members.add(resultId);
      }
    }
    for (final id in members) { grouped.add(id); }
    groups.add(members.toList());
  }
  return groups;
}

/// 完整性门：被撤回的消息必须留在可见流中。
class AcpIntegrityWithdrawals {
  const AcpIntegrityWithdrawals({
    required this.withdrawn,
    required this.splitTurnCount,
    required this.splitPairCount,
  });

  final Set<String> withdrawn;
  final int splitTurnCount;
  final int splitPairCount;
}

/// 推理被折而同回合调用保留、或工具对只折一半时，整组撤回。
AcpIntegrityWithdrawals computeIntegrityWithdrawals(
  List<AcpMessage> messages,
  Set<String> foldedIds, {
  Set<String> invisibleIds = const <String>{},
}) {
  final remaining = <String>{...foldedIds};
  final withdrawn = <String>{};
  final handledTurns = <int>{};
  final handledPairs = <String>{};
  final groups = computeTurnGroups(messages);
  final reasoningIds = messages
      .where((m) => m.kind == AcpMessageKind.reasoning)
      .map((m) => m.id)
      .toSet();
  final callIds = messages
      .where((m) => m.kind == AcpMessageKind.toolCall)
      .map((m) => m.id)
      .toSet();
  final callIdByMessageId = <String, String>{};
  final resultIdByCallId = <String, String>{};
  final callMessages = <AcpMessage>[];
  for (final message in messages) {
    if (message.kind == AcpMessageKind.toolCall) {
      callMessages.add(message);
      if (message.toolCallId != null) {
        callIdByMessageId[message.id] = message.toolCallId!;
      }
    }
    if (message.kind == AcpMessageKind.toolResult && message.toolCallId != null) {
      resultIdByCallId.putIfAbsent(message.toolCallId!, () => message.id);
    }
  }
  var changed = true;
  while (changed) {
    changed = false;
    for (var g = 0; g < groups.length; g++) {
      if (handledTurns.contains(g)) continue;
      final group = groups[g];
      final foldHasReasoning = group.any((id) =>
          remaining.contains(id) && reasoningIds.contains(id));
      if (!foldHasReasoning) continue;
      final keptHasCall = group.any((id) =>
          !remaining.contains(id) &&
          callIds.contains(id) &&
          !invisibleIds.contains(id));
      if (!keptHasCall) continue;
      handledTurns.add(g);
      for (final id in group) { remaining.remove(id); withdrawn.add(id); }
      changed = true;
    }
    for (final call in callMessages) {
      final callId = callIdByMessageId[call.id];
      if (callId == null || handledPairs.contains(callId)) continue;
      final resultId = resultIdByCallId[callId];
      if (resultId == null) continue;
      if (remaining.contains(call.id) == remaining.contains(resultId)) continue;
      handledPairs.add(callId);
      remaining.remove(call.id);
      remaining.remove(resultId);
      withdrawn.addAll(<String>[call.id, resultId]);
      changed = true;
    }
  }
  return AcpIntegrityWithdrawals(
    withdrawn: withdrawn,
    splitTurnCount: handledTurns.length,
    splitPairCount: handledPairs.length,
  );
}
