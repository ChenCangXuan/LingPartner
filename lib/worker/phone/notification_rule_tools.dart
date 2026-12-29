/// 通知拦截族（4 个工具，契约 `06` §6.3.4）。
///
/// ## 规则的写者只有这四个工具
///
/// 规则由**模型**维护、由**程序**执行（`01` 对外接口表 `InterceptRuleStore` 的
/// 定位）。所以这里既是唯一写入口，也是唯一读入口——没有「另一个页面也能改规则」
/// 的第二条路径，改规则的行为因此永远留在这条工具调用链里（`00` §0.5 I7）。
///
/// ## 名字不带前缀的三个
///
/// `rule_list` / `rule_test` / `rule_delete` 是契约里的**保留名**（§6.3.4），
/// 不带 `notification_` 前缀。不要顺手统一成 `notification_rule_list`：
/// 名字集合要与契约逐项相等（§6.6.4 G-3），门禁脚本会逐字比对。
library;

import 'dart:math';

import '../../observe/automation/automation_rule_engine.dart';
import '../../observe/automation/automation_rule_store.dart';
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'automation_rule_tool.dart';
import 'intercept_rules.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 规则总数上限（§6.3.4）。
const int kMaxInterceptRules = 50;

/// 构造通知拦截与事件触发器五工具。
List<LocalTool> buildNotificationRuleTools({
  required InterceptRuleStore store,
  AutomationRuleStore? automationStore,
  AutomationRuleEngine? automationEngine,
  Random? random,
}) {
  final Random rng = random ?? Random.secure();
  final AutomationRuleStore effectiveAutomationStore =
      automationStore ?? InMemoryAutomationRuleStore();
  final AutomationRuleEngine effectiveAutomationEngine =
      automationEngine ??
      AutomationRuleEngine(store: effectiveAutomationStore);

  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.notificationRuleCreate,
        family: PhoneToolFamilies.notificationRule,
        description:
            '新建一条通知拦截规则。正则长度≤200、禁嵌套量词与回溯型分支、编译超过 50ms 拒绝。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'pattern': param('string', 'Dart 正则，1-200 字符，匹配「标题\\n正文」'),
            'action': <String, Object?>{
              'type': 'string',
              'description': '命中后的动作',
              'enum': <String>['fold', 'highlight', 'drop', 'allow'],
            },
            'appFilter': param('string', '只对该包名生效，最长 120 字符'),
            'priority': param('integer', '0-100，大的先判，默认 50'),
            'enabled': param('boolean', '是否启用，默认 true'),
            'source': <String, Object?>{
              'type': 'string',
              'description': '规则来源，模型新建缺省 regex；人写正则传 manual',
              'enum': <String>['regex', 'manual'],
            },
          },
          required: <String>['pattern', 'action'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String pattern = ToolArgs.needString(args, 'pattern');
        final RuleAction? action = RuleAction.tryParse(
          ToolArgs.needString(args, 'action'),
        );
        if (action == null) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'action 必须是 fold/highlight/drop/allow',
          );
        }
        final String? appFilter = ToolArgs.optString(args, 'appFilter');
        if (appFilter != null && appFilter.length > 120) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'appFilter 最长 120 字符',
          );
        }
        final int priority = ToolArgs.optInt(args, 'priority') ?? 50;
        if (priority < 0 || priority > 100) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'priority 必须在 0-100',
          );
        }
        final bool enabled = ToolArgs.optBool(args, 'enabled', true);
        // **来源是闭集，非法值直接拒绝**：静默回落会把「界面标错段」变成
        // 用户看不出来的静默错误——规则页按来源分段展示（08 §8.6.2）。
        final String source =
            ToolArgs.optString(args, 'source') ?? InterceptRule.sourceRegex;
        if (!InterceptRule.isKnownSource(source)) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'source 必须是 regex/manual',
          );
        }

        // 容量先判：满了两条都写不进去，先回 rule_capacity 比先编译更省事。
        final List<InterceptRule> existing = store.list();
        if (existing.length >= kMaxInterceptRules) {
          return ToolResult.fail(
            '${PhoneToolCodes.ruleCapacity}:$kMaxInterceptRules',
          );
        }

        final (RegExp?, String?) compiled = RegexGuard.compile(pattern);
        if (compiled.$1 == null) {
          return ToolResult.fail(
            '${PhoneToolCodes.regexRejected}:${compiled.$2}',
          );
        }

        final Stopwatch watch = Stopwatch()..start();
        compiled.$1!.hasMatch('');
        watch.stop();
        final double compiledMs =
            (watch.elapsedMicroseconds / 1000).clamp(0, 999999).toDouble();

        final String ruleId = 'rule_${_hex(rng, 8)}';
        final InterceptRule rule = InterceptRule(
          ruleId: ruleId,
          pattern: pattern,
          action: action,
          appFilter: appFilter,
          priority: priority,
          enabled: enabled,
          revision: 1,
          createdAt: DateTime.now().toUtc().toIso8601String(),
          compiledMs: compiledMs,
          source: source,
        );
        await store.save(rule);
        return ToolResult.ok(<String, Object?>{
          'ruleId': ruleId,
          'revision': 1,
          'compiledMs': compiledMs,
          'action': action.wire,
        });
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.ruleList,
        family: PhoneToolFamilies.notificationRule,
        description: '列出拦截规则，按 priority 降序。被自动停用的规则带 disabledReason。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'includeDisabled': param('boolean', '是否包含被停用的规则，默认 false'),
          'limit': param('integer', '返回条数，1-50，默认 20'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final bool includeDisabled = ToolArgs.optBool(
          args,
          'includeDisabled',
          false,
        );
        final int limit = ToolArgs.optInt(args, 'limit') ?? 20;
        if (limit < 1 || limit > 50) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'limit 必须在 1-50',
          );
        }
        final List<InterceptRule> all = store.list();
        final List<InterceptRule> filtered = includeDisabled
            ? all
            : all.where((InterceptRule rule) => rule.usable).toList(growable: false);
        return ToolResult.ok(<String, Object?>{
          'rules': <Object?>[
            for (final InterceptRule rule in filtered.take(limit)) rule.toJson(),
          ],
          'total': all.length,
        });
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.ruleTest,
        family: PhoneToolFamilies.notificationRule,
        description: '试跑一条规则（已存的或临时的）看它是否命中样例，返回捕获组与耗时。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'ruleId': param('string', '已存规则 ID，前缀 rule_；与 inlinePattern 二选一'),
          'inlinePattern': param('string', '临时正则，1-200 字符，不入库；与 ruleId 二选一'),
          'sample': param('string', '样例文本，1-2000 字符'),
          'samples': <String, Object?>{
            'type': 'array',
            'description': '多条样例，最多 20 条，每条 1-2000 字符；给了它就用它',
            'items': <String, Object?>{'type': 'string'},
          },
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final String? ruleId = ToolArgs.optString(args, 'ruleId');
        final String? inlinePattern = ToolArgs.optString(args, 'inlinePattern');
        if ((ruleId == null) == (inlinePattern == null)) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'ruleId 与 inlinePattern 必须且只能给一个',
          );
        }
        String pattern;
        if (ruleId != null) {
          if (!ruleId.startsWith('rule_')) {
            throw const ArgumentErrorLite(
              ToolErrorCodes.badArgument,
              'ruleId 必须以前缀 rule_ 开头',
            );
          }
          final InterceptRule? rule = store
              .list()
              .where((InterceptRule item) => item.ruleId == ruleId)
              .firstOrNull;
          if (rule == null) {
            throw ArgumentErrorLite(ToolErrorCodes.notFound, ruleId);
          }
          pattern = rule.pattern;
        } else {
          pattern = inlinePattern!;
        }

        final List<String> samples = _samples(args);
        final (RegExp?, String?) compiled = RegexGuard.compile(pattern);
        if (compiled.$1 == null) {
          return ToolResult.fail(
            '${PhoneToolCodes.regexRejected}:${compiled.$2}',
          );
        }
        final RegExp regex = compiled.$1!;
        final List<Object?> matches = <Object?>[];
        for (int i = 0; i < samples.length; i++) {
          final Stopwatch watch = Stopwatch()..start();
          final RegExpMatch? match = regex.firstMatch(samples[i]);
          watch.stop();
          matches.add(<String, Object?>{
            'sampleIndex': i,
            'matched': match != null,
            'captures': <Object?>[
              if (match != null)
                for (int g = 1; g < match.groupCount + 1; g++) match.group(g),
            ],
            'elapsedMs': watch.elapsedMicroseconds / 1000,
          });
        }
        return ToolResult.ok(<String, Object?>{'matches': matches});
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.ruleDelete,
        family: PhoneToolFamilies.notificationRule,
        description: '删除一条拦截规则。必须带 expectedRevision，版本不符即拒绝。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'ruleId': param('string', '规则 ID，前缀 rule_'),
            'expectedRevision': param('integer', '调用方看到的 revision，用于防并发覆盖'),
          },
          required: <String>['ruleId', 'expectedRevision'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String ruleId = ToolArgs.needString(args, 'ruleId');
        if (!ruleId.startsWith('rule_')) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'ruleId 必须以前缀 rule_ 开头',
          );
        }
        final int expected = ToolArgs.needInt(args, 'expectedRevision');
        final InterceptRule? rule = store
            .list()
            .where((InterceptRule item) => item.ruleId == ruleId)
            .firstOrNull;
        if (rule == null) {
          throw ArgumentErrorLite(ToolErrorCodes.notFound, ruleId);
        }
        if (rule.revision != expected) {
          throw ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'revision_mismatch:当前 ${rule.revision}',
          );
        }
        await store.remove(ruleId);
        return ToolResult.ok(<String, Object?>{'ruleId': ruleId, 'deleted': true});
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.automationRule,
        family: PhoneToolFamilies.notificationRule,
        description:
            '事件触发器网关（方案 A）：按需查询 7 类原生事件源 Schema，并管理/试跑蓝牙、Wi-Fi、充断电、亮息屏、耳机、前台应用与通知短信自动化规则（支持快轨直跑与智能慢轨）。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'action': <String, Object?>{
              'type': 'string',
              'description': '操作类型：先调 describe_triggers 按需获取全部触发源与双轨动作 Schema',
              'enum': kAutomationRuleActions,
            },
            'ruleId': param('string', '规则 ID（前缀 rule_），用于更新、删除或定向试跑'),
            'expectedRevision': param('integer', '删除时可选乐观锁版本号'),
            'includeDisabled': param('boolean', 'list 时是否包含停用规则，默认 true'),
            'limit': param('integer', 'list 返回条数，1-100，默认 50'),
            'name': param('string', '规则名称，1-80 字符（upsert 必填，也可放在 rule 对象内）'),
            'enabled': param('boolean', '是否启用，默认 true'),
            'triggerKind': <String, Object?>{
              'type': 'string',
              'description': '事件源类型',
              'enum': AutomationTriggerKinds.all,
            },
            'triggerFilter': <String, Object?>{
              'type': 'object',
              'description': '触发过滤条件（如 event/deviceName/ssid/batteryPctBelow/packageName/keyword）',
            },
            'window': <String, Object?>{
              'type': 'object',
              'description': '可选生效时间窗 {startTime, endTime, daysOfWeek?}',
            },
            'cooldownSeconds': param('integer', '冷却防抖秒数，0-86400，默认 60'),
            'trackKind': <String, Object?>{
              'type': 'string',
              'description': '执行轨道：fast_shell（快轨，零 Token）或 smart_worker（智能慢轨）',
              'enum': <String>['fast_shell', 'smart_worker', 'fast', 'smart'],
            },
            'actionPayload': <String, Object?>{
              'type': 'object',
              'description': '轨道动作参数（fast_shell 需 command/packageName/reminderTitle；smart_worker 需 instruction）',
            },
            'rule': <String, Object?>{
              'type': 'object',
              'description': '可选嵌套规则对象（upsert 时与顶层字段等效）',
            },
            'sampleEvent': <String, Object?>{
              'type': 'object',
              'description': 'test 试跑时的模拟原生事件对象',
            },
          },
          required: <String>['action'],
        ),
      ),
      handler: (Map<String, Object?> args) => handleAutomationRuleAction(
        args,
        store: effectiveAutomationStore,
        engine: effectiveAutomationEngine,
        random: rng,
      ),
    ),
  ];
}

List<String> _samples(Map<String, Object?> args) {
  final List<Object?>? raw = args['samples'] is List
      ? args['samples']! as List<Object?>
      : null;
  if (raw != null && raw.isNotEmpty) {
    if (raw.length > 20) {
      throw const ArgumentErrorLite(
        ToolErrorCodes.badArgument,
        'samples 最多 20 条',
      );
    }
    return <String>[
      for (final Object? item in raw)
        if (item is String && item.isNotEmpty && item.length <= 2000) item,
    ];
  }
  final String sample = ToolArgs.needString(args, 'sample');
  if (sample.length > 2000) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'sample 最长 2000 字符',
    );
  }
  return <String>[sample];
}

String _hex(Random rng, int bytes) {
  final StringBuffer buffer = StringBuffer();
  for (int i = 0; i < bytes; i++) {
    buffer.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}
