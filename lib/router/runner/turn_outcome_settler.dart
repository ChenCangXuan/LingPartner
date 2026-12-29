/// 单轮对话结算与状态收尾协作者。
///
/// 职责：
/// - 生产装配轮次与折叠写回台账登记；
/// - 静默轮、复读抑制、已说过台账与报告轮可见性判定；
/// - 写回落库触发、召回记忆去重登记、Token 占用与归档/自动压缩调度；
/// - 终态回复清洗与模型错误码到可读文案映射。
library;

import '../../core/logging/app_logger.dart';
import '../../data/db/partner_told_store.dart';
import '../../observe/care/care_presentation_binding.dart';
import '../../worker/mission_board/mission_ack_sync.dart';
import '../../worker/report_tool.dart';
import '../budget.dart';
import '../context_assembler.dart';
import '../event_batch.dart';
import '../model_client.dart';
import '../production_assembly_ledger.dart';
import '../router_assembler.dart';
import '../router_loop.dart';
import '../router_service.dart';
import '../session_rotation.dart';
import '../session_window.dart';
import '../session_window_session.dart';
import '../tools/outreach_tools.dart'
    show
        OutreachToolNames,
        kPromiseDeliveryReceiptKey;
import 'generation_rotation_coordinator.dart';
import 'post_turn_compressor.dart';
import 'runner_inputs_reader.dart';
import 'care_turn_settlement.dart';
import 'runner_models.dart';
import 'turn_writeback_coordinator.dart';

/// 负责将一次 `RouterService.respond` 返回的 [PartnerTurnResult] 结算为最终 [PartnerReply]。
class TurnOutcomeSettler {
  TurnOutcomeSettler({
    required this.personaKey,
    required this.sessionId,
    required this.assemblyEntry,
    required this.inputsReader,
    required this.generationCoordinator,
    required this.compressionCoordinator,
    required this.writeBack,
    required this.logReportTurnDecision,
    required this.buildSuccessReply,
    this.toldStore,
    this.productionAssembly,
    this.onCareToolBubbleDelivered,
  });

  final String personaKey;
  final String sessionId;
  final String assemblyEntry;
  final RunnerInputsReader inputsReader;
  final GenerationRotationCoordinator generationCoordinator;
  final PostTurnCompressionCoordinator compressionCoordinator;
  final TurnWriteBackCoordinator writeBack;
  final void Function({
    required bool systemTurn,
    required PartnerTurnResult result,
    required List<String> worklineIds,
    required List<String> proposalIds,
  }) logReportTurnDecision;
  final Future<PartnerReply> Function({
    required PartnerTurnResult result,
    required bool userInitiated,
    required bool systemTurn,
    required bool effectiveSilent,
    required List<String> worklineIds,
    required List<String> proposalIds,
    required Future<void> Function() recordTold,
  }) buildSuccessReply;
  final PartnerToldStorage? toldStore;
  final RouterAssembly? productionAssembly;
  final void Function(String decisionId)? onCareToolBubbleDelivered;

  /// 最近一轮的完整结果（诊断用；含折叠与写回结论）。
  PartnerTurnResult? _lastTurn;
  PartnerTurnResult? get lastTurnResult => _lastTurn;

  /// 每轮入口清零上一轮记录。
  void resetForNewTurn() {
    _lastTurn = null;
  }

  /// 登记「这一份生产装配真的跑过一轮」（无论成败，只要 `respond` 返回即登记）。
  void recordProductionRound(DateTime now) {
    final RouterAssembly? production = productionAssembly;
    if (production == null) return;
    final ledger = ProductionAssemblyLedger.shared;
    ledger.recordRound(
      personaKey: personaKey,
      entry: assemblyEntry,
      assembly: production,
      at: now,
      reusedFrom: ledger.reusedFrom(personaKey, sessionId, assemblyEntry),
    );
  }

  /// 执行响应后的写回、去重、水位与压缩调度、台账登记，并构造对外 [PartnerReply]。
  Future<PartnerReply> settle({
    required PartnerTurnResult result,
    required PartnerSessionWindowSession? winSession,
    required DateTime now,
    required bool userInitiated,
    required List<SessionEntry> newEntries,
  }) async {
    inputsReader.releaseInFlightCare(result.batch.admitted);
    final List<String> worklineIds = result.ok
        ? assignmentIdsOf(result.outcome)
        : const <String>[];
    final List<String> proposalIds = result.ok
        ? proposalIdsOf(result.outcome)
        : const <String>[];
    final List<AttentionItem> deliveryItems = result.batch.admitted
        .where((AttentionItem item) => item.hasDeliverySettlement)
        .toList(growable: false);

    final bool systemTurn = !userInitiated;
    final bool silent = result.ok && result.outcome.silent;
    final Set<AttentionItem> repeats = (result.ok && systemTurn && !silent)
        ? await _findRepeatedItems(result.batch, now)
        : const <AttentionItem>{};
    // 旧报告命中复读不能把同批的新报告一起静音；只有整批每个条目都重复时才免于开口。
    final AttentionItem? repeated =
        repeats.isNotEmpty &&
            result.batch.admitted.every(repeats.contains)
        ? repeats.first
        : null;
    final bool effectiveSilent = silent || repeated != null;
    if (repeated != null) {
      AppLogger.instance.i(
        '系统唤醒复读已抑制 entry=${repeated.id}',
        tag: LogTag.router,
      );
    }
    final Map<String, String> promiseChannels = _promiseChannels(
      result.batch.admitted,
      result.outcome,
    );

    await _persistTurnOutcome(
      result: result,
      systemTurn: systemTurn,
      effectiveSilent: effectiveSilent,
      repeated: repeated,
      worklineIds: worklineIds,
      proposalIds: proposalIds,
      newEntries: newEntries,
      promiseChannels: promiseChannels,
    );

    if (result.ok &&
        !effectiveSilent &&
        result.assembly.recallItems.isNotEmpty) {
      inputsReader.recordInjected(
        generationLabel: generationCoordinator.generationLabel,
        ids: <String>[
          for (final AssemblyRecallItem hit in result.assembly.recallItems)
            hit.id,
        ],
      );
    }

    await _updateSessionUsageAndCompression(
      result: result,
      winSession: winSession,
      effectiveSilent: effectiveSilent,
      now: now,
    );

    AppLogger.instance.i(
      '伙伴对话 ok=${result.ok} error=${result.ok ? 'none' : result.outcome.error?.name ?? 'unknown'} '
      'calls=${result.outcome.modelCalls} '
      'tools=${result.outcome.toolCalls.length} '
      'tokens=${result.outcome.usage.totalTokens}',
      tag: LogTag.router,
    );

    _markAndRecordFoldWriteBack(result);

    if (!result.ok) {
      inputsReader.requeueCareForRetry(result.batch.admitted);
      final Future<void>? deliveryRequeue = inputsReader
          .requeueDeliveryItems(deliveryItems);
      if (deliveryRequeue != null) await deliveryRequeue;
      return writeBack.withWriteBack(mapModelError(result.outcome.error!));
    }

    final PartnerReply built = await buildSuccessReply(
      result: result,
      userInitiated: userInitiated,
      systemTurn: systemTurn,
      effectiveSilent: effectiveSilent,
      worklineIds: worklineIds,
      proposalIds: proposalIds,
      // 混批放行时只登记新报告，不能把已播报的旧记录再续期 24 小时。
      recordTold: () {
        if (writeBack.lastWriteBack?.failed ?? false) {
          return Future<void>.value();
        }
        return _recordTold(
          result.batch.admitted.where(
            (AttentionItem item) => !repeats.contains(item),
          ),
          now,
        );
      },
    );
    final PartnerReply settled = writeBack.withWriteBack(built);
    if (settled.writeBackFailed) {
      inputsReader.requeueCareForRetry(result.batch.admitted);
      final Future<void>? deliveryRequeue = inputsReader
          .requeueDeliveryItems(deliveryItems);
      if (deliveryRequeue != null) await deliveryRequeue;
      return settled;
    }
    final PartnerReplyOrigin origin = PartnerReplyOrigin.fromAdmitted(
      result.batch.admitted,
      hasUserInput:
          userInitiated ||
          result.batch.admitted.any(
            (AttentionItem item) => item.kind == AttentionKind.userMessage,
          ),
      createdWorkline: worklineIds.isNotEmpty,
    );
    final bool replyVisible =
        !effectiveSilent &&
        !settled.silent &&
        !settled.hiddenReply &&
        settled.text.trim().isNotEmpty;
    final bool reportReplyVisible =
        replyVisible && origin == PartnerReplyOrigin.workReport;
    final bool replyPersisted =
        !settled.writeBackFailed && settled.replySeq != null;
    final bool persistedVisibleReply = replyVisible && replyPersisted;
    CareTurnSettler(
      personaKey: personaKey,
      onToolBubbleDelivered:
          onCareToolBubbleDelivered ?? _acknowledgeToolBubble,
    ).settle(
      admitted: result.batch.admitted,
      repeats: repeats,
      persistedVisibleReply: persistedVisibleReply,
      replySeq: settled.replySeq,
      outcome: result.outcome,
      inputsReader: inputsReader,
    );
    // 普通对话直接交还本轮结果，避免无事可结算时让后台压缩先改写窗口。
    if (deliveryItems.isEmpty) return settled;
    final Map<AttentionItem, ReportSettlement> outcomes =
        <AttentionItem, ReportSettlement>{
          for (final AttentionItem item in deliveryItems)
            item: () {
              if (repeats.contains(item) || effectiveSilent) {
                return ReportSettlement.suppressed;
              }
              final bool expressed;
              if (item.kind == AttentionKind.promiseOrSilence &&
                  item.id.startsWith('promise:')) {
                // 承诺必须同时有可核验的渠道回执和已持久化的可见回复；
                // 仅凭本轮成功、正文含词或同批另一件事的回复都不销账。
                expressed =
                    persistedVisibleReply &&
                    promiseChannels.containsKey(item.id);
              } else {
                expressed = reportReplyVisible;
              }
              return expressed
                  ? ReportSettlement.expressed
                  : ReportSettlement.historySaved;
            }(),
        };
    await _settleDeliveries(outcomes);
    return settled;
  }

  static void _acknowledgeToolBubble(String decisionId) {
    CarePresentationBinding.current?.acknowledge(
      decisionId: decisionId,
      presentationRef: 'bubble-tool:$decisionId',
    );
  }

  Future<void> _settleDeliveries(
    Map<AttentionItem, ReportSettlement> outcomes,
  ) async {
    if (outcomes.isEmpty) return;
    final List<AttentionItem> failed = <AttentionItem>[];
    for (final MapEntry<AttentionItem, ReportSettlement> entry
        in outcomes.entries) {
      try {
        await entry.key.notifySettled(entry.value);
      } catch (error) {
        failed.add(entry.key);
        AppLogger.instance.w(
          '报告结果结算失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    if (failed.isNotEmpty) {
      final Future<void>? deliveryRequeue = inputsReader
          .requeueDeliveryItems(failed);
      if (deliveryRequeue != null) await deliveryRequeue;
    }
  }

  Future<void> _persistTurnOutcome({
    required PartnerTurnResult result,
    required bool systemTurn,
    required bool effectiveSilent,
    required AttentionItem? repeated,
    required List<String> worklineIds,
    required List<String> proposalIds,
    required List<SessionEntry> newEntries,
    required Map<String, String> promiseChannels,
  }) async {
    if (!result.ok) {
      await writeBack.persistNewEntries(newEntries);
      return;
    }
    if (!effectiveSilent) {
      writeBack.appendTurnEntries(
        result.outcome,
        newEntries,
        worklineIds: worklineIds,
        proposalIds: proposalIds,
        promiseChannels: promiseChannels,
      );
      await writeBack.persistNewEntries(newEntries);
    } else {
      AppLogger.instance.i(
        '静默轮不写会话历史 entries=${newEntries.length} '
        'repeat=${repeated != null}',
        tag: LogTag.router,
      );
    }
    final bool reportTurn = systemTurn && wokeByWorkerReport(result.batch);
    if (reportTurn && !effectiveSilent) {
      logReportTurnDecision(
        systemTurn: systemTurn,
        result: result,
        worklineIds: worklineIds,
        proposalIds: proposalIds,
      );
    }
  }

  Future<void> _updateSessionUsageAndCompression({
    required PartnerTurnResult result,
    required PartnerSessionWindowSession? winSession,
    required bool effectiveSilent,
    required DateTime now,
  }) async {
    if (winSession != null) {
      winSession.activeTurnExcludeSeq = null;
      final ModelUsage occupancy = result.outcome.contextOccupancyUsage;
      final int rawUsed = occupancy.isRealSample
          ? occupancy.totalTokens
          : result.assembly.budgetReport.usedTotal + occupancy.totalTokens;
      final int freed = result.outcome.compressedNetFreedTokens;
      winSession.recordTurnUsage(
        occupancy,
        effectiveUsedTokens: rawUsed > freed ? rawUsed - freed : 0,
      );
    }

    if (result.hasArchiveEnded) {
      await generationCoordinator.handleArchiveTriggered(
        winSession: winSession,
        usageIsRealSample: result.outcome.usage.isRealSample,
        now: now,
      );
    } else if (winSession != null && result.ok && !effectiveSilent) {
      winSession.projectVisibleAcpMessages();
      await winSession.persistAcpState(now: now);
      compressionCoordinator.schedulePostTurnAutoCompress(
        winSession: winSession,
        occupancy: result.outcome.contextOccupancyUsage,
        systemPromptTokens: TokenEstimator.estimate(result.personaText),
        now: now,
      );
    }

    if (winSession != null && !effectiveSilent) {
      final SessionState? prev = winSession.rotationState;
      winSession.rotationState = prev == null
          ? const SessionRotationPolicy().firstSession(now)
          : prev.touch(now);
    }
  }

  void _markAndRecordFoldWriteBack(PartnerTurnResult result) {
    final WriteBackReport? report = writeBack.lastWriteBack;
    final bool foldFailed = writeBack.foldWriteBackFailed;
    result.markFoldWriteBack(
      failed: foldFailed,
      statusCode: foldFailed
          ? (report?.statusCode ?? 'session-history-write-failed')
          : null,
    );
    _lastTurn = result;

    if (productionAssembly == null) return;
    try {
      final bool recorded = ProductionAssemblyLedger.shared.recordFoldWriteBack(
        personaKey: personaKey,
        entry: assemblyEntry,
        failed: result.foldWriteBackFailed,
        statusCode: result.foldWriteBackStatusCode,
      );
      if (!recorded) {
        AppLogger.instance.w(
          'production-assembly-fold-writeback-skipped '
          'entry=${assemblyEntry.isEmpty ? 'none' : assemblyEntry}',
          tag: LogTag.router,
        );
      }
    } catch (error) {
      AppLogger.instance.w(
        'production-assembly-fold-writeback-failed '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }

  Future<Set<AttentionItem>> _findRepeatedItems(
    BatchResult batch,
    DateTime now,
  ) async {
    final Set<AttentionItem> repeats = <AttentionItem>{};
    final PartnerToldStorage? store = toldStore;
    try {
      for (final AttentionItem item in batch.admitted) {
        if (MissionControlSyncCoordinator.shared.isAttentionItemCovered(item)) {
          repeats.add(item);
          continue;
        }
        final ({String sessionId, int seq})? parsed =
            MissionControlSyncCoordinator.parseSessionAndSeq(item.id);
        final String? state = item.reportState;
        final String? summary = item.reportSummary;
        final String? source = item.sourceSessionId;
        if (store == null) continue;
        if (state != null && summary != null && source != null) {
          final bool told = await store.alreadyTold(
            sessionId: source,
            state: state,
            summaryHash: reportSummaryHash(state, summary),
            now: now,
            reportSeq: parsed?.seq,
          );
          if (told) {
            repeats.add(item);
            continue;
          }
        }
        if (parsed != null && parsed.sessionId != source) {
          final bool toldByWorkerSession = await store.alreadyTold(
            sessionId: parsed.sessionId,
            state: state ?? '',
            summaryHash: (state != null && summary != null)
                ? reportSummaryHash(state, summary)
                : '',
            now: now,
            reportSeq: parsed.seq,
          );
          if (toldByWorkerSession) repeats.add(item);
        }
      }
    } catch (error) {
      AppLogger.instance.w(
        '已说过台账查询失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    return repeats;
  }

  Future<void> _recordTold(Iterable<AttentionItem> items, DateTime now) async {
    final PartnerToldStorage? store = toldStore;
    if (store == null) return;
    try {
      for (final AttentionItem item in items) {
        final String? state = item.reportState;
        final String? summary = item.reportSummary;
        final String? source = item.sourceSessionId;
        if (state == null || summary == null || source == null) continue;
        await store.markTold(
          personaKey: personaKey,
          sessionId: source,
          state: state,
          summaryHash: reportSummaryHash(state, summary),
          at: now,
        );
      }
    } catch (error) {
      AppLogger.instance.w(
        '已说过台账写入失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }

  static Map<String, String> _promiseChannels(
    List<AttentionItem> admitted,
    TurnOutcome outcome,
  ) {
    final Set<String> promised = <String>{
      for (final AttentionItem item in admitted)
        if (item.kind == AttentionKind.promiseOrSilence &&
            item.id.startsWith('promise:') &&
            item.id.length > 'promise:'.length)
          item.id,
    };
    if (promised.isEmpty) return const <String, String>{};
    final Map<String, String> verified = <String, String>{};
    for (final ToolCallRecord call in outcome.toolCalls) {
      if (!call.result.ok) continue;
      if (call.name != OutreachToolNames.sendBubble &&
          call.name != OutreachToolNames.sendNotification) {
        continue;
      }
      final Map<String, Object?>? payload = call.result.payload;
      if (payload == null) continue;
      final String outcomeValue = (payload['outcome'] ?? '').toString().trim();
      if (outcomeValue != 'delivered' && outcomeValue != 'deduped') continue;
      final String surface = (payload['surface'] ?? '').toString().trim();
      if (surface != 'overlay-bubble' && surface != 'outreach-notification') {
        continue;
      }
      final Object? rawReceipt = payload[kPromiseDeliveryReceiptKey];
      if (rawReceipt is! Map) continue;
      final String promiseId = (rawReceipt['promiseId'] ?? '').toString().trim();
      final String receiptChannel =
          (rawReceipt['channel'] ?? '').toString().trim();
      if (!promised.contains(promiseId) || receiptChannel != surface) continue;
      verified.putIfAbsent(promiseId, () => receiptChannel);
    }
    return Map<String, String>.unmodifiable(verified);
  }

  /// 本轮是不是被工作线报告唤醒的（终态或进度）。
  static bool wokeByWorkerReport(BatchResult batch) {
    for (final AttentionItem item in batch.admitted) {
      switch (item.kind) {
        case AttentionKind.workerReportTerminal:
        case AttentionKind.workerReportProgress:
          return true;
        default:
          break;
      }
    }
    return false;
  }

  /// 从本 turn 的工具记录里挑出真正建成工作线的 id。
  static List<String> assignmentIdsOf(TurnOutcome outcome) {
    final List<String> ids = <String>[];
    for (final ToolCallRecord call in outcome.toolCalls) {
      if (call.name != 'create_assignment' || !call.result.ok) continue;
      final Map<String, Object?>? payload = call.result.payload;
      if (payload == null) continue;
      final Object? outcomeValue = payload['outcome'];
      if (outcomeValue == 'dispatch_failed') continue;
      if (payload['dispatchFailureCode'] != null) continue;
      if (outcomeValue != null &&
          outcomeValue != 'created' &&
          outcomeValue != 'reused') {
        continue;
      }
      final Object? id = payload['assignmentId'];
      if (id is String && id.isNotEmpty) ids.add(id);
    }
    return ids;
  }

  /// 从本 turn 的工具记录里挑出待确认提案 id。
  static List<String> proposalIdsOf(TurnOutcome outcome) {
    final List<String> ids = <String>[];
    for (final ToolCallRecord call in outcome.toolCalls) {
      if (!call.result.ok) continue;
      final Map<String, Object?>? payload = call.result.payload;
      if (payload == null) continue;
      if (payload['status'] != 'pending_confirmation') continue;
      final Object? rawId = payload['proposalId'];
      if (rawId is String) {
        final String id = rawId.trim();
        if (id.isNotEmpty && !ids.contains(id)) ids.add(id);
      }
    }
    return ids;
  }

  /// 把模型错误码翻成用户能读的稳定文案（绝不暴露异常原文）。
  static PartnerReply mapModelError(ModelErrorCode code) => switch (code) {
    ModelErrorCode.notConfigured => PartnerReply.failure(
      'not-configured',
      '还没配置模型密钥。去「设置与我的」里填一下就能聊了。',
    ),
    ModelErrorCode.unreachable => PartnerReply.failure(
      'unreachable',
      '连不上网。伙伴还在，但我这会儿说不了话。',
    ),
    ModelErrorCode.unauthorized => PartnerReply.failure(
      'unauthorized',
      '密钥好像不对，检查一下？',
    ),
    ModelErrorCode.rateLimited => PartnerReply.failure(
      'rate-limited',
      '我这边被限流了，过一会儿再找我。',
    ),
    ModelErrorCode.serverError => PartnerReply.failure(
      'server',
      '服务那边出问题了，等会儿再试。',
    ),
    ModelErrorCode.badResponse => PartnerReply.failure(
      'bad-response',
      '对方的回复我看不懂，换一个模型试试？',
    ),
    ModelErrorCode.cancelled => PartnerReply.failure('cancelled', '好，停下了。'),
  };
}
