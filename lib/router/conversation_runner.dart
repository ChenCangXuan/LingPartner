/// 伙伴对话的运行入口（契约 `07`、`02`）。
///
/// 本文件作为对外统一门面与数据模型导出入口，将具体职责拆分委托给 `lib/router/runner/`
/// 下的协作者（输入读取、代际轮换、全双工调度、单轮执行、写回落库与回合后自动压缩），
/// 保持单会话串行/全双工语义与外部 API 100% 向后兼容。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/events/partner_domain_event_bus.dart';
import '../core/logging/app_logger.dart';
import '../core/time/testable_clock.dart';
import '../data/db/databases.dart' show PartnerDatabase;
import '../data/db/partner_told_store.dart';
import '../data/session_history_store.dart';
import '../observe/observation_segment_inbox.dart';
import '../partner/persona_renderer.dart';
import '../ui/partner/partner_context_anchor.dart';
import 'acp_kernel/acp_kernel.dart';
import 'assembly_inputs_source.dart';
import 'attention_inbox.dart';
import 'partner_context_anchor_resolver.dart';
import 'partner_host_turn_arbiter.dart';
import 'report_turn_policy.dart';
import 'router_assembler.dart';
import 'router_loop.dart';
import 'router_service.dart';
import 'runner/full_duplex_turn_executor.dart';
import 'runner/generation_rotation_coordinator.dart';
import 'runner/post_turn_compressor.dart';
import 'runner/runner_inputs_reader.dart';
import 'runner/runner_models.dart';
import 'runner/turn_outcome_settler.dart';
import 'runner/turn_scheduler.dart';
import 'runner/turn_writeback_coordinator.dart';
import 'session_registry.dart';
import 'session_rotation.dart';
import 'session_window.dart';
import 'session_window_session.dart';
import 'status_tag.dart';
import 'text_sanitize.dart';

export 'runner/runner_models.dart';

/// 伙伴对话入口（生产唯一入口）。
///
/// 构造即可用；[sessionFactory] 决定每次装配用哪套模型客户端与工具面，
/// 这样测试可以注入假客户端而不碰网络。
class PartnerConversationRunner {
  PartnerConversationRunner({
    required this.sessionFactory,
    required this.personaKey,
    this.productionAssembly,
    this.assemblyEntry = '',
    DateTime Function()? clock,
    ObservationSegmentInbox? inbox,
    this.attentionInbox,
    this.plainSummaryWriter,
    this.toldStore,
    this.sessionId = PartnerSessionIds.mainConversation,
    PartnerSessionRegistry? registry,
    Future<String> Function()? coreMemoryIndexReader,
    Future<String> Function(String generation)? coreMemoryIndexForGeneration,
    Future<String> Function()? l0BodyReader,
    Future<List<NarrativeSegment>> Function()? narrativeReader,
    AssemblyInputsSource? inputsSource,
    SessionWindow? sessionWindow,
    this.windowSession,
    PartnerSessionHistoryStore? sessionHistoryStore,
    Future<void> Function()? afterEntriesPersisted,
    this.beforeGenerationRotate,
    this.bridgeGenerator,
    this.bridgeStore,
    this.openItemsReader,
    this.onRangeCompressed,
    this.autoCompressSummarizer,
    this.autoCompressor,
    this.enablePostTurnAutoCompression = true,
    this.contextAnchorResolver,
    this.onTurnPersisted,
  }) : _window =
           windowSession?.window ??
           sessionWindow ??
           SessionWindow(entries: <SessionEntry>[]),
       sessionHistoryStore = sessionHistoryStore ?? windowSession?.historyStore,
       afterEntriesPersisted =
           afterEntriesPersisted ?? windowSession?.refreshBackup,
       _seqWatermark = SessionSeqWatermark.of(
         windowSession?.window ?? sessionWindow,
         floor: windowSession?.storedMaxSeq ??
             (sessionWindow == null ? 0 : storedMaxSeqForWindow(sessionWindow)),
       ),
       _clock = clock ?? TestableClock.now,
       _registry = registry ?? PartnerSessionRegistry.shared,
       _inputsReader = RunnerInputsReader(
         coreMemoryIndexReader: coreMemoryIndexReader,
         coreMemoryIndexForGeneration: coreMemoryIndexForGeneration,
         l0BodyReader: l0BodyReader,
         narrativeReader: narrativeReader,
         inputsSource: inputsSource,
         inbox: inbox,
         attentionInbox: attentionInbox,
         personaKey: personaKey,
         contextAnchorResolver: contextAnchorResolver,
       ),
       _scheduler = TurnScheduler(clock: clock ?? TestableClock.now) {
    _generationCoordinator = GenerationRotationCoordinator(
      personaKey: personaKey,
      window: _window,
      seqWatermark: _seqWatermark,
      inputsReader: _inputsReader,
      clock: _clock,
      windowSessionGetter: () => windowSession,
      beforeGenerationRotate: beforeGenerationRotate,
      bridgeGenerator: bridgeGenerator,
      bridgeStore: bridgeStore,
      openItemsReader: openItemsReader,
    );
    _compressionCoordinator = PostTurnCompressionCoordinator(
      enablePostTurnAutoCompression: enablePostTurnAutoCompression,
      autoCompressSummarizer: autoCompressSummarizer,
      autoCompressor: autoCompressor,
      productionAssembly: productionAssembly,
      sessionHistoryStore: this.sessionHistoryStore,
      onRangeCompressed: onRangeCompressed,
    );
    _writeBackCoordinator = TurnWriteBackCoordinator(
      window: _window,
      seqWatermark: _seqWatermark,
      sessionId: sessionId,
      personaKey: personaKey,
      clock: _clock,
      windowSessionGetter: () => windowSession,
      sanitizeDisplayReply: _sanitizeOutcomeDisplayReply,
      sessionHistoryStore: this.sessionHistoryStore,
      afterEntriesPersisted: this.afterEntriesPersisted,
    );
    _outcomeSettler = TurnOutcomeSettler(
      personaKey: personaKey,
      sessionId: sessionId,
      assemblyEntry: assemblyEntry,
      inputsReader: _inputsReader,
      generationCoordinator: _generationCoordinator,
      compressionCoordinator: _compressionCoordinator,
      writeBack: _writeBackCoordinator,
      logReportTurnDecision: _logReportTurnDecision,
      buildSuccessReply: _buildSuccessReply,
      toldStore: toldStore,
      productionAssembly: productionAssembly,
    );
    _turnExecutor = FullDuplexTurnExecutor(
      personaKey: personaKey,
      sessionId: sessionId,
      assemblyEntry: assemblyEntry,
      sessionFactory: sessionFactory,
      invokeRespond: _invokeRouterRespond,
      runInTurnScope: _runInTurnRegistryScope,
      clock: _clock,
      windowSessionGetter: () => windowSession,
      inputsReader: _inputsReader,
      generationCoordinator: _generationCoordinator,
      compressionCoordinator: _compressionCoordinator,
      scheduler: _scheduler,
      writeBack: _writeBackCoordinator,
      settler: _outcomeSettler,
      onRangeCompressed: onRangeCompressed,
      onStreamDeltaGetter: () => onStreamDelta,
      onIntermediateSpokenGetter: () => onIntermediateSpoken,
      takeSilentUiReceipts: takeSilentUiReceipts,
    );
  }

  /// 装配一个 [RouterService]。每次调用返回新实例。
  final RouterService Function() sessionFactory;
  final String personaKey;

  /// 本轮真正使用的生产装配结果（为 null 时不登记）。
  final RouterAssembly? productionAssembly;

  /// 本轮的入口稳定码；空串表示不登记入口。
  final String assemblyEntry;

  /// 这条对话线所属的会话（派活方身份）。
  final String sessionId;

  /// 伙伴会话条目的写库入口；为 null 时跳过。
  final PartnerSessionHistoryStore? sessionHistoryStore;

  /// 写库成功后的快照刷新钩子；为 null 时跳过。
  final Future<void> Function()? afterEntriesPersisted;

  /// 代际切换前的线索沉淀钩子。
  final Future<void> Function(String reason)? beforeGenerationRotate;

  /// 可选跨代桥生成器（产 <=200 字衔接摘要；缺省由近期对话概括）。
  final String Function(SessionWindow window, String reason)? bridgeGenerator;

  /// 跨代桥持久化存储（`generation_bridge_state`）。
  final GenerationBridgeStore? bridgeStore;

  /// 当前是否存在未结事项的只读探针。
  final Future<bool> Function()? openItemsReader;

  /// `T15` `compress` 或回合后自动压缩落块后的线索抽取通知钩子（可选）。
  final Future<void> Function(int startSeq, int endSeq)? onRangeCompressed;

  /// 回合后低水位自动压缩的可选模型摘要生成器。
  final AcpSummaryGenerator? autoCompressSummarizer;

  /// 可选显式注入的自动压缩器实例（便于单测自定义阈值或桩）。
  final PostTurnAutoCompressor? autoCompressor;

  /// 是否在回合结算后后台异步执行 `PostTurnAutoCompressor`（默认开启）。
  final bool enablePostTurnAutoCompression;

  /// 可选的界面事项引用锚点实时解析器。
  final PartnerContextAnchorResolver? contextAnchorResolver;

  /// 本运行器实例级回合落库完成钩子（用于单测或特定入口直连外部触达）。
  final TurnPersistedHook? onTurnPersisted;

  /// 进程级离页/后台外部触达兜底钩子（由启动装配层注册，脱离 UI 控制器生命周期）。
  static TurnPersistedHook? processTurnPersistedHook;

  /// 跨来源注意力收件箱（可为 null）。
  final AttentionInbox? attentionInbox;

  /// 白话正文写入口（保留构造签名兼容；W4A 起派活轮不再覆写新建工作线摘要）。
  final Future<void> Function(List<String> worklineIds, String text)?
  plainSummaryWriter;

  /// 已说过台账的口（可为 null）。
  final PartnerToldStorage? toldStore;

  /// 窗口持有物（可选）；[dispose] 会将其置空（须晚于待重试表清理）。
  PartnerSessionWindowSession? windowSession;

  /// 同一条目连续被延后多少次后丢弃。
  static const int maxDeferAttempts = RunnerInputsReader.maxDeferAttempts;

  /// 延后计数表的上限。
  static const int maxDeferFailureKeys = RunnerInputsReader.maxDeferFailureKeys;

  final DateTime Function() _clock;
  final SessionWindow _window;
  final SessionSeqWatermark _seqWatermark;
  final PartnerSessionRegistry _registry;
  final RunnerInputsReader _inputsReader;
  final TurnScheduler _scheduler;
  late final GenerationRotationCoordinator _generationCoordinator;
  late final PostTurnCompressionCoordinator _compressionCoordinator;
  late final TurnWriteBackCoordinator _writeBackCoordinator;
  late final TurnOutcomeSettler _outcomeSettler;
  late final FullDuplexTurnExecutor _turnExecutor;
  final Object _arbiterOwner = Object();

  /// 流式增量的下行口（轻量层全量前缀可视化）。
  void Function(String text)? onStreamDelta;

  /// 过程正文的下行口（完整对话页增量过程气泡可视化）。
  void Function(String text)? onIntermediateSpoken;

  /// 观察段队列（供装配方与测试读）。
  ObservationSegmentInbox? get inbox => _inputsReader.inbox;

  /// 因连续延后达到上限而被丢弃的条数（诊断用）。
  int get deferredDropped => _inputsReader.deferredDropped;

  /// 当前实时阶段状态文本通知器（供席位下方透明状态行实时订阅，无读秒计时）。
  ValueNotifier<String?> get phaseStatusNotifier =>
      _scheduler.phaseStatusNotifier;

  /// 当前忙碌快照（只读，仅标识是否有用户轮在跑）。
  PartnerTurnBusySnapshot get busySnapshot => _scheduler.busySnapshot;

  /// 当前用户主动轮是否已吐出可见流式正文（用于驱动在场层 `ArtSlot.speaking`）。
  bool get isUserTurnStreaming => _scheduler.isUserTurnStreaming;

  /// 这个实例是否已经关掉（池的强制摘除、或计数归零）。
  bool get isDisposed => _scheduler.isDisposed;

  /// 最近一次结果（供 UI 首帧直接显示，不必等流）。
  PartnerReply? get lastReply => _scheduler.lastReply;

  /// 最近一轮的完整结果（诊断用；含折叠与写回结论）。
  PartnerTurnResult? get lastTurnResult => _outcomeSettler.lastTurnResult;

  /// 最近一次写库结果（供调用方与诊断读）。
  WriteBackReport? get lastWriteBack => _writeBackCoordinator.lastWriteBack;

  /// 最近一次回合后自动压缩执行结果（供诊断与单测观测）。
  PostTurnAutoCompressResult? get lastAutoCompressResult =>
      _compressionCoordinator.lastAutoCompressResult;

  /// 当前会话代际只读视图。
  SessionGeneration get currentGeneration =>
      _generationCoordinator.currentGeneration;

  /// 等待当前在途的后台回合后自动压缩完成（无在途任务时立刻返回最近结果）。
  Future<PostTurnAutoCompressResult?> flushPostTurnCompression() =>
      _compressionCoordinator.flushPostTurnCompression();

  /// 边界 2：用户显式发起「新对话」——先沉淀未抽取线索、立即换代、清空延续桥。
  Future<void> startNewConversation({DateTime? at}) =>
      _generationCoordinator.startNewConversation(at: at);

  /// 执行阶段折成头像下方那一行短状态。
  static String? formatExecutionPhase(
    RouterExecutionPhase phase, {
    String? toolName,
    String? argumentsJson,
    int? retryAttempt,
  }) => TurnScheduler.formatExecutionPhase(
    phase,
    toolName: toolName,
    argumentsJson: argumentsJson,
    retryAttempt: retryAttempt,
  );

  /// 中止当前用户轮（逻辑中止 + 物理取消协同）。
  ///
  /// 立刻递增取消代际、触发在飞 HTTP 请求取消句柄、复位忙碌快照与阶段提示，
  /// 让在飞结果到达后丢弃回答侧并取消未执行的排队追加，已入窗用户句保留落库。
  Future<void> cancelCurrentUserTurn() => _scheduler.cancelCurrentUserTurn();

  /// 断掉这个实例对外部持有物的引用（不销毁窗口）。
  ///
  /// 顺序约束：先中止在飞用户轮，再清理待重试表（触发延迟写回状态绑定），最后置空 [windowSession]。
  Future<void> dispose() async {
    if (_scheduler.isDisposed) return;
    _scheduler.markDisposed();
    await cancelCurrentUserTurn();
    _writeBackCoordinator.clearPendingRetries();
    windowSession = null;
  }

  /// 发一条。永不抛异常：失败一律折成 [PartnerReply.failure]。
  Future<PartnerReply> send(PartnerUtterance utterance) {
    final PartnerHostTurnArbiter arbiter =
        PartnerHostTurnArbiterRegistry.shared.arbiterFor(personaKey);
    final TurnPriority priority = resolveTurnPriority(
      explicit: utterance.turnPriority,
      isCorrection: utterance.isCorrection,
      userInitiated: utterance.userInitiated,
      text: utterance.text,
    );
    return arbiter.schedule<PartnerReply>(
      priority: priority,
      owner: _arbiterOwner,
      sessionId: sessionId,
      action: () => _sendThroughScheduler(utterance),
      onDisposed: () =>
          PartnerReply.failure('disposed', '（这条会话已经关掉了）'),
    );
  }

  Future<PartnerReply> _sendThroughScheduler(PartnerUtterance utterance) async {
    final PartnerReply reply = await _scheduler.scheduleSend(
      utterance,
      personaKey: personaKey,
      sessionId: sessionId,
      runStep: _turnExecutor.execute,
    );
    await _dispatchTurnPersistedReachability(utterance, reply);
    return reply;
  }

  /// 回合落库完成后的进程级触达兜底分发（脱离 UI 控制器 `_attached` 状态）。
  Future<void> _dispatchTurnPersistedReachability(
    PartnerUtterance utterance,
    PartnerReply reply,
  ) async {
    if (utterance.handleExternalReachabilityExternally) return;
    if (reply.superseded ||
        reply.absorbed ||
        reply.cancelled ||
        reply.silent ||
        reply.hiddenReply ||
        reply.errorCode == PartnerReply.cancelledCode ||
        reply.errorCode == 'empty' ||
        reply.errorCode == 'disposed') {
      return;
    }
    final TurnPersistedHook? instanceHook = onTurnPersisted;
    final TurnPersistedHook? processHook = processTurnPersistedHook;
    if (instanceHook == null && processHook == null) return;

    final String primaryText = reply.finalText.trim().isNotEmpty
        ? reply.finalText.trim()
        : reply.text.trim();
    final String displayText = primaryText.isNotEmpty
        ? primaryText
        : (reply.proposalIds.isNotEmpty
              ? '请确认以下事项：'
              : (!reply.ok ? '这次请求未能完成，请检查网络或模型配置后重试。' : ''));
    if (displayText.isEmpty) return;

    final PersistedTurnNotice notice = PersistedTurnNotice(
      personaKey: personaKey,
      sessionId: sessionId,
      reply: reply,
      displayText: displayText,
      userInitiated: utterance.userInitiated,
      assemblyEntry: assemblyEntry,
    );
    if (instanceHook != null) {
      try {
        await instanceHook(notice);
      } catch (error) {
        AppLogger.instance.w(
          '实例级回合触达钩子失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    if (processHook != null) {
      try {
        await processHook(notice);
      } catch (error) {
        AppLogger.instance.w(
          '进程级回合触达钩子失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
  }

  /// Router 服务对话响应调用点（由执行器经此入口调用 [RouterService.respond]）。
  static Future<PartnerTurnResult> _invokeRouterRespond(
    RouterService service,
    PartnerTurnRequest request,
  ) => service.respond(request);

  /// 轮次所属会话登记作用域：轮次开始时写入派活方，异常与正常结束均在 `finally` 清空。
  Future<FullDuplexStepResult> _runInTurnRegistryScope(
    Future<FullDuplexStepResult> Function() body,
  ) async {
    _registry.beginTurn(sessionId);
    try {
      return await body();
    } finally {
      _registry.endTurn();
    }
  }

  /// 落库前清洗终态正文（剥离状态标记并清理内部引用号）。
  static String _sanitizeOutcomeDisplayReply(TurnOutcome outcome) =>
      sanitizeUserFacingText(stripStatusBlocks(outcome.displayReply));

  /// 记录报告轮原始正文的可见性判据日志。
  static void _logReportTurnDecision({
    required bool systemTurn,
    required PartnerTurnResult result,
    required List<String> worklineIds,
    required List<String> proposalIds,
  }) {
    final bool hideReply = shouldHideReportReply(
      systemTurn: systemTurn,
      batch: result.batch,
      worklineIds: worklineIds,
      proposalIds: proposalIds,
      reply: result.reply,
      intermediates: result.outcome.intermediateReplies,
    );
    AppLogger.instance.i(
      '报告轮判据 hide=$hideReply chars=${result.reply.trim().length} '
      'worklines=${worklineIds.length} proposals=${proposalIds.length}',
      tag: LogTag.router,
    );
  }

  /// 清洗上屏正文与终态结论、按报告轮策略判定是否隐藏气泡并构造成功回复。
  static Future<PartnerReply> _buildSuccessReply({
    required PartnerTurnResult result,
    required bool userInitiated,
    required bool systemTurn,
    required bool effectiveSilent,
    required List<String> worklineIds,
    required List<String> proposalIds,
    required Future<void> Function() recordTold,
  }) async {
    final String reply = effectiveSilent
        ? ''
        : sanitizeUserFacingText(stripStatusBlocks(result.reply));
    final String finalText = effectiveSilent
        ? ''
        : sanitizeUserFacingText(
            stripStatusBlocks(result.outcome.displayReply),
          );
    final bool reportTurn =
        systemTurn && TurnOutcomeSettler.wokeByWorkerReport(result.batch);
    final bool hiddenReply =
        reportTurn &&
        !effectiveSilent &&
        shouldHideReportReply(
          systemTurn: systemTurn,
          batch: result.batch,
          worklineIds: worklineIds,
          proposalIds: proposalIds,
          reply: reply,
          intermediates: result.outcome.intermediateReplies,
        );
    if (systemTurn && !effectiveSilent && !hiddenReply) {
      await recordTold();
    }
    if (hiddenReply) {
      AppLogger.instance.i(
        '报告轮正文不上屏（纯进度走状态条）chars=${reply.trim().length}',
        tag: LogTag.router,
      );
    }
    return PartnerReply(
      text: userInitiated && reply.isEmpty && !effectiveSilent
          ? '（我没有想好要说什么）'
          : reply,
      finalText: finalText,
      ok: true,
      errorCode: null,
      silent: effectiveSilent,
      hiddenReply: hiddenReply,
      modelCalls: result.outcome.modelCalls,
      toolCalls: result.outcome.toolCalls.length,
      assignmentIds: worklineIds,
      proposalIds: proposalIds,
    );
  }

  /// 按会话暂存的界面静默操作回执（仅在下一轮投影进 `<partner_senses>`）。
  static final Map<String, List<String>> _silentUiReceiptsBySession =
      <String, List<String>>{};
  static const int _maxSilentUiReceiptsPerSession = 12;

  static void _recordSilentUiReceipt({
    required String sessionId,
    required String summary,
  }) {
    final List<String> bucket = _silentUiReceiptsBySession.putIfAbsent(
      sessionId,
      () => <String>[],
    );
    bucket.add(summary);
    while (bucket.length > _maxSilentUiReceiptsPerSession) {
      bucket.removeAt(0);
    }
  }

  /// 只读查看指定会话待投影的静默界面操作回执。
  static List<String> peekSilentUiReceipts(String sessionId) {
    final List<String>? list = _silentUiReceiptsBySession[sessionId];
    if (list == null || list.isEmpty) return const <String>[];
    return List<String>.unmodifiable(list);
  }

  /// 取出并清空指定会话待投影的静默界面操作回执（在对话轮进入 `<partner_senses>` 时消费）。
  static List<String> takeSilentUiReceipts(String sessionId) {
    final List<String>? list = _silentUiReceiptsBySession.remove(sessionId);
    if (list == null || list.isEmpty) return const <String>[];
    return List<String>.unmodifiable(list);
  }

  /// 仅供测试清理进程级静默回执缓存。
  @visibleForTesting
  static void clearSilentUiReceiptsForTesting() {
    _silentUiReceiptsBySession.clear();
  }

  /// 记录一条零 Token 静默界面操作回执（供掌控看板直操调用，不触发模型请求）。
  Future<bool> recordUiActionReceipt({
    required String summary,
    PartnerContextAnchor? contextAnchor,
    Map<String, Object?>? extraMeta,
    DateTime? at,
  }) async {
    final String clean = summary.trim();
    if (_scheduler.isDisposed || clean.isEmpty) return false;
    _recordSilentUiReceipt(sessionId: sessionId, summary: clean);
    PartnerDomainEventBus.shared.emit(
      PartnerConversationUpdatedEvent(
        sessionId: sessionId,
        personaKey: personaKey,
        source: 'ui_action_receipt',
        occurredAt: at ?? _clock(),
      ),
    );
    return true;
  }

  /// 静态便捷入口：无运行器实例时记录静默界面操作回执并广播刷新事件。
  static Future<bool> recordUiActionReceiptToHistory({
    required PartnerDatabase db,
    required String personaKey,
    required String summary,
    String? sessionId,
    PartnerContextAnchor? contextAnchor,
    Map<String, Object?>? extraMeta,
    DateTime? at,
  }) async {
    final String clean = summary.trim();
    if (clean.isEmpty) return false;
    final String effectiveSessionId =
        sessionId ?? PartnerSessionIds.mainConversationFor(personaKey);
    _recordSilentUiReceipt(sessionId: effectiveSessionId, summary: clean);
    PartnerDomainEventBus.shared.emit(
      PartnerConversationUpdatedEvent(
        sessionId: effectiveSessionId,
        personaKey: personaKey,
        source: 'ui_action_receipt',
        occurredAt: at ?? TestableClock.now(),
      ),
    );
    return true;
  }

  /// 把一句回复裁成白话正文（300 字符上限，按句边界）。
  static String plainSummaryText(String reply, {int limit = 300}) {
    final String trimmed = stripStatusBlocks(reply).trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.length <= limit) return trimmed;
    const String ends = '。！？；\n.!?;';
    for (int i = limit - 1; i >= limit ~/ 2; i--) {
      if (ends.contains(trimmed[i])) return trimmed.substring(0, i + 1).trim();
    }
    return trimmed.substring(0, limit).trim();
  }
}
