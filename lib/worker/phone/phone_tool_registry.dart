/// 手机 Worker 的工具注册表（契约 `06` §6.3、§6.6.2；`02` §2.6 的四层闸之一）。
///
/// 注：本批新增 `material` 族后运行时为 13 族 / 44 工具；契约 `06` §6.3 的计数
/// 与本文件同步维护（`material_save` / `note_attach_material` 见 §6.3.14）。
///
/// ## 这个文件是唯一装配点
///
/// `06` §6.6.2 要求「注册点物理分叉」：44 个工具只能从一处装进注册表。
/// 别处再 new 一次工具列表，就会出现「模型看到的 schema」与「实际能调的东西」
/// 两份，而两份一定会漂。所以各族的 `build*Tools()` 只在本文件被调用。
///
/// ## schema 在这里闭合
///
/// `06` §6.3.1 的 A 组通则要求每个工具的 inputSchema 带 `additionalProperties: false`
/// ——参数面是闭集，模型不能自造参数。各族的 `toolParams()` 不写这个键（它同时被
/// Router 侧工具复用，Router 的参数面按 `06` §6.2 是另一套口径），因此**在注册时
/// 统一补上**：一处补，44 个都补，不会漏。
///
/// ## 校验器与 Router 侧对称
///
/// `lib/router/tools/router_tools.dart::validateRouterRegistry` 断言 Router 侧
/// 九族的名字集合；本文件的 [validatePhoneRegistry] 断言手机侧 13 族 / 44 个。
/// 两边都返回稳定码列表而不是抛，门禁脚本与测试都能直接读。
library;

import 'dart:math';

import '../../observe/automation/automation_rule_engine.dart';
import '../../observe/automation/automation_rule_store.dart';
import '../../router/tool_api.dart';
import '../../services/file_library/material_intake.dart';
import '../local/agent_types.dart';
import '../local/local_tool.dart';
import 'app_behavior_tools.dart';
import 'app_config_tools.dart';
import 'compute_tools.dart';
import 'file_tools.dart';
import 'gallery_tools.dart';
import 'intercept_rules.dart';
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'mail_accounts.dart';
import 'mail_execution_ledger.dart';
import 'mail_tools.dart';
import 'material_tools.dart';
import 'notification_hub.dart';
import 'notification_rule_tools.dart';
import 'notification_tools.dart';
import 'phone_carrier.dart';
import 'phone_control_channel.dart';
import 'phone_execution_guard.dart';
import 'phone_tool_families.dart';
import 'screen_session.dart';
import 'screen_tools.dart';
import 'sms_tools.dart';
import 'time_tools.dart';

/// 手机工具注册表。
///
/// 与 `RouterToolRegistry` 的两点差别：
/// 1. 元素是 [LocalTool] 而不是 `RouterTool`——手机工具要带并行/串行、交互型、
///    终结型三种调度属性（`02` §2.6 的第四层闸靠 `terminatesTurn`）。
/// 2. 表里的 `spec.parameters` 已被 [closeSchema] 补上 `additionalProperties: false`。
class PhoneToolRegistry {
  PhoneToolRegistry(Iterable<LocalTool> tools)
    : _byName = <String, LocalTool>{
        for (final LocalTool tool in tools) tool.spec.name: tool,
      };

  final Map<String, LocalTool> _byName;

  /// 工具清单（按族序 + 名字排序，保证同一集合在任何构造顺序下输出相同）。
  List<ToolSpec> get specs {
    final List<ToolSpec> out = <ToolSpec>[
      for (final LocalTool tool in _byName.values) tool.spec,
    ]..sort((ToolSpec a, ToolSpec b) {
      final int byFamily = _familyOrder(a.family).compareTo(
        _familyOrder(b.family),
      );
      if (byFamily != 0) return byFamily;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  /// 工具本体（循环要用它拿 `terminatesTurn` / `executionMode`）。
  List<LocalTool> get tools {
    final List<ToolSpec> ordered = specs;
    return <LocalTool>[
      for (final ToolSpec spec in ordered)
        if (_byName[spec.name] != null) _byName[spec.name]!,
    ];
  }

  Set<String> get families =>
      <String>{for (final ToolSpec spec in specs) spec.family};

  int get length => _byName.length;

  bool contains(String name) => _byName.containsKey(name);

  LocalTool? tool(String name) => _byName[name];

  /// 调一个工具。未知名与未预期异常都折成稳定码，**不抛**（与 Router 侧同口径）。
  Future<ToolResult> invoke(
    String name,
    Map<String, Object?> arguments, {
    String toolCallId = 'registry',
  }) async {
    final LocalTool? tool = _byName[name];
    if (tool == null) return ToolResult.fail('unknown_tool:$name');
    try {
      return await tool.execute(toolCallId, arguments);
    } on Object catch (error) {
      return ToolResult.fail('tool_error:${error.runtimeType}');
    }
  }

  /// 给模型看的 function schema 列表。
  List<Map<String, Object?>> get modelSchemas => <Map<String, Object?>>[
    for (final ToolSpec spec in specs) spec.toJson(),
  ];

  static int _familyOrder(String family) {
    final int index = PhoneToolFamilies.all.indexOf(family);
    return index < 0 ? PhoneToolFamilies.all.length : index;
  }
}

/// 把参数面闭合（`06` §6.3.1 的 A 组通则）。
///
/// 只补 `additionalProperties: false`，其余原样：改别的就等于在这里重写 44 份 schema。
Map<String, Object?> closeSchema(Map<String, Object?> parameters) {
  if (parameters.isEmpty) {
    return const <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{},
      'additionalProperties': false,
    };
  }
  if (parameters['additionalProperties'] == false) return parameters;
  return <String, Object?>{...parameters, 'additionalProperties': false};
}

/// 装配 44 个工具。
///
/// 依赖按族传入：短信/相册/文件/资料与笔记/屏幕/App 行为要载体或服务，通知要内存事实库，
/// 拦截与触发器要规则存储，邮箱要账号存储与载体（附件字节从文件族拿）。
/// **没有任何一个族能自己 new 依赖**——那样注册点就不再是唯一装配点。
PhoneToolRegistry buildPhoneToolRegistry({
  required PhoneCarrier carrier,
  required InterceptRuleStore rules,
  required PhoneNotificationHub hub,
  required MailAccountStore accounts,
  AutomationRuleStore? automationRules,
  AutomationRuleEngine? automationEngine,
  PhoneControlChannel? controlChannel,
  PhoneExecutionGuard? executionGuard,
  MailService? mailService,
  MailRecipientGate? mailGate,
  MailExecutionStore? mailExecutionStore,
  AppConfigStore? config,
  ScreenSessionTracker? screenTracker,
  MailRateLimiter? mailLimiter,
  Random? random,
  BoundMaterialAttachments? materialAttachments,
  MaterialIntake? materialIntake,
  NoteMaterialLinker? materialLinker,
}) {
  final ScreenSessionTracker tracker = screenTracker ?? ScreenSessionTracker();
  final PhoneExecutionGuard guard = executionGuard ?? PhoneExecutionGuard();
  final List<LocalTool> raw = <LocalTool>[
    ...buildSmsTools(carrier: carrier),
    ...buildNotificationTools(carrier: carrier, hub: hub),
    ...buildNotificationRuleTools(
      store: rules,
      automationStore: automationRules,
      automationEngine: automationEngine,
      random: random,
    ),
    ...buildGalleryTools(carrier: carrier),
    ...buildFileTools(carrier: carrier),
    ...buildMaterialTools(
      attachments: materialAttachments,
      intake: materialIntake,
      linker: materialLinker,
    ),
    ...buildScreenTools(
      carrier: carrier,
      tracker: tracker,
      controlChannel: controlChannel,
      guard: guard,
    ),
    ...buildAppBehaviorTools(carrier: carrier, guard: guard),
    ...buildMailTools(
      service: mailService ?? const EnoughMailService(),
      accounts: accounts,
      carrier: carrier,
      gate: mailGate,
      config: config,
      limiter: mailLimiter,
      executionStore: mailExecutionStore ?? SqliteMailExecutionStore(),
      executionGuard: guard,
    ),
    ...buildComputeTools(),
    ...buildTimeTools(),
    ...buildAppConfigTools(store: config),
    ...?EditionPorts.owner?.diagnosticTools(),
  ];
  // 注册即闭合 schema：44 个工具一个入口。
  final List<LocalTool> closed = <LocalTool>[
    for (final LocalTool tool in raw)
      if (tool.spec.parameters['additionalProperties'] == false)
        tool
      else
        _ReSpecTool(tool, _closeSpec(tool.spec)),
  ];
  return PhoneToolRegistry(closed);
}

ToolSpec _closeSpec(ToolSpec spec) => ToolSpec(
  name: spec.name,
  family: spec.family,
  description: spec.description,
  parameters: closeSchema(spec.parameters),
);

/// 只换 spec、执行原样转发的包装（避免为「补一个键」重写 44 个工具）。
final class _ReSpecTool implements LocalTool {
  _ReSpecTool(this._inner, this.spec);

  final LocalTool _inner;

  @override
  final ToolSpec spec;

  @override
  ToolExecutionMode get executionMode => _inner.executionMode;

  @override
  bool get isInteractive => _inner.isInteractive;

  @override
  bool get terminatesTurn => _inner.terminatesTurn;

  @override
  Map<String, Object?> prepareArguments(Map<String, Object?> args) =>
      _inner.prepareArguments(args);

  @override
  Future<ToolResult> execute(
    String toolCallId,
    Map<String, Object?> params, {
    AbortSignal? signal,
    AgentToolContext? context,
  }) => _inner.execute(toolCallId, params, signal: signal, context: context);
}

/// 注册表校验（`06` §6.6.4 G-3 的可执行形式）。
///
/// 返回空列表表示通过；否则每条是一个稳定码：
/// - `missing_family:<f>` / `unknown_family:<f>` / `bad_family_count:<f>:<n>!=<m>`
/// - `missing_tool:<name>` / `unexpected_tool:<name>` / `duplicate_tool_name:<name>`
/// - `bad_total:<n>!=44`
/// - `schema_not_closed:<name>` / `schema_not_object:<name>`
/// - `tool_name_mismatch:<family>:<name>`（名字挂错了族）
List<String> validatePhoneRegistry(PhoneToolRegistry registry) {
  final List<String> problems = <String>[];
  final List<ToolSpec> specs = registry.specs;
  final Set<String> names = <String>{for (final ToolSpec s in specs) s.name};
  final Set<String> expected = PhoneToolNames.all.toSet();

  if (specs.length != PhoneToolNames.all.length) {
    problems.add('bad_total:${specs.length}!=${PhoneToolNames.all.length}');
  }
  for (final String name in expected) {
    if (!names.contains(name)) problems.add('missing_tool:$name');
  }
  for (final String name in names) {
    if (!expected.contains(name)) problems.add('unexpected_tool:$name');
  }
  if (names.length != specs.length) {
    final Set<String> seen = <String>{};
    for (final ToolSpec spec in specs) {
      if (!seen.add(spec.name)) problems.add('duplicate_tool_name:${spec.name}');
    }
  }

  final Set<String> families = registry.families;
  for (final String family in PhoneToolFamilies.all) {
    if (!families.contains(family)) {
      problems.add('missing_family:$family');
      continue;
    }
    final int actual = specs.where((ToolSpec s) => s.family == family).length;
    final int want = PhoneToolFamilies.counts[family] ?? 0;
    if (actual != want) {
      problems.add('bad_family_count:$family:$actual!=$want');
    }
  }
  for (final String family in families) {
    if (!PhoneToolFamilies.isKnown(family)) {
      problems.add('unknown_family:$family');
    }
  }

  for (final ToolSpec spec in specs) {
    if (spec.parameters['type'] != 'object') {
      problems.add('schema_not_object:${spec.name}');
    }
    if (spec.parameters['additionalProperties'] != false) {
      problems.add('schema_not_closed:${spec.name}');
    }
    final List<String>? familyNames = PhoneToolNames.byFamily[spec.family];
    if (familyNames != null && !familyNames.contains(spec.name)) {
      problems.add('tool_name_mismatch:${spec.family}:${spec.name}');
    }
  }
  problems.sort();
  return problems;
}

/// 44 个工具的名字（门禁脚本从这里读，保证与装配结果同源）。
List<String> phoneRegistryToolNames(PhoneToolRegistry registry) =>
    <String>[for (final ToolSpec spec in registry.specs) spec.name];

/// 工具参数面是否为闭集（供测试与门禁复用）。
bool phoneSchemaClosed(ToolSpec spec) =>
    spec.parameters['additionalProperties'] == false;
