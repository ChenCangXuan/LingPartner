/// 方案 A 单入口渐进式事件触发器网关 `automation_rule` 实现。
///
/// 由 `notification_rule_tools.dart` 挂入手机 Worker 的 `notification_rule` 族
/// （第 5 个工具，使手机侧工具精确为 42 个，不挤占日常提示词上下文）。
library;

import 'dart:math';

import '../../observe/automation/automation_rule_engine.dart';
import '../../observe/automation/automation_rule_store.dart';
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import 'phone_tool_support.dart';

/// 自动化规则总数上限。
const int kMaxAutomationRules = 100;

/// `automation_rule.action` 闭集。
const List<String> kAutomationRuleActions = <String>[
  'describe_triggers',
  'list',
  'upsert',
  'delete',
  'test',
];

/// 按需返回的全部 7 类事件源、时间窗、冷却防抖与双轨动作 Schema。
Map<String, Object?> buildAutomationTriggerCatalog() {
  return <String, Object?>{
    'channel': kAutomationEventsChannelName,
    'method': kAutomationEventMethodName,
    'storage': 'filesDir/user/automation_rules.json',
    'triggerSources': <Map<String, Object?>>[
      <String, Object?>{
        'category': 'bluetooth',
        'triggerKind': AutomationTriggerKinds.bluetooth,
        'label': '蓝牙设备连接/断开',
        'events': <String>['connected', 'disconnected'],
        'filterFields': <String>['event', 'deviceName', 'deviceNameContains', 'deviceAddress'],
      },
      <String, Object?>{
        'category': 'wifi',
        'triggerKind': AutomationTriggerKinds.wifi,
        'label': 'Wi-Fi 接入/离开',
        'events': <String>['connected', 'disconnected'],
        'filterFields': <String>['event', 'ssid', 'ssidContains'],
      },
      <String, Object?>{
        'category': 'charging_battery',
        'triggerKind': AutomationTriggerKinds.charging,
        'additionalTriggerKinds': <String>[AutomationTriggerKinds.battery],
        'label': '充断电与电量阈值',
        'events': <String>['connected', 'disconnected', 'changed'],
        'filterFields': <String>[
          'event',
          'charging',
          'batteryPctBelow',
          'batteryPctAbove',
        ],
      },
      <String, Object?>{
        'category': 'screen',
        'triggerKind': AutomationTriggerKinds.screen,
        'label': '亮屏解锁/息屏',
        'events': <String>['unlocked', 'off'],
        'filterFields': <String>['event'],
      },
      <String, Object?>{
        'category': 'audio',
        'triggerKind': AutomationTriggerKinds.audio,
        'label': '耳机/音频外设插拔',
        'events': <String>['connected', 'disconnected'],
        'filterFields': <String>['event', 'deviceName', 'deviceNameContains'],
      },
      <String, Object?>{
        'category': 'app_foreground',
        'triggerKind': AutomationTriggerKinds.appForeground,
        'label': '前台应用启动/退出',
        'events': <String>['entered', 'exited'],
        'filterFields': <String>['event', 'packageName'],
      },
      <String, Object?>{
        'category': 'notification_sms',
        'triggerKind': AutomationTriggerKinds.notification,
        'additionalTriggerKinds': <String>[AutomationTriggerKinds.sms],
        'label': '通知/短信关键词到达',
        'events': <String>['received'],
        'filterFields': <String>[
          'event',
          'packageName',
          'titleContains',
          'textContains',
          'keyword',
          'keywords',
        ],
      },
    ],
    'windowSchema': <String, Object?>{
      'startTime': 'HH:mm（24小时制，如 22:00；支持跨午夜）',
      'endTime': 'HH:mm（24小时制，如 07:00）',
      'daysOfWeek': '可选整数数组 1..7（1=周一..7=周日，留空表示每天）',
    },
    'cooldownSeconds': <String, Object?>{
      'type': 'integer',
      'min': 0,
      'max': 86400,
      'default': 60,
      'description': '同一规则两次触发之间的最小冷却防抖秒数',
    },
    'tracks': <String, Object?>{
      AutomationTrackKinds.fastShell: <String, Object?>{
        'description': '确定性快轨：零大模型延迟与 Token，直接执行本机动作',
        'actionKinds': <String, Object?>{
          'shell': <String, Object?>{
            'required': <String>['command'],
            'optional': <String>['timeoutMs'],
          },
          'open_app': <String, Object?>{
            'required': <String>['packageName'],
            'optional': <String>['activity', 'background'],
          },
          'reminder': <String, Object?>{
            'required': <String>['reminderTitle'],
            'optional': <String>['reminderBody'],
          },
        },
      },
      AutomationTrackKinds.smartWorker: <String, Object?>{
        'description': '智能慢轨：唤醒 PhoneWorker 执行自然语言指令',
        'required': <String>['instruction'],
        'optional': <String>['title'],
        'templateVariables': <String>[
          '{{triggerKind}}',
          '{{event}}',
          '{{deviceName}}',
          '{{deviceAddress}}',
          '{{ssid}}',
          '{{batteryPct}}',
          '{{packageName}}',
          '{{title}}',
          '{{text}}',
        ],
      },
    },
  };
}

/// 执行 `automation_rule` 工具调用。
Future<ToolResult> handleAutomationRuleAction(
  Map<String, Object?> args, {
  required AutomationRuleStore store,
  required AutomationRuleEngine engine,
  required Random random,
}) async {
  final String action = ToolArgs.needEnum(
    args,
    'action',
    kAutomationRuleActions,
  );
  switch (action) {
    case 'describe_triggers':
      return ToolResult.ok(buildAutomationTriggerCatalog());
    case 'list':
      return _handleList(args, store);
    case 'upsert':
      return _handleUpsert(args, store, random);
    case 'delete':
      return _handleDelete(args, store);
    case 'test':
      return _handleTest(args, store, engine);
    default:
      throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        '未知 action',
      );
  }
}

ToolResult _handleList(
  Map<String, Object?> args,
  AutomationRuleStore store,
) {
  final bool includeDisabled = ToolArgs.optBool(args, 'includeDisabled', true);
  final int limit = ToolArgs.optInt(args, 'limit') ?? 50;
  if (limit < 1 || limit > kMaxAutomationRules) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'limit 必须在 1-$kMaxAutomationRules',
    );
  }
  final List<AutomationRule> all = store.list();
  final Iterable<AutomationRule> filtered = includeDisabled
      ? all
      : all.where((AutomationRule r) => r.enabled);
  return ToolResult.ok(<String, Object?>{
    'rules': <Object?>[
      for (final AutomationRule rule in filtered.take(limit)) rule.toJson(),
    ],
    'total': all.length,
  });
}

Future<ToolResult> _handleUpsert(
  Map<String, Object?> args,
  AutomationRuleStore store,
  Random random,
) async {
  final Map<String, Object?> ruleArgs =
      ToolArgs.optMap(args, 'rule') ?? args;
  final String? explicitId = ToolArgs.optString(ruleArgs, 'ruleId') ??
      ToolArgs.optString(args, 'ruleId');
  if (explicitId != null && !explicitId.startsWith('rule_')) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'ruleId 必须以前缀 rule_ 开头',
    );
  }
  final AutomationRule? existing =
      explicitId == null ? null : store.findById(explicitId);
  if (existing == null && store.list().length >= kMaxAutomationRules) {
    return const ToolResult.fail(
      '${PhoneToolCodes.ruleCapacity}:$kMaxAutomationRules',
    );
  }

  final String name = ToolArgs.optString(ruleArgs, 'name') ??
      existing?.name ??
      ToolArgs.needString(ruleArgs, 'name');
  if (name.length > 80) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'name 最长 80 字符',
    );
  }
  final String triggerKind = ToolArgs.needEnum(
    ruleArgs,
    'triggerKind',
    AutomationTriggerKinds.all,
  );
  final Map<String, Object?> triggerFilter =
      ToolArgs.optMap(ruleArgs, 'triggerFilter') ?? const <String, Object?>{};

  final String rawTrack = ToolArgs.needString(ruleArgs, 'trackKind');
  final String? trackKind = AutomationTrackKinds.normalize(rawTrack);
  if (trackKind == null) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'trackKind 必须是 fast_shell（或 fast）/ smart_worker（或 smart）',
    );
  }
  final Map<String, Object?> actionPayload =
      ToolArgs.optMap(ruleArgs, 'actionPayload') ?? const <String, Object?>{};
  _validateActionPayload(trackKind, actionPayload);

  final int cooldownSeconds =
      ToolArgs.optInt(ruleArgs, 'cooldownSeconds') ??
      existing?.cooldownSeconds ??
      60;
  if (cooldownSeconds < 0 || cooldownSeconds > 86400) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'cooldownSeconds 必须在 0-86400',
    );
  }

  AutomationTimeWindow? window;
  if (ruleArgs.containsKey('window') && ruleArgs['window'] != null) {
    window = AutomationTimeWindow.fromJson(ruleArgs['window']);
    if (window == null) {
      throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        'window 格式错误，需要 {startTime: "HH:mm", endTime: "HH:mm", daysOfWeek?: [1..7]}',
      );
    }
  } else if (existing != null && !ruleArgs.containsKey('window')) {
    window = existing.window;
  }

  final bool enabled = ToolArgs.optBool(
    ruleArgs,
    'enabled',
    existing?.enabled ?? true,
  );
  final String nowIso = _formatLocalIso(DateTime.now());
  final String ruleId = explicitId ?? 'rule_${_hex(random, 8)}';
  final int revision = existing == null ? 1 : existing.revision + 1;
  final AutomationRule saved = await store.upsert(
    AutomationRule(
      ruleId: ruleId,
      name: name,
      enabled: enabled,
      triggerKind: triggerKind,
      triggerFilter: triggerFilter,
      window: window,
      cooldownSeconds: cooldownSeconds,
      trackKind: trackKind,
      actionPayload: actionPayload,
      revision: revision,
      createdAt: existing?.createdAt ?? nowIso,
      updatedAt: nowIso,
      lastFiredAt: existing?.lastFiredAt,
      fireCount: existing?.fireCount ?? 0,
    ),
  );
  return ToolResult.ok(<String, Object?>{
    'created': existing == null,
    'rule': saved.toJson(),
  });
}

Future<ToolResult> _handleDelete(
  Map<String, Object?> args,
  AutomationRuleStore store,
) async {
  final String ruleId = ToolArgs.needString(args, 'ruleId');
  if (!ruleId.startsWith('rule_')) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'ruleId 必须以前缀 rule_ 开头',
    );
  }
  final AutomationRule? existing = store.findById(ruleId);
  if (existing == null) {
    throw ArgumentErrorLite(ToolErrorCodes.notFound, ruleId);
  }
  final int? expectedRev = ToolArgs.optInt(args, 'expectedRevision');
  if (expectedRev != null && existing.revision != expectedRev) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'revision_mismatch:当前 ${existing.revision}',
    );
  }
  await store.delete(ruleId);
  return ToolResult.ok(<String, Object?>{'ruleId': ruleId, 'deleted': true});
}

ToolResult _handleTest(
  Map<String, Object?> args,
  AutomationRuleStore store,
  AutomationRuleEngine engine,
) {
  final Map<String, Object?>? sampleEvent = ToolArgs.optMap(args, 'sampleEvent');
  if (sampleEvent == null || sampleEvent.isEmpty) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.missingArgument,
      'sampleEvent 必填',
    );
  }
  final String? ruleId = ToolArgs.optString(args, 'ruleId');
  if (ruleId != null && store.findById(ruleId) == null) {
    throw ArgumentErrorLite(ToolErrorCodes.notFound, ruleId);
  }
  final AutomationNativeEvent event = AutomationNativeEvent.fromMap(sampleEvent);
  final List<AutomationRuleEvaluation> results = engine.dryRunEvaluate(
    event,
    ruleId: ruleId,
  );
  return ToolResult.ok(<String, Object?>{
    'dryRun': true,
    'event': event.toJson(),
    'evaluations': <Object?>[
      for (final AutomationRuleEvaluation item in results) item.toJson(),
    ],
    'matchedCount':
        results.where((AutomationRuleEvaluation item) => item.matched).length,
  });
}

void _validateActionPayload(
  String trackKind,
  Map<String, Object?> payload,
) {
  if (trackKind == AutomationTrackKinds.fastShell) {
    final String? command = ToolArgs.optString(payload, 'command');
    final String? pkg = ToolArgs.optString(payload, 'packageName');
    final String? reminderTitle =
        ToolArgs.optString(payload, 'reminderTitle') ??
        ToolArgs.optString(payload, 'title');
    if (command == null && pkg == null && reminderTitle == null) {
      throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        'fast_shell 轨的 actionPayload 至少需要 command / packageName / reminderTitle 之一',
      );
    }
    return;
  }
  final String? instruction = ToolArgs.optString(payload, 'instruction');
  if (instruction == null || instruction.isEmpty) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'smart_worker 轨的 actionPayload 必须包含 instruction',
    );
  }
}

String _hex(Random rng, int bytes) {
  final StringBuffer buffer = StringBuffer();
  for (int i = 0; i < bytes; i++) {
    buffer.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

String _formatLocalIso(DateTime dt) {
  final DateTime local = dt.toLocal();
  final Duration offset = local.timeZoneOffset;
  final String sign = offset.isNegative ? '-' : '+';
  final int absMinutes = offset.inMinutes.abs();
  final String offH = (absMinutes ~/ 60).toString().padLeft(2, '0');
  final String offM = (absMinutes % 60).toString().padLeft(2, '0');
  final String y = local.year.toString().padLeft(4, '0');
  final String m = local.month.toString().padLeft(2, '0');
  final String d = local.day.toString().padLeft(2, '0');
  final String hh = local.hour.toString().padLeft(2, '0');
  final String mm = local.minute.toString().padLeft(2, '0');
  final String ss = local.second.toString().padLeft(2, '0');
  return '$y-$m-${d}T$hh:$mm:$ss$sign$offH:$offM';
}
