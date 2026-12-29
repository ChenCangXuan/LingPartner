/// Router 循环（契约 `02` §2.1、§2.2.1；RW-1、RW-2）：
/// 组装事件批与上下文 → 直连外部模型 API → 执行壳侧工具 → 收敛回复 → 一次性置 handled/needs-repair。
/// 硬约束：不引执行入口与巩固写通道、失败不吞、工具轮数有界。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../core/logging/app_logger.dart';
import '../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import 'budget.dart';
import 'event_batch.dart';
import 'input_ref.dart';
import 'input_target_guard.dart';
import 'model_client.dart';
import 'reply_dedupe.dart';
import 'session_entry_json.dart' show PersistedChatAttachment;
import 'state_projection.dart';
import 'status_tag.dart';
import 'tool_api.dart';
import 'tools/assignment_tools.dart'
    show AssignmentToolNames, currentSubmittedWorkspaceFiles, runWithInputFiles;
import 'wire_tap_observer.dart';

part 'router_pending_user_queue.dart';
part 'router_request_scope.dart';
part 'router_loop_guards.dart';
part 'router_loop_json.dart';

/// Router 主循环当前所处的实时执行阶段（供全双工状态感知与阶段一/二分级）。
enum RouterExecutionPhase {
  idle,
  connecting,
  retrying,
  thinking,
  executingTool,
  streaming,
}
/// 阶段变化回调。
typedef RouterPhaseCallback = void Function(
  RouterExecutionPhase phase, {
  String? toolName,
  String? argumentsJson,
  int? retryAttempt,
  String? retryReason,
});

/// 把一次流式增量折成「可见正文 + 短状态位」（08 §8.4.4）。
///
/// [previous] 要传**上一帧的 [visible]**，不是模型原文：原文里未闭合块的半截
/// 标签更长，拿去当基准会被「不许回退」的守卫当成该保留的旧内容。
///
/// 为什么状态位在正文一吐字就清空：头像下方那一行是「我此刻在干什么」，
/// 正文开始滚动之后它已经回答了同一个问题；再挂着「想一下」只会跟正在
/// 生长的回答打架。未闭合的 `[[status:…]]` 永远不进可见正文，否则用户会
/// 看着半截标签一个字一个字长出来。
({String visible, String? statusPhrase}) advanceStreamStatus({
  required String previous,
  required String full,
}) {
  final ({String visible, String? phrase, bool inBlock}) step = scanStatusDelta(
    previous,
    full,
  );
  return (
    visible: step.visible,
    statusPhrase: step.visible.isEmpty ? step.phrase : null,
  );
}

/// 一次 Router turn 的输入。
class RouterTurn {
  const RouterTurn({
    required this.turnId,
    required this.systemPrompt,
    this.systemPromptWithoutSharedPortrait,
    this.allowsSharedUserBackground,
    required this.userText,
    this.userTextWithoutSharedRelations,
    required this.admittedIds,
    this.userContentParts = const <ModelContentPart>[],
    this.inputRef,
    this.inputRefAmbiguous = false,
    this.historyMessages = const <ModelMessage>[],
    this.generation = 'gen-1',
    this.sideEffectStarted = const <String>{},
    this.allowSilent = false,
    this.cancellation,
    this.pendingUserQueue,
    this.onPhaseChange,
    this.onTextDelta,
    this.onIntermediateSpoken,
    this.onStatusPhrase,
    this.onInjectedUserMessages,
  });

  /// 稳定 turn id（日志与准入账本用）。
  final String turnId;

  /// system prompt（人格段 + 工具指引）。**同一代际内字节稳定**（`02` §2.15.4），
  /// 由调用方保证；循环只原样使用。
  final String systemPrompt;
  final String Function()? systemPromptWithoutSharedPortrait;
  final bool Function()? allowsSharedUserBackground;

  /// 当前代际内由不可变会话历史 + 压缩块投影出的多轮上下文消息（`V1.3-W6b`）。
  final List<ModelMessage> historyMessages;

  /// 所属代际标签（仅作观察元数据，不改变提示词拼接）。
  final String generation;

  /// user message（动态上下文增量 + 事件批文本）。
  final String userText;
  final String Function()? userTextWithoutSharedRelations;

  /// 多模态用户输入附加内容块（图片 / 文本片段）；空表时按纯文本发送。
  final List<ModelContentPart> userContentParts;

  /// 可信用户原话身份，只用于业务串联。
  final InputRef? inputRef;
  final bool inputRefAmbiguous;

  /// 本 turn 的消费集（`02` §2.11.5）。
  final List<String> admittedIds;

  /// 已产生副作用的条目（失败时置 needs-repair 而非 retryable，`02` §2.14）。
  final Set<String> sideEffectStarted;

  /// 本轮是否允许合法静默；强开口项由调用方强制关闭。
  final bool allowSilent;

  /// 单次轮次在阶段一可立刻 abort 底层 HTTP socket 的取消句柄。
  final ModelCancellation? cancellation;

  /// 阶段二全双工追加消息实时队列。
  final PendingUserQueue? pendingUserQueue;

  /// 阶段变化回调，驱动界面透明单行状态指示与全双工阶段切换。
  final RouterPhaseCallback? onPhaseChange;

  /// 正文增量回调（全量前缀），只用于过程中的可视化。
  ///
  /// 与 [onPhaseChange] 同一条通道下发，但**不进入**会话历史：终态正文仍由
  /// [TurnOutcome.reply] 交回，增量不参与落库与计费。
  final void Function(String text)? onTextDelta;

  /// 过程正文通道（**增量片段，不是全量前缀**）。
  ///
  /// 与 [onTextDelta] 的区别只有一条但很关键：这里交出去的是「这一轮已经说完
  /// 的那段正文」，一段只交一次、按真实时序，页面可以直接把它当成一条过程
  /// 消息挂在对话里；[onTextDelta] 交的是**正在生长的全量前缀**，只能拿去覆盖
  /// 同一个临时位置。
  ///
  /// 交付时机两处：工具轮里「说了一句话又要工具」的那段正文、以及阶段二
  /// 收到插话前已经说完的那段。终态那次回复**不走这里**，仍由
  /// [TurnOutcome.finalReply] 交回。空正文不调用。
  final void Function(String text)? onIntermediateSpoken;

  /// 短状态短语通道（新增）：模型在正文里写的 `[[status:短语]]` 被识别出来
  /// 后走这里，页面那一行状态位即时换词；正文开始吐字或没有具体动作时给
  /// null（隐藏状态位）。
  ///
  /// 为什么单独一条通道而不是塞进 [onTextDelta]：正文要落库、要计费、要
  /// 拼进历史，而状态短语一个字都不该进历史（08 §8.4.4）。
  final void Function(String? phrase)? onStatusPhrase;

  /// 阶段二消息在循环内被真实消费并写入模型上下文时的通知。
  final void Function(List<PendingUserMessage> messages)?
  onInjectedUserMessages;
}

/// 一轮里「说出口的正文」与「发出的工具调用」按真实时序排成的台账。
///
/// 单轮时序台账条目：记录过程正文与工具调用的真实发生顺序与时刻。
class TurnLedgerItem {
  const TurnLedgerItem.spoken(String this.text, {this.at}) : call = null;

  const TurnLedgerItem.toolCall(ToolCallRecord this.call, {this.at})
    : text = null;

  /// 说出口的过程正文；工具调用段为 null。
  final String? text;

  /// 工具调用记录；正文段为 null。
  final ToolCallRecord? call;

  /// 该条目的真实发生时刻（供落库真实发送时间戳使用）。
  final DateTime? at;

  /// 这一段是正文（而不是工具调用）。
  bool get isSpoken => call == null;
}

/// 一次 turn 的结果。
///
/// 正文按「过程」与「终态」两段分开存（[intermediateReplies] / [finalReply]），
/// 对外仍由 [reply] 交出拼好的整段。拆开不是为了好看：界面要在过程里就把
/// 中间那段正文上屏（[RouterTurn.onIntermediateSpoken]），而落库与气泡要的是
/// 「同一句话只说一遍」——两段分得开，去重才有地方做（见 [reply]）。
class TurnOutcome {
  TurnOutcome({
    required this.turnId,
    required List<String> intermediateReplies,
    required this.finalReply,
    required this.toolCalls,
    required this.modelCalls,
    required this.usage,
    this.lastCallUsage = const ModelUsage.zero(),
    this.error,
    this.contextOverflow = false,
    this.aggregateState = AggregateState.idle,
    this.silent = false,
    this.retried = false,
    this.truncated = false,
    List<TurnLedgerItem> timeline = const <TurnLedgerItem>[],
  }) : intermediateReplies = List<String>.unmodifiable(<String>[
         for (final String piece in intermediateReplies)
           if (piece.trim().isNotEmpty) piece.trim(),
       ]),
       timeline = List<TurnLedgerItem>.unmodifiable(timeline);

  final String turnId;

  /// 工具调用之前说出口的过程正文，按真实时序（不可变、已去空、已去首尾空白）。
  ///
  /// 「说话」与「调工具」在同一轮里可以同时发生：模型先说「我看看」再要工具，
  /// 是正常形态而不是异常。这段正文不会因为工具调用而被吞掉（`02` §2.4.7）。
  final List<String> intermediateReplies;

  /// 终态那次模型回复的正文（**未**与过程正文拼接）。
  ///
  /// 静默轮、失败轮与「到顶收尾但没话可说」的分支给空串。
  final String finalReply;

  /// 本轮「正文段」与「工具调用」的发生顺序（不可变）。
  ///
  /// 落库按它写条目，回放顺序才与当场一致。为空时按「先全部过程正文、
  /// 再全部工具调用」的旧口径处理（单测里直接构造 [TurnOutcome] 的场景）。
  final List<TurnLedgerItem> timeline;

  /// 终态正文在「不重复过程里已说过的内容」之后的形态。
  ///
  /// 失败轮与静默轮给空串（与改造前一致）；正常轮把与过程正文重复的终态
  /// 收掉（判据见 [dedupeFinalAgainstIntermediates]）。
  ///
  /// 界面的终态气泡读这里，历史落库也读这里，两处都不再各自去重。
  String get displayReply {
    if (error != null || silent) return '';
    return dedupeFinalAgainstIntermediates(finalReply, intermediateReplies);
  }

  /// 交付给界面与历史的完整回复正文。
  ///
  /// 过程正文在前、终态正文在后，空段跳过、段间以空行连接（`02` §2.4.7）。
  ///
  /// **去重放在这一层**：这是全仓唯一把两段拼成一段的地方，界面气泡
  /// （`PartnerTurnResult.reply` 一路）与会话历史（`_appendTurnEntries`）读的
  /// 都是它，放在这里两边自动一致；放到任何一侧的消费端都会漏掉另一侧，
  /// 放两处则会让「已经去重过的空串」再被去重一次。
  String get reply {
    // 失败轮没有可交付的正文、静默轮按契约不许有正文：两处都与改造前逐字一致。
    if (error != null || silent) return '';
    final List<String> parts = <String>[
      for (final String piece in <String>[...intermediateReplies, displayReply])
        if (piece.trim().isNotEmpty) piece.trim(),
    ];
    return parts.join('\n\n');
  }

  /// 本轮全部工具调用记录（诊断用；不进用户可见面）。
  final List<ToolCallRecord> toolCalls;

  /// 模型请求次数（含工具后回灌的后续轮）。
  final int modelCalls;

  /// 累计 usage（计费与日志诊断总口径；多次模型调用求和）。
  final ModelUsage usage;

  /// 本轮最后一次成功模型调用的 usage（用于衡量单次上下文窗口占用，避免工具/重试轮累加失真）。
  final ModelUsage lastCallUsage;

  /// 用于上下文占用与 90%/95% 归档判定的单次窗口样本。
  ///
  /// 正常循环中取 [lastCallUsage]；单测若直接构造 `TurnOutcome(usage: ...)`
  /// 而未显式传 `lastCallUsage`，回退至 [usage]。
  ModelUsage get contextOccupancyUsage =>
      (lastCallUsage.totalTokens > 0 || lastCallUsage.isRealSample)
      ? lastCallUsage
      : usage;

  /// 本轮成功调用 `compress` 净释放的上下文 token 估算值，用于扣减同轮循环内尚未剥离的旧历史占用。
  int get compressedNetFreedTokens {
    int freed = 0;
    for (final ToolCallRecord call in toolCalls) {
      if (call.name != 'compress' || !call.result.ok) continue;
      final Object? rawShadowed = call.result.payload?['shadowedTokens'];
      if (rawShadowed is! int || rawShadowed <= 0) continue;
      int summaryTokens = 0;
      try {
        final Object? decoded = decodeJsonValue(call.argumentsJson);
        if (decoded is Map) {
          final Object? rawSummary = decoded['summary'];
          if (rawSummary is String && rawSummary.isNotEmpty) {
            summaryTokens = TokenEstimator.estimate(rawSummary);
          }
        }
      } catch (_) {}
      if (rawShadowed > summaryTokens) {
        freed += rawShadowed - summaryTokens;
      }
    }
    return freed;
  }

  /// 失败时的稳定错误码；成功为 null。
  final ModelErrorCode? error;

  /// 失败原因是否属于上游上下文窗口超限（用于折叠后单次自愈重放）。
  final bool contextOverflow;

  final AggregateState aggregateState;

  /// 本轮是否为合法静默（回复正文为空且没有可上屏的话）。
  final bool silent;

  /// 本轮是否已用掉一次隐藏续推。
  final bool retried;

  /// 本轮正文是否被截断（结束原因为 `length` / `max_tokens`）。
  ///
  /// 截断**严禁**判静默（契约 `02` §2.12.1 护栏①）：截断是「没说完」，
  /// 不是「选择不说话」。这一位只做标记，正文照常返回。
  final bool truncated;

  bool get ok => error == null;
}

/// 一次工具调用的记录。
class ToolCallRecord {
  const ToolCallRecord({
    required this.callId,
    required this.name,
    required this.argumentsJson,
    required this.result,
  });

  final String callId;
  final String name;
  final String argumentsJson;
  final ToolResult result;
}

/// 循环配置。
///
/// 按全量定稿设计拆除机械固定上限：`maxToolRounds` / `maxModelCalls` / `maxOutputTokens`
/// 默认均为 null（不机械截断），由语义死循环断路器防卡死。
class RouterLoopConfig {
  const RouterLoopConfig({
    this.maxToolRounds,
    this.maxModelCalls,
    this.maxOutputTokens,
  });

  /// 可选最大工具轮数；为 null 时不设固定机械上限。
  final int? maxToolRounds;

  /// 可选模型请求总次数上限；为 null 时不设固定机械上限。
  final int? maxModelCalls;

  /// 可选单次请求的 `max_tokens` 覆盖；为 null 时交由模型通道/配置决定。
  final int? maxOutputTokens;
}

const String _kSemanticDeadLoopNudge =
    '检测到连续多次重复调用同一工具且未取得新进展。'
    '请不要再重复完全相同的参数；换一种方法、修正参数，'
    '或直接向用户如实说明当前遇到的困难并结束本轮。';

/// Router 循环。
class RouterLoop {
  RouterLoop({
    required this.client,
    required this.tools,
    this.config = const RouterLoopConfig(),
    AdmissionLedger? ledger,
    WireTapObserver? wireTapObserver,
  }) : ledger = ledger ?? AdmissionLedger(),
       _wireTapObserver = kReleaseMode ? null : wireTapObserver;

  final RouterModelClient client;
  final RouterToolRegistry tools;
  final RouterLoopConfig config;
  final AdmissionLedger ledger;
  final WireTapObserver? _wireTapObserver;

  /// 线缆抓包观察器（release 模式物理恒 `null`）。
  WireTapObserver? get wireTapObserver =>
      kReleaseMode ? null : _wireTapObserver;

  /// 已注入的工具 schema（OpenAI function 形状），构造一次复用。
  List<Map<String, Object?>> get toolSchemas => <Map<String, Object?>>[
    for (final ToolSpec spec in tools.specs) spec.toJson(),
  ];

  /// 执行一次 turn。
  ///
  /// 失败路径（§2.11.5）：整批置 needs-repair（副作用已开始的）或 retryable（未开始的），
  /// **不逐条重试**。成功路径：整批置 handled。
  Future<TurnOutcome> run(RouterTurn turn) async {
    ledger.admit(turn.admittedIds);

    final List<ModelContentPart> initialParts = turn.userContentParts.isEmpty
        ? const <ModelContentPart>[]
        : <ModelContentPart>[
            if (turn.userText.isNotEmpty) ModelContentPart.text(turn.userText),
            ...turn.userContentParts,
          ];
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(turn.systemPrompt),
      ...turn.historyMessages,
      ModelMessage.user(turn.userText, parts: initialParts),
    ];
    final List<ToolCallRecord> records = <ToolCallRecord>[];
    ModelUsage usage = const ModelUsage.zero();
    ModelUsage lastCallUsage = const ModelUsage.zero();
    int modelCalls = 0;
    int toolRounds = 0;
    bool retried = false;

    String? lastCallSig;
    String? lastCallResultSig;
    int consecutiveNoProgress = 0;
    String? lastBatchOutcomeKey;
    int consecutiveRepeatedBatch = 0;
    bool deadLoopNudgeSent = false;

    void emitPhase(
      RouterExecutionPhase phase, {
      String? toolName,
      String? argumentsJson,
      int? retryAttempt,
      String? retryReason,
    }) {
      turn.onPhaseChange?.call(
        phase,
        toolName: toolName,
        argumentsJson: argumentsJson,
        retryAttempt: retryAttempt,
        retryReason: retryReason,
      );
    }

    // 状态短语的扫描基准：存的是**已经发出去的可见正文**，不是模型原文。
    // 拿原文当基准会把未闭合块的半截标签当成「上一帧已显示」，于是守着它
    // 不放手，半截标签就漏到屏幕上了。每次模型调用都从头累计，所以调用之间
    // 必须归零，否则上一轮的旧前缀会把这一轮的增量判成「回退」。
    String streamStatusPrev = '';

    Future<void> drainPendingMessages() async {
      final queue = turn.pendingUserQueue;
      if (queue == null || queue.isEmpty) return;
      final drained = queue.drainAll();
      final resolve = queue.resolveText;
      final appended = <ModelMessage>[];
      for (final msg in drained) {
        if (turn.cancellation?.isCancelled == true) return;
        final text = resolve == null ? msg.text : await resolve(msg);
        appended.add(msg._asModelMessage(text));
      }
      if (turn.cancellation?.isCancelled == true) return;
      messages.addAll(appended);
      turn.onInjectedUserMessages?.call(drained);
      for (final msg in drained) {
        msg.onConsumed?.call();
      }
    }

    // 本轮在阶段二插话前已完成的真实回复段（不含中间工具轮思考短句）。
    final List<String> said = <String>[];

    // 仅在工具轮达到上限或死循环熔断且终态正文为空时兜底。
    String? lastToolSpokenFallback;

    // 正文段与工具调用的发生顺序（落库与回放按它排，见 [TurnLedgerItem]）。
    final List<TurnLedgerItem> timeline = <TurnLedgerItem>[];

    bool isCancelled() => turn.cancellation?.isCancelled == true;
    TurnOutcome cancelledOutcome() {
      ledger.onTurnFailed(
        turn.admittedIds,
        sideEffectStarted: turn.sideEffectStarted,
      );
      return TurnOutcome(
        turnId: turn.turnId,
        intermediateReplies: said,
        timeline: timeline,
        finalReply: '',
        toolCalls: records,
        modelCalls: modelCalls,
        usage: usage,
        lastCallUsage: lastCallUsage,
        error: ModelErrorCode.cancelled,
      );
    }

    try {
      while (config.maxModelCalls == null ||
          modelCalls < config.maxModelCalls!) {
        if (isCancelled()) return cancelledOutcome();
        final _RouterRequestScope requestScope = _RouterRequestScope(
          turn,
          List<ModelMessage>.of(messages),
        );
        final List<Map<String, Object?>> requestTools = toolSchemas;
        final Stopwatch stopwatch = Stopwatch()..start();
        streamStatusPrev = '';
        // 每一轮模型请求都如实发射 connecting，不再因 phase2Started 伪装成 streaming
        // （phase2Started 仅用于阶段二用户插话判定，避免工具后的思考窗口状态消失）。
        emitPhase(RouterExecutionPhase.connecting);
        if (isCancelled()) return cancelledOutcome();
        final ModelResponse response;
        try {
          response = await client.complete(
            ModelRequest(
              messages: requestScope.select(),
              messagesForDispatch: requestScope.hasSharedView
                  ? requestScope.select
                  : null,
              tools: requestTools,
              maxTokens: config.maxOutputTokens,
              cancellation: turn.cancellation,
              onRetry: (int attempt, Duration _, String reason) {
                emitPhase(
                  RouterExecutionPhase.retrying,
                  retryAttempt: attempt,
                  retryReason: reason,
                );
              },
              onPhaseChange: (String wirePhase) {
                switch (wirePhase) {
                  case 'connecting':
                    emitPhase(RouterExecutionPhase.connecting);
                  case 'thinking':
                    emitPhase(RouterExecutionPhase.thinking);
                  case 'streaming':
                    emitPhase(RouterExecutionPhase.streaming);
                }
              },
              // 正文与状态位在同一处一起折：正文走 [RouterTurn.onTextDelta]，
              // 已闭合的 [[status:…]] 走 [RouterTurn.onStatusPhrase]。
              onTextDelta: (String full) {
                if (isCancelled()) return;
                final ({String visible, String? statusPhrase}) step =
                    advanceStreamStatus(previous: streamStatusPrev, full: full);
                streamStatusPrev = step.visible;
                turn.onStatusPhrase?.call(step.statusPhrase);
                if (step.visible.isEmpty) return;
                turn.onTextDelta?.call(step.visible);
              },
            ),
          );
        } on ModelException catch (error) {
          if (isCancelled()) return cancelledOutcome();
          ledger.onTurnFailed(
            turn.admittedIds,
            sideEffectStarted: turn.sideEffectStarted,
          );
          return TurnOutcome(
            turnId: turn.turnId,
            intermediateReplies: said,
            timeline: timeline,
            finalReply: '',
            toolCalls: records,
            modelCalls: modelCalls,
            usage: usage,
            lastCallUsage: lastCallUsage,
            error: error.code,
            contextOverflow: error.isContextOverflow,
          );
        }
        stopwatch.stop();
        modelCalls++;
        lastCallUsage = response.usage;
        final ModelUsage responseUsage = response.usage;
        final bool responseReported = responseUsage.isRealSample;
        final int unreportedSamples =
            usage.unreportedSamples + (responseUsage.hasCompleteSample ? 0 : 1);
        final bool hasReportedSample =
            usage.isRealSample || responseUsage.isRealSample;
        final bool allSamplesComplete =
            hasReportedSample && unreportedSamples == 0;
        usage = ModelUsage(
          promptTokens:
              usage.promptTokens +
              (responseReported && responseUsage.promptTokensKnown
                  ? responseUsage.promptTokens
                  : 0),
          completionTokens:
              usage.completionTokens +
              (responseReported && responseUsage.completionTokensKnown
                  ? responseUsage.completionTokens
                  : 0),
          cachedPromptTokens:
              usage.cachedPromptTokens +
              (responseReported && responseUsage.cachedPromptTokensKnown
                  ? responseUsage.cachedPromptTokens
                  : 0),
          isRealSample: hasReportedSample,
          promptTokensKnown: allSamplesComplete,
          completionTokensKnown: allSamplesComplete,
          cachedPromptTokensKnown: allSamplesComplete,
          unreportedSamples: unreportedSamples,
        );
        // 即使适配器无视取消、把迟到的模型结果送回，也不得开始新动作。
        if (isCancelled()) return cancelledOutcome();
        final WireTapObserver? tap = wireTapObserver;
        if (tap != null) {
          final String tailPreview = response.content.trim();
          final bool truncatedPreview = _isTruncatedFinish(
            response.finishReason,
          );
          final bool callSilent =
              !response.wantsTools &&
              turn.allowSilent &&
              (tailPreview == kSilentReplyMarker ||
                  (tailPreview.isEmpty && !truncatedPreview)) &&
              said.isEmpty;
          if (tap is InMemoryWireTapObserver) {
            tap.capture(
              turnId: turn.turnId,
              callIndex: modelCalls,
              generation: turn.generation,
              messages: requestScope.selected,
              toolSchemas: requestTools,
              usage: response.usage,
              finishReason: response.finishReason,
              toolCallNames: <String>[
                for (final ModelToolCall c in response.toolCalls) c.name,
              ],
              silent: callSilent,
              durationMs: stopwatch.elapsedMilliseconds,
            );
          } else {
            final List<String> hashes = <String>[
              for (final ModelMessage m in requestScope.selected)
                hashModelMessage(m),
            ];
            tap.onModelCall(
              WireTapRecord(
                turnId: turn.turnId,
                callIndex: modelCalls,
                generation: turn.generation,
                messageHashes: hashes,
                toolSchemasHash: hashToolSchemas(requestTools),
                commonPrefixLength: 0,
                usage: response.usage,
                finishReason: response.finishReason,
                toolCallNames: <String>[
                  for (final ModelToolCall c in response.toolCalls) c.name,
                ],
                silent: callSilent,
                durationMs: stopwatch.elapsedMilliseconds,
                messages: requestScope.selected,
              ),
            );
          }
        }

        if (!response.wantsTools) {
          final String tail = response.content.trim();
          // 截断判定：结束原因为 length / max_tokens（形态兼容见 _isTruncatedFinish）。
          final bool truncated = _isTruncatedFinish(response.finishReason);
          // 静默判据（契约 `02` §2.12.1 S-1）：正文**精确**等于标记，
          // 或正文为空且结束原因为正常停止（即非截断）。
          // 长文本里顺手写出这串字、或大小写变体，都不是静默。
          final bool markerShape = tail == kSilentReplyMarker;
          final bool emptyShape = tail.isEmpty && !truncated;
          // 本轮此前已经说过话时不算静默：静默轮的回复必须为空。
          final bool silent =
              turn.allowSilent && (markerShape || emptyShape) && said.isEmpty;

          final int? maxModelCalls = config.maxModelCalls;
          final bool canRetry =
              !retried && (maxModelCalls == null || modelCalls < maxModelCalls);
          // 静默许可不成立时模型回了精确标记 = 不合规作答（S-2）。
          final bool rejectMarker = !turn.allowSilent && markerShape;
          // 护栏①：截断且正文为空（这不是静默）。
          final bool truncatedEmpty = truncated && tail.isEmpty && said.isEmpty;
          // 护栏③：纯文本伪工具标签（工具调用为空时才判）。
          final bool fakeTag =
              records.isEmpty && _hasFakeToolTag(response.content);
          // 护栏②：光答应不干活（工具调用为空时才判）。
          final bool promise =
              records.isEmpty && _needsPromiseNudge(response.content);

          if (canRetry &&
              (rejectMarker || truncatedEmpty || fakeTag || promise)) {
            retried = true;
            final String nudge = rejectMarker
                ? _kSilentRejectNudge
                : truncatedEmpty
                ? _kTruncatedNudge
                : fakeTag
                ? _kFakeToolNudge
                : _kPromiseNudge;
            // 续推提醒只进内部轮次消息：不进用户气泡、不进会话历史。
            messages.add(
              ModelMessage.assistant(
                response.content,
                toolCalls: response.toolCalls,
              ),
            );
            messages.add(ModelMessage.user(nudge));
            await drainPendingMessages();
            continue;
          }

          // 重试后仍不合规：记失败，用既有稳定错误码，不新造。
          // 截断且正文为空只在系统唤醒轮判失败：用户轮的空回复由
          // 「空回复兜底文案」接住（契约 `02` §2.12.1 S-3）。
          if (rejectMarker || (truncatedEmpty && turn.allowSilent)) {
            ledger.onTurnFailed(
              turn.admittedIds,
              sideEffectStarted: turn.sideEffectStarted,
            );
            return TurnOutcome(
              turnId: turn.turnId,
              intermediateReplies: said,
              timeline: timeline,
              finalReply: '',
              toolCalls: records,
              modelCalls: modelCalls,
              usage: usage,
              lastCallUsage: lastCallUsage,
              error: ModelErrorCode.badResponse,
              retried: retried,
              truncated: truncated,
            );
          }

          // 阶段二收尾衔接：主回复生成期间若有新用户插话入队，
          // 保留已输出内容并无缝追加用户消息后开启紧邻下一回应轮。
          if (turn.pendingUserQueue != null &&
              turn.pendingUserQueue!.isNotEmpty) {
            if (tail.isNotEmpty) {
              said.add(tail);
              timeline.add(TurnLedgerItem.spoken(tail, at: DateTime.now()));
              // 这段正文已经说完了：过程通道即时交出去，页面按真实时序上屏。
              turn.onIntermediateSpoken?.call(tail);
            }
            messages.add(ModelMessage.assistant(response.content));
            await drainPendingMessages();
            retried = false;
            continue;
          }

          ledger.onTurnSucceeded(turn.admittedIds);
          return TurnOutcome(
            turnId: turn.turnId,
            intermediateReplies: said,
            timeline: timeline,
            // 终态正文只剥离伪工具标签；拼接与去重都在 [reply] 里做。
            finalReply: silent ? '' : _stripFakeToolTags(response.content),
            toolCalls: records,
            modelCalls: modelCalls,
            usage: usage,
            lastCallUsage: lastCallUsage,
            silent: silent,
            retried: retried,
            truncated: truncated,
          );
        }

        // 若调用方显式指定 maxToolRounds，按显式边界收敛；默认 null 不机械截断。
        final int? maxToolRounds = config.maxToolRounds;
        if (maxToolRounds != null && toolRounds >= maxToolRounds) {
          ledger.onTurnSucceeded(turn.admittedIds);
          final String composed = _composeReply(said, response.content);
          final String fallbackTail = response.content.trim().isNotEmpty
              ? response.content
              : (lastToolSpokenFallback ?? '');
          return TurnOutcome(
            turnId: turn.turnId,
            intermediateReplies: said,
            timeline: timeline,
            finalReply: composed.isEmpty && fallbackTail.isEmpty
                ? _fallbackReply(response, reason: 'tool_round_limit')
                : fallbackTail,
            toolCalls: records,
            modelCalls: modelCalls,
            usage: usage,
            lastCallUsage: lastCallUsage,
          );
        }
        toolRounds++;

        // 纯净聊天流：中间工具轮的思考过渡短句不再推入用户可见气泡或聊天历史，
        // 仅提取状态标签/短语刷新顶栏席位，模型上下文中照常保留完整 assistant 消息。
        final String spoken = response.content.trim();
        if (spoken.isNotEmpty) {
          final String? tagPhrase = latestStatusIn(spoken);
          final String cleanSpoken = stripStatusBlocks(spoken).trim();
          if (tagPhrase != null) {
            turn.onStatusPhrase?.call(tagPhrase);
          } else if (cleanSpoken.isNotEmpty &&
              cleanSpoken.runes.length <= kStatusPhraseMaxCodePoints) {
            final String? shortPhrase = normalizeStatusPhrase(cleanSpoken);
            if (shortPhrase != null) {
              turn.onStatusPhrase?.call(shortPhrase);
            }
          }
          if (cleanSpoken.isNotEmpty) {
            lastToolSpokenFallback = cleanSpoken;
          }
        }

        messages.add(
          ModelMessage.assistant(
            response.content,
            toolCalls: response.toolCalls,
          ),
        );
        final List<String> roundOutcomeEntries = <String>[];
        for (final ModelToolCall call in response.toolCalls) {
          emitPhase(
            RouterExecutionPhase.executingTool,
            toolName: call.name,
            argumentsJson: call.argumentsJson,
          );
          if (isCancelled()) return cancelledOutcome();
          final ToolResult result = await _invoke(call, turn.pendingUserQueue);
          final ToolCallRecord record = ToolCallRecord(
            callId: call.id,
            name: call.name,
            argumentsJson: call.argumentsJson,
            result: result,
          );
          records.add(record);
          timeline.add(TurnLedgerItem.toolCall(record));
          // 保留已经完成的动作账；后续工具、复读补救与下一次模型调用不再启动。
          if (isCancelled()) return cancelledOutcome();
          final String encodedResult = _encodeResult(result);
          // 截图走独立的 parts 通道，但 JSON 正文必须留在里面：只挂图片块会让
          // toJson() 用 parts 整体替换 content（组装规则见 toolResultParts）。
          messages.add(
            ModelMessage.tool(
              call.id,
              encodedResult,
              parts: toolResultParts(result, encodedResult),
            ),
          );

          final String callSig = _canonicalCallSignature(
            call.name,
            call.argumentsJson,
          );
          final String resultSig = _encodeResult(result);
          roundOutcomeEntries.add('$callSig=>$resultSig');
          final bool repeatedNoProgress =
              lastCallSig == callSig &&
              (!result.ok || lastCallResultSig == resultSig);
          if (repeatedNoProgress) {
            consecutiveNoProgress++;
          } else {
            lastCallSig = callSig;
            lastCallResultSig = resultSig;
            consecutiveNoProgress = 1;
          }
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
            messages.add(ModelMessage.user(_kSemanticDeadLoopNudge));
          } else {
            ledger.onTurnSucceeded(turn.admittedIds);
            final String composed = _composeReply(said, '');
            return TurnOutcome(
              turnId: turn.turnId,
              intermediateReplies: said,
              timeline: timeline,
              finalReply: composed.isEmpty
                  ? '已连续多次尝试同一操作但未取得新进展，已自动中止重复尝试，请换个方向或补充信息。'
                  : '',
              toolCalls: records,
              modelCalls: modelCalls,
              usage: usage,
              lastCallUsage: lastCallUsage,
            );
          }
        }
        await drainPendingMessages();
      }

      // 模型请求次数到顶：同样以已有内容收尾，不让一次 turn 无限打转。
      // 有正文就交正文；一次都没说过话时交空串，**不凭空补一句**。
      ledger.onTurnSucceeded(turn.admittedIds);
      return TurnOutcome(
        turnId: turn.turnId,
        intermediateReplies: said,
        timeline: timeline,
        finalReply: '',
        toolCalls: records,
        modelCalls: modelCalls,
        usage: usage,
        lastCallUsage: lastCallUsage,
      );
    } finally {
      emitPhase(RouterExecutionPhase.idle);
    }
  }

  /// 调一个工具。参数不是合法 JSON 时**不抛**：把解析错误回给模型让它自己改。
  Future<ToolResult> _invoke(
    ModelToolCall call,
    PendingUserQueue? queue,
  ) async {
    final Stopwatch sw = Stopwatch()..start();
    final Map<String, Object?> decoded;
    try {
      decoded = call.argumentsJson.trim().isEmpty
          ? const <String, Object?>{}
          : _decodeJsonObject(call.argumentsJson);
    } on FormatException {
      sw.stop();
      _logToolCall(
        call.name,
        const ToolResult.fail('bad_arguments:json'),
        sw.elapsedMilliseconds,
      );
      return const ToolResult.fail('bad_arguments:json');
    }
    Future<ToolResult> invoke() => tools.invoke(call.name, decoded);
    final result = await (queue == null
        ? invoke()
        : queue._invoke(call.name, decoded, invoke));
    sw.stop();
    _logToolCall(call.name, result, sw.elapsedMilliseconds);
    return result;
  }

  /// 记录隐私安全的工具调用诊断摘要（只记工具名、耗时、状态码与 ID，绝不记正文/路径/凭据）。
  static void _logToolCall(String name, ToolResult result, int elapsedMs) {
    final StringBuffer sb = StringBuffer(
      '工具调用 tool=$name ok=${result.ok} ms=$elapsedMs',
    );
    bool warn = !result.ok;
    if (result.error != null) {
      sb.write(' error=${result.error}');
    }
    final Map<String, Object?>? payload = result.payload;
    if (payload != null) {
      const List<String> safeKeys = <String>[
        'outcome',
        'dispatchFailureCode',
        'hostKitState',
        'hostCode',
        'reason',
        'stopMode',
        'archiveMode',
        'kind',
        'directSession',
        'retryable',
        'assignmentId',
        'sessionId',
        'count',
      ];
      for (final String key in safeKeys) {
        final Object? val = payload[key];
        if (val == null) continue;
        if (val is String || val is num || val is bool) {
          final String text = '$val'.trim();
          if (text.isEmpty || text.length > 80) continue;
          sb.write(' $key=$text');
          if (key == 'dispatchFailureCode' ||
              key == 'hostCode' ||
              (key == 'outcome' &&
                  (text == 'accept-uncertain' ||
                      text == 'session-not-found' ||
                      text == 'host-unreachable' ||
                      text == 'host_workspace_mismatch' ||
                      text == 'bad-intent' ||
                      text == 'rejected' ||
                      text == 'unavailable' ||
                      text == 'uncertain'))) {
            warn = true;
          }
        }
      }
    }
    if (warn) {
      AppLogger.instance.w(sb.toString(), tag: LogTag.router);
    } else {
      AppLogger.instance.i(sb.toString(), tag: LogTag.router);
    }
  }

  /// 工具结果回灌给模型的 JSON 文本。
  ///
  /// 直接由 [ToolResult.toJson] 编码，**不手工拼串**：手拼花括号在本文件的
  /// 第一版里就写错了（成功分支多一个 `}`），而这条路径的错误表现是
  /// 「模型看到坏 JSON 后胡编」，不报任何异常——属于最难查的一类。
  static String _encodeResult(ToolResult result) => encodeToolResult(result);

  static String _canonicalCallSignature(String name, String rawArgs) =>
      canonicalToolCallSignature(name, rawArgs);

  /// 把本轮说过的正文按出现顺序拼成一条回复，空段直接跳过。
  static String _composeReply(List<String> said, String tail) {
    final List<String> parts = <String>[
      for (final String piece in <String>[...said, tail])
        if (piece.trim().isNotEmpty) piece.trim(),
    ];
    return parts.join('\n\n');
  }

  static String _fallbackReply(
    ModelResponse response, {
    required String reason,
  }) {
    final String said = response.content.trim();
    if (said.isNotEmpty) return said;
    return '（本轮工具轮数已达上限：$reason）';
  }
}
