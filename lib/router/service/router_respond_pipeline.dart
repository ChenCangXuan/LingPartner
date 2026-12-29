/// Router 对话响应执行管线。
///
/// 将单轮 `respond` 编排为清晰阶段：
/// 1. 活动时钟与审计队列预热；
/// 2. 人格输入绑定与代际冻结；
/// 3. 上下文装配与 `<partner_senses>` 感官信封构建（委托 [RouterContextStage]）；
/// 4. 模型与工具循环（含上下文溢出自动折叠与历史裁剪重试）；
/// 5. 归档判定、轮尾折叠与结果封装。
library;

import '../../core/logging/app_logger.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../partner/persona_inputs.dart';
import '../../partner/persona_renderer.dart';
import '../../partner/self_state_computer.dart';
import '../archive.dart';
import '../budget.dart';
import '../chain_recall.dart';
import '../context_assembler.dart';
import '../event_batch.dart';
import '../model_client.dart';
import '../projection_store.dart';
import '../recall_service.dart';
import '../router_loop.dart';
import '../segment_digest.dart';
import '../session_rotation.dart';
import '../session_window.dart';
import '../standing_summary.dart';
import '../tools/assignment_tools.dart'
    show SubmittedWorkspaceFiles, runWithTurnDispatchedAssignments;
import '../tools/outreach_tools.dart'
    show withPromiseDelivery, withSingleReminder;
import 'router_context_stage.dart';
import 'router_segment_fold_runner.dart';
import 'router_turn_models.dart';

/// 路由响应管线与 [RouterService] 门面之间的端口集合。
class RouterRespondPorts {
  const RouterRespondPorts({
    required this.memoryStore,
    required this.budget,
    required this.batchLimits,
    required this.archivePolicy,
    required this.archiveSequencePrefix,
    required this.defaultContextWindow,
    required this.fallbackContextWindow,
    required this.recallService,
    required this.standingSummary,
    required this.standingInputProvider,
    required this.projectionStore,
    required this.segmentDigest,
    required this.sessionWindow,
    required this.generationProvider,
    required this.foldRunner,
    required this.archiveSinkProvider,
    required this.composeSystemPrompt,
    required this.readPortraitPrompt,
    required this.allowsSharedUserBackground,
    required this.snapshotPersona,
    required this.rotateGeneration,
    required this.matchPromotionRules,
    required this.assembleStanding,
    required this.invokeRecall,
    required this.assembleContext,
    required this.buildAttentionBatch,
    required this.runLoopTurn,
    required this.evaluateArchive,
    required this.onTurnPrepared,
  });

  final MemoryStore memoryStore;
  final ContextBudget budget;
  final BatchLimits batchLimits;
  final ArchivePolicy archivePolicy;
  final String archiveSequencePrefix;
  final int? defaultContextWindow;
  final int fallbackContextWindow;
  final RecallService? recallService;
  final StandingSummary? standingSummary;
  final StandingInputProvider? standingInputProvider;
  final ProjectionStore? projectionStore;
  final SegmentDigest? segmentDigest;
  final SessionWindow? sessionWindow;
  final GenerationState Function() generationProvider;
  final RouterSegmentFoldRunner foldRunner;
  final ArchiveDecisionSink? Function() archiveSinkProvider;
  final String Function(String personaText) composeSystemPrompt;
  final Future<PortraitPrompt?> Function(PartnerTurnRequest request)
  readPortraitPrompt;
  final bool Function(String personaKey) allowsSharedUserBackground;
  final PersonaSnapshot Function({
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    required SelfState? selfState,
    required PortraitPrompt? portrait,
    required bool sharedPortraitAllowed,
  })
  snapshotPersona;
  final void Function(String reason) rotateGeneration;
  final List<String> Function(
    NextRoundPromoter promoter,
    PromotionContext context,
    ObjectAffinity? affinity,
  )
  matchPromotionRules;
  final StandingProjection Function(
    StandingSummary summary,
    StandingInput input,
  )
  assembleStanding;
  final Future<List<RecallItem>> Function(
    RecallService service,
    RecallQuery query,
  )
  invokeRecall;
  final AssemblyOutput Function(AssemblyInput input) assembleContext;
  final BatchResult Function(List<AttentionItem> items, BatchLimits limits)
  buildAttentionBatch;
  final Future<TurnOutcome> Function(RouterTurn turn) runLoopTurn;
  final ArchiveDecision Function({
    required ArchivePolicy policy,
    required int usedTokens,
    required int contextWindow,
  })
  evaluateArchive;
  final void Function(RouterTurn turn) onTurnPrepared;
}

/// 对话响应分阶段执行器。
class RouterRespondPipeline {
  RouterRespondPipeline({required this.ports});

  final RouterRespondPorts ports;

  late final RouterContextStage _contextStage = RouterContextStage(
    budget: ports.budget,
    batchLimits: ports.batchLimits,
    recallService: ports.recallService,
    standingSummary: ports.standingSummary,
    standingInputProvider: ports.standingInputProvider,
    projectionStore: ports.projectionStore,
    composeSystemPrompt: ports.composeSystemPrompt,
    matchPromotionRules: ports.matchPromotionRules,
    assembleStanding: ports.assembleStanding,
    invokeRecall: ports.invokeRecall,
    assembleContext: ports.assembleContext,
    buildAttentionBatch: ports.buildAttentionBatch,
  );

  int _archiveSeq = 0;

  /// 壳侧重发入口：跳数累积不清零。
  RecallQuery? redeliverLastRecall() => _contextStage.redeliverLastRecall();

  /// 执行一轮对话。
  Future<PartnerTurnResult> execute(PartnerTurnRequest request) async {
    final bool allowSilent = _effectiveAllowSilent(request);
    if (!allowSilent) {
      PartnerActivityClock.shared.beginTurn(request.now);
    }

    try {
      await ports.foldRunner.flushFoldAuditQueue();
      ports.foldRunner.resetForTurn(request.personaKey);

      // 阶段一：绑定人格输入并取当前代际冻结快照。
      final ({
        List<NarrativeSegment> narrative,
        PortraitPrompt? portrait,
      bool portraitAllowedWhenRead,
        SelfState? selfState,
      })
      bound = await _bindPersonaInputs(request);
      final bool allowedAtBinding = bound.portraitAllowedWhenRead &&
          ports.allowsSharedUserBackground(request.personaKey);
      final PersonaSnapshot preparedPersona = ports.snapshotPersona(
        narrative: bound.narrative,
        coreMemoryIndex: request.coreMemoryIndex,
        now: request.now,
        selfState: bound.selfState,
        portrait: bound.portrait,
        sharedPortraitAllowed: allowedAtBinding,
      );

      // 阶段二与三：上下文装配、感官信封与 RouterTurn 构造。
      final ContextStageResult preparedContext = await _contextStage.prepare(
        request,
        preparedPersona,
      );
      bool stillAllowsSharedBackground() =>
          ports.allowsSharedUserBackground(request.personaKey);
      final PersonaSnapshot persona = stillAllowsSharedBackground()
          ? preparedPersona
          : preparedPersona.withoutSharedPortrait();
      final ContextStageResult contextStage = stillAllowsSharedBackground()
          ? preparedContext
          : preparedContext.ownRelationScope?.call() ?? preparedContext;
      final RouterTurn turn = _contextStage.buildTurn(
        request: request,
        persona: persona,
        contextStage: contextStage,
        allowSilent: allowSilent,
        allowsSharedUserBackground: stillAllowsSharedBackground,
      );
      ports.onTurnPrepared(turn);

      // 阶段四：模型与工具循环（含溢出自动折叠与历史裁剪重试）。
      final bool automatic = request.userText.trim().isEmpty &&
          request.userContentParts.isEmpty && request.onInjectedUserMessages == null;
      final TurnOutcome outcome = automatic
          ? await withPromiseDelivery(
              contextStage.batch.admitted,
              () => withSingleReminder(
                contextStage.batch.admitted,
                () => _runLoopWithOverflowRecovery(turn),
              ),
            )
          : await _runLoopWithOverflowRecovery(
              turn,
              submittedWorkspaceFiles: request.submittedWorkspaceFiles,
            );
      if (allowSilent && outcome.ok && !outcome.silent) {
        PartnerActivityClock.shared.record(request.now);
      }

      // 阶段五：归档水位评估与落盘触发。
      final ({
        int window,
        int occupiedTokens,
        bool archived,
        bool ended,
        String? archiveId,
      })
      archiveStage = await _handlePostTurnArchive(
        request: request,
        assembly: contextStage.assembly,
        outcome: outcome,
      );

      _logTurnCompletion(
        turnId: turn.turnId,
        persona: persona,
        outcome: outcome,
        batch: contextStage.batch,
      );

      // 阶段六：轮尾分段折叠（带安全阀）与结果封装。
      final FoldResult? foldResult = outcome.silent ||
          outcome.error == ModelErrorCode.cancelled ||
          request.cancellation?.isCancelled == true
          ? null
          : await ports.foldRunner.runSegmentFold(
              enforceSafetyValve: true,
              occupancy: outcome.contextOccupancyUsage,
              occupiedTokens: archiveStage.occupiedTokens,
              archivePolicy: ports.archivePolicy,
              contextWindow: archiveStage.window,
            );

      return PartnerTurnResult(
        turnId: turn.turnId,
        reply: outcome.reply,
        assembly: contextStage.assembly,
        batch: contextStage.batch,
        outcome: outcome,
        personaText: persona.text,
        archiveTriggered: archiveStage.archived,
        archiveId: archiveStage.archiveId,
        archiveEnded: archiveStage.ended,
        recallItems: contextStage.recallItems,
        standingText: contextStage.standingText,
        foldResult: foldResult,
        foldUnavailableReason: ports.foldRunner.unavailableReason,
      );
    } finally {
      if (!allowSilent) {
        PartnerActivityClock.shared.endTurn();
      }
    }
  }

  /// 有效静默许可：强开口项强制关闭静默许可。
  bool _effectiveAllowSilent(PartnerTurnRequest request) {
    if (!request.allowSilent) return false;
    for (final AttentionItem item in request.events) {
      if (item.kind == AttentionKind.approvalRequest ||
          item.kind == AttentionKind.promiseOrSilence ||
          item.kind == AttentionKind.reminderDue) {
        return false;
      }
    }
    return true;
  }

  Future<
    ({
      List<NarrativeSegment> narrative,
      PortraitPrompt? portrait,
      bool portraitAllowedWhenRead,
      SelfState? selfState,
    })
  >
  _bindPersonaInputs(PartnerTurnRequest request) async {
    final GenerationState generation = ports.generationProvider();
    generation.consumeInvalidationAndRotate();

    final String l0Body =
        request.l0Body ??
        await readL0Body(
          store: ports.memoryStore,
          personaKey: request.personaKey,
        );
    final List<NarrativeSegment> narrative =
        request.narrative ??
        await readActiveNarrative(
          store: ports.memoryStore,
          personaKey: request.personaKey,
        );
    final SelfState? selfState =
        request.selfState ?? await _readSelfState(request);
    final bool portraitAllowedWhenRead =
        ports.allowsSharedUserBackground(request.personaKey);
    final PortraitPrompt? portrait = portraitAllowedWhenRead
        ? await ports.readPortraitPrompt(request)
        : null;
    generation.bindPersona(personaKey: request.personaKey, l0Body: l0Body);
    final PersonaSnapshot? frozenBefore = generation.frozenSnapshot;
    if (frozenBefore == null) {
      return (
        narrative: narrative,
        portrait: portrait,
        portraitAllowedWhenRead: portraitAllowedWhenRead,
        selfState: selfState,
      );
    }
    if (frozenBefore.personaKey != request.personaKey) {
      ports.rotateGeneration('persona_switch:${request.personaKey}');
    } else if ((generation.frozenL0Body ?? '').isEmpty && l0Body.isNotEmpty) {
      ports.rotateGeneration('l0_late_bind');
    }
    return (
        narrative: narrative,
        portrait: portrait,
        portraitAllowedWhenRead: portraitAllowedWhenRead,
        selfState: selfState,
      );
  }

  Future<SelfState?> _readSelfState(PartnerTurnRequest request) async {
    try {
      final String? raw = await ports.memoryStore.readRaw(
        request.personaKey,
        MemoryArea.selfState.segment,
      );
      if (raw == null || raw.isEmpty) return null;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null || doc.status != MemoryStatus.active) return null;
      return SelfState.tryParse(doc.frontMatter);
    } catch (_) {
      return null;
    }
  }

  Future<TurnOutcome> _runLoopWithOverflowRecovery(
    RouterTurn turn, {
    SubmittedWorkspaceFiles Function()? submittedWorkspaceFiles,
  }) async {
    final ModelCancellation? cancellation = turn.cancellation;
    final bool Function()? isCancelled =
        cancellation == null ? null : () => cancellation.isCancelled;
    TurnOutcome outcome = await runWithTurnDispatchedAssignments(
      () => ports.runLoopTurn(turn),
      isCancelled: isCancelled,
      submittedWorkspaceFiles: submittedWorkspaceFiles,
      inputRef: turn.inputRef,
      inputRefAmbiguous: turn.inputRefAmbiguous,
    );
    if (!outcome.contextOverflow || cancellation?.isCancelled == true) {
      return outcome;
    }

    final bool folded =
        ports.segmentDigest != null &&
        ports.sessionWindow != null &&
        (await ports.foldRunner.runSegmentFold())?.folded == true;
    final List<ModelMessage> compactedHistory = _compactOverflowHistory(
      turn.historyMessages,
    );
    if (cancellation?.isCancelled != true &&
        (compactedHistory.length < turn.historyMessages.length || folded)) {
      AppLogger.instance.w(
        'router-context-overflow-recover '
        'before=${turn.historyMessages.length} '
        'after=${compactedHistory.length} folded=$folded',
        tag: LogTag.router,
      );
      outcome = await runWithTurnDispatchedAssignments(
        () => ports.runLoopTurn(
          RouterTurn(
            turnId: '${turn.turnId}-overflow-retry',
            systemPrompt: turn.systemPrompt,
            systemPromptWithoutSharedPortrait: turn.systemPromptWithoutSharedPortrait,
            allowsSharedUserBackground: turn.allowsSharedUserBackground,
            userText: turn.userText,
            userTextWithoutSharedRelations: turn.userTextWithoutSharedRelations,
            userContentParts: turn.userContentParts,
            inputRef: turn.inputRef,
            inputRefAmbiguous: turn.inputRefAmbiguous,
            admittedIds: turn.admittedIds,
            historyMessages: compactedHistory,
            generation: turn.generation,
            sideEffectStarted: turn.sideEffectStarted,
            allowSilent: turn.allowSilent,
            cancellation: turn.cancellation,
            pendingUserQueue: turn.pendingUserQueue,
            onPhaseChange: turn.onPhaseChange,
            onTextDelta: turn.onTextDelta,
            onIntermediateSpoken: turn.onIntermediateSpoken,
            onStatusPhrase: turn.onStatusPhrase,
            onInjectedUserMessages: turn.onInjectedUserMessages,
          ),
        ),
        isCancelled: isCancelled,
        submittedWorkspaceFiles: submittedWorkspaceFiles,
        inputRef: turn.inputRef,
        inputRefAmbiguous: turn.inputRefAmbiguous,
      );
    }
    return outcome;
  }

  Future<
    ({
      int window,
      int occupiedTokens,
      bool archived,
      bool ended,
      String? archiveId,
    })
  >
  _handlePostTurnArchive({
    required PartnerTurnRequest request,
    required AssemblyOutput assembly,
    required TurnOutcome outcome,
  }) async {
    final int window =
        request.contextWindow ??
        ports.defaultContextWindow ??
        ports.fallbackContextWindow;
    final ModelUsage occupancy = outcome.contextOccupancyUsage;
    final int rawOccupied = occupancy.isRealSample
        ? occupancy.totalTokens
        : assembly.budgetReport.usedTotal + occupancy.totalTokens;
    final int freedByCompression = outcome.compressedNetFreedTokens;
    final int occupiedTokens = rawOccupied > freedByCompression
        ? rawOccupied - freedByCompression
        : 0;
    final ArchiveDecision decision = ports.evaluateArchive(
      policy: ports.archivePolicy,
      usedTokens: occupiedTokens,
      contextWindow: window,
    );
    String? archiveId;
    bool archived = false;
    bool ended = false;
    final bool shouldRequestArchive = decision.shouldArchive &&
        !outcome.silent &&
        outcome.error != ModelErrorCode.cancelled &&
        request.cancellation?.isCancelled != true;
    if (shouldRequestArchive) {
      final FoldResult? fallbackFold = await ports.foldRunner.runSegmentFold();
      AppLogger.instance.i(
        '归档前折叠 folded=${fallbackFold?.folded ?? 'none'} '
        'span=${fallbackFold == null ? '-' : '${fallbackFold.startSeq}-${fallbackFold.endSeq}'} '
        'reason=${ports.foldRunner.unavailableReason ?? 'none'}',
        tag: LogTag.router,
      );
      final ArchiveDecisionSink? sink = ports.archiveSinkProvider();
      if (sink != null) {
        try {
          final ({bool ended, String? archiveId}) result = await sink(
            decision,
            request.now,
            request.personaKey,
          );
          ended = result.ended;
          archiveId = result.ended ? result.archiveId : null;
          archived = ended && archiveId != null;
          if (result.ended) {
            ports.rotateGeneration('archive:${result.archiveId ?? 'forced'}');
          }
          AppLogger.instance.i(
            '归档钩子 ratio=${decision.effectiveRatio.toStringAsFixed(3)} '
            'ended=${result.ended} archived=$archived '
            'id=${archiveId ?? 'none'}',
            tag: LogTag.router,
          );
        } catch (error) {
          AppLogger.instance.w(
            '归档钩子失败 type=${error.runtimeType}',
            tag: LogTag.router,
          );
        }
      } else {
        _archiveSeq++;
        archiveId = SessionArchive.makeId(
          now: request.now,
          sequence: _archiveSeq,
          prefix: ports.archiveSequencePrefix,
        );
        AppLogger.instance.w(
          '归档触发 ratio=${decision.effectiveRatio.toStringAsFixed(3)} '
          'id=$archiveId',
          tag: LogTag.router,
        );
        ports.rotateGeneration('archive:$archiveId');
        archived = true;
        ended = true;
      }
    }
    return (
      window: window,
      occupiedTokens: occupiedTokens,
      archived: archived,
      ended: ended,
      archiveId: archiveId,
    );
  }

  void _logTurnCompletion({
    required String turnId,
    required PersonaSnapshot persona,
    required TurnOutcome outcome,
    required BatchResult batch,
  }) {
    AppLogger.instance.i(
      '人格段 persona=${persona.text.length}chars '
      'lang=${persona.text.contains('始终说中文')} '
      'gen=${persona.generation}',
      tag: LogTag.router,
    );
    AppLogger.instance.i(
      '对话轮完成 turn=$turnId calls=${outcome.modelCalls} '
      'tools=${outcome.toolCalls.length} tokens=${outcome.usage.totalTokens} '
      'admitted=${batch.admitted.length} deferred=${batch.deferred.length}',
      tag: LogTag.router,
    );
  }

  static List<ModelMessage> _compactOverflowHistory(
    List<ModelMessage> history,
  ) {
    if (history.isEmpty) return const <ModelMessage>[];
    final int half = (history.length + 1) ~/ 2;
    for (int i = half; i < history.length; i++) {
      if (history[i].role == 'user') {
        return List<ModelMessage>.unmodifiable(history.sublist(i));
      }
    }
    return const <ModelMessage>[];
  }
}
