/// 单轮全双工对话执行器。
///
/// 负责单轮的准入检查、人格与代际准备、上下文与延续桥装配、流式与并发注入回调构建、
/// `RouterService.respond` 执行与中断/异常处理；响应后的写回与终态结算委托给 [TurnOutcomeSettler]。
library;

import 'dart:convert';

import '../../core/logging/app_logger.dart';
import '../../partner/persona_renderer.dart';
import '../../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import '../assembly_inputs_source.dart';
import '../event_batch.dart';
import '../input_ref.dart';
import '../model_client.dart';
import '../production_assembly_ledger.dart';
import '../router_loop.dart';
import '../router_service.dart';
import '../session_window.dart';
import '../session_window_session.dart';
import '../status_tag.dart';
import '../tools/outreach_tools.dart'
    show OutreachToolNames, admittedReminderKey, reminderBubbleKey;
import 'generation_rotation_coordinator.dart';
import 'post_turn_compressor.dart';
import 'runner_inputs_reader.dart';
import 'runner_models.dart';
import 'turn_outcome_settler.dart';
import 'turn_scheduler.dart';
import 'turn_writeback_coordinator.dart';

part 'full_duplex_prepared_inputs.dart';

/// 单轮全双工对话执行器（由 [PartnerConversationRunner] 编排驱动）。
class FullDuplexTurnExecutor {
  FullDuplexTurnExecutor({
    required this.personaKey,
    required this.sessionId,
    required this.assemblyEntry,
    required this.sessionFactory,
    required this.invokeRespond,
    required this.runInTurnScope,
    required this.clock,
    required this.windowSessionGetter,
    required this.inputsReader,
    required this.generationCoordinator,
    required this.compressionCoordinator,
    required this.scheduler,
    required this.writeBack,
    required this.settler,
    required this.onRangeCompressed,
    required this.onStreamDeltaGetter,
    required this.onIntermediateSpokenGetter,
    required this.takeSilentUiReceipts,
  });

  final String personaKey;
  final String sessionId;
  final String assemblyEntry;
  final RouterService Function() sessionFactory;
  final Future<PartnerTurnResult> Function(
    RouterService service,
    PartnerTurnRequest request,
  ) invokeRespond;
  final Future<FullDuplexStepResult> Function(
    Future<FullDuplexStepResult> Function() body,
  ) runInTurnScope;
  final DateTime Function() clock;
  final PartnerSessionWindowSession? Function() windowSessionGetter;
  final RunnerInputsReader inputsReader;
  final GenerationRotationCoordinator generationCoordinator;
  final PostTurnCompressionCoordinator compressionCoordinator;
  final TurnScheduler scheduler;
  final TurnWriteBackCoordinator writeBack;
  final TurnOutcomeSettler settler;
  final Future<void> Function(int startSeq, int endSeq)? onRangeCompressed;
  final void Function(String text)? Function() onStreamDeltaGetter;
  final void Function(String text)? Function() onIntermediateSpokenGetter;
  final List<String> Function(String sessionId) takeSilentUiReceipts;

  /// 执行单个全双工轮次步（支持阶段一抢占回退与阶段二流式注入）。
  Future<FullDuplexStepResult> execute({
    required List<PendingUserMessage> entriesToAppend,
    required PreemptedSeed? seed,
    String? surfaceHint,
    required bool userInitiated,
    required bool allowSilent,
    required int epoch,
    required ActiveUserTurn? activeTurn,
  }) async {
    final messages = [...?seed?.messages, ...entriesToAppend];
    final text = messages.map((m) => m.text).where((t) => t.isNotEmpty).join('\n\n');

    writeBack.resetForNewTurn();
    settler.resetForNewTurn();

    final PartnerReply? blockedReply = writeBack.checkWriteGateBlocked();
    if (blockedReply != null) {
      return (reply: blockedReply, supersededInPhase1: false, nextSeed: null);
    }

    if (userInitiated && epoch != scheduler.cancelEpoch) {
      AppLogger.instance.i('用户轮次在开跑前被中止', tag: LogTag.router);
      return (
        reply: PartnerReply.cancelled(),
        supersededInPhase1: false,
        nextSeed: null,
      );
    }

    final RouterService service = sessionFactory();
    final List<SessionEntry> newEntries = <SessionEntry>[];
    int? currentTurnUserSeq;

    return runInTurnScope(() async {
      List<AttentionItem> unsettledDelivery = const <AttentionItem>[];
      try {
        final _PreparedTurnBase base = await _prepareTurnBase(
          entriesToAppend: entriesToAppend,
          seed: seed,
          at: entriesToAppend.last.at,
          userInitiated: userInitiated,
          newEntries: newEntries,
        );
        currentTurnUserSeq = base.currentTurnUserSeq;

        final FullDuplexStepResult? afterAppendInterruption =
            await _checkInterruption(
              userInitiated: userInitiated,
              epoch: epoch,
              activeTurn: activeTurn,
              newEntries: newEntries,
              messages: messages,
              currentTurnUserSeq: currentTurnUserSeq,
              cancelReasonLog: '用户轮次已中止，保留用户句并丢弃回答侧',
            );
        if (afterAppendInterruption != null) return afterAppendInterruption;

        final _PreparedRequestContext ctx = await _prepareRequestContext(
          service: service,
          winSession: base.winSession,
          now: base.now,
          text: text,
          messages: messages,
          surfaceHint: surfaceHint,
          userInitiated: userInitiated,
          currentTurnUserSeq: currentTurnUserSeq,
        );

        final FullDuplexStepResult? beforeSendInterruption =
            await _checkInterruption(
              userInitiated: userInitiated,
              epoch: epoch,
              activeTurn: activeTurn,
              newEntries: newEntries,
              messages: messages,
              currentTurnUserSeq: currentTurnUserSeq,
              cancelReasonLog: '用户轮次在发请求前被中止，保留用户句并丢弃回答侧',
            );
        if (beforeSendInterruption != null) return beforeSendInterruption;

        final PartnerTurnRequest request = _buildTurnRequest(
          base: base,
          ctx: ctx,
          messages: messages,
          userInitiated: userInitiated,
          allowSilent: allowSilent,
          epoch: epoch,
          activeTurn: activeTurn,
          newEntries: newEntries,
        );
        unsettledDelivery = request.events
            .where(
              (AttentionItem item) =>
                  item.hasDeliverySettlement || item.hasCareDecision,
            )
            .toList(growable: false);

        final PartnerTurnResult result = await invokeRespond(service, request);

        settler.recordProductionRound(base.now);
        final Future<void>? deferredRequeue = inputsReader.requeueDeferred(
          result.batch,
        );
        if (deferredRequeue != null) await deferredRequeue;
        unsettledDelivery = result.batch.admitted
            .where(
              (AttentionItem item) =>
                  item.hasDeliverySettlement || item.hasCareDecision,
            )
            .toList(growable: false);

        final FullDuplexStepResult? afterResponseInterruption =
            await _checkInterruption(
              userInitiated: userInitiated,
              epoch: epoch,
              activeTurn: activeTurn,
              newEntries: newEntries,
              messages: messages,
              currentTurnUserSeq: currentTurnUserSeq,
              cancelReasonLog: '用户轮次在飞期间被中止，保留用户句并丢弃回答侧',
              preemptLog: '阶段一抢占合入：已中止未吐字草案并合入后续用户输入',
            );
        if (afterResponseInterruption != null) {
          final Future<void>? deliveryRequeue = inputsReader
              .requeueDeliveryItems(unsettledDelivery);
          if (deliveryRequeue != null) await deliveryRequeue;
          unsettledDelivery = const <AttentionItem>[];
          return afterResponseInterruption;
        }

        final PartnerReply settledReply = await settler.settle(
          result: result,
          winSession: base.winSession,
          now: base.now,
          userInitiated: userInitiated,
          newEntries: newEntries,
        );
        unsettledDelivery = const <AttentionItem>[];
        return (
          reply: _withAdmittedContext(
            settledReply,
            result,
            hasUserInput: userInitiated ||
                request.userText.trim().isNotEmpty ||
                request.userContentParts.isNotEmpty,
          ),
          supersededInPhase1: false,
          nextSeed: null,
        );
      } on ModelException catch (error) {
        final Future<void>? deliveryRequeue = inputsReader
            .requeueDeliveryItems(unsettledDelivery);
        if (deliveryRequeue != null) await deliveryRequeue;
        return _handleModelException(
          error: error,
          userInitiated: userInitiated,
          epoch: epoch,
          activeTurn: activeTurn,
          newEntries: newEntries,
          messages: messages,
          currentTurnUserSeq: currentTurnUserSeq,
        );
      } catch (error) {
        final Future<void>? deliveryRequeue = inputsReader
            .requeueDeliveryItems(unsettledDelivery);
        if (deliveryRequeue != null) await deliveryRequeue;
        return _handleUnexpectedError(
          error: error,
          userInitiated: userInitiated,
          epoch: epoch,
          newEntries: newEntries,
        );
      } finally {
        windowSessionGetter()?.activeTurnExcludeSeq = null;
        service.close();
      }
    });
  }

  /// 阶段 1：读取 L0/L1 人格输入、处理轮前代际切换并追加本轮用户条目。
  Future<_PreparedTurnBase> _prepareTurnBase({
    required List<PendingUserMessage> entriesToAppend,
    required PreemptedSeed? seed,
    required DateTime at,
    required bool userInitiated,
    required List<SessionEntry> newEntries,
  }) async {
    final String l0Body = await inputsReader.readL0Body();
    final List<NarrativeSegment> narrative = await inputsReader.readNarrative();
    AppLogger.instance.i(
      '人格输入 l0=${l0Body.length}chars l1=${narrative.length}seg '
      'reader=${inputsReader.hasL0BodyReader ? 'set' : 'null'}',
      tag: LogTag.router,
    );
    final DateTime now = at.microsecondsSinceEpoch == 0 ? clock() : at;
    final PartnerSessionWindowSession? winSession = windowSessionGetter();
    if (winSession != null) {
      await generationCoordinator.prepareForTurn(
        winSession: winSession,
        now: now,
      );
    }
    final int? currentTurnUserSeq = userInitiated
        ? writeBack.appendUserEntriesForTurn(
            entriesToAppend: entriesToAppend,
            sink: newEntries,
            seedMinExcludeSeq: seed?.minExcludeSeq,
          )
        : null;
    return _PreparedTurnBase(
      l0Body: l0Body,
      narrative: narrative,
      now: now,
      winSession: winSession,
      currentTurnUserSeq: currentTurnUserSeq,
    );
  }

  /// 阶段 2：等待后台压缩落定、必要时执行紧急压缩、投影历史并读取上下文输入与延续桥。
  Future<_PreparedRequestContext> _prepareRequestContext({
    required RouterService service,
    required PartnerSessionWindowSession? winSession,
    required DateTime now,
    required String text,
    required List<PendingUserMessage> messages,
    required String? surfaceHint,
    required bool userInitiated,
    required int? currentTurnUserSeq,
  }) async {
    await compressionCoordinator.waitIfInFlight();
    if (winSession != null) {
      if (onRangeCompressed != null) {
        winSession.onRangeCompressed = onRangeCompressed;
      }
      winSession.activeTurnExcludeSeq = currentTurnUserSeq;
      winSession.lastEffectiveWindow =
          service.defaultContextWindow ?? ContractDefaults.contextWindow;
      await compressionCoordinator.maybeRunEmergencyCompression(
        winSession: winSession,
        now: now,
      );
    }
    final List<ModelMessage> historyMessages =
        winSession?.buildHistoryModelMessages() ?? const <ModelMessage>[];
    final TurnInputs inputs = await inputsReader.readInputs(
      now: now,
      request: text,
      generationLabel: generationCoordinator.generationLabel,
    );
    AppLogger.instance.i(
      '装配输入 recall=${inputs.recallCandidates.length} '
      'standing=${inputs.standingText.length} '
      'index=${inputs.indexIds.length} '
      'injected=${inputs.alreadyInjected.length} '
      'segment=${inputs.activitySegment == null ? 'none' : 'present'}',
      tag: LogTag.router,
    );
    final String coreMemoryIndex = await inputsReader.readCoreMemoryIndex(
      generationCoordinator.generationLabel,
    );
    final String? turnBridge = await generationCoordinator
        .consumeOrLoadTurnBridge(winSession: winSession, now: now);
    final String? urgentAlignment = inputsReader.latestUrgentAlignmentStatus();
    final resolved = <String>[];
    for (final (i, message) in messages.indexed) {
      final body = await _resolveMessage(message);
      if (messages.length == 1) {
        resolved.add(body);
      } else {
        final source = message.inputRef?.quotedItem == null ? '，无事项引用' : '';
        resolved.add('[第${i + 1}条消息$source]\n$body');
      }
    }
    final effectiveUserText = resolved.join('\n\n');
    final String? resolvedSurfaceHint = surfaceHint ??
        (assemblyEntry == AssemblyEntry.lightweight
            ? kSurfaceHintCompactOverlay
            : (userInitiated ? kSurfaceHintFullChat : null));
    final List<String> silentReceipts = takeSilentUiReceipts(sessionId);
    return _PreparedRequestContext(
      historyMessages: historyMessages,
      inputs: inputs,
      coreMemoryIndex: coreMemoryIndex,
      turnBridge: turnBridge,
      urgentAlignment: urgentAlignment,
      effectiveUserText: effectiveUserText,
      resolvedSurfaceHint: resolvedSurfaceHint,
      silentReceipts: silentReceipts,
    );
  }

  Future<String> _resolveMessage(PendingUserMessage message) async {
    final ref = message.inputRef;
    if (ref != null && ref.targetRefs.length > 1) {
      return '[本条有多个可能的目标，须先核对，不能据此执行变更]\n${message.text}';
    }
    return inputsReader.resolveEffectiveUserText(
      text: message.text,
      effectiveAnchor: ref?.quotedItem,
    );
  }

  /// 阶段 3：组装 [PartnerTurnRequest] 与流式/相位/注入回调。
  PartnerTurnRequest _buildTurnRequest({
    required _PreparedTurnBase base,
    required _PreparedRequestContext ctx,
    required List<PendingUserMessage> messages,
    required bool userInitiated,
    required bool allowSilent,
    required int epoch,
    required ActiveUserTurn? activeTurn,
    required List<SessionEntry> newEntries,
  }) {
    final queue = activeTurn?.pendingQueue;
    queue?.resolveText = _resolveMessage;
    queue?.admit(messages);
    final allPromptParts = <ModelContentPart>[
      for (final (i, message) in messages.indexed)
        if (message.contentParts.isNotEmpty) ...[
          if (messages.length > 1)
            ModelContentPart.text('[第${i + 1}条消息的材料]'),
          ...message.contentParts,
        ],
    ];
    final upstreamInputRef = userInitiated
        ? singleUpstreamAssignmentInputRef(messages)
        : null;
    return PartnerTurnRequest(
      personaKey: personaKey,
      userText: ctx.effectiveUserText,
      userContentParts: allPromptParts,
      inputRef: upstreamInputRef,
      inputRefAmbiguous: upstreamAssignmentInputAmbiguous(
        messages,
        userInitiated: userInitiated,
      ),
      now: base.now,
      events: inputsReader.drainAttentionItems(),
      alignmentStatus: ctx.urgentAlignment,
      coreMemoryIndex: ctx.coreMemoryIndex,
      l0Body: base.l0Body,
      narrative: base.narrative,
      recallCandidates: ctx.inputs.recallCandidates,
      recallSources: ctx.inputs.recallSources,
      alreadyInjected: ctx.inputs.alreadyInjected,
      injectedFingerprints: ctx.inputs.alreadyInjectedFingerprints,
      indexIds: ctx.inputs.indexIds,
      diffNotice: ctx.inputs.diffNotice,
      activitySegment: ctx.inputs.activitySegment,
      affinities: ctx.inputs.affinities,
      bridgeText: ctx.turnBridge,
      historyMessages: ctx.historyMessages,
      allowSilent: allowSilent,
      surfaceHint: ctx.resolvedSurfaceHint,
      silentUiReceipts: ctx.silentReceipts,
      cancellation: activeTurn?.cancellation,
      submittedWorkspaceFiles: userInitiated
          ? () => (
              sessionId: sessionId,
              files:
                  queue?.unboundFiles(sessionId) ??
                  const <PendingWorkspaceFile>[],
            )
          : null,
      pendingUserQueue: activeTurn?.pendingQueue,
      onPhaseChange: userInitiated
          ? (
              RouterExecutionPhase phase, {
              String? toolName,
              String? argumentsJson,
              int? retryAttempt,
              String? retryReason,
            }) {
              if (epoch != scheduler.cancelEpoch) return;
              if (phase == RouterExecutionPhase.streaming ||
                  phase == RouterExecutionPhase.executingTool) {
                activeTurn?.hasEnteredPhase2 = true;
              }
              if (activeTurn?.superseded == true &&
                  phase == RouterExecutionPhase.idle) {
                return;
              }
              // 首字可见门控：进入 streaming 但未吐出首个可见字符前保持状态位。
              if (phase == RouterExecutionPhase.streaming) {
                if (!scheduler.isStreamingVisible) {
                  scheduler.phaseStatusNotifier.value ??= '组织回复';
                }
                return;
              }
              scheduler.isStreamingVisible = false;
              final String? nextPhrase = TurnScheduler.formatExecutionPhase(
                phase,
                toolName: toolName,
                argumentsJson: argumentsJson,
                retryAttempt: retryAttempt,
              );
              // 防闪烁：不让通用兜底词覆盖模型已给出的具体动作短语。
              if (nextPhrase == '在做' &&
                  scheduler.phaseStatusNotifier.value != null &&
                  scheduler.phaseStatusNotifier.value != '在做') {
                return;
              }
              scheduler.phaseStatusNotifier.value = nextPhrase;
            }
          : null,
      onTextDelta: userInitiated
          ? (String deltaText) {
              if (epoch != scheduler.cancelEpoch) return;
              if (activeTurn?.superseded == true) return;
              if (deltaText.trim().isNotEmpty) {
                scheduler.isStreamingVisible = true;
                scheduler.phaseStatusNotifier.value = null;
              }
              onStreamDeltaGetter()?.call(deltaText);
            }
          : null,
      onIntermediateSpoken: userInitiated
          ? (String spokenText) {
              if (epoch != scheduler.cancelEpoch) return;
              if (activeTurn?.superseded == true) return;
              onIntermediateSpokenGetter()?.call(spokenText);
            }
          : null,
      onStatusPhrase: (String? phrase) {
        if (epoch != scheduler.cancelEpoch) return;
        if (activeTurn?.superseded == true) return;
        scheduler.phaseStatusNotifier.value = normalizeStatusPhrase(phrase);
      },
      onInjectedUserMessages: userInitiated
          ? (List<PendingUserMessage> injected) {
              queue?.admit(injected);
              writeBack.appendUserEntriesForTurn(
                entriesToAppend: injected,
                sink: newEntries,
                seedMinExcludeSeq: null,
              );
            }
          : null,
    );
  }

  // 只使用本轮真正消费的事件。待处理、退回下轮的条目都不能提前抵消兜底。
  static PartnerReply _withAdmittedContext(
    PartnerReply reply,
    PartnerTurnResult result, {
    required bool hasUserInput,
  }) {
    if (!reply.ok || reply.silent || reply.hiddenReply) return reply;
    final Set<String> keys = <String>{};
    bool onlyReminders = !hasUserInput &&
        reply.proposalIds.isEmpty &&
        reply.assignmentIds.isEmpty;
    for (final AttentionItem item in result.batch.admitted) {
      final String? key = admittedReminderKey(item);
      if (key == null) {
        onlyReminders = false;
      } else {
        keys.add(key);
      }
    }
    final PartnerReplyOrigin origin = PartnerReplyOrigin.fromAdmitted(
      result.batch.admitted,
      hasUserInput: hasUserInput,
      createdWorkline: reply.assignmentIds.isNotEmpty,
    );
    if (keys.isEmpty && origin == PartnerReplyOrigin.ordinary) return reply;
    return reply.withWriteBack(
      origin: origin,
      writeBackFailed: reply.writeBackFailed,
      writeBackStatusCode: reply.writeBackStatusCode,
      foldWriteBackFailed: reply.foldWriteBackFailed,
      reminderOccurrenceIds: List<String>.unmodifiable(keys),
      isReminderOnly: keys.isNotEmpty && onlyReminders &&
          result.outcome.toolCalls.every(
            (ToolCallRecord call) => _isSameReminderTool(call, keys),
          ),
    );
  }

  // 同一触发点的发送/去重回执仍属提醒。是否真正展示，由投递侧另行确认。
  static bool _isSameReminderTool(ToolCallRecord call, Set<String> keys) {
    if (call.name != OutreachToolNames.sendBubble || !call.result.ok) {
      return false;
    }
    final Object? outcome = call.result.payload?['outcome'];
    if (outcome != 'delivered' && outcome != 'deduped') return false;
    try {
      final Object? args = jsonDecode(call.argumentsJson);
      return args is Map<String, Object?> &&
          keys.contains(reminderBubbleKey(args, keys.length == 1 ? keys.single : null));
    } on FormatException {
      return false;
    }
  }

  Future<FullDuplexStepResult?> _checkInterruption({
    required bool userInitiated,
    required int epoch,
    required ActiveUserTurn? activeTurn,
    required List<SessionEntry> newEntries,
    required List<PendingUserMessage> messages,
    required int? currentTurnUserSeq,
    required String cancelReasonLog,
    String? preemptLog,
  }) async {
    if (userInitiated && epoch != scheduler.cancelEpoch) {
      return (
        reply: await writeBack.abortKeepingUser(newEntries, cancelReasonLog),
        supersededInPhase1: false,
        nextSeed: null,
      );
    }
    if (activeTurn != null &&
        activeTurn.superseded &&
        (!activeTurn.hasEnteredPhase2 || !userInitiated) &&
        (epoch == scheduler.cancelEpoch || !userInitiated)) {
      await writeBack.persistNewEntries(newEntries, includeDigests: false);
      if (preemptLog != null) {
        AppLogger.instance.i(preemptLog, tag: LogTag.router);
      }
      return (
        reply: PartnerReply.superseded(),
        supersededInPhase1: true,
        nextSeed: PreemptedSeed(
          messages: messages,
          minExcludeSeq: currentTurnUserSeq,
        ),
      );
    }
    return null;
  }

  Future<FullDuplexStepResult> _handleModelException({
    required ModelException error,
    required bool userInitiated,
    required int epoch,
    required ActiveUserTurn? activeTurn,
    required List<SessionEntry> newEntries,
    required List<PendingUserMessage> messages,
    required int? currentTurnUserSeq,
  }) async {
    final FullDuplexStepResult? interrupted = await _checkInterruption(
      userInitiated: userInitiated,
      epoch: epoch,
      activeTurn: activeTurn,
      newEntries: newEntries,
      messages: messages,
      currentTurnUserSeq: currentTurnUserSeq,
      cancelReasonLog: '用户轮次在飞期间被中止（异常后收口），保留用户句并丢弃回答侧',
    );
    if (interrupted != null) return interrupted;
    if (newEntries.isNotEmpty) {
      await writeBack.persistNewEntries(newEntries);
    }
    return (
      reply: writeBack.withWriteBack(
        TurnOutcomeSettler.mapModelError(error.code),
      ),
      supersededInPhase1: false,
      nextSeed: null,
    );
  }

  Future<FullDuplexStepResult> _handleUnexpectedError({
    required Object error,
    required bool userInitiated,
    required int epoch,
    required List<SessionEntry> newEntries,
  }) async {
    if (userInitiated && epoch != scheduler.cancelEpoch) {
      return (
        reply: await writeBack.abortKeepingUser(
          newEntries,
          '用户轮次在飞期间被中止（异常后收口），保留用户句并丢弃回答侧',
        ),
        supersededInPhase1: false,
        nextSeed: null,
      );
    }
    if (newEntries.isNotEmpty) {
      try {
        await writeBack.persistNewEntries(newEntries);
      } catch (persistError) {
        AppLogger.instance.w(
          'history-writeback-failed type=${persistError.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    AppLogger.instance.e('伙伴对话失败', tag: LogTag.router, error: error);
    return (
      reply: writeBack.withWriteBack(
        PartnerReply.failure('internal', '我这会儿连不上，等会儿再试？'),
      ),
      supersededInPhase1: false,
      nextSeed: null,
    );
  }
}
