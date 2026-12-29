import 'dart:async';
import 'dart:convert';

import 'package:uuid/uuid.dart';
import 'package:yaml/yaml.dart';

import '../../router/model_client.dart';
import 'automation_flow.dart';

class ScheduleDraftQuestion implements Exception {
  const ScheduleDraftQuestion(this.question);
  final String question;
}

/// A model can fill a small form. It cannot name an existing rule, schedule
/// it, supply step IDs, choose an app, or inject an executable action.
Future<AutomationFlow> draftNotification({
  required RouterModelClient model,
  required String request,
  required Future<String> Function(String path) load,
  required ModelCancellation cancellation,
  Duration timeout = const Duration(seconds: 30),
}) async {
  if (request.trim().isEmpty || request.length > 2000) {
    throw const FormatException();
  }
  final instructions = loadYaml(
    await load('assets/prompts_src/business/phone_schedule_draft.yaml'),
  );
  if (cancellation.isCancelled) throw const FormatException();
  final response = await model
      .complete(
        ModelRequest(
          messages: [
            ModelMessage.system(instructions['content'] as String),
            ModelMessage.user(request.trim()),
          ],
          maxTokens: 650,
          cancellation: cancellation,
        ),
      )
      .timeout(
        timeout,
        onTimeout: () {
          cancellation.cancel();
          throw TimeoutException('等待草稿超时');
        },
      );
  if (cancellation.isCancelled ||
      response.wantsTools ||
      response.interrupted ||
      response.finishReason != 'stop') {
    throw const FormatException();
  }
  final value = jsonDecode(response.content.trim());
  if (value is! Map<String, Object?>) throw const FormatException();
  String text(String key, int max) {
    final v = value[key];
    if (v is! String ||
        v.trim().isEmpty ||
        v.length > max ||
        v.contains(RegExp(r'[\x00-\x1f\x7f{}]'))) {
      throw const FormatException();
    }
    return v.trim();
  }

  if (value.length == 1 && value.containsKey('clarify')) {
    throw ScheduleDraftQuestion(text('clarify', 150));
  }
  int number(String key, int lo, int hi) {
    final v = value[key];
    if (v is! int || v < lo || v > hi) throw const FormatException();
    return v;
  }

  final days = value['weekdays'];
  if (value.length != 7 ||
      days is! List ||
      days.isEmpty ||
      days.length > 7 ||
      days.toSet().length != days.length ||
      days.any((v) => v is! int || v < 1 || v > 7)) {
    throw const FormatException();
  }
  final count = number('times', 1, 6);
  final gap = count == 1 ? number('interval', 0, 0) : number('interval', 1, 30);
  final now = DateTime.now().toIso8601String();
  final name = text('name', 48);
  final body = text('body', 300);
  return AutomationFlow(
    name: name,
    flowId: const Uuid().v4(),
    revision: 0,
    createdAt: now,
    updatedAt: now,
    targetDevice: 'local',
    timeZone: 'local',
    enabled: false,
    startStepId: 'notify',
    trigger: AutomationFlowTrigger(
      kind: AutomationFlowTriggerKinds.clock,
      minuteOfDay: number('hour', 0, 23) * 60 + number('minute', 0, 59),
      weekdays: days.cast<int>().toList()..sort(),
    ),
    totalTimeoutSeconds: count * gap * 60 + 120,
    maxLoops: count == 1 ? 1 : count - 1,
    steps: [
      AutomationFlowStep(
        stepId: 'notify',
        kind: AutomationFlowStepKinds.notify,
        label: '提醒我',
        params: {'title': name, 'body': body},
      ),
      if (count > 1) ...[
        AutomationFlowStep(
          stepId: 'delay',
          kind: AutomationFlowStepKinds.wait,
          label: '等待下一次提醒',
          params: {'seconds': gap * 60},
        ),
        const AutomationFlowStep(
          stepId: 'again',
          kind: AutomationFlowStepKinds.loop,
          label: '按次数重复',
          params: {'target': 'notify'},
        ),
      ],
      const AutomationFlowStep(
        stepId: 'end',
        kind: AutomationFlowStepKinds.end,
        label: '结束',
      ),
    ],
  );
}
