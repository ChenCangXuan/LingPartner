/// Router 上下文装配、常驻摘要/情境召回与 `<partner_senses>` 感官信封构建协作者。
library;

import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../worker/report_tool.dart' show kWorkerReportHandlingAppendix;
import '../budget.dart';
import '../chain_recall.dart';
import '../context_assembler.dart';
import '../attention_inbox.dart' show RecheckableAttentionItem;
import '../event_batch.dart';
import '../global_workspace_board.dart';
import '../projection_store.dart';
import '../recall.dart';
import '../recall_followup.dart';
import '../recall_service.dart';
import '../router_loop.dart';
import '../session_rotation.dart';
import '../standing_summary.dart';
import '../tools/outreach_tools.dart' show kPromiseDeliveryAppendix;
import 'router_turn_models.dart';

/// 单轮上下文装配阶段的中间产物。
class ContextStageResult {
  const ContextStageResult({
    required this.standingText,
    required this.recallItems,
    required this.assembly,
    required this.batch,
    this.globalWorkspaceBoardText = '',
    this.ownRelationScope,
  });

  final String standingText;
  final List<RecallItem> recallItems;
  final AssemblyOutput assembly;
  final BatchResult batch;
  final String globalWorkspaceBoardText;
  final ContextStageResult Function()? ownRelationScope;
}

/// 负责常驻摘要、投影来源持久化、情境召回、上下文组装与感官信封构造。
class RouterContextStage {
  RouterContextStage({
    required this.budget,
    required this.batchLimits,
    required this.recallService,
    required this.standingSummary,
    required this.standingInputProvider,
    required this.projectionStore,
    required this.composeSystemPrompt,
    required this.matchPromotionRules,
    required this.assembleStanding,
    required this.invokeRecall,
    required this.assembleContext,
    required this.buildAttentionBatch,
  });

  final ContextBudget budget;
  final BatchLimits batchLimits;
  final RecallService? recallService;
  final StandingSummary? standingSummary;
  final StandingInputProvider? standingInputProvider;
  final ProjectionStore? projectionStore;
  final String Function(String personaText) composeSystemPrompt;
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

  int _lastRecallHopsUsed = 0;
  RecallQuery? _lastRecallQuery;
  Set<String> _lastRecallVisibleIds = const <String>{};
  List<String> _lastRecallSummaries = const <String>[];

  /// 壳侧重发入口：跳数累积不清零。
  RecallQuery? redeliverLastRecall() {
    final RecallQuery? previous = _lastRecallQuery;
    if (previous == null) return null;
    return RecallQuery.forRedelivery(previous, hopsUsed: _lastRecallHopsUsed);
  }

  /// 执行本轮上下文装配：提升判定 → 常驻摘要 → token 预算 → 情境召回 → 组装与事件批。
  Future<ContextStageResult> prepare(
    PartnerTurnRequest request,
    PersonaSnapshot persona,
  ) async {
    final NextRoundPromoter promoter = NextRoundPromoter(
      budget: budget,
      affinities: request.affinities,
    );
    final PromotionContext promotionContext = PromotionContext(
      now: request.now,
      activitySegment: request.activitySegment,
    );
    final Set<String> promoteIds = <String>{
      for (final RecallCandidate candidate in request.recallCandidates)
        if (candidate.fullText != null &&
            candidate.fullText!.trim().isNotEmpty &&
            matchPromotionRules(
              promoter,
              promotionContext,
              request.affinities[candidate.id],
            ).isNotEmpty)
          candidate.id,
    };

    final standingOptions = await _runStanding(
      request,
      persona.generation,
      tokenBudget: budget.recallTokensLimit(0),
    );
    final StandingProjection? standing = standingOptions.projection;
    final String standingText = standing?.standingText ?? '';
    final int standingUsed = TokenEstimator.estimate(standingText);
    final int recallTokenBudget = budget.recallTokensLimit(standingUsed);

    final Set<String> hiddenIds = <String>{
      ...?standing?.hiddenIds,
      ...request.indexIds,
    };
    final List<RecallItem> recallItems = await _runRecall(
      request,
      persona.generation,
      tokenBudget: recallTokenBudget,
      hiddenIds: hiddenIds,
      promoteIds: promoteIds,
    );

    AssemblyOutput assembleWithStanding(String standingText) => assembleContext(
      AssemblyInput(
        personaKey: request.personaKey,
        generation: persona.generation,
        request: request.userText,
        now: request.now,
        budget: budget,
        standingText: standingText,
        recallHits: <AssemblyRecallItem>[
          for (final RecallItem it in recallItems)
            AssemblyRecallItem(
              id: it.id,
              summary: it.summary,
              kind: it.type,
              score: it.score,
              promoted: it.promoted,
              bodyFragment: it.bodyFragment,
            ),
        ],
        activitySegment: request.activitySegment,
        alignmentStatus: request.alignmentStatus,
        diffNotice: request.diffNotice,
        bridgeText: request.bridgeText,
      ),
    );

    final String boardText = request.globalWorkspaceBoard != null
        ? request.globalWorkspaceBoard!.trim()
        : await GlobalWorkspaceBoardRegistry.readAsyncFor(request.personaKey);
    // 取出提醒后，记忆和看板读取期间工作线可能已结束；以最后一刻的有效项入批。
    final current = <AttentionItem>[
      for (final item in request.events)
        if (item is RecheckableAttentionItem)
          ?(item as RecheckableAttentionItem).recheck()
        else
          item,
    ];
    final BatchResult batch = buildAttentionBatch(current, batchLimits);

    final String Function()? ownStandingText = standingOptions.ownText;
    ContextStageResult? ownContext;
    return ContextStageResult(
      standingText: standingText,
      recallItems: recallItems,
      assembly: assembleWithStanding(standingText),
      batch: batch,
      globalWorkspaceBoardText: boardText,
      ownRelationScope: ownStandingText == null ? null : () {
        if (ownContext != null) return ownContext!;
        final String safe = ownStandingText();
        return ownContext = ContextStageResult(
          standingText: safe,
          recallItems: recallItems,
          assembly: assembleWithStanding(safe),
          batch: batch,
          globalWorkspaceBoardText: boardText,
        );
      },
    );
  }

  /// 构建 `<partner_senses>` 感官信封与本轮 [RouterTurn]。
  RouterTurn buildTurn({
    required PartnerTurnRequest request,
    required PersonaSnapshot persona,
    required ContextStageResult contextStage,
    required bool allowSilent,
    required bool Function() allowsSharedUserBackground,
  }) {
    String scopedUserText(ContextStageResult scopedStage) {
      final String spokenText = allowSilent ? '' : request.userText.trim();
      final List<String> sensesParts = <String>[];
      final String resolvedSurfaceHint =
          (request.surfaceHint != null && request.surfaceHint!.trim().isNotEmpty)
          ? request.surfaceHint!.trim()
          : (!request.allowSilent && spokenText.isNotEmpty
                ? kSurfaceHintFullChat
                : '');
      if (resolvedSurfaceHint.isNotEmpty) {
        sensesParts.add(resolvedSurfaceHint);
      }
      if (request.silentUiReceipts.isNotEmpty) {
        final List<String> lines = <String>[
          '[界面静默操作记录]',
          for (final String receipt in request.silentUiReceipts)
            if (receipt.trim().isNotEmpty) '- ${receipt.trim()}',
        ];
        if (lines.length > 1) {
          sensesParts.add(lines.join('\n'));
        }
      }
      if (scopedStage.batch.mergePrompt.isNotEmpty) {
        sensesParts.add(scopedStage.batch.mergePrompt);
      }
      if (scopedStage.batch.contextText.isNotEmpty) {
        sensesParts.add(scopedStage.batch.contextText);
      }
      if (!allowSilent && spokenText.isNotEmpty && !scopedStage.batch.isEmpty) {
        sensesParts.add(kPartnerSensesCollisionGuidance);
      }
      if (scopedStage.assembly.contextAppend.isNotEmpty) {
        sensesParts.add(scopedStage.assembly.contextAppend);
      }
      if (scopedStage.globalWorkspaceBoardText.isNotEmpty) {
        sensesParts.add(scopedStage.globalWorkspaceBoardText);
      }
      if (request.acpNudge != null && request.acpNudge!.trim().isNotEmpty) {
        sensesParts.add(request.acpNudge!.trim());
      }
      if (allowSilent) {
        sensesParts.add(kWorkerReportHandlingAppendix.trim());
      }
      final List<AttentionItem> admitted = scopedStage.batch.admitted;
      if (admitted.length == 1 &&
          admitted.single.kind == AttentionKind.promiseOrSilence &&
          admitted.single.id.startsWith('promise:')) {
        sensesParts.add(kPromiseDeliveryAppendix.trim());
      }
      sensesParts.add(kPartnerSensesRecencyAnchor);
      final String sensesEnvelope =
          '<partner_senses>\n${sensesParts.join('\n\n')}\n</partner_senses>';
      return spokenText.isEmpty
          ? sensesEnvelope
          : '$spokenText\n\n$sensesEnvelope';
    }

    final String turnId =
        'turn-${request.now.microsecondsSinceEpoch}-${request.personaKey}';
    String? promptWithoutPortrait;
    String? userTextWithoutShared;
    final ContextStageResult Function()? ownScope = contextStage.ownRelationScope;
    return RouterTurn(
      turnId: turnId,
      systemPrompt: composeSystemPrompt(persona.text),
      systemPromptWithoutSharedPortrait: persona.hasSharedPortrait
          ? () => promptWithoutPortrait ??=
                composeSystemPrompt(persona.textWithoutSharedPortrait)
          : null,
      allowsSharedUserBackground: allowsSharedUserBackground,
      historyMessages: request.historyMessages,
      generation: persona.generation,
      userText: scopedUserText(contextStage),
      userTextWithoutSharedRelations: ownScope == null
          ? null
          : () => userTextWithoutShared ??= scopedUserText(ownScope()),
      userContentParts: request.userContentParts,
      inputRef: request.inputRef,
      inputRefAmbiguous: request.inputRefAmbiguous,
      admittedIds: contextStage.batch.admittedIds,
      allowSilent: allowSilent,
      cancellation: request.cancellation,
      pendingUserQueue: request.pendingUserQueue,
      onPhaseChange: request.onPhaseChange,
      onTextDelta: request.onTextDelta,
      onIntermediateSpoken: request.onIntermediateSpoken,
      onStatusPhrase: request.onStatusPhrase,
      onInjectedUserMessages: request.onInjectedUserMessages,
    );
  }

  Future<List<RecallItem>> _runRecall(
    PartnerTurnRequest request,
    String generation, {
    required int tokenBudget,
    Set<String> hiddenIds = const <String>{},
    Set<String> promoteIds = const <String>{},
  }) async {
    final RecallService? service = recallService;
    if (service == null) {
      return const <RecallItem>[];
    }
    final RecallQuery? previousQuery = _lastRecallQuery;
    final bool explicitFollowUp =
        previousQuery != null &&
        previousQuery.personaKey == request.personaKey &&
        _lastRecallVisibleIds.isNotEmpty &&
        isExplicitFactualFollowUp(
          currentRequest: request.userText,
          previousRequest: previousQuery.request,
          previousSummaries: _lastRecallSummaries,
          historyMessages: request.historyMessages,
        );
    final RecallQuery query = RecallQuery(
      personaKey: request.personaKey,
      generation: generation,
      request: request.userText,
      now: request.now,
      tokenBudget: tokenBudget,
      sources: request.recallSources,
      alreadyInjected: request.alreadyInjected,
      injectedFingerprints: request.injectedFingerprints,
      explicitFollowUp: explicitFollowUp,
      followUpIds: explicitFollowUp
          ? _lastRecallVisibleIds
          : const <String>{},
      hiddenIds: hiddenIds,
      promoteIds: promoteIds,
    );
    final List<RecallItem> items = await invokeRecall(service, query);
    _lastRecallHopsUsed = service.lastHopsUsed;
    _lastRecallQuery = query;
    _lastRecallVisibleIds = <String>{
      for (final RecallItem item in items) item.id,
    };
    _lastRecallSummaries = <String>[
      for (final RecallItem item in items) item.summary,
    ];
    AppLogger.instance.i('情境召回 items=${items.length}', tag: LogTag.router);
    return items;
  }

  Future<({StandingProjection? projection, String Function()? ownText})> _runStanding(
    PartnerTurnRequest request,
    String generation, {
    required int tokenBudget,
  }) async {
    final StandingSummary? summary = standingSummary;
    final StandingInputProvider? provider = standingInputProvider;
    if (summary == null || provider == null) return (projection: null, ownText: null);
    try {
      final FutureOr<StandingInput?> result = provider(request, generation);
      final StandingInput? input = result is Future<StandingInput?> ? await result : result;
      if (input == null) return (projection: null, ownText: null);
      final StandingProjection projection = assembleStanding(
        summary,
        _withTokenBudget(input, tokenBudget),
      );
      AppLogger.instance.i(
        '常驻摘要 chars=${projection.standingText.length} '
        'sources=${projection.standingSources.length} '
        'hidden=${projection.hiddenIds.length} '
        'dropped=${projection.droppedIds.length}',
        tag: LogTag.router,
      );
      await _persistProjectionSources(request, generation, projection);
      return (
        projection: projection,
        ownText: input.ownPersons == null ? null : () => assembleStanding(
          summary,
          _withTokenBudget(input, tokenBudget, ownOnly: true),
        ).standingText,
      );
    } catch (error) {
      AppLogger.instance.w(
        '常驻摘要装配失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
      return (projection: null, ownText: null);
    }
  }

  StandingInput _withTokenBudget(StandingInput input, int tokenBudget, {bool ownOnly = false}) {
    return StandingInput(
      personaKey: input.personaKey,
      generation: input.generation,
      request: input.request,
      now: input.now,
      tokenBudget: tokenBudget,
      budget: input.budget,
      alreadyInjected: input.alreadyInjected,
      injectedFingerprints: input.injectedFingerprints,
      persons: ownOnly ? input.ownPersons ?? input.persons : input.persons,
      ownPersons: ownOnly ? null : input.ownPersons,
      focuses: input.focuses,
      episodes: input.episodes,
      recallCandidates: input.recallCandidates,
    );
  }

  Future<void> _persistProjectionSources(
    PartnerTurnRequest request,
    String generation,
    StandingProjection projection,
  ) async {
    final ProjectionStore? store = projectionStore;
    if (store == null) {
      AppLogger.instance.w(
        '投影来源未持久化：未注入 ProjectionStore（本波无持久化，'
        'sources=${projection.standingSources.length}）',
        tag: LogTag.router,
      );
      return;
    }
    final TrimmingAudit audit = TrimmingAudit(
      hiddenIds: projection.hiddenIds,
      droppedIds: projection.droppedIds,
      notes: projection.budgetReport.notes,
      at: request.now,
    );
    try {
      final ProjectionLedger ledger = store;
      await ledger.record(
        personaKey: request.personaKey,
        layer: ProjectionStore.layer,
        sources: projection.standingSources,
        audit: audit,
      );
      await store.write(
        personaKey: request.personaKey,
        generation: generation,
        sources: projection.standingSources,
        audit: audit,
      );
      AppLogger.instance.i(
        '投影来源已持久化层=${ProjectionStore.layer} gen=$generation '
        'sources=${projection.standingSources.length} '
        'hidden=${audit.hiddenIds.length} dropped=${audit.droppedIds.length}',
        tag: LogTag.router,
      );
    } catch (error) {
      AppLogger.instance.w(
        '投影来源持久化失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
    }
  }
}
