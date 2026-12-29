/// 主动关怀条目在一轮模型对话结束时的状态收口。
///
/// 只区分三件事：模型调气泡工具真发出了、模型写出可见正文等待外部投递确认、
/// 或者模型选择沉默/只发了系统通知（关闭候选，不计打扰）。
library;

import 'dart:convert';

import '../../observe/care/care_delivery_handoff.dart';
import '../event_batch.dart';
import '../router_loop.dart';
import 'runner_inputs_reader.dart';

class CareTurnSettler {
  const CareTurnSettler({
    required this.personaKey,
    required this.onToolBubbleDelivered,
  });

  final String personaKey;
  final void Function(String decisionId)? onToolBubbleDelivered;

  void settle({
    required List<AttentionItem> admitted,
    required Set<AttentionItem> repeats,
    required bool persistedVisibleReply,
    required int? replySeq,
    required TurnOutcome outcome,
    required RunnerInputsReader inputsReader,
  }) {
    final List<AttentionItem> suppressed = <AttentionItem>[
      for (final AttentionItem item in admitted)
        if (item.hasCareDecision && repeats.contains(item)) item,
    ];
    if (suppressed.isNotEmpty) {
      inputsReader.closeCareDecisions(suppressed, 'silence');
    }
    final List<AttentionItem> careItems = <AttentionItem>[
      for (final AttentionItem item in admitted)
        if (item.hasCareDecision && !repeats.contains(item)) item,
    ];
    if (careItems.isEmpty) return;

    final List<AttentionItem> remaining = <AttentionItem>[];
    for (final AttentionItem item in careItems) {
      if (_isToolBubbleDelivered(item, outcome)) {
        onToolBubbleDelivered?.call(item.careDecisionId!);
      } else {
        remaining.add(item);
      }
    }
    if (remaining.isEmpty) return;

    if (!persistedVisibleReply || replySeq == null) {
      inputsReader.closeCareDecisions(remaining, 'silence');
      return;
    }
    CareDeliveryHandoff.instance.registerForReply(
      replySeq: replySeq,
      personaKey: personaKey,
      items: <CarePendingHandoff>[
        for (final AttentionItem item in remaining)
          CarePendingHandoff(
            decisionId: item.careDecisionId!,
            replySeq: replySeq,
            personaKey: personaKey,
            occurrenceId: item.careOccurrenceId,
            planVersion: item.carePlanVersion,
          ),
      ],
    );
  }

  static bool _isToolBubbleDelivered(
    AttentionItem item,
    TurnOutcome outcome,
  ) {
    final String decisionId = item.careDecisionId!;
    final String? occurrence = item.careOccurrenceId?.trim();
    for (final ToolCallRecord call in outcome.toolCalls) {
      if (!call.result.ok ||
          call.name != 'outreach_send_bubble' ||
          call.result.payload == null) {
        continue;
      }
      final Map<String, Object?> payload = call.result.payload!;
      final String outcomeValue = (payload['outcome'] ?? '').toString().trim();
      if (outcomeValue != 'delivered' && outcomeValue != 'deduped') continue;
      if ((payload['surface'] ?? '').toString().trim() != 'overlay-bubble') {
        continue;
      }
      Object? args;
      try {
        args = jsonDecode(call.argumentsJson);
      } catch (_) {
        args = null;
      }
      if (args is! Map) {
        if (outcomeValue == 'delivered' &&
            (payload['sessionId'] == null ||
                (payload['sessionId'] as String).isEmpty)) {
          return true;
        }
        continue;
      }
      final String dedupe = (args['dedupeKey'] ?? '').toString().trim();
      final String occArg = (args['occurrenceId'] ?? '').toString().trim();
      final String taskArg = (args['taskId'] ?? '').toString().trim();
      final String normalizedTaskArg = taskArg.startsWith('task:')
          ? taskArg
          : (taskArg.isEmpty ? '' : 'task:$taskArg');
      final String normalizedOcc = occurrence == null
          ? ''
          : (occurrence.startsWith('task:') ? occurrence : 'task:$occurrence');
      if (dedupe == decisionId ||
          occArg == decisionId ||
          (occArg.isNotEmpty &&
              occurrence != null &&
              (occArg == occurrence || occArg == normalizedOcc)) ||
          (taskArg.isNotEmpty &&
              occurrence != null &&
              (taskArg == occurrence ||
                  normalizedTaskArg == normalizedOcc))) {
        return true;
      }
      if (dedupe.isEmpty &&
          occArg.isEmpty &&
          taskArg.isEmpty &&
          outcomeValue == 'delivered') {
        return true;
      }
    }
    return false;
  }
}
