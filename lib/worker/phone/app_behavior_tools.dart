/// App 行为与受控操控族（4 个工具，契约 `06` §6.3.8）。
///
/// - `app_usage_stats` / `app_foreground_stats` 来自 `UsageStatsManager`（载体 `UsageStatsReader`）；
/// - `app_open` 支持前台启动或通过 Shizuku + Android 14+ 虚拟桌面后台启动，
///   受金融支付硬黑名单与三档执行信任模式约束；
/// - `android_shell` 受金融/灾难性命令硬黑名单与三档执行信任模式约束：
///   全权托管静默直通，智能自动只读直通而写操作弹确认，严格确认逐笔经全局弹窗确认。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_execution_guard.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构造 App 行为与受控操控四工具。
List<LocalTool> buildAppBehaviorTools({
  required PhoneCarrier carrier,
  PhoneExecutionGuard? guard,
}) {
  final PhoneExecutionGuard effectiveGuard = guard ?? PhoneExecutionGuard();

  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.appUsageStats,
        family: PhoneToolFamilies.appBehavior,
        description: '按应用统计前台使用时长与启动次数，可按小时或天分桶。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'from': param('string', 'ISO-8601 起始时间'),
            'to': param('string', 'ISO-8601 结束时间，不早于 from'),
            'app': param('string', '只统计该包名，最长 120 字符'),
            'granularity': <String, Object?>{
              'type': 'string',
              'description': '分桶粒度，默认 day',
              'enum': <String>['hour', 'day'],
            },
            'limit': param('integer', '返回条数，1-100，默认 20'),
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
        final String? app = ToolArgs.optString(args, 'app');
        if (app != null && app.length > 120) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'app 最长 120 字符',
          );
        }
        return carrierResult(
          await carrier.appUsageStats(
            from: from.toUtc().toIso8601String(),
            to: to.toUtc().toIso8601String(),
            app: app,
            granularity:
                ToolArgs.optEnum(
                  args,
                  'granularity',
                  <String>['hour', 'day'],
                  'day',
                ) ??
                'day',
            limit: _limit(args, 20),
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.appForegroundStats,
        family: PhoneToolFamilies.appBehavior,
        description: '按应用统计前台时长，可选返回逐次使用会话（起止时间）。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'from': param('string', 'ISO-8601 起始时间'),
            'to': param('string', 'ISO-8601 结束时间，不早于 from'),
            'includeSessions': param('boolean', '是否返回逐次会话，默认 false'),
            'limit': param('integer', '返回条数，1-100，默认 20'),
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
        return carrierResult(
          await carrier.appForegroundStats(
            from: from.toUtc().toIso8601String(),
            to: to.toUtc().toIso8601String(),
            includeSessions: ToolArgs.optBool(args, 'includeSessions', false),
            limit: _limit(args, 20),
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.appOpen,
        family: PhoneToolFamilies.appBehavior,
        description:
            '按包名打开本机应用；background 为 true 时要求 Shizuku 授权与 Android 14+ 后台虚拟桌面，受金融黑名单与三档执行信任模式保护。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'packageName': param('string', '目标应用包名，最长 120 字符'),
            'activity': param('string', '可选目标 Activity 类名，最长 180 字符'),
            'background': param(
              'boolean',
              '是否在 Android 14+ 后台虚拟桌面中启动，默认 false',
            ),
          },
          required: <String>['packageName'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String packageName = ToolArgs.needString(args, 'packageName').trim();
        if (packageName.length > 120) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'packageName 最长 120 字符',
          );
        }
        final String? activity = ToolArgs.optString(args, 'activity')?.trim();
        if (activity != null && activity.length > 180) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'activity 最长 180 字符',
          );
        }
        final bool background = ToolArgs.optBool(args, 'background', false);
        final PhoneGuardDecision decision = await effectiveGuard.checkAppOpen(
          packageName: packageName,
          background: background,
        );
        if (!decision.allowed) {
          return ToolResult.fail(decision.errorText);
        }
        return carrierResult(
          await carrier.appOpen(
            packageName: packageName,
            activity: activity,
            background: background,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.androidShell,
        family: PhoneToolFamilies.appBehavior,
        description:
            '通过 Shizuku 执行一条本机命令（受金融/高危硬黑名单与三档执行信任模式约束）。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'command': param('string', '待执行命令字符串，1-2000 字符'),
            'timeoutMs': param('integer', '超时毫秒数，1000-30000，默认 10000'),
          },
          required: <String>['command'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String command = ToolArgs.needString(args, 'command').trim();
        if (command.isEmpty || command.length > 2000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'command 必须在 1-2000 字符',
          );
        }
        final int timeoutMs = ToolArgs.optInt(args, 'timeoutMs') ?? 10000;
        if (timeoutMs < 1000 || timeoutMs > 30000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'timeoutMs 必须在 1000-30000',
          );
        }
        final PhoneGuardDecision decision = await effectiveGuard.checkAndroidShell(
          command: command,
          timeoutMs: timeoutMs,
        );
        if (!decision.allowed) {
          return ToolResult.fail(decision.errorText);
        }
        return carrierResult(
          await carrier.androidShell(
            command: command,
            timeoutMs: timeoutMs,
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
