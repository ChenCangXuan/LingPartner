/// 手机 Worker 的工具抽象与 hooks（移植自 SymNex `agent_tool.dart`）。
///
/// **复用 `lib/router/tool_api.dart` 的 `ToolSpec` / `ToolResult` / `RouterTool` 形状**：
/// 契约 `06` §6.3.1 明写「语义工具的 `ToolSpec` 同为 OpenAI function 形状
/// （`lib/router/tool_api.dart::ToolSpec`）」。另建一套同名类型会让「工具清单」
/// 与「模型看到的 schema」各写一份，那正是工具面模块存在的理由。
///
/// 与 `RouterTool` 的差别只有执行语义：本层要表达**并行/串行**、**交互型**、
/// **终结型**三种调度属性（SymNex 的 `AgentTool` 原样承接）。
library;

import 'dart:async';

import '../../router/tool_api.dart';
import 'agent_types.dart';

/// 工具执行模式（一批调用里怎么排）。
enum ToolExecutionMode {
  /// 并行执行。默认值：手机工具绝大多数是只读查询，互不依赖。
  parallel,

  /// 串行执行。有副作用的写工具必须用它（规则写入、配置写入、发信）。
  sequential,
}

/// 执行上下文（目前只有图像附件位，保留 SymNex 的形状以免将来改动签名）。
class AgentToolContext {
  const AgentToolContext({this.userImages = const <Object?>[]});

  final List<Object?> userImages;
}

/// 一次工具调用之前。
class BeforeToolCallContext {
  const BeforeToolCallContext({
    required this.toolCallId,
    required this.toolName,
    required this.args,
  });

  final String toolCallId;
  final String toolName;
  final Map<String, Object?> args;
}

/// 前置 hook 的裁决：`block` 为真即拒绝执行，理由回给模型。
class BeforeToolCallResult {
  const BeforeToolCallResult({required this.block, this.reason});

  final bool block;
  final String? reason;
}

/// 一次工具调用之后。
class AfterToolCallContext {
  const AfterToolCallContext({
    required this.toolCallId,
    required this.toolName,
    required this.result,
    required this.isError,
  });

  final String toolCallId;
  final String toolName;
  final ToolResult result;
  final bool isError;
}

/// 后置 hook 的裁决：`terminate` 为真即结束本轮，`overrideContent` 可改写回给模型的正文。
class AfterToolCallResult {
  const AfterToolCallResult({this.terminate, this.overrideContent});

  final bool? terminate;
  final String? overrideContent;
}

typedef BeforeToolCallHook =
    FutureOr<BeforeToolCallResult?> Function(
      BeforeToolCallContext context,
      AbortSignal? signal,
    );

typedef AfterToolCallHook =
    FutureOr<AfterToolCallResult?> Function(
      AfterToolCallContext context,
      AbortSignal? signal,
    );

/// 手机 Worker 可调用的一次工具。
abstract class LocalTool {
  /// 名字、族、描述与 JSON Schema（OpenAI function 形状）。
  ToolSpec get spec;

  /// 默认并行；写类工具必须覆写为 [ToolExecutionMode.sequential]。
  ToolExecutionMode get executionMode => ToolExecutionMode.parallel;

  /// 交互型：执行到它就把手机交还用户（`handoff` 是唯一一个，`06` §6.5.2）。
  bool get isInteractive => false;

  /// 终结型：成功即结束本轮（`report_to_orchestrator` 是唯一一个，`02` §2.5）。
  bool get terminatesTurn => false;

  /// 参数预处理（模型常把数字写成字符串；各工具可在这里归一）。
  Map<String, Object?> prepareArguments(Map<String, Object?> args) => args;

  /// 执行。**失败不抛异常**：回 [ToolResult.fail] 让模型自己纠正（`06` §6.1 的反例口径）。
  Future<ToolResult> execute(
    String toolCallId,
    Map<String, Object?> params, {
    AbortSignal? signal,
    AgentToolContext? context,
  });
}

/// 把「规格 + 处理函数」包成 [LocalTool]。
final class FnLocalTool implements LocalTool {
  FnLocalTool({
    required this.spec,
    required FutureOr<ToolResult> Function(Map<String, Object?> args) handler,
    this.executionMode = ToolExecutionMode.parallel,
    this.isInteractive = false,
    this.terminatesTurn = false,
    Map<String, Object?> Function(Map<String, Object?> args)? prepare,
  }) : _handler = handler,
       _prepare = prepare;

  @override
  final ToolSpec spec;

  @override
  final ToolExecutionMode executionMode;

  @override
  final bool isInteractive;

  @override
  final bool terminatesTurn;

  final FutureOr<ToolResult> Function(Map<String, Object?> args) _handler;
  final Map<String, Object?> Function(Map<String, Object?> args)? _prepare;

  @override
  Map<String, Object?> prepareArguments(Map<String, Object?> args) =>
      _prepare == null ? args : _prepare(args);

  @override
  Future<ToolResult> execute(
    String toolCallId,
    Map<String, Object?> params, {
    AbortSignal? signal,
    AgentToolContext? context,
  }) async {
    // **不在这里吞异常**：未预期异常由执行器压成 `tool_error:<类型>`，
    // 那是未知故障，不该被工具层伪装成稳定码（与 `FnRouterTool` 同一口径）。
    return await _handler(params);
  }
}
