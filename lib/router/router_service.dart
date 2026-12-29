/// Router 装配服务门面：把「人格渲染 → 上下文组装 → 事件批 → 循环 → 归档触发」串成一条。
///
/// 职责划分：
/// - 对外请求/结果模型与展示面常量见 `service/router_turn_models.dart`（本文件重新 `export`）；
/// - 分阶段执行管线见 `service/router_respond_pipeline.dart`；
/// - 分段折叠与审计落盘队列见 `service/router_segment_fold_runner.dart`。
///
/// 热路径不写 L1，本文件不引用任何 L1 写通道。
library;

import 'package:flutter/foundation.dart';

import '../core/logging/app_logger.dart';
import '../core/partner/companion_profile.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../partner/persona_renderer.dart';
import '../partner/self_state_computer.dart';
import '../present/action_catalog.dart';
import 'archive.dart';
import 'budget.dart';
import 'chain_recall.dart';
import 'context_assembler.dart';
import 'event_batch.dart';
import 'fold_audit_writer.dart';
import 'model_client.dart';
import 'projection_store.dart';
import 'recall_service.dart';
import 'router_loop.dart';
import 'segment_digest.dart';
import 'segment_selector.dart';
import 'service/router_respond_pipeline.dart';
import 'service/router_segment_fold_runner.dart';
import 'service/router_turn_models.dart';
import 'session_rotation.dart';
import 'session_window.dart';
import 'standing_summary.dart';
import 'status_tag.dart';
import 'tool_api.dart';
import 'wire_tap_observer.dart';

export 'service/router_turn_models.dart';

/// 拼接系统提示词的唯一真源（`RouterService.respond` 与 `partner_state_dump.dart` 共用）。
String composePartnerSystemPrompt(String personaText) => <String>[
  personaText.trimRight(),
  kPartnerEcologyAppendix.trim(),
  kDomainRoutingAppendix.trim(),
  kActionCatalogAppendix.trim(),
  kStatusTagAppendix.trim(),
].where((String s) => s.isNotEmpty).join('\n\n');

/// 域判定附录（编译期副本，与 `assets/prompts_src/business/domain_routing.yaml` 由门禁对账）。
const String kDomainRoutingAppendix = '''

## 域判定（用户随口说一句话时）

先判它落在哪个域，再决定用哪个工具。这不是分类器，也没有「智能录入模式」
——用户说人话，你给结果。

- **task**：需要兑现——执行、跟进、完成、排程或提醒。
- **note**：需要想起——回忆、检索、引用、留给未来的自己看。

**有无日期不是边界**，这两个反例最容易判错：
- 没有日期但需要兑现跟进 → task（不是 note）。
- 有日期但只为以后想起/回忆 → note（不是 task）。

锚点：
- 「车异响，留待保养时回忆」→ note
- 「考公学习计划」→ 带日期的 task 树
- 「安排明天任务并写今日复盘」→ 一张混合提案，不要拆成两轮
- 语义模糊的无日期待办 → **先问一句**（"要作为待办跟进，还是只留作备忘？"），
  只问一次，不反复追问
- 错别字、省略、半截句子照常处理；字段仍须过校验，不得静默丢字段
- 严禁把 `m000xx`、`tsk_`、`rec_`、`plan-` 等内部引用号或调试编号写进给用户看的正文
- 写任务工具返回 `status: pending_confirmation` 时，系统会直接在本条回复旁挂出待确认项；只需简述事项请他点一下确认，不要让他另找不存在的确认页面''';

/// Router 装配服务。
class RouterService {
  RouterService({
    required this.modelClient,
    required this.tools,
    required this.memoryStore,
    this.renderer = const PersonaRenderer(),
    this.budget = const ContextBudget(),
    this.batchLimits = const BatchLimits(),
    this.loopConfig = const RouterLoopConfig(),
    this.archivePolicy = const ArchivePolicy(thresholdRatio: 0.95),
    this.archiveSequencePrefix = 'arch',
    this.recallService,
    this.standingSummary,
    this.standingInputProvider,
    this.segmentDigest,
    this.sessionWindow,
    this.projectionStore,
    this.foldAuditSink,
    this.foldAuditDir,
    this.generationState,
    this.defaultContextWindow,
    this.wireTapObserver,
  });

  final RouterModelClient modelClient;
  final RouterToolRegistry tools;
  final MemoryStore memoryStore;
  final PersonaRenderer renderer;
  final ContextBudget budget;
  final BatchLimits batchLimits;
  final RouterLoopConfig loopConfig;
  final ArchivePolicy archivePolicy;
  final String archiveSequencePrefix;

  /// 可选跨轮长驻的代际状态持有者。
  final GenerationState? generationState;

  /// 来自 `RouterModelConfig.contextWindow` 的默认上下文窗口。
  final int? defaultContextWindow;

  /// 只读线缆抓包观察器（release 构建恒忽略为 null）。
  final WireTapObserver? wireTapObserver;

  /// 情境召回服务（可选注入）。
  final RecallService? recallService;

  /// 常驻摘要装配器（可选注入）。
  final StandingSummary? standingSummary;

  /// 常驻摘要的输入提供者（可选注入，与 [standingSummary] 成对）。
  final StandingInputProvider? standingInputProvider;

  /// 分段折叠器（可选注入，与 [sessionWindow] 成对）。
  final SegmentDigest? segmentDigest;

  /// 当前会话窗口（可选注入，由调用方持有）。
  final SessionWindow? sessionWindow;

  /// 投影持久化端口（可选注入）。
  final ProjectionStore? projectionStore;

  /// 折叠审计的旁路观察者（可选）。
  final FoldAuditSink? foldAuditSink;

  /// 折叠审计的磁盘根（可选；null = 只内存）。
  final String? foldAuditDir;

  late final RouterLoop _loop = RouterLoop(
    client: modelClient,
    tools: tools,
    config: loopConfig,
    wireTapObserver: wireTapObserver,
  );

  /// 代际状态：人格段在同一代际内字节不变。
  late final GenerationState _generation = generationState ?? GenerationState();

  late final RouterSegmentFoldRunner _foldRunner = RouterSegmentFoldRunner(
    segmentDigest: segmentDigest,
    sessionWindow: sessionWindow,
    foldAuditSink: foldAuditSink,
    foldAuditDir: foldAuditDir,
    generationProvider: () => _generation,
    invokeFold: _invokeSegmentFold,
  );

  late final RouterRespondPipeline _pipeline = RouterRespondPipeline(
    ports: RouterRespondPorts(
      memoryStore: memoryStore,
      budget: budget,
      batchLimits: batchLimits,
      archivePolicy: archivePolicy,
      archiveSequencePrefix: archiveSequencePrefix,
      defaultContextWindow: defaultContextWindow,
      fallbackContextWindow: ContractDefaults.contextWindow,
      recallService: recallService,
      standingSummary: standingSummary,
      standingInputProvider: standingInputProvider,
      projectionStore: projectionStore,
      segmentDigest: segmentDigest,
      sessionWindow: sessionWindow,
      generationProvider: () => _generation,
      foldRunner: _foldRunner,
      archiveSinkProvider: () => archiveSink,
      composeSystemPrompt: composePartnerSystemPrompt,
      readPortraitPrompt: _readPortraitPrompt,
    allowsSharedUserBackground: _allowsSharedUserBackground,
      snapshotPersona: _snapshotPersona,
      rotateGeneration: _rotateGeneration,
      matchPromotionRules: _matchPromotionRules,
      assembleStanding: _assembleStanding,
      invokeRecall: _invokeRecall,
      assembleContext: _assembleContext,
      buildAttentionBatch: _buildAttentionBatch,
      runLoopTurn: _runLoopTurn,
      evaluateArchive: _evaluateArchive,
      onTurnPrepared: _recordDebugTurn,
    ),
  );

  /// 生产归档落盘钩子（进程级单点，由 `lib/worker/archive_assembly.dart` 装配）。
  static ArchiveDecisionSink? archiveSink;

  static RouterTurn? _debugLastTurn;
  static int _debugTurnCount = 0;

  /// 进程内最近一轮的 [RouterTurn] 原文；没跑过对话时为 null。
  static RouterTurn? get lastTurnForDiagnostics => _debugLastTurn;

  /// 进程内已跑过的对话轮数（debug 构建统计；release 恒 0）。
  static int get turnCountForDiagnostics => _debugTurnCount;

  GenerationState get generation => _generation;

  /// 按路由当前持有的 [PersonaRenderer] 渲染一份非冻结的人格提示词预览（不改动代际冻结态）。
  PersonaRender renderPersonaPreview({
    required String personaKey,
    required String l0Body,
    required List<NarrativeSegment> narrative,
    required String l3Index,
    SelfState? selfState,
    PortraitPrompt? portrait,
  }) => renderer.render(
    personaKey: personaKey,
    l0Body: l0Body,
    narrative: narrative,
    l3Index: l3Index,
    selfState: selfState,
    portrait: portrait,
  );

  /// 执行一轮对话。
  Future<PartnerTurnResult> respond(PartnerTurnRequest request) =>
      _pipeline.execute(request);

  /// 壳侧重发入口：跳数累积不清零。
  RecallQuery? redeliverLastRecall() => _pipeline.redeliverLastRecall();

  /// 解析并缓存某个 `fold_audit` 目录的写入器（全进程共享）。
  static FoldAuditWriter foldAuditWriterFor(String dir) =>
      RouterSegmentFoldRunner.foldAuditWriterFor(dir);

  /// 仅供测试：某条 digest 的 trail 里确认写成功的条数。
  @visibleForTesting
  static int debugFoldAuditPersistedCountFor(SegmentDigest digest) =>
      RouterSegmentFoldRunner.debugFoldAuditPersistedCountFor(digest);

  /// 仅供测试：按本实例的 [foldAuditDir] 解析某个 persona 的写入器。
  @visibleForTesting
  FoldAuditWriter debugFoldAuditWriterFor(String personaKey) {
    final String? root = foldAuditDir;
    if (root == null) {
      throw StateError('foldAuditDir 为 null：没有可解析的写入器');
    }
    return _foldRunner.writerFor(root, personaKey);
  }

  /// 仅供测试：清空进程级 writer 缓存与待写队列。
  @visibleForTesting
  static void debugResetFoldAuditSharedState() =>
      RouterSegmentFoldRunner.debugResetFoldAuditSharedState();

  PersonaSnapshot _snapshotPersona({
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    required SelfState? selfState,
    required PortraitPrompt? portrait,
    required bool sharedPortraitAllowed,
  }) => _generation.snapshot(
    renderer: renderer,
    narrative: narrative,
    coreMemoryIndex: coreMemoryIndex,
    now: now,
    selfState: selfState,
    portrait: portrait,
    sharedPortraitAllowed: sharedPortraitAllowed,
  );

  void _rotateGeneration(String reason) => _generation.rotate(reason: reason);

  List<String> _matchPromotionRules(
    NextRoundPromoter promoter,
    PromotionContext context,
    ObjectAffinity? affinity,
  ) => promoter.matchRules(context, affinity);

  StandingProjection _assembleStanding(
    StandingSummary summary,
    StandingInput input,
  ) => summary.assemble(input);

  Future<List<RecallItem>> _invokeRecall(
    RecallService service,
    RecallQuery query,
  ) => service.recall(query);

  AssemblyOutput _assembleContext(AssemblyInput input) =>
      const PartnerContextAssembler().assemble(input);

  BatchResult _buildAttentionBatch(
    List<AttentionItem> items,
    BatchLimits limits,
  ) => AttentionBatcher.build(items: items, limits: limits);

  Future<TurnOutcome> _runLoopTurn(RouterTurn turn) => _loop.run(turn);

  ArchiveDecision _evaluateArchive({
    required ArchivePolicy policy,
    required int usedTokens,
    required int contextWindow,
  }) => ArchiveTrigger.evaluate(
    policy: policy,
    usedTokens: usedTokens,
    contextWindow: contextWindow,
  );

  Future<FoldResult> _invokeSegmentFold(
    SegmentDigest digest,
    SessionWindow window,
    SegmentSpan span,
  ) => digest.fold(window, startSeq: span.startSeq, endSeq: span.endSeq);

  void _recordDebugTurn(RouterTurn turn) {
    if (kDebugMode) {
      _debugLastTurn = turn;
      _debugTurnCount += 1;
    }
  }

  /// 读当日画像（缺今日未生成则沿用最近一份 `active` 非空画像），转成渲染器要的 [PortraitPrompt]。
  bool _allowsSharedUserBackground(String personaKey) => activeCompanionNotifier
      .value
      .profileFor(personaKey)
      .includeSharedUserBackground;

  Future<PortraitPrompt?> _readPortraitPrompt(
    PartnerTurnRequest request,
  ) async {
    if (!_allowsSharedUserBackground(request.personaKey)) {
      return null;
    }
    try {
      final PortraitStore portraitStore = PortraitStore(
        personaKey: request.personaKey,
        store: memoryStore,
      );
      final ({PortraitSnapshot snapshot, bool exactDate})? resolved =
          await portraitStore.resolveLatestActive(request.now);
      if (resolved == null) return null;
      final PortraitSnapshot snapshot = resolved.snapshot;
      if (snapshot.status != 'active' || snapshot.isEmptyGrid) return null;
      final String body = PortraitBody.renderForPrompt(snapshot.grid);
      if (body.trim().isEmpty) return null;
      AppLogger.instance.i(
        '画像段纳入 date=${snapshot.dateKey} exact=${resolved.exactDate} chars=${body.runes.length}',
        tag: LogTag.router,
      );
      return PortraitPrompt(source: snapshot.relativePath, body: body);
    } on Object catch (error) {
      AppLogger.instance.w(
        '画像段读取失败，本段跳过 reason=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
  }

  /// 关闭底层模型客户端（若它持有 http.Client）。
  void close() {
    final RouterModelClient client = modelClient;
    if (client is HttpRouterModelClient) client.close();
  }
}

/// 契约默认值（单点定义，避免魔法数散落）。
abstract final class ContractDefaults {
  /// 保守的上下文窗口（真实值来自 `RouterModelConfig.contextWindow`）。
  static const int contextWindow = 128000;

  /// 输出预留（阈值必须扣掉输出预留与 headroom 再比）。
  static const int outputReserve = 8192;

  /// headroom：给工具结果与突发内容留的空间。
  static const int headroom = 4096;
}
