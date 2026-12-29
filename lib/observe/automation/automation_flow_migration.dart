/// 旧提醒与旧事件规则到版本化多步流程的一次性转换。
///
/// 转换只登记定义，不接管调度：新流程的已生效版本仍为 0，原提醒与旧事件规则
/// 继续由既有调度器处理。核对触发源后由界面调用 [LegacyFlowMigration.activate]
/// 才交给新执行器，避免两份同时执行。
library;

import 'dart:convert';

import 'automation_flow.dart';
import 'automation_flow_store.dart';
import 'automation_rule_store.dart';

const String kLegacyRuleSourcePrefix = 'rule:';
const String kLegacyScheduleSourcePrefix = 'schedule:';

/// 转换前的本机固定提醒。只带调度需要的字段，避免观察层依赖界面模型。
class LegacyTimedReminder {
  const LegacyTimedReminder({
    required this.id,
    required this.title,
    required this.message,
    required this.minuteOfDay,
    required this.weekdays,
    required this.enabled,
  });

  final String id;
  final String title;
  final String message;
  final int minuteOfDay;
  final List<int> weekdays;
  final bool enabled;
}

/// 一次导入的结果。三个列表都放稳定标识，便于界面按条展示。
class LegacyFlowImportResult {
  const LegacyFlowImportResult({
    this.created = const <String>[],
    this.alreadyImported = const <String>[],
    this.skipped = const <String>[],
  });

  final List<String> created;
  final List<String> alreadyImported;
  final List<String> skipped;

  bool get changed => created.isNotEmpty;

  LegacyFlowImportResult merge(LegacyFlowImportResult other) =>
      LegacyFlowImportResult(
        created: <String>[...created, ...other.created],
        alreadyImported: <String>[...alreadyImported, ...other.alreadyImported],
        skipped: <String>[...skipped, ...other.skipped],
      );
}

/// 旧事件规则转成单步流程。未知动作保留原资料，执行时停在待处理。
AutomationFlow? flowFromLegacyRule(
  AutomationRule rule, {
  required String nowIso,
}) {
  if (!AutomationFlowTriggerKinds.isEvent(rule.triggerKind)) return null;
  if (rule.ruleId.trim().isEmpty) return null;
  final AutomationFlowStep? action = _actionStepOf(rule);
  if (action == null) return null;
  final String endId = 'end_${action.stepId}';
  return AutomationFlow(
    flowId: 'legacy_${rule.ruleId}',
    revision: rule.revision < 1 ? 1 : rule.revision,
    name: rule.name.trim().isEmpty ? rule.ruleId : rule.name.trim(),
    enabled: rule.enabled,
    targetDevice: 'local',
    timeZone: 'local',
    trigger: AutomationFlowTrigger(
      kind: rule.triggerKind,
      filter: <String, Object?>{
        ...rule.triggerFilter,
        if (rule.window != null) 'window': rule.window!.toJson(),
        'cooldownSeconds': rule.cooldownSeconds,
      },
    ),
    variables: <String, String>{
      'legacy.sourceId': kLegacyRuleSourcePrefix + rule.ruleId,
      'legacy.rule': jsonEncode(rule.toJson()),
    },
    startStepId: action.stepId,
    maxLoops: 1,
    totalTimeoutSeconds: 600,
    resumeOnReboot: false,
    createdAt: rule.createdAt.isEmpty ? nowIso : rule.createdAt,
    updatedAt: rule.updatedAt.isEmpty ? nowIso : rule.updatedAt,
    origin: 'legacy_rule',
    legacySourceId: kLegacyRuleSourcePrefix + rule.ruleId,
    steps: List<AutomationFlowStep>.unmodifiable(<AutomationFlowStep>[
      action,
      AutomationFlowStep(
        stepId: endId,
        kind: AutomationFlowStepKinds.end,
        label: '结束',
        params: const <String, Object?>{'reason': 'legacy_done'},
      ),
    ]),
  );
}

/// 旧固定提醒转成本机时钟触发的通知流程。时间、星期与文案原样保留。
AutomationFlow? flowFromLegacySchedule(
  LegacyTimedReminder reminder, {
  required String nowIso,
}) {
  final String id = reminder.id.trim();
  if (id.isEmpty) return null;
  if (reminder.minuteOfDay < 0 ||
      reminder.minuteOfDay >= 24 * 60 ||
      reminder.weekdays.isEmpty) {
    return null;
  }
  final String title = reminder.title.trim().isEmpty
      ? '固定提醒'
      : reminder.title.trim();
  final List<int> days = reminder.weekdays.toSet().toList()..sort();
  return AutomationFlow(
    flowId: 'legacy_schedule_$id',
    revision: 1,
    name: title,
    enabled: reminder.enabled,
    targetDevice: 'local',
    timeZone: 'local',
    trigger: AutomationFlowTrigger(
      kind: AutomationFlowTriggerKinds.clock,
      minuteOfDay: reminder.minuteOfDay,
      weekdays: List<int>.unmodifiable(days),
    ),
    variables: <String, String>{
      'legacy.sourceId': kLegacyScheduleSourcePrefix + id,
    },
    startStepId: 'notify_legacy',
    maxLoops: 1,
    totalTimeoutSeconds: 600,
    resumeOnReboot: false,
    createdAt: nowIso,
    updatedAt: nowIso,
    origin: 'legacy_schedule',
    legacySourceId: kLegacyScheduleSourcePrefix + id,
    steps: <AutomationFlowStep>[
      AutomationFlowStep(
        stepId: 'notify_legacy',
        kind: AutomationFlowStepKinds.notify,
        label: title,
        params: <String, Object?>{
          'title': title,
          'body': reminder.message,
          'tag': 'legacy_schedule_$id',
        },
      ),
      const AutomationFlowStep(
        stepId: 'end_legacy',
        kind: AutomationFlowStepKinds.end,
        label: '结束',
        params: <String, Object?>{'reason': 'legacy_schedule_done'},
      ),
    ],
  );
}

/// 旧事件规则的动作转成单个步骤。认不出动作时返回 null，由调用方记为跳过，
/// 原规则留在旧存储里继续由旧引擎调度。
AutomationFlowStep? _actionStepOf(AutomationRule rule) {
  const String stepId = 'act';
  final Map<String, Object?> payload = rule.actionPayload;
  if (rule.trackKind == AutomationTrackKinds.smartWorker) {
    final String instruction = payload['instruction']?.toString().trim() ?? '';
    if (instruction.isEmpty) return null;
    return AutomationFlowStep(
      stepId: stepId,
      kind: AutomationFlowStepKinds.worker,
      label: '手机办事模型',
      params: <String, Object?>{'instruction': instruction},
    );
  }
  final String actionKind = switch (payload['actionKind']
      ?.toString()
      .trim()
      .toLowerCase()) {
    final String value when value.isNotEmpty => value,
    _ when payload['command'] != null => 'shell',
    _ when payload['packageName'] != null => 'open_app',
    _ => 'reminder',
  };
  switch (actionKind) {
    case 'shell':
      final String command = payload['command']?.toString().trim() ?? '';
      if (command.isEmpty) return null;
      return AutomationFlowStep(
        stepId: stepId,
        kind: AutomationFlowStepKinds.shell,
        label: '手机命令',
        params: <String, Object?>{
          'command': command,
          if (payload['timeoutMs'] != null) 'timeoutMs': payload['timeoutMs'],
        },
      );
    case 'open_app':
      final String package = payload['packageName']?.toString().trim() ?? '';
      if (package.isEmpty) return null;
      return AutomationFlowStep(
        stepId: stepId,
        kind: AutomationFlowStepKinds.openApp,
        label: '打开应用',
        params: <String, Object?>{
          'packageName': package,
          if (payload['activity'] != null) 'activity': payload['activity'],
          'background': payload['background'] == true,
        },
      );
    case 'reminder':
      return AutomationFlowStep(
        stepId: stepId,
        kind: AutomationFlowStepKinds.notify,
        label: '发本地提醒',
        params: <String, Object?>{
          'title':
              payload['reminderTitle']?.toString() ??
              payload['title']?.toString() ??
              rule.name,
          'body':
              payload['reminderBody']?.toString() ??
              payload['body']?.toString() ??
              '自动化规则「${rule.name}」已触发',
        },
      );
    default:
      return null;
  }
}

/// 旧数据的一次性导入与显式接管。
///
/// 导入只登记定义，不改变谁在调度。接管时先把已生效版本登记为当前修订，再由
/// 调用方停掉旧调度；取消旧闹钟失败就不要接管，两份同时执行比晚一会儿更糟。
class LegacyFlowMigration {
  const LegacyFlowMigration();

  Future<LegacyFlowImportResult> importAll({
    required AutomationFlowStore store,
    Iterable<AutomationRule> rules = const <AutomationRule>[],
    Iterable<LegacyTimedReminder> reminders = const <LegacyTimedReminder>[],
    required String nowIso,
  }) async {
    final List<String> created = <String>[];
    final List<String> alreadyImported = <String>[];
    final List<String> skipped = <String>[];
    for (final AutomationRule rule in rules) {
      final String sourceId = kLegacyRuleSourcePrefix + rule.ruleId;
      if (store.isLegacyImported(sourceId)) {
        alreadyImported.add(sourceId);
        continue;
      }
      final AutomationFlow? flow = flowFromLegacyRule(rule, nowIso: nowIso);
      if (flow == null) {
        skipped.add(sourceId);
        continue;
      }
      if (store.findFlow(flow.flowId) == null) {
        await store.saveFlow(flow);
      }
      await store.markLegacyImported(sourceId);
      created.add(flow.flowId);
    }
    for (final LegacyTimedReminder reminder in reminders) {
      final String sourceId = kLegacyScheduleSourcePrefix + reminder.id;
      if (store.isLegacyImported(sourceId)) {
        alreadyImported.add(sourceId);
        continue;
      }
      final AutomationFlow? flow = flowFromLegacySchedule(
        reminder,
        nowIso: nowIso,
      );
      if (flow == null) {
        skipped.add(sourceId);
        continue;
      }
      if (store.findFlow(flow.flowId) == null) {
        await store.saveFlow(flow);
      }
      await store.markLegacyImported(sourceId);
      created.add(flow.flowId);
    }
    return LegacyFlowImportResult(
      created: List<String>.unmodifiable(created),
      alreadyImported: List<String>.unmodifiable(alreadyImported),
      skipped: List<String>.unmodifiable(skipped),
    );
  }

  /// 接管一条已导入的流程：登记生效版本。
  Future<AutomationFlow> activate(
    AutomationFlowStore store,
    String flowId, {
    required String nowIso,
  }) async {
    final AutomationFlow? flow = store.findFlow(flowId);
    if (flow == null) {
      throw ArgumentError.value(flowId, 'flowId', '流程不存在');
    }
    final List<String> problems = flow.validate();
    if (problems.isNotEmpty) {
      throw StateError('流程还不能接管：${problems.first}');
    }
    final AutomationFlow ready = flow.enabled && flow.disabledAt == null
        ? flow
        : flow.copyWith(enabled: true, disabledAt: null, updatedAt: nowIso);
    final AutomationFlow saved = await store.saveFlow(ready);
    await store.markActive(saved.flowId, saved.revision);
    return saved;
  }
}
