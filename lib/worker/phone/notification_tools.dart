/// 通知族（3 个工具，契约 `06` §6.3.3）。
///
/// ## 只读
///
/// 这一族**不 dismiss、不回复 action**（§6.3.3 末尾的硬约束）。撤回一条通知
/// 是拦截族 `drop` 规则的副作用，不是模型能随手调的动词：随手 dismiss 会让
/// 用户在通知栏里找不到本该看到的东西，而且没有任何痕迹说明是谁撤的。
///
/// 事实真源是 [PhoneNotificationHub]（Dart 侧），Kotlin 只上报。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'notification_hub.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构造通知三工具。
List<LocalTool> buildNotificationTools({
  required PhoneCarrier carrier,
  required PhoneNotificationHub hub,
}) {
  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.notificationList,
        family: PhoneToolFamilies.notification,
        description: '按时间倒序列出收到的通知。只读：不撤回、不回复。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'limit': param('integer', '返回条数，1-100，默认 20'),
          'cursor': param('string', '上一页返回的 nextCursor'),
          'since': param('string', 'ISO-8601 时间，只返回该时刻之后的通知'),
          'app': param('string', '只返回该包名的通知，最长 120 字符'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final String? app = ToolArgs.optString(args, 'app');
        if (app != null && app.length > 120) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'app 最长 120 字符',
          );
        }
        return carrierResult(
          await carrier.notificationList(
            limit: _limit(args, 20),
            cursor: ToolArgs.optString(args, 'cursor'),
            since: _iso(args, 'since'),
            app: app,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.notificationApps,
        family: PhoneToolFamilies.notification,
        description: '列出最近发过通知的应用，可选带条数与最近时间。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'since': param('string', 'ISO-8601 时间，只统计该时刻之后'),
          'includeStats': param('boolean', '是否带 count 与 lastAt，默认 false'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        return carrierResult(
          await carrier.notificationApps(
            since: _iso(args, 'since'),
            includeStats: ToolArgs.optBool(args, 'includeStats', false),
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.notificationStats,
        family: PhoneToolFamilies.notification,
        description: '按应用 / 小时 / 规则聚合通知条数。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'from': param('string', 'ISO-8601 起始时间'),
            'to': param('string', 'ISO-8601 结束时间，不早于 from'),
            'groupBy': <String, Object?>{
              'type': 'string',
              'description': '聚合维度，默认 app',
              'enum': <String>['app', 'hour', 'rule'],
            },
          },
          required: <String>['from', 'to'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final DateTime from = ToolArgs.needIso(args, 'from');
        final DateTime to = ToolArgs.needIso(args, 'to');
        if (to.isBefore(from)) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'to 不能早于 from',
          );
        }
        final String groupBy =
            ToolArgs.optEnum(
              args,
              'groupBy',
              <String>['app', 'hour', 'rule'],
              'app',
            ) ??
            'app';
        return carrierResult(
          await carrier.notificationStats(
            from: from.toUtc().toIso8601String(),
            to: to.toUtc().toIso8601String(),
            groupBy: groupBy,
          ),
        );
      },
    ),
  ];
}

int _limit(Map<String, Object?> args, int fallback) {
  final int? raw = ToolArgs.optInt(args, 'limit');
  if (raw == null) return fallback;
  if (raw < 1 || raw > 100) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'limit 必须在 1-100',
    );
  }
  return raw;
}

String? _iso(Map<String, Object?> args, String name) {
  final DateTime? at = ToolArgs.optIso(args, name);
  return at?.toUtc().toIso8601String();
}
