/// 对话页的运行器桥（P3 笔 6）。
///
/// 只做三件事：读配置 → 装配 Router → 入池 runner；再把 runner 的回调翻成
/// [PartnerChatEvent] 交给控制器。本文件不碰 Widget、不碰 BuildContext、
/// 不碰 setState——界面怎么变由控制器写 notifier 决定。
///
/// **为什么单独一层**：装配要拿到 DshClient、窗口单例、巩固装配等一堆进程级
/// 依赖，而控制器只该关心「这一轮说了什么」。两者混在一起，控制器就会为了
/// 装配去 import 半个 lib/router/，测试也没法只测状态机。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:flutter/foundation.dart'
    show ValueChanged, ValueNotifier;

import '../../app/runtime/app_runtime_container.dart';
import '../../app/runtime/prefs_watchers.dart' as prefs_watchers;
import '../../app/runtime/attention_feeds.dart'
    show activeReportHost, ensureProductionSpeakDeadlineWatch;
import '../../app/runtime/memory_reads.dart'
    show readCoreMemoryIndex, readCoreMemoryIndexForGeneration;
import '../../app/runtime/remote_session_bootstrap.dart'
    show hostSessionObserver, rescanGlobalHostAsks;
import '../../app/runtime/steward/steward_decision.dart';
import '../../app/runtime/steward/steward_gate.dart';
import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../core/logging/app_logger.dart';
import '../../core/time/testable_clock.dart';
import '../../data/db/obs_store.dart';
import '../../data/db/partner_told_store.dart';
import '../../data/db/token_usage_store.dart';
import '../../data/db/databases.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../data/memory/net_diff_observer.dart';
import '../../data/partner_data_layer.dart';
import '../../data/session_history_store.dart';
import '../../observe/observation_segment_inbox.dart';
import '../../partner/persona_inputs.dart';
import '../../present/attention_turn_trigger.dart';
import '../../present/steward_turn_gate.dart';
import '../../present/diary_port_impl.dart';
import '../../present/outreach_dispatcher.dart';
import '../../present/presence_coordinator.dart';
import '../../present/report_inbox_feed.dart';
import '../../present/report_source_label.dart';
import '../../present/steward_undelivered_ledger.dart';
import '../../present/routine_assembly.dart';
import '../../router/session_entry_json.dart' show PersistedChatAttachment;
import '../../remote/host_link.dart';
import '../../remote/model_catalog_port.dart';
import '../../remote/remote_session_port.dart';
import '../../remote/session_tool_port.dart';
import '../../router/assembly_inputs_source.dart';
import '../../router/attention_inbox.dart';
import '../../router/conversation_runner.dart';
import '../../router/input_ref.dart';
import '../../router/metered_model_client.dart';
import '../../router/model_request.dart' show ModelContentPart;
import '../../router/partner_context_anchor_resolver.dart';
import '../../router/partner_runner_pool.dart';
import '../../router/process_model_client.dart';
import '../../router/production_assembly_ledger.dart';
import '../../router/router_assembler.dart';
import '../../router/segment_digest.dart' show BackupPort;
import '../../router/session_registry.dart';
import '../../router/session_rotation.dart' show GenerationBridgeStore;
import '../../router/session_window.dart';
import '../../router/session_window_session.dart';
import '../../worker/assignment_assembly.dart';
import '../../worker/host_ask_debounce.dart' show HostAskPendingCounter;
import '../../worker/host_kit_sync.dart' show flushPendingProgressNudgeMinutes;
import '../../worker/ledger_day_runner.dart';
import '../../worker/report_ingest.dart';
import '../../worker/report_traffic_budget.dart';
import '../../worker/startup_reconcile.dart';
import '../../worker/work_legacy_linkage.dart';
import 'partner_chat_history_loader.dart';
import 'partner_chat_view_models.dart';
import 'partner_context_anchor.dart';

part 'partner_chat_events.dart';
part 'partner_chat_runner_report_feed.dart';

/// 控制器与运行器桥共用的依赖出口。
///
/// 只做「从进程容器取现成实例」这一件事，不缓存、不新建连接链：缓存会把
/// 换宿主、换数据层之后的旧实例一直带在身上，而本页是长驻页面。
class PartnerChatServices {
  const PartnerChatServices({this.assembleConversation});

  final RouterAssembly Function(PartnerDataLayer layer, SessionWindow window,
      String personaKey)? assembleConversation;

  PartnerDataLayer? get dataLayer =>
      AppRuntimeContainer.instance.partnerDataLayer;

  DshClient? get client =>
      AppRuntimeContainer.instance.remoteSessionPort?.client;

  RemoteSessionPort? get remotePort =>
      AppRuntimeContainer.instance.remoteSessionPort;

  PresenceCoordinator? get presence =>
      AppRuntimeContainer.instance.presenceCoordinator;

  RouterSettings get routerSettings =>
      RouterSettings(secrets: KeystoreSecretStore());
}

/// 装配、起轮与流式三段。
class PartnerChatRunnerBridge {
  PartnerChatRunnerBridge({
    required this.services,
    required this.emit,
    required this.sessionId,
    required this.personaKey,
    this.allowSend,
  });

  final PartnerChatServices services;

  /// 事件出口。控制器实现它，桥不知道对面是页面还是测试。
  final void Function(PartnerChatEvent) emit;

  /// 这一轮算哪个会话的账（契约 08 §8.4.1c）。
  final String Function() sessionId;

  /// 装配与几个 reader 共用的 persona key。
  final String Function() personaKey;

  /// 发送前的会话守卫：旧自建会话只能看，不能在这里续写第二份回答。
  final bool Function()? allowSend;

  /// 历史投影器（控制器建好塞进来）：桥只调，不持有它的依赖。
  PartnerChatHistoryLoader? historyLoader;

  PartnerConversationRunner? _runner;
  String? _pooledPersonaKey;
  String? _pooledSessionId;
  PartnerConversationRunner? _phaseBoundRunner;
  ValueChanged<String?>? _phaseSink;
  int _inFlightUserTurns = 0;
  int _generationToken = 0;
  final _sending = <Object, (int, PartnerConversationRunner)>{};
  int _wireEpoch = 0;
  bool _deferredPoolRelease = false;

  /// 还没跑完就得先离开的运行器，各自欠池里几次归还：池归零会 dispose()，
  /// 而它会取消在途轮，用户那句的回答直接丢。等轮跑完再还；记次数而非一条
  /// ——反复借同一忙实例时每借一次多一份引用，只记一条会永久漏还。
  final Map<PartnerConversationRunner, ({String pk, String sid, int owed})>
      _deferredReleases =
      <PartnerConversationRunner, ({String pk, String sid, int owed})>{};
  bool _syncingOverlayTurn = false;
  StreamSubscription<HostLinkState>? _linkSub;
  RemoteSessionPort? _linkBoundPort;
  ValueNotifier<HostLinkState>? _linkNotifier;

  /// 当前池化的运行器（未装配时为 null）。
  PartnerConversationRunner? get runner => _runner;

  /// 在飞轮数（用户轮）。
  int get inFlightUserTurns => _inFlightUserTurns;

  /// 会话代际令牌：切会话 +1，用来丢弃上一轮迟到的回调。
  int get generationToken => _generationToken;

  /// 是否正有一轮用户发言在跑（判忙口径与 sending 等价）。
  bool get userTurnBusy => _runner?.busySnapshot.isUserTurnBusy ?? false;

  /// 装配一次（可重复调用：切会话、伙伴变更、配置热重载都走它）。
  /// 先使旧连接失效，装配期间不能从旧账号发起请求。
  Future<void> reloadModel({bool selectionOnly = false}) {
    if (selectionOnly && RouterSettings.lastChangeWasSelection) {
      // Keep this page's reply callbacks. Fresh assembly still uses the
      // current revision and cannot create another request on the old client.
      _wireEpoch++;
      unawaited(releasePooledRunner());
      _runner = null;
      bindPhaseListener(_phaseSink);
    } else {
      invalidateModel();
    }
    return wire(restoreMessages: false);
  }

  void invalidateModel() {
    _wireEpoch++;
    unawaited(cancelActiveTurn());
    unawaited(releasePooledRunner());
    _runner = null;
    bindPhaseListener(_phaseSink);
  }

  Future<void> wire({bool restoreMessages = true}) async {
    final PartnerDataLayer? layer = services.dataLayer;
    if (layer == null) {
      emit(const PartnerChatBlocked('数据层没起来，重启一下应用试试。'));
      return;
    }
    final RouterSettings settings = services.routerSettings;
    final String session = sessionId();
    final String personaKeyForLayer = personaKey();
    final int generation = _generationToken;
    final int wireEpoch = ++_wireEpoch;
    final revision = RouterSettings.changeRevision.value;
    bool isStale() =>
        wireEpoch != _wireEpoch ||
        revision != RouterSettings.changeRevision.value ||
        generation != _generationToken ||
        session != sessionId() ||
        personaKeyForLayer != personaKey();
    // **会话窗口（W4-B）**：造一次、装配一次、runner 用同一个实例。
    // 三条链共用一份条目流，折叠才可能真的省下 token；各拿一份副本，
    // digest 折的是「另一份历史」，界面上的对话与折叠的血统从此对不上。
    final PartnerSessionWindowSession windowSession =
        await partnerSessionWindowCache.acquire(
      db: layer.partnerDatabase,
      sessionId: session,
    );
    if (isStale()) return;
    final SessionWindow window = windowSession.window;
    // 表未初始化时备份口为 null，装配层如实报 no-backup-port；就绪时传真端口。
    final BackupPort? backupPort = windowSession.backupPort;
    final PartnerSessionHistoryStore? historyStore = windowSession.historyStore;
    final Future<void> Function() refreshHistory = windowSession.refreshBackup;
    // **气泡恢复（契约 04 §4.7.9 的界面侧）**：窗口是消息流的唯一真源，
    // 界面只是把它的 user / assistant 条目投影成气泡。
    if (restoreMessages) {
      final PartnerChatHistoryLoader? loader = historyLoader;
      if (loader != null) {
        final List<PartnerMessage> restored = await loader.projectWindow(
          layer: layer,
          sessionId: session,
          window: window,
          historyStore: historyStore,
          personaKey: personaKeyForLayer,
        );
        if (isStale()) return;
        emit(PartnerChatMessagesRestored(restored));
      }
    }
    final assignmentPort = buildAssignmentPort(
      layer,
      personaKey: personaKeyForLayer,
      workIdentity: AppRuntimeContainer.instance.assignmentWorkIdentity,
      trustedDispatcherSessionId: session,
      clientProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.client,
      activeHostIdProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
      appVersion: runtimeAppVersion,
      // 链路断/重连时让等结果的一方立刻以 link-lost 失败，不干等超时。
      remoteStateChangesProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.stateChanges,
    );
    final RouterAssembly assembly = services.assembleConversation?.call(
      layer,
      window,
      personaKeyForLayer,
    ) ?? await RouterAssembler.assemble(
      settings: settings,
      dataLayer: layer,
      personaKey: personaKeyForLayer,
      sessionWindow: window,
      backupPort: backupPort,
      consolidationGeneratorAvailable: () =>
          AppRuntimeContainer.instance.consolidationAssembly?.generator
              .canGenerate ??
          false,
      generationState: windowSession.generationState,
      assignments: assignmentPort,
      routines: buildRoutinePort(
        layer,
        personaKey: personaKeyForLayer,
        assignments: assignmentPort,
        wakes: WakeSchedulerRoutineWakeSink(),
      ),
      diaries: DiaryToolPortImpl(
        assembly: () => AppRuntimeContainer.instance.consolidationAssembly,
        store: layer.memoryStore,
        personaKey: personaKeyForLayer,
        clock: DateTime.now,
      ),
      workspaceActivity: LedgerDayRunner(workspaceRoot: layer.filesDir).call,
      outreach: outreachPortForTools(),
      sessions: sessionPortFromTransport(
        sharedSessionToolPort(
          () => AppRuntimeContainer.instance.remoteSessionPort,
        ),
        onArchived: (String archivedId) =>
            PartnerSessionRegistry.shared.markArchived(
          db: layer.partnerDatabase,
          sessionId: archivedId,
        ),
      ),
      models: RemoteModelCatalogPort(
        clientProvider: () =>
            AppRuntimeContainer.instance.remoteSessionPort?.client,
      ),
      sessionHostView: hostSessionObserver,
    );
    if (isStale()) return;
    if (!assembly.isReady) {
      emit(PartnerChatBlocked(switch (assembly.reason) {
        'not-configured' => '还没配置模型。去「设置与我的」里填端点、模型和密钥。',
        'incomplete' => '模型配置不完整，去「设置与我的」补全。',
        'no-data-layer' => '数据层没起来，重启一下试试。',
        _ => '我还不能说话（${assembly.reason}）。',
      }));
      return;
    }
    // **池化（W4-2 §4.4）**：先放掉上一次持有的引用、再取新的。
    await releasePooledRunner();
    if (isStale()) return;
    final PartnerConversationRunner pooledRunner =
        await PartnerRunnerPool.shared.acquire(
      personaKey: personaKeyForLayer,
      sessionId: session,
      build: () => PartnerConversationRunner(
        sessionFactory: assembly.buildRequired,
        productionAssembly: assembly,
        assemblyEntry: AssemblyEntry.conversationPage,
        personaKey: personaKeyForLayer,
        sessionId: session,
        windowSession: windowSession,
        sessionWindow: window,
        sessionHistoryStore: historyStore,
        afterEntriesPersisted: refreshHistory,
        clock: TestableClock.now,
        bridgeStore: GenerationBridgeStore(layer.partnerDatabase),
        beforeGenerationRotate: (_) =>
            AppRuntimeContainer.instance.consolidationAssembly?.beforeCollect
                ?.call(personaKeyForLayer) ??
            Future<void>.value(),
        onRangeCompressed: (_, _) =>
            AppRuntimeContainer.instance.consolidationAssembly?.beforeCollect
                ?.call(personaKeyForLayer) ??
            Future<void>.value(),
        openItemsReader: () async {
          if (HostAskPendingCounter.shared.value > 0 ||
              AttentionInbox.instance.length > 0) {
            return true;
          }
          return WorkerAssignmentStore(
            db: layer.partnerDatabase,
          ).hasWorkingForPersona(personaKeyForLayer);
        },
        inbox: ObservationSegmentInbox.instance,
        attentionInbox: AttentionInbox.instance,
        plainSummaryWriter: writePlainSummary,
        coreMemoryIndexReader: () =>
            readCoreMemoryIndex(personaKey: personaKeyForLayer),
        coreMemoryIndexForGeneration: (String generation) =>
            readCoreMemoryIndexForGeneration(
              generation,
              personaKey: personaKeyForLayer,
            ),
        l0BodyReader: () async => readL0Body(
          store: layer.memoryStore,
          personaKey: personaKeyForLayer,
        ),
        narrativeReader: () async => readActiveNarrative(
          store: layer.memoryStore,
          personaKey: personaKeyForLayer,
        ),
        inputsSource: AssemblyInputsSource(
          store: layer.memoryStore,
          personaKey: personaKeyForLayer,
          diffObserver: NetDiffObserver(
            store: layer.memoryStore,
            db: layer.partnerDatabase,
          ),
          activitySegmentReader: () => ObsStore.readLatestActivitySegment(
            AppRuntimeContainer.instance.obsStoreHandle,
            now: TestableClock.now(),
          ),
        ),
        toldStore: PartnerToldLedgerStore(database: layer.partnerDatabase),
        contextAnchorResolver: PartnerContextAnchorResolver(layer: layer),
      ),
    );
    if (isStale()) {
      await PartnerRunnerPool.shared.release(
        personaKeyForLayer,
        session,
        expectedRunner: pooledRunner,
      );
      return;
    }
    _pooledPersonaKey = personaKeyForLayer;
    _pooledSessionId = session;
    _runner = pooledRunner;
    emit(const PartnerChatBlocked(null));
    bindPhaseListener(_phaseSink);
    // **收件箱起轮触发点**（2026-11-16 裁定四）：runner 就绪之后才接。
    startTurnTrigger();
  }

  /// 还回池里那一份引用（切会话、伙伴变更、页面关闭都走它）。实现见
  /// `partner_chat_events.dart`：在途轮没跑完时先记账，等跑完再还。
  Future<void> releasePooledRunner() async {
    final String? pk = _pooledPersonaKey;
    final String? sid = _pooledSessionId;
    final PartnerConversationRunner? r = _runner;
    _pooledPersonaKey = null;
    _pooledSessionId = null;
    if (pk == null || sid == null) return;
    if (_deferIfBusy(this, pk, sid, r)) return;
    await _releaseRecorded(pk, sid, r);
    _forgetDeferredBridge(this);
  }

  void adoptPooledRunnerForTest(String pk, String sid) {
    _pooledPersonaKey = pk;
    _pooledSessionId = sid;
  }

  int get debugDeferredReleaseCount =>
      _deferredReleases.values.fold<int>(0, (int s, e) => s + e.owed);

  /// 收掉运行器与相位监听（页面 dispose、切会话）。
  ///
  /// 若此时仍有在途用户轮（例如用户在路线 B 快聊发完话立刻关掉快聊），
  /// 必须延后归还运行器池引用至该轮落库完成，防止计数归零提前 `dispose()` 中止在途请求。
  void release() {
    _wireEpoch += 1;
    bindPhaseListener(null);
    if (_inFlightUserTurns > 0) {
      _deferredPoolRelease = true;
      return;
    }
    _deferredPoolRelease = false;
    unawaited(releasePooledRunner());
  }

  /// 挂上相位状态出口；null 表示摘掉。
  ///
  /// **成对挂摘**（池化共享实例，单槽字段）：不摘会把本页的回调留给轻量层
  /// 与下一轮，屏上就会一直挂着上一轮的「想一下」。
  void bindPhaseListener(ValueChanged<String?>? sink) {
    _phaseSink = sink;
    final PartnerConversationRunner? previous = _phaseBoundRunner;
    if (identical(previous, _runner)) {
      sink?.call(_runner?.phaseStatusNotifier.value);
      return;
    }
    previous?.phaseStatusNotifier.removeListener(_onRunnerPhaseChanged);
    _phaseBoundRunner = _runner;
    _runner?.phaseStatusNotifier.addListener(_onRunnerPhaseChanged);
    sink?.call(_runner?.phaseStatusNotifier.value);
  }

  void _onRunnerPhaseChanged() {
    _phaseSink?.call(_phaseBoundRunner?.phaseStatusNotifier.value);
  }

  /// 测试钩子：接管一个现成运行器（生产路径由 [wire] 自己装配）。
  void adoptRunnerForTest(PartnerConversationRunner runner) {
    _runner = runner;
    bindPhaseListener(_phaseSink);
  }

  /// 切会话：令牌 +1 丢弃上一轮迟到回调，清在飞计数，摘相位监听。
  void beginSessionSwitch() {
    _generationToken += 1;
    _inFlightUserTurns = 0;
    bindPhaseListener(null);
    _runner = null;
  }

  /// 物理中止当前在飞用户轮次：推进代际令牌丢弃迟到回调，并通知底层 Runner 中止在途请求。
  Future<void> cancelActiveTurn() async {
    final running = {
      ?_runner,
      for (final (generation, runner) in _sending.values)
        if (generation == _generationToken) runner,
    };
    _generationToken += 1;
    _inFlightUserTurns = 0;
    emit(const PartnerChatStreamDelta(null));
    emit(const PartnerChatTurnActivity(false));
    await Future.wait(running.map((runner) async {
      runner.onStreamDelta = null;
      runner.onIntermediateSpoken = null;
      await runner.cancelCurrentUserTurn();
    }));
    // 取消之后才核对：取消前它还是忙的，那会儿 flush 会把欠账原样留着。
    // 只还本页名下那份——已切走那页的旧轮不归这里管，替它还就是掐别人回答。
    // runner 为空时不能传 only:null：那等于「不限运行器」，会把别页的账一起还掉。
    for (final runner in running) {
      _flushDeferredPoolRelease(this, only: runner);
      _forgetDeferredBridge(this);
    }
  }

  /// 把原消息交给当前运行器，回调按代际隔离，上屏内容仍由控制器决定。
  Future<PartnerReply?> deliver(
    String text, {
    List<PartnerMessageAttachment> attachments = const [],
    List<PersistedChatAttachment> persistedAttachments =
        const <PersistedChatAttachment>[],
    List<ModelContentPart> parts = const <ModelContentPart>[],
    InputRef? inputRef,
    PartnerContextAnchor? contextAnchor,
    String? surfaceHint,
    String? sentText,
  }) async {
    final bool Function()? guard = allowSend;
    if (guard != null && !guard()) {
      emit(const PartnerChatBlocked('旧对话只能查看，不能在这里继续。请回到当前对话里接着说。'));
      _decrementInFlight();
      return null;
    }
    final PartnerConversationRunner? runner = _runner;
    if (runner == null) {
      _decrementInFlight();
      return null;
    }
    final int activeGen = _generationToken;
    // 已经显示的过程段不再作为终态结论重复展示。
    int processSegments = 0;
    runner.onStreamDelta = (String prefix) {
      if (activeGen != _generationToken) return;
      emit(PartnerChatStreamDelta(prefix));
    };
    runner.onIntermediateSpoken = (String segment) {
      if (activeGen != _generationToken) return;
      processSegments += 1;
      // 这一段已经说完并落成正式气泡，正在长的前缀气泡让位（同一次状态变更）。
      emit(PartnerChatProcessSegment(segment));
    };
    final PartnerReply reply;
    final ticket = Object();
    _sending[ticket] = (activeGen, runner);
    try {
      final input = inputRef ?? InputRef.capture(
        persona: runner.personaKey,
        scope: runner.sessionId,
        localTime: DateTime.now(),
        quotedItem: contextAnchor,
        attachmentCount: persistedAttachments.length,
      );
      reply = await PartnerRunnerPool.shared.send(runner,
        PartnerUtterance(
          text: text,
          at: input.localTime,
          inputRef: input,
          contentParts: parts,
          persistedAttachments: persistedAttachments,
          contextAnchor: contextAnchor ?? input.quotedItem,
          surfaceHint: surfaceHint,
        ),
      );
    } finally {
      _sending.remove(ticket);
      runner.onStreamDelta = null;
      runner.onIntermediateSpoken = null;
      if (activeGen == _generationToken) _decrementInFlight();
      // 即使发送抛错也要清除忙态（契约 08 §8.4.4）；旧轮不能抹掉新会话的流式正文。
      if (activeGen == _generationToken) {
        emit(const PartnerChatStreamDelta(null));
      }
      if (_deferredPoolRelease && _inFlightUserTurns == 0) {
        _deferredPoolRelease = false;
        unawaited(releasePooledRunner());
      }
      _flushDeferredPoolRelease(this);
      // 这轮可能记在别的页面账上（共用同一实例）：本页收尾顺手也还掉，
      // 否则那页再也等不到自己的 finally，引用永远挂在池里。
      _flushAllDeferredPoolReleases();
    }
    AppLogger.instance.i(
      '对话页回复 ok=${reply.ok} code=${reply.errorCode ?? 'none'} '
      '${reply.writeBackLogFields}',
      tag: LogTag.router,
    );
    if (activeGen != _generationToken) return null;
    emit(PartnerChatTurnFinished(
      reply: reply,
      processSegments: processSegments,
      sentText: sentText,
    ));
    return reply;
  }

  /// 收件箱起一轮（不是用户发言，没有用户气泡）。
  Future<void> wakeFromInbox() async {
    final PartnerConversationRunner? runner = _runner;
    if (runner == null) return;
    if (userTurnBusy) return;
    final int generation = _generationToken;
    final PartnerReply reply =
        await runner.send(PartnerUtterance.system(at: DateTime.now()));
    // Runner 已按原会话写回，过期只拦当前页面的显示。
    if (generation != _generationToken || !identical(_runner, runner)) return;
    AppLogger.instance.i(
      '收件箱起轮回复 ok=${reply.ok} code=${reply.errorCode ?? 'none'} '
      'chars=${reply.text.trim().length} silent=${reply.silent} '
      'cancelled=${reply.cancelled}',
      tag: LogTag.router,
    );
    if (!reply.ok || reply.silent || reply.cancelled) return;
    if (reply.hiddenReply) return;
    emit(PartnerChatTurnFinished(
      reply: reply,
      processSegments: 0,
      fromInbox: true,
    ));
  }

  /// 轻量层刚跑完一轮：重投影窗口，让完整页与它对齐。
  Future<void> syncFromOverlayTurn() async {
    if (_syncingOverlayTurn) return;
    final PartnerChatHistoryLoader? loader = historyLoader;
    final PartnerDataLayer? layer = services.dataLayer;
    if (loader == null || layer == null) return;
    _syncingOverlayTurn = true;
    // 跨 await 重投影：取身份前后各一次，中途切了会话/伙伴就不再 emit，
    // 否则重建出来的旧窗口会把新会话的屏上消息整体顶掉。
    final int generation = _generationToken;
    final int wireEpoch = _wireEpoch;
    final String ownerSession = sessionId();
    final String ownerPersona = personaKey();
    bool stale() =>
        generation != _generationToken ||
        wireEpoch != _wireEpoch ||
        ownerSession != sessionId() ||
        ownerPersona != personaKey();
    try {
      final PartnerSessionWindowSession windowSession =
          await partnerSessionWindowCache.acquire(
        db: layer.partnerDatabase,
        sessionId: sessionId(),
      );
      final List<PartnerMessage> rebuilt = await loader.projectWindow(
        layer: layer,
        sessionId: sessionId(),
        window: windowSession.window,
        historyStore: windowSession.historyStore,
        personaKey: personaKey(),
      );
      if (stale()) return;
      emit(PartnerChatMessagesRestored(rebuilt, overlay: true));
    } finally {
      _syncingOverlayTurn = false;
    }
  }

  /// 接上「收件箱非空就起一轮」的触发点（裁定四）。
  ///
  /// **判忙口径**：正在送一轮或还没有 runner 都算忙——前者会让两轮抢同一个
  /// 窗口，后者根本没有轮可起。
  void startTurnTrigger() {
    AttentionTurnTrigger.ensureStarted(
      inbox: AttentionInbox.instance,
      isBusy: () async => _inFlightUserTurns > 0 || _runner == null,
      hasUrgentObservation: () => ObservationSegmentInbox.instance.hasUrgent,
      personaKeyOf: personaKey,
      onWake: wakeFromInbox,
    );
  }

  /// 建（或复用）报告回收链与承诺/沉默兜底链。
  ///
  /// **为什么不在这里 stop**：两条链是进程级的（ensureStarted 返回同一个
  /// 实例），页面 dispose 时停掉会让另一个装配点（轻量层提交）的链一起断。
  void startAttentionFeeds() {
    final PartnerDataLayer? layer = services.dataLayer;
    final DshClient? client = services.client;
    if (layer != null && client != null) startReportFeed(layer, client);
    if (layer == null) return;
    ensureProductionSpeakDeadlineWatch(layer, inbox: AttentionInbox.instance);
  }

  /// 建（或复用）报告回收链：宿主报告落库之后翻成注意力条目。
  ///
  /// 统一经 [HostSessionDirectory] 与动态 `currentClient` 工厂拉取，
  /// 杜绝重连换代后闭包持旧客户端抛 `DshClosedException` 或绕过唯一目录。
  void startReportFeed(PartnerDataLayer layer, DshClient client) {
    _startReportFeed(layer, client);
  }

  /// 挂上「连上之后补建报告回收链」的连接订阅。
  void bindGlobalHostAsks(ValueNotifier<HostLinkState> linkNotifier) {
    _linkNotifier = linkNotifier;
    final RemoteSessionPort? port = services.remotePort;
    if (identical(port, _linkBoundPort)) return;
    unawaited(_linkSub?.cancel() ?? Future<void>.value());
    _linkSub = null;
    _linkBoundPort = port;
    // 换端口时先把当前值灌进 notifier：新端口可能已经连着，
    // 等第一条事件会让胶囊先闪一下「未连接」。
    linkNotifier.value = port?.state ?? HostLinkState.idle;
    if (port != null) _linkSub = port.stateChanges.listen(_onHostLinkChanged);
  }

  /// 连接状态变了：连上了就补建报告回收链。
  ///
  /// 审批桥不在这里重挂——它跟着端口装配在 main.dart 里换（进程级一份）。
  void _onHostLinkChanged(HostLinkState state) {
    _linkNotifier?.value = state;
    if (state != HostLinkState.connected) return;
    final PartnerDataLayer? layer = services.dataLayer;
    final DshClient? client = services.client;
    if (layer != null && client != null) startReportFeed(layer, client);
  }

  /// 把伙伴这一轮真的开口说的话写进工作线的白话正文（D55）。
  ///
  /// **失败不抛**：详情页少一段正文不该让这一轮回复失败。写不进去只记日志。
  Future<void> writePlainSummary(List<String> worklineIds, String text) async {
    final PartnerDataLayer? layer = services.dataLayer;
    if (layer == null) return;
    final WorkerAssignmentStore store = WorkerAssignmentStore(
      db: layer.partnerDatabase,
    );
    for (final String id in worklineIds) {
      try {
        await store.setPlainSummary(id, text);
      } on Object catch (error) {
        AppLogger.instance.w(
          '白话正文写入失败 id=$id type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
  }

  /// 拆连接订阅（页面 dispose）。
  void detachHostLink() {
    unawaited(_linkSub?.cancel() ?? Future<void>.value());
    _linkSub = null;
    _linkBoundPort = null;
  }

  /// 记一轮用户发言开始（在飞 +1）。
  void noteTurnStarted() {
    _inFlightUserTurns += 1;
    emit(const PartnerChatTurnActivity(true));
  }

  void _decrementInFlight() {
    _inFlightUserTurns = _inFlightUserTurns > 0 ? _inFlightUserTurns - 1 : 0;
    emit(PartnerChatTurnActivity(_inFlightUserTurns > 0));
  }
}
