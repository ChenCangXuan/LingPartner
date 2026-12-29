/// 工具调用执行器（移植自 SymNex `tool_call_executor.dart`）。
///
/// 只保留三件事：**并行/串行选择**、**hooks**、**参数解析**。原实现里与笔记
/// 管线耦合的部分（`SymnexErrorReporter` 的用户文案、`json_repair` 依赖）不移植：
///
/// - 错误文案：手机 Worker 的错误回给**模型**，不回给用户（`02` §2.1.3 禁令二）。
///   所以文案是稳定码，不是「墨理执行这个操作时遇到了点问题」这类人话。
/// - 参数修复：`json_repair` 是一个新依赖，而手机侧只需要处理三种最常见形态
///   （首尾空白、尾逗号、单引号）。为此引一个包会让「工具面依赖树」多一条
///   不受控来源，收益不抵成本。修不动的一律回 `bad_arguments` 让模型重写。
///
/// 与 `lib/router/tool_api.dart::RouterToolRegistry` 的分工：注册表管**名字闭集**
/// 与单次调用，本执行器管**一批调用的编排**（顺序、并发、终止判定）。
library;

import 'dart:async';
import 'dart:convert';

import '../../router/tool_api.dart';
import 'agent_types.dart';
import 'local_tool.dart';

/// 一条模型产出的工具调用（`arguments` 是原始 JSON 文本，不预先解析）。
class AgentToolCall {
  const AgentToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
  });

  final String id;
  final String name;
  final String argumentsJson;
}

/// 一批工具调用的执行结果。
class ExecutedToolBatch {
  const ExecutedToolBatch({
    required this.messages,
    required this.terminate,
    required this.resultsByToolCallId,
  });

  /// 回填进模型上下文的工具结果消息（与 `toolCalls` 一一对应）。
  final List<ToolResultMessage> messages;

  /// 是否有工具声明「本轮到此为止」（报告工具的终态、handoff）。
  final bool terminate;

  final Map<String, ToolResult> resultsByToolCallId;
}

/// 工具调用执行器。
class ToolCallExecutor {
  ToolCallExecutor({
    required List<LocalTool> tools,
    BeforeToolCallHook? beforeToolCall,
    AfterToolCallHook? afterToolCall,
  }) : _tools = <String, LocalTool>{
         for (final LocalTool tool in tools) tool.spec.name: tool,
       },
       _ordered = List<LocalTool>.unmodifiable(tools),
       _beforeToolCall = beforeToolCall,
       _afterToolCall = afterToolCall;

  final Map<String, LocalTool> _tools;
  final List<LocalTool> _ordered;
  final BeforeToolCallHook? _beforeToolCall;
  final AfterToolCallHook? _afterToolCall;

  /// 工具清单（装配顺序）。
  List<LocalTool> get tools => _ordered;

  /// 按名查找。未注册返回 null（调用方回 `unknown_tool:<name>`）。
  LocalTool? findTool(String name) => _tools[name];

  /// 解析参数 JSON。
  ///
  /// 失败返回 null（**不返回空映射**：空映射会让工具以为模型什么都没传，
  /// 于是报 `missing_argument`，把「JSON 坏了」误诊成「少传了参数」）。
  Map<String, Object?>? parseArgs(String arguments) {
    final String text = arguments.trim();
    if (text.isEmpty) return <String, Object?>{};
    final Object? decoded = _decode(text);
    if (decoded is Map) {
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> entry in decoded.entries)
          '${entry.key}': entry.value,
      };
    }
    return null;
  }

  Object? _decode(String text) {
    try {
      final Object? decoded = jsonDecode(text);
      // 模型偶尔把 JSON 当字符串再编码一次：解出来是 String 且内容像对象时，
      // 再解一层。只有第二层解得成 Map 才认，否则原样返回（正文就是字符串）。
      if (decoded is String && _looksLikeObject(decoded)) {
        try {
          final Object? inner = jsonDecode(decoded);
          if (inner is Map) return inner;
        } on FormatException {
          // 忽略：不是二次编码，按普通字符串处理。
        }
      }
      return decoded;
    } on FormatException {
      // 三种最常见形态的轻量修复，按顺序试，任何一种成功即返回。
      for (final String candidate in _repairCandidates(text)) {
        try {
          return jsonDecode(candidate);
        } on FormatException {
          continue;
        }
      }
      return null;
    }
  }

  static bool _looksLikeObject(String text) {
    final String trimmed = text.trim();
    return trimmed.length >= 2 && trimmed.startsWith('{') && trimmed.endsWith('}');
  }

  /// 修复候选（顺序即优先级）。
  static List<String> _repairCandidates(String text) {
    final List<String> out = <String>[];
    // 1. 尾逗号：`{"a":1,}` → `{"a":1}`（JSON5 允许、JSON 不允许）。
    final String noTrailing = text.replaceAllMapped(
      RegExp(r',\s*([}\]])'),
      (Match m) => m.group(1)!,
    );
    if (noTrailing != text) out.add(noTrailing);
    // 2. 外层多包了一层引号（模型偶尔把 JSON 当字符串再编码一次）。
    if (text.length > 1 &&
        ((text.startsWith('"') && text.endsWith('"')) ||
            (text.startsWith("'") && text.endsWith("'")))) {
      out.add(text.substring(1, text.length - 1).replaceAll(r'\"', '"'));
    }
    // 3. 单引号键值（只做最常见的 `'k':` 与 `:'v'` 两处，不做全文替换——
    //    正文里合法出现单引号时全文替换会改坏内容）。
    if (text.contains("'")) {
      out.add(
        text
            .replaceAllMapped(
              RegExp(r"'([^'\\]*)'\s*:"),
              (Match m) => '"${m.group(1)}":',
            )
            .replaceAllMapped(
              RegExp(r":\s*'([^'\\]*)'"),
              (Match m) => ':"${m.group(1)}"',
            ),
      );
    }
    return out;
  }

  /// 执行一批调用。
  ///
  /// 串行条件（任一成立）：显式要求串行、批里有工具声明串行。
  /// 串行不是保守，是正确性：写工具并行执行会让「读-改-写」互相覆盖。
  Future<ExecutedToolBatch> execute({
    required List<AgentToolCall> toolCalls,
    required ToolExecutionMode executionMode,
    required AbortSignal? signal,
    required Future<void> Function(AgentEvent event) emit,
    AgentToolContext? toolContext,
  }) async {
    if (toolCalls.isEmpty) {
      return const ExecutedToolBatch(
        messages: <ToolResultMessage>[],
        terminate: false,
        resultsByToolCallId: <String, ToolResult>{},
      );
    }
    final bool hasSequential = toolCalls.any(
      (AgentToolCall call) =>
          findTool(call.name)?.executionMode == ToolExecutionMode.sequential,
    );
    if (executionMode == ToolExecutionMode.sequential || hasSequential) {
      return _executeSequential(
        toolCalls: toolCalls,
        signal: signal,
        emit: emit,
        toolContext: toolContext,
      );
    }
    return _executeParallel(
      toolCalls: toolCalls,
      signal: signal,
      emit: emit,
      toolContext: toolContext,
    );
  }

  Future<ExecutedToolBatch> _executeParallel({
    required List<AgentToolCall> toolCalls,
    required AbortSignal? signal,
    required Future<void> Function(AgentEvent event) emit,
    AgentToolContext? toolContext,
  }) async {
    final List<_Prepared> prepared = <_Prepared>[];
    for (final AgentToolCall call in toolCalls) {
      prepared.add(await _prepare(call, signal, toolContext));
    }

    final List<Future<_Finished>> futures = <Future<_Finished>>[];
    for (final _Prepared item in prepared) {
      await emit(
        ToolExecutionStartEvent(
          toolCallId: item.call.id,
          toolName: item.call.name,
          arguments: item.args,
        ),
      );
      futures.add(_runOne(item, signal: signal));
    }
    final List<_Finished> finished = await Future.wait(futures);
    return _finalize(finished, signal: signal, emit: emit);
  }

  Future<ExecutedToolBatch> _executeSequential({
    required List<AgentToolCall> toolCalls,
    required AbortSignal? signal,
    required Future<void> Function(AgentEvent event) emit,
    AgentToolContext? toolContext,
  }) async {
    final List<_Finished> finished = <_Finished>[];
    for (final AgentToolCall call in toolCalls) {
      if (signal?.aborted == true) break;
      final _Prepared item = await _prepare(call, signal, toolContext);
      await emit(
        ToolExecutionStartEvent(
          toolCallId: item.call.id,
          toolName: item.call.name,
          arguments: item.args,
        ),
      );
      finished.add(await _runOne(item, signal: signal));
    }
    return _finalize(finished, signal: signal, emit: emit);
  }

  /// 准备一条调用：查工具、解析参数、过前置 hook。
  Future<_Prepared> _prepare(
    AgentToolCall call,
    AbortSignal? signal,
    AgentToolContext? toolContext,
  ) async {
    final LocalTool? tool = findTool(call.name);
    if (tool == null) {
      return _Prepared(
        call: call,
        tool: null,
        args: const <String, Object?>{},
        blocked: true,
        reason: 'unknown_tool:${call.name}',
        context: toolContext,
      );
    }
    final Map<String, Object?>? parsed = parseArgs(call.argumentsJson);
    if (parsed == null) {
      return _Prepared(
        call: call,
        tool: tool,
        args: const <String, Object?>{},
        blocked: true,
        reason: 'bad_arguments:${call.name}',
        context: toolContext,
      );
    }
    final Map<String, Object?> args = tool.prepareArguments(parsed);
    final BeforeToolCallHook? hook = _beforeToolCall;
    if (hook != null) {
      try {
        final BeforeToolCallResult? verdict = await hook(
          BeforeToolCallContext(
            toolCallId: call.id,
            toolName: call.name,
            args: args,
          ),
          signal,
        );
        if (verdict != null && verdict.block) {
          return _Prepared(
            call: call,
            tool: tool,
            args: args,
            blocked: true,
            reason: verdict.reason ?? 'blocked_by_hook',
            context: toolContext,
          );
        }
      } on Object catch (error) {
        // hook 自身出错不该让整轮崩：放行并记类型（`09` 证据纪律：只记类型）。
        return _Prepared(
          call: call,
          tool: tool,
          args: args,
          hookError: error.runtimeType.toString(),
          context: toolContext,
        );
      }
    }
    return _Prepared(call: call, tool: tool, args: args, context: toolContext);
  }

  Future<_Finished> _runOne(_Prepared item, {AbortSignal? signal}) async {
    if (item.blocked || item.tool == null) {
      return _Finished(
        call: item.call,
        result: ToolResult.fail(item.reason ?? 'unknown_tool'),
        isError: true,
      );
    }
    try {
      final ToolResult result = await item.tool!.execute(
        item.call.id,
        item.args,
        signal: signal,
        context: item.context,
      );
      return _Finished(call: item.call, result: result, isError: !result.ok);
    } on Object catch (error) {
      // 未预期异常压成稳定码：类型名，不带异常正文（`09` 证据纪律）。
      return _Finished(
        call: item.call,
        result: ToolResult.fail('tool_error:${error.runtimeType}'),
        isError: true,
      );
    }
  }

  Future<ExecutedToolBatch> _finalize(
    List<_Finished> finished, {
    AbortSignal? signal,
    required Future<void> Function(AgentEvent event) emit,
  }) async {
    final List<ToolResultMessage> messages = <ToolResultMessage>[];
    final Map<String, ToolResult> results = <String, ToolResult>{};
    // 只有**全部**结果都声明终结，整批才算终结：一条报告 + 一条失败的查询
    // 不该被当成「可以收工」。
    bool terminate = finished.isNotEmpty;

    for (int i = 0; i < finished.length; i++) {
      _Finished item = finished[i];
      final AfterToolCallHook? hook = _afterToolCall;
      if (hook != null) {
        try {
          final AfterToolCallResult? verdict = await hook(
            AfterToolCallContext(
              toolCallId: item.call.id,
              toolName: item.call.name,
              result: item.result,
              isError: item.isError,
            ),
            signal,
          );
          if (verdict?.terminate != true) terminate = false;
          if (verdict?.overrideContent != null) {
            item = item.override(verdict!.overrideContent!);
          }
        } on Object {
          terminate = false;
        }
      } else {
        final LocalTool? tool = findTool(item.call.name);
        if (tool == null || !tool.terminatesTurn || item.isError) {
          terminate = false;
        }
      }

      results[item.call.id] = item.result;
      await emit(
        ToolExecutionEndEvent(
          toolCallId: item.call.id,
          toolName: item.call.name,
          isError: item.isError,
          error: item.result.error,
        ),
      );
      messages.add(
        ToolResultMessage(
          toolCallId: item.call.id,
          toolName: item.call.name,
          content: _render(item.result),
          isError: item.isError,
        ),
      );
    }

    return ExecutedToolBatch(
      messages: messages,
      terminate: terminate,
      resultsByToolCallId: results,
    );
  }

  /// 工具结果回给模型的正文。
  ///
  /// **成功时是 `result` 的 JSON，失败时是 `error` 串**：模型要能直接读出
  /// 失败码并据此纠正（`06` §6.1.2 的「把信息补成上下文」）。
  static String _render(ToolResult result) {
    if (result.ok) {
      return jsonEncode(result.toJson());
    }
    final StringBuffer out = StringBuffer()
      ..write(result.error ?? 'tool_failed');
    if (result.draft.isNotEmpty) {
      out
        ..writeln()
        ..writeAll(result.draft, '\n');
    }
    return out.toString();
  }
}

class _Prepared {
  const _Prepared({
    required this.call,
    required this.tool,
    required this.args,
    this.blocked = false,
    this.reason,
    this.hookError,
    this.context,
  });

  final AgentToolCall call;
  final LocalTool? tool;
  final Map<String, Object?> args;
  final bool blocked;
  final String? reason;
  final String? hookError;
  final AgentToolContext? context;
}

class _Finished {
  const _Finished({
    required this.call,
    required this.result,
    required this.isError,
  });

  final AgentToolCall call;
  final ToolResult result;
  final bool isError;

  _Finished override(String content) => _Finished(
    call: call,
    result: ToolResult.ok(<String, Object?>{'content': content}),
    isError: false,
  );
}
