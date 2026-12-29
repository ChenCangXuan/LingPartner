/// 壳内 ReAct 循环（移植自 SymNex `agent_loop.dart`）。
///
/// 骨架照搬，**能力面按本工程契约重写**：
///
/// | SymNex 的做法 | 本工程的做法 | 为什么 |
/// |---|---|---|
/// | `AiChannelRouter` + 自带 SSE 归并 | 复用壳侧 `RouterModelClient` | 单一真源：模型通道只有一条（`00` §0.5 I5）。`lib/router/model_client.dart` 已把 SSE 三坑处理完 |
/// | 自由文本即输出 | 唯一出口是 `report_to_orchestrator` | `02` §2.1.3 禁令二 + §2.5.6 `WorkerOutputGuard` |
/// | 交互型工具 → `AwaitingUserInputEvent` | `handoff` 就地等用户（`06` §6.5.2） | 手机交还用户是工具自己的语义，不是循环的停因 |
/// | 无轮数上限 | `maxRounds`（默认 12） | 手机内存与额度都要有界 |
///
/// **不做什么**：不压缩上下文（SymNex 的 `compaction_service` 不移植——
/// 一条有界任务不该长到需要压缩，真需要时那是派活粒度错了）。
library;

import 'dart:async';
import 'dart:convert';

import '../../router/model_client.dart';
import '../../router/tool_api.dart';
import '../report_tool.dart';
import 'agent_types.dart';
import 'local_tool.dart';
import 'report_local_tool.dart';
import 'tool_call_executor.dart';

const String _kWorkerDeadLoopNudge =
    '检测到连续多次重复调用同一工具且未取得新进展。'
    '请不要再重复相同参数；换一种方法、修正参数，'
    '或直接调用 update_task_progress 如实汇报当前阻塞原因。';

/// 循环配置。
class AgentLoopConfig {
  const AgentLoopConfig({
    required this.systemPrompt,
    required this.tools,
    this.maxRounds,
    this.toolExecution = ToolExecutionMode.parallel,
    this.maxRetries = 1,
    this.retryBackoff = const Duration(milliseconds: 400),
    this.beforeToolCall,
    this.afterToolCall,
    this.deadline,
    this.clock,
  });

  final String systemPrompt;
  final List<LocalTool> tools;

  /// 可选 ReAct 轮数上限；为 null（默认）时不机械截断，由截止时刻与语义死循环断路器收敛。
  final int? maxRounds;
  final ToolExecutionMode toolExecution;

  /// 截止时刻（`02` §2.4.5，来自 `AssignmentRequest.deadline`，可空）。
  ///
  /// 给了就**每一轮开始前**检查一次：到点即停，停因 [AgentStopReason.deadlineExceeded]，
  /// 由执行器按 `deadline_exceeded` 落报告。为什么不在工具执行中途打断：一轮里的
  /// 工具调用要么已经发出去了、要么还没发；中途砍断只会留下「发了一半」的批，
  /// 而报告通道的唯一性要求收尾一定是完整的报告调用。
  final DateTime? deadline;

  /// 取当前时刻。测试注入用；为空时取 [DateTime.now]。
  final DateTime Function()? clock;

  /// 模型通道失败的重试次数（**只对可重试错误**：网络/限流/5xx）。
  final int maxRetries;

  final Duration retryBackoff;

  final BeforeToolCallHook? beforeToolCall;
  final AfterToolCallHook? afterToolCall;
}

/// 循环跑完的结论。
class AgentLoopResult {
  const AgentLoopResult({
    required this.stopReason,
    required this.rounds,
    required this.toolCallCount,
    required this.reportCalls,
    required this.lastReport,
    required this.lastFreeText,
    this.errorCode,
  });

  final AgentStopReason stopReason;
  final int rounds;
  final int toolCallCount;
  final int reportCalls;

  /// 本轮内最后一次成功的报告（没有则 null）。
  final WorkerReport? lastReport;

  /// 模型最后一条自由文本（用于 `WorkerOutputGuard` 判 `text_without_report`）。
  final String lastFreeText;

  final String? errorCode;
}

/// 壳内 ReAct 循环。
///
/// 一轮 = 一次模型调用 + 一批工具调用。停因见 [AgentStopReason]。
class LocalAgentLoop {
  LocalAgentLoop({required RouterModelClient client}) : _client = client;

  final RouterModelClient _client;

  /// 跑一条指令，返回结论。
  ///
  /// [prompts] 是**已经组装好的消息**（system 已由调用方放进 [config]）。
  /// 这里只负责循环，不做人格/记忆装配——那是 Router 的事（`02` §2.2 R2）。
  Future<AgentLoopResult> run(
    List<ModelMessage> prompts, {
    required AgentLoopConfig config,
    AbortSignal? signal,
    Future<void> Function(AgentEvent event)? onEvent,
  }) async {
    final Future<void> Function(AgentEvent) emit =
        onEvent ?? (AgentEvent _) async {};
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(config.systemPrompt),
      ...prompts,
    ];
    final ToolCallExecutor executor = ToolCallExecutor(
      tools: config.tools,
      beforeToolCall: config.beforeToolCall,
      afterToolCall: config.afterToolCall,
    );
    final List<Object?> toolSchemas = <Object?>[
      for (final LocalTool tool in config.tools) tool.spec.toJson(),
    ];

    final DateTime Function() now = config.clock ?? DateTime.now;
    int rounds = 0;
    int toolCallCount = 0;
    int reportCalls = 0;
    WorkerReport? lastReport;
    String lastFreeText = '';

    String? lastCallSig;
    String? lastCallResultSig;
    int consecutiveNoProgress = 0;
    String? lastBatchOutcomeKey;
    int consecutiveRepeatedBatch = 0;
    bool deadLoopNudgeSent = false;

    await emit(AgentStartEvent(channel: 'local-worker'));

    while (true) {
      if (signal?.aborted == true) {
        return AgentLoopResult(
          stopReason: AgentStopReason.aborted,
          rounds: rounds,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
        );
      }
      // 截止时刻：每轮开始前检查（`02` §2.4.5）。判据是「到点即停」，
      // 所以用 `!isBefore`——恰好等于截止时刻也算到点，别为了「还差一毫秒」
      // 再跑一整轮模型调用。
      final DateTime? deadline = config.deadline;
      if (deadline != null && !now().isBefore(deadline)) {
        await emit(const AgentErrorEvent('deadline_exceeded'));
        return AgentLoopResult(
          stopReason: AgentStopReason.deadlineExceeded,
          rounds: rounds,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
        );
      }
      rounds++;
      final int? maxRounds = config.maxRounds;
      if (maxRounds != null && rounds > maxRounds) {
        return AgentLoopResult(
          stopReason: AgentStopReason.maxRounds,
          rounds: rounds - 1,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
        );
      }
      await emit(TurnStartEvent(rounds));

      final ModelResponse? response = await _complete(
        messages: messages,
        tools: toolSchemas,
        config: config,
        signal: signal,
      );
      if (response == null) {
        await emit(const AgentErrorEvent('model_unavailable'));
        return AgentLoopResult(
          stopReason: AgentStopReason.error,
          rounds: rounds,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
          errorCode: 'model_unavailable',
        );
      }

      lastFreeText = response.content;
      final List<AgentToolCall> calls = <AgentToolCall>[
        for (final ModelToolCall call in response.toolCalls)
          AgentToolCall(
            id: call.id,
            name: call.name,
            argumentsJson: call.argumentsJson,
          ),
      ];
      messages.add(
        ModelMessage.assistant(response.content, toolCalls: response.toolCalls),
      );

      if (calls.isEmpty) {
        // 没有工具调用：本轮自然结束。是否算交付由调用方按
        // `WorkerOutputGuard` 判（自由文本不算出口）。
        await emit(
          TurnEndEvent(round: rounds, toolCallCount: 0, hasReport: false),
        );
        return AgentLoopResult(
          stopReason: AgentStopReason.completed,
          rounds: rounds,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
        );
      }

      final ExecutedToolBatch batch = await executor.execute(
        toolCalls: calls,
        executionMode: config.toolExecution,
        signal: signal,
        emit: emit,
      );
      toolCallCount += batch.messages.length;

      final Map<String, String> rawArgsById = <String, String>{
        for (final AgentToolCall call in calls) call.id: call.argumentsJson,
      };
      final List<String> roundOutcomeEntries = <String>[];
      for (final ToolResultMessage message in batch.messages) {
        messages.add(
          ModelMessage.tool(message.toolCallId, message.content)
              .withName(message.toolName),
        );
        final String callSig = _canonicalWorkerCallSignature(
          message.toolName,
          rawArgsById[message.toolCallId] ?? '',
        );
        final String resultSig = message.content;
        roundOutcomeEntries.add('$callSig=>$resultSig');
        final ToolResult? toolRes =
            batch.resultsByToolCallId[message.toolCallId];
        final bool isFailure = toolRes != null && !toolRes.ok;
        final bool repeatedNoProgress =
            lastCallSig == callSig &&
            (isFailure || lastCallResultSig == resultSig);
        if (repeatedNoProgress) {
          consecutiveNoProgress++;
        } else {
          lastCallSig = callSig;
          lastCallResultSig = resultSig;
          consecutiveNoProgress = 1;
        }
      }

      // 报告只认名字 + 解析成功的参数（`02` §2.5.5 四条纪律里的前两条：
      // 只认名字、按 callId 幂等；这里一个 callId 只处理一次，天然幂等）。
      for (final AgentToolCall call in calls) {
        if (call.name != reportToolName) continue;
        final ToolResult? result = batch.resultsByToolCallId[call.id];
        if (result == null || !result.ok) continue;
        final Map<String, Object?>? args = executor.parseArgs(
          call.argumentsJson,
        );
        if (args == null) continue;
        final ReportValidation validation = WorkerReportCodec.parse(args);
        if (!validation.ok) continue;
        reportCalls++;
        lastReport = validation.report;
      }

      await emit(
        TurnEndEvent(
          round: rounds,
          toolCallCount: batch.messages.length,
          hasReport: lastReport != null,
        ),
      );

      if (batch.terminate) {
        return AgentLoopResult(
          stopReason: lastReport?.state.isTerminal == true
              ? AgentStopReason.reported
              : AgentStopReason.awaitingUserInput,
          rounds: rounds,
          toolCallCount: toolCallCount,
          reportCalls: reportCalls,
          lastReport: lastReport,
          lastFreeText: lastFreeText,
        );
      }

      final String batchOutcomeKey = roundOutcomeEntries.join('\n');
      if (lastBatchOutcomeKey != null &&
          batchOutcomeKey == lastBatchOutcomeKey) {
        consecutiveRepeatedBatch++;
      } else {
        lastBatchOutcomeKey = batchOutcomeKey;
        consecutiveRepeatedBatch = 1;
      }

      final int deadLoopLimit = deadLoopNudgeSent ? 2 : 4;
      if (consecutiveNoProgress >= deadLoopLimit ||
          consecutiveRepeatedBatch >= deadLoopLimit) {
        if (!deadLoopNudgeSent) {
          deadLoopNudgeSent = true;
          consecutiveNoProgress = 0;
          consecutiveRepeatedBatch = 0;
          messages.add(ModelMessage.user(_kWorkerDeadLoopNudge));
        } else {
          await emit(const AgentErrorEvent('semantic_dead_loop'));
          return AgentLoopResult(
            stopReason: AgentStopReason.error,
            rounds: rounds,
            toolCallCount: toolCallCount,
            reportCalls: reportCalls,
            lastReport: lastReport,
            lastFreeText: lastFreeText,
            errorCode: 'semantic_dead_loop',
          );
        }
      }
    }
  }

  /// 一次模型调用（带可重试错误的退避重试）。
  ///
  /// **只重试可重试错误**（`ModelException.isRetryable`）：401 重试一百次也还是 401，
  /// 那只会把「配置错了」拖成「一直转圈」。
  Future<ModelResponse?> _complete({
    required List<ModelMessage> messages,
    required List<Object?> tools,
    required AgentLoopConfig config,
    AbortSignal? signal,
  }) async {
    int attempt = 0;
    while (true) {
      if (signal?.aborted == true) return null;
      try {
        return await _client.complete(
          ModelRequest(
            messages: List<ModelMessage>.unmodifiable(messages),
            tools: <Map<String, Object?>>[
              for (final Object? schema in tools)
                if (schema is Map) <String, Object?>{
                  for (final MapEntry<Object?, Object?> entry in schema.entries)
                    '${entry.key}': entry.value,
                },
            ],
          ),
        );
      } on ModelException catch (error) {
        if (!error.isRetryable || attempt >= config.maxRetries) return null;
        attempt++;
        await Future<void>.delayed(config.retryBackoff * attempt);
      } on Object {
        return null;
      }
    }
  }

  static String _canonicalWorkerCallSignature(String name, String rawArgs) {
    final String trimmed = rawArgs.trim();
    if (trimmed.isEmpty) return '$name::{}';
    try {
      final Object? decoded = jsonDecode(trimmed);
      return '$name::${jsonEncode(_canonicalizeWorkerJsonValue(decoded))}';
    } on FormatException {
      return '$name::$trimmed';
    }
  }

  static Object? _canonicalizeWorkerJsonValue(Object? value) {
    if (value is Map) {
      final List<String> keys = <String>[
        for (final Object? k in value.keys) '$k',
      ]..sort();
      return <String, Object?>{
        for (final String key in keys)
          key: _canonicalizeWorkerJsonValue(value[key]),
      };
    }
    if (value is List) {
      return <Object?>[
        for (final Object? item in value) _canonicalizeWorkerJsonValue(item),
      ];
    }
    return value;
  }
}

/// `ModelMessage` 补一个 `name` 字段的构造入口。
///
/// 为什么不改 `lib/router/model_client.dart`：那个文件是 Router 的生产通道，
/// 为一个 Worker 侧的便利方法去动它，等于把两条路径的耦合面扩大一格。
/// 扩展方法只在本文件可见，且只补一个字段。
extension on ModelMessage {
  ModelMessage withName(String name) => ModelMessage(
    role: role,
    content: content,
    toolCalls: toolCalls,
    toolCallId: toolCallId,
    name: name,
  );
}
