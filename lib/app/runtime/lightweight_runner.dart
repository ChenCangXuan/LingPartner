/// 轻量层共享运行器的状态、装配、提交与收件箱唤醒（W5-1 第 3 笔 3b / 3f1 从 lib/main.dart 下沉）。
///
/// 本文件持有轻量层的**进程级状态**（当前 runner、它属于哪个伙伴、冷却与忙标记）、
/// 装配结果类型、确认摘要下发、模型热改后的失效钩子，以及收件箱起轮触发点。
/// 3f1 起，懒装配 / 唯一装配实现 / 原生提交链 / 收件箱唤醒的函数体也在这里，
/// 状态继续只认 AppRuntimeContainer.instance 一份真源，本文件单向读取。
library;

import 'dart:async';
import 'package:path/path.dart' as p;

import 'package:flutter/foundation.dart' show ValueNotifier;

import '../../app/bootstrap.dart' as boot;
import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/time/testable_clock.dart';
import '../../data/db/databases.dart';
import '../../data/db/obs_store.dart';
import '../../data/partner_data_layer.dart';
import '../../data/db/partner_told_store.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../data/memory/net_diff_observer.dart';
import '../../data/session_history_store.dart';
import '../../observe/observation_segment_inbox.dart';
import '../../present/attention_turn_trigger.dart';
import '../../present/bridge_impl.dart' show MethodChannelPresentBridge;
import '../../present/bridge_protocol.dart' show ChannelConfirmSummarySink;
import '../../present/diary_port_impl.dart';
import '../../present/inline_emotion_encoder.dart';
import '../../present/lightweight_summary_text.dart';
import '../../present/outreach_dispatcher.dart';
import '../../present/presence_coordinator.dart';
import '../../present/routine_assembly.dart';
import '../../remote/model_catalog_port.dart';
import '../../remote/session_tool_port.dart' show sharedSessionToolPort;
import '../../router/assembly_inputs_source.dart';
import '../../router/attention_inbox.dart';
import '../../router/conversation_runner.dart';
import '../../router/input_ref.dart';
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
import '../../router/status_tag.dart'
    show StatusPhraseDebouncer, agentEventPhrase, kStatusConnectingPhrase;
import '../../worker/assignment_assembly.dart';
import '../../worker/host_ask_debounce.dart' show HostAskPendingCounter;
import '../../worker/host_session_view.dart';
import '../../worker/ledger_day_runner.dart';
import '../../writechain/confirm_card.dart';
import '../../writechain/payload_hash.dart' show CanonicalJson, FrozenStep;
import '../../writechain/proposal_store.dart';
import './app_runtime_container.dart';
import './consolidation_bootstrap.dart' as consolidation_bootstrap;
import './emotion_dispatch.dart' show dispatchEmotionIds;
import './lightweight_composer_status.dart' show safeSetComposerPhaseStatus;
import './memory_reads.dart' as memory_reads;
import './observation_bootstrap.dart' as observation_bootstrap;
import './persisted_turn_reachability.dart'
    show ExternalBubbleCategory, consumeReminderReply, deliverExternalMessage,
         handleCareInboxReply, externalBubbleCategoryFor;
import './prefs_watchers.dart' as prefs_watchers;

export './persisted_turn_reachability.dart'
    show dispatchPersistedTurnReachability;

/// 一次轻量层装配的结果（S-9：提交与收件箱唤醒共用同一条装配路径）。
///
/// 三种形态必须分得开：数据层还没起来（等它起来就会好）、装配被拒（模型没配 /
/// 缺端口，重试也没用）、装配好了（有 runner）。
class LightweightAssembly {
  const LightweightAssembly.ready(PartnerConversationRunner this.runner)
    : blockedReason = null,
      dataLayerMissing = false;

  const LightweightAssembly.blocked(String this.blockedReason)
    : runner = null,
      dataLayerMissing = false;

  const LightweightAssembly.noDataLayer()
    : runner = null,
      blockedReason = null,
      dataLayerMissing = true;

  final PartnerConversationRunner? runner;

  /// 装配被拒的原因码（`RouterAssembly.reason`）；数据层缺失时为 null。
  final String? blockedReason;

  /// 数据层还没起来。
  final bool dataLayerMissing;

  bool get isReady => runner != null;
}

/// 源码级测试仍按旧类型名定位装配点；公开名与私有名指向同一类型。
typedef _LightweightAssembly = LightweightAssembly;
/// 轻量层刚跑完一轮（成功、失败或产生了提案）：完整对话页监听它以便同步窗口里的最新消息与确认卡。
final ValueNotifier<int> lightweightTurnCompletedNotifier = ValueNotifier<int>(
  0,
);

/// 轻量层最近一次用过的 runner（收件箱触发点要拿它起一轮，裁定四）。
///
/// 轻量层每提交一次就新建一个 runner（装配、窗口、reader 都按当次上下文来），
/// 所以这里记的是「最近一次可用的那个」，不是唯一实例。为空表示还没有过一轮。
PartnerConversationRunner? _activeRunner;

/// 最近一次可用 runner 的只读视图（main.dart 的装配与起轮路径用）。
PartnerConversationRunner? get activeRunner => _activeRunner;

/// 装配点专用写入口（3e 删 main.dart 转发壳后收回私有）。
set activeRunner(PartnerConversationRunner? runner) {
  _activeRunner = runner;
}

String? _activeRunnerPersonaKey;

/// 当前缓存那份 runner 属于哪个伙伴键（判「同伙伴命中」的唯一依据）。
String? get activeRunnerPersonaKey => _activeRunnerPersonaKey;

/// 装配点专用写入口（3e 删 main.dart 转发壳后收回私有）。
set activeRunnerPersonaKey(String? personaKey) {
  _activeRunnerPersonaKey = personaKey;
}

/// 还掉 [activeRunner] 在池里的那一份引用（幂等；没持引用时什么都不做）。
///
/// **轻量层是池的持有者之一**：它持的是「收件箱唤醒与原生提交」这条链的那一份，
/// 页面持的是完整页那一份。两边各自只还自己的，计数归零才真 dispose，
/// 页面退出不会把轻量层的实例打成 `_disposed`。
void releaseActiveRunnerRef() {
  final String? personaKey = _activeRunnerPersonaKey;
  _activeRunnerPersonaKey = null;
  if (personaKey == null) return;
  unawaited(
    PartnerRunnerPool.shared.release(
      personaKey,
      PartnerSessionIds.mainConversationFor(personaKey),
      expectedRunner: _activeRunner,
    ),
  );
}

/// 轻量层是否正在跑一轮（触发点的判忙口径）。
bool _lightweightBusy = false;

/// 判忙口径的只读视图（收件箱起轮触发点与提交链共用这一份）。
bool get lightweightBusy => _lightweightBusy;

/// 提交链与起轮路径的写入口（3e 删 main.dart 转发壳后收回私有）。
set lightweightBusy(bool value) {
  _lightweightBusy = value;
}

String? _lastLightweightBlockedReason;

/// 最近一次装配被拒的原因码（提交链据此回话给用户）。
String? get lastLightweightBlockedReason => _lastLightweightBlockedReason;

/// 装配路径的写入口（3e 删 main.dart 转发壳后收回私有）。
set lastLightweightBlockedReason(String? reason) {
  _lastLightweightBlockedReason = reason;
}

/// 懒装配失败后的冷却截止时刻（S-9）。
///
/// 「装配不出来只记日志不抛」有个反面：收件箱触发点每一拍都会再来问一次，
/// 模型没配或宿主没连时每拍都重跑一遍装配（窗口回填、端口构造全白做）。
/// 记一个截止时刻把重试压到每两分钟一次；装配成功就清空。
DateTime? _lightweightAssemblyRetryAt;

/// 冷却截止时刻的只读视图。
DateTime? get lightweightAssemblyRetryAt => _lightweightAssemblyRetryAt;

/// 装配路径的写入口（3e 删 main.dart 转发壳后收回私有）。
set lightweightAssemblyRetryAt(DateTime? at) {
  _lightweightAssemblyRetryAt = at;
}

/// 懒装配失败后的重试间隔。
const Duration lightweightAssemblyRetryWindow = Duration(minutes: 2);

bool _modelHotReloadHookAttached = false;

/// 挂上模型配置热改监听（幂等）。
///
/// 只挂一次：RouterSettings 的监听表是进程级的，重复挂会让同一份失效逻辑
/// 跑多遍（第一遍已经把 runner 还回池，第二遍再还对不上）。
void ensureModelHotReloadHook(void Function() onConfigChanged) {
  if (_modelHotReloadHookAttached) return;
  _modelHotReloadHookAttached = true;
  RouterSettings.addConfigChangeListener(onConfigChanged);
}

/// 模型配置热改后的失效前半段：作废进程级模型客户端并还掉缓存 runner。
///
/// 后半段是 [onGlobalModelConfigChanged] 里的观察侧重算。两段顺序不能换——
/// 先失效再重算，否则重算拿到旧客户端。
void invalidateForModelConfigChange() {
  ProcessModelClient.invalidate();
  releaseActiveRunnerRef();
  _activeRunner = null;
  _lightweightAssemblyRetryAt = null;
  _lastLightweightBlockedReason = null;
}

/// 模型配置热改后的统一失效（W5-1 第 3 笔 3d 合成；3a 遗留 6 在此收口）。
///
/// 两段合到一处，因为它们的先后关系是语义的一部分：
/// 1. [invalidateForModelConfigChange] 作废进程级客户端、还掉缓存 runner、清三个状态；
/// 2. 重算观察运行时的准入与视觉客户端（下沉在 `observation_bootstrap.dart`）。
///
/// 由 [ensureModelHotReloadHook] 挂到 `RouterSettings` 的监听表上。
void onGlobalModelConfigChanged() {
  invalidateForModelConfigChange();
  unawaited(observation_bootstrap.refreshObservationModelConfig());
}

/// 把当前待确认事项渲染成轻量层的确认摘要条（空则收起）。
///
/// 只下发摘要文本，不落库也不改提案状态：真源始终是 ProposalStore。
Future<void> syncLightweightConfirmSummary(
  PartnerDataLayer? layer, {
  required String personaKey,
  required String sessionId,
  List<String> fallbackProposalIds = const <String>[],
}) async {
  if (layer == null) return;
  try {
    final ProposalStore store = ProposalStore(db: layer.partnerDatabase);
    final List<PlanRow> pending = await store.pendingPlansForSession(
      personaKey: personaKey,
      sessionId: sessionId,
    );
    final List<String> planIds = <String>[
      for (final PlanRow row in pending) row.id,
      for (final String id in fallbackProposalIds)
        if (!pending.any((PlanRow p) => p.id == id)) id,
    ];
    if (planIds.isEmpty) {
      await const ChannelConfirmSummarySink().hideConfirmSummary();
      return;
    }
    final List<PlanStepV2Row> stepRows = await store.stepsOf(planIds.first);
    if (stepRows.isEmpty) {
      await const ChannelConfirmSummarySink().showConfirmSummary(
        planIds.length == 1
            ? '有 1 项待确认事项'
            : '有 ${planIds.length} 项待确认事项',
      );
      return;
    }
    final List<FrozenStep> steps = <FrozenStep>[
      for (final PlanStepV2Row row in stepRows)
        FrozenStep(
          stepIndex: row.stepIndex,
          domain: row.domain,
          module: row.module,
          operation: row.operation,
          payload: CanonicalJson.decode(row.payloadJson) ??
              const <String, Object?>{},
          baseVersion: row.baseVersion,
        ),
    ];
    final String base = LightweightSummaryText.of(
      ConfirmCardBuilder.build(steps),
    );
    final String label = planIds.length > 1
        ? '$base（共 ${planIds.length} 项待确认）'
        : base;
    await const ChannelConfirmSummarySink().showConfirmSummary(label);
  } catch (_) {
    // 摘要下发失败不阻断轻量层对话与落库。
  }
}

String get _currentLightweightPersona =>
    memory_reads.resolveActivePersonaKey(
      AppRuntimeContainer.instance.partnerDataLayer,
    ) ?? CompanionProfileStore.activePersonaKey;

/// 轻量层的懒装配入口（同伙伴命中缓存，不重跑装配）。
Future<PartnerConversationRunner?> ensureLightweightRunner({
  bool forceRetry = false,
}) async {
  final String currentPersonaKey = _currentLightweightPersona;
  // 缓存先判活：池可能已经把这份实例强制摘掉了（换走伙伴再换回来）。
  //
  // 判活与「同伙伴命中」分开写是有意的：命中判据必须仍是「同一个伙伴」这一条，
  // 死引用不靠判据本身排除，而是先在下面这一支里还回引用、清空缓存。
  final PartnerConversationRunner? cached = _activeRunner;
  if (cached != null && cached.isDisposed) {
    releaseActiveRunnerRef();
    _activeRunner = null;
  }
  final PartnerConversationRunner? existing = _activeRunner;
  if (existing != null && _activeRunnerPersonaKey == currentPersonaKey) {
    return existing;
  }
  final DateTime now = TestableClock.now();
  final DateTime? retryAt = _lightweightAssemblyRetryAt;
  if (!forceRetry && retryAt != null && now.isBefore(retryAt)) return null;
  if (existing != null) {
    // 走到这里说明缓存过期：伙伴换了，或这份实例已被池强制摘掉（换伙伴后换回来）。
    // 先把引用还回池再重装配——死引用留在缓存里会让下一轮永远 fetch 不到。
    releaseActiveRunnerRef();
    _activeRunner = null;
  }
  final _LightweightAssembly assembly;
  try {
    final revision = RouterSettings.changeRevision.value;
    assembly = await _assembleLightweightRunner();
    if (revision != RouterSettings.changeRevision.value) return null;
  } on Object catch (error) {
    _lightweightAssemblyRetryAt = now.add(lightweightAssemblyRetryWindow);
    _lastLightweightBlockedReason = 'unknown';
    AppLogger.instance.w(
      '轻量层收件箱唤醒时装配失败 type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return null;
  }
  final PartnerConversationRunner? runner = assembly.runner;
  if (runner == null) {
    _lightweightAssemblyRetryAt = now.add(lightweightAssemblyRetryWindow);
    _lastLightweightBlockedReason = assembly.blockedReason;
    // 如实记日志：给的是原因码，不是「静默丢弃」。收件箱条目留在队列里，
    // 下一拍触发点还会再来一次。
    AppLogger.instance.w(
      '轻量层收件箱唤醒拿不到运行器 reason='
      '${assembly.blockedReason ?? (assembly.dataLayerMissing ? 'data-layer-missing' : 'unknown')}',
      tag: LogTag.router,
    );
  } else {
    _activeRunnerPersonaKey = currentPersonaKey;
    _lightweightAssemblyRetryAt = null;
    _lastLightweightBlockedReason = null;
  }
  return runner;
}

/// 唯一装配实现，提交链与收件箱唤醒共用。
/// 轻量层运行器的**唯一装配实现**（S-9）。
///
/// 两个调用点共用：原生轻量层的一次提交（`_handleLightweightSubmitInner`）与
/// 收件箱唤醒的懒装配（`_ensureLightweightRunner`）。合出第二套装配逻辑会让
/// 窗口、备份口与工具端口在两条链上各拿一份实例——同一场会话被折两次。
// ignore: library_private_types_in_public_api
Future<_LightweightAssembly> assembleLightweightRunner() async {
  final revision = RouterSettings.changeRevision.value;
  final AppRuntimeContainer container = AppRuntimeContainer.instance;
  final HostSessionViewAdapter hostSessionObserver = HostSessionViewAdapter(
    observer: () => prefs_watchers.hostSessionObserverInstance,
  );
  final PartnerDataLayer? layer = container.partnerDataLayer;
  if (layer == null) {
    AppLogger.instance.w('轻量层装配时数据层未就绪', tag: LogTag.router);
    return const _LightweightAssembly.noDataLayer();
  }
  final String activePersonaKey = memory_reads.activePersonaKeyOrGlobal(layer);
  final String activeSessionId = PartnerSessionIds.mainConversationFor(
    activePersonaKey,
  );
  // **会话窗口（W4-B）**：条目流由 runner 逐条追加，折叠由 digest 换进同一实例。
  // 必须是「造窗口 → 交给装配 → 交给 runner」三步同一个对象，拷贝一份就等于两条链。
  //
  // **窗口进程内只有一份**（契约 `04` §4.7.9）：窗口、备份口、写库口由
  // `partnerSessionWindowCache` 按会话持有，首次使用时从 session_history
  // 回填建窗（`rehydrateSessionWindow` 是唯一的重建实现），之后复用同一实例。
  //
  // 修前每次提交都重新 load + 回填 + 新建窗口，于是**上一轮的 digest
  // 下一轮就没了**——「一生只折一次」（§4.7.5）只在单轮内成立，跨轮跨进程都不成立。
  // 伙伴会话页用的是同一个单例，两处看到的是同一个窗口。
  final PartnerSessionWindowSession session = await partnerSessionWindowCache
      .acquire(
        db: layer.partnerDatabase,
        sessionId: activeSessionId,
      );
  final SessionWindow window = session.window;
  // 表未初始化时备份口为 null，装配层如实报 no-backup-port；就绪时传真端口。
  final BackupPort? backupPort = session.backupPort;
  final PartnerSessionHistoryStore? historyStore = session.historyStore;
  // 写库之后让备份口重新装载快照（`hasFullCopy` 的答案来自那张表）。
  final Future<void> Function() refreshHistory = session.refreshBackup;
  // T8 派活端口**只建一份**：例行任务的 `run_now` 与模型直接派活走同一条信道，
  // 建两份会让「同一 continuityKey 复用同一会话」的判据在两个实例间失配。
  final assignmentPort = buildAssignmentPort(
    layer,
    personaKey: activePersonaKey,
    workIdentity: container.assignmentWorkIdentity,
    trustedDispatcherSessionId: activeSessionId,
    clientProvider: () => container.remoteSessionPort?.client,
    activeHostIdProvider: () => container.remoteSessionPort?.activeHostId,
    appVersion: runtimeAppVersion,
    // 链路断/重连时让等结果的一方立刻以 link-lost 失败，不干等超时。
    remoteStateChangesProvider: () => container.remoteSessionPort?.stateChanges,
    // 插话判活：库里那列 `activity` 会滞后（报告没回来、turn/end 没收到时
    // 一直停在 working），先问宿主实时视图，答不出才回落库里。
    hostSessionView: hostSessionObserver,
  );
  final RouterAssembly assembly = await RouterAssembler.assemble(
    settings: RouterSettings(secrets: KeystoreSecretStore()),
    dataLayer: layer,
    personaKey: activePersonaKey,
    // 条目 8：`event:` 引用要查观察库的真值，而观察库不在 `PartnerDataLayer`
    // （它只有 task / records / partner 三库），由本层单独持有；不传时
    // 工具面退回「无法查、按原字节直塞」的老行为。
    obsDatabase: container.obsStoreHandle,
    sessionWindow: window,
    // 表未初始化时传 null，让装配层如实报 no-backup-port；就绪时传真端口。
    backupPort: backupPort,
    consolidationGeneratorAvailable: () =>
        container.consolidationAssembly?.generator.canGenerate ?? false,
    generationState: session.generationState,
    // T8 派活族端口：构造需要 `DshClient`，只能在这里（`lib/worker/`）建，
    // 不能放进 `lib/router/`——RW-2 的反向断言禁止那里出现引擎层引用。
    assignments: assignmentPort,
    // T11 例行任务端口：要开 `routines` 表、排系统闹钟、且要派活给 T8，
    // 三件事都在数据层与呈现层，只能在这里装配（工具层只认窄接口）。
    // `W3` 不启动调度 tick（`RoutineScheduler.ensureStarted` 属 W4）。
    routines: buildRoutinePort(
      layer,
      personaKey: activePersonaKey,
      assignments: assignmentPort,
      wakes: WakeSchedulerRoutineWakeSink(),
    ),
    // T13 日记端口：跑一轮巩固、如实回报写了哪些条目。装配用懒取闭包——
    // `container.consolidationAssembly` 是启动期异步建好的，本次装配可能早于它就绪。
    diaries: DiaryToolPortImpl(
      assembly: () => container.consolidationAssembly,
      store: layer.memoryStore,
      personaKey: activePersonaKey,
      clock: TestableClock.now,
    ),
    outreach: outreachPortForTools(), // T9 触达：复用投递管道的**同一个端口实例**（幂等窗只有一份）。取不到时工具面装 `AbsentOutreachPort`，模型得到稳定码 `no_port:T9`。
    // T10 会话族端口：五个方法要打宿主会话接口，只能在这里接；进程级单例，
    // 与伙伴会话页那个装配点用**同一个实例**（归档集合的探测与回执要一致）。
    sessions: sessionPortFromTransport(
      sharedSessionToolPort(() => container.remoteSessionPort),
      // 归档成功之后补写伙伴库的 `archived_at`（契约 `02` §2.8.4）：
      // 宿主回执里没有可信时间，来源标注只认这一列。
      onArchived: (String sessionId) =>
          PartnerSessionRegistry.shared.markArchived(
            db: layer.partnerDatabase,
            sessionId: sessionId,
          ),
    ),
    // T12 模型目录族端口：目录来自宿主 `session/modelCatalog`，
    // 同样由本层注入；未连宿主时工具如实回 `no_port:T12`。
    models: RemoteModelCatalogPort(clientProvider: () => container.remoteSessionPort?.client),
    // 工作区当日活动执行器（方案 P2-c）：同样只能在这里建——它要跑宿主脚本，
    // 而 Router 侧不碰进程。不注入时该工具恒返回 `unknown`（`no_runner`）。
    workspaceActivity: LedgerDayRunner(
      pythonExecutable: boot.ledgerPythonExecutable(),
      scriptPath: p.join(layer.filesDir, 'tools', 'ledger_day.py'),
      workspaceRoot: layer.filesDir,
    ).call,
    // 九键视图的运行时来源（契约 `02` §2.8.6，V1.1-W4）：running 与
    // waitingChildren 只有观察器知道（镜像表没有 running 列），pendingAsksCount
    // 只有审批防抖层知道。取不到就如实 null / false / 0，不现算冒充。
    sessionHostView: hostSessionObserver,
  );
  if (revision != RouterSettings.changeRevision.value) return const _LightweightAssembly.blocked('not-configured');
  if (!assembly.isReady) {
    AppLogger.instance.w(
      '轻量层装配被拒 reason=${assembly.reason}',
      tag: LogTag.router,
    );
    return _LightweightAssembly.blocked(assembly.reason ?? 'unknown');
  }
  // **池化（W4-2 §4.4）**：与完整对话页共用同一个运行器实例。
  //
  // 实参口径同时收敛：这一处补上 `inbox: ObservationSegmentInbox.instance`
  // （进程级单例，与页面同值）。收敛之后谁先建都得到同一形状的实例，
  // 复用才不会把某条链路专属的端口丢掉。
  final PartnerConversationRunner runner =
      await PartnerRunnerPool.shared.acquire(
    personaKey: activePersonaKey,
    sessionId: activeSessionId,
    build: () => PartnerConversationRunner(
    sessionFactory: assembly.buildRequired,
    // **把这份装配登记给诊断面**（契约 `04` §4.7.9）：它真的跑了一轮，
    // 所以它是「生产运行时的那一次装配」。诊断面按 `personaKey` 读登记处，
    // 不再自己另起一份只给自己看的装配。
    productionAssembly: assembly,
    assemblyEntry: AssemblyEntry.lightweight,
    personaKey: activePersonaKey,
    sessionId: activeSessionId,
    // 同一个窗口实例（不拷贝）：runner 记「发生过什么」，装配好的 digest 折它，
    // 并共用跨轮长驻的 `generationState` 单一真源（V1.3-W5b）。
    windowSession: session,
    sessionWindow: window,
    sessionHistoryStore: historyStore,
    afterEntriesPersisted: refreshHistory,
    clock: TestableClock.now,
    bridgeStore: GenerationBridgeStore(layer.partnerDatabase),
    beforeGenerationRotate: (_) =>
        container.consolidationAssembly?.beforeCollect?.call(activePersonaKey) ??
        Future<void>.value(),
    onRangeCompressed: (_, _) =>
        container.consolidationAssembly?.beforeCollect?.call(activePersonaKey) ??
        Future<void>.value(),
    openItemsReader: () async {
      if (HostAskPendingCounter.shared.value > 0 ||
          AttentionInbox.instance.length > 0) {
        return true;
      }
      return WorkerAssignmentStore(
        db: layer.partnerDatabase,
      ).hasWorkingForPersona(activePersonaKey);
    },
    // **「已说过」台账（契约 `02` §2.12.1 的复读抑制）**：数据层就绪时用同一份
    // 伙伴库构造（24 小时抑制窗、14 天留存）；台账查不查是 runner 的判据，
    // 这里只负责把它交进去。
    toldStore: PartnerToldLedgerStore(database: layer.partnerDatabase),
    // **注意力收件箱的消费端**（D45）：与完整对话页取同一个进程级单例。
    attentionInbox: AttentionInbox.instance,
    // **白话正文的写入口**（D55）：轻量层这一轮真的开口了，详情页就有话可讲。
    plainSummaryWriter: consolidation_bootstrap.writePlainSummaryForRunner,
    // **Core Memory 段必须有值**：修前 `coreMemoryIndex` 默认空串且
    // 生产侧从不传，于是 L3 经历索引在 prompt 里恒空。
    coreMemoryIndexReader: memory_reads.readCoreMemoryIndex,
    // **三层索引（契约 `04` §4.4.3）**：索引按代际冻结，所以给的是
    // 「代际 → 文本」的读取器，而不是无参版本。它为 null 时退回旧行为。
    coreMemoryIndexForGeneration: memory_reads.readCoreMemoryIndexForGeneration,
    // **L0 与 L1 的 reader 修前从来没传**（2026-11-09 修）。
    //
    // `_readL0Body` / `_readNarrative` 在 reader 为 null 时直接返回空串/空表，
    // 于是 `GenerationState.l0Body` 恒空 → Soul 段只剩一行头 → **人格提示词
    // 一个字都没进 system prompt**。
    //
    // 设备实测：加诊断日志后看到 `人格段 persona=61chars lang=false`，
    // 61 字符正是那行头的长度；而资产里「你始终说中文」这条**优先级最高**的
    // 语言条款因此从未生效，模型用英文回答中文提问。
    l0BodyReader: memory_reads.readL0BodyForRunner,
    narrativeReader: memory_reads.readNarrativeForRunner,
    // **装配期输入（`04` §4.4.6）**：修前 `PartnerTurnRequest` 只传 7 个字段，
    // 其余 8 个落构造默认空值 → `contextAppend` 恒空串，**记忆一个字都没进
    // user message**。这里注入生产端，读盘产出常驻条目 / 召回候选 / 索引 ID /
    // 已注入去重表 / 活动锚点。
    //
    // **`store` 取不到时不传**（`container.partnerDataLayer` 尚未就绪的极早期）：不传时
    // `TurnInputs.empty` 与构造默认值逐字段一致，行为退回修前但不崩。
    inputsSource: container.partnerDataLayer == null
        ? null
        : AssemblyInputsSource(
            store: container.partnerDataLayer!.memoryStore,
            personaKey: activePersonaKey,
            diffObserver: NetDiffObserver(
              store: container.partnerDataLayer!.memoryStore,
              db: container.partnerDataLayer!.partnerDatabase,
            ),
            activitySegmentReader: () => ObsStore.readLatestActivitySegment(
              container.obsStoreHandle,
              now: TestableClock.now(),
            ),
          ),
    // **观察段队列的消费端**：与完整对话页同一个进程级单例（收敛项，见上）。
      inbox: ObservationSegmentInbox.instance,
      contextAnchorResolver: PartnerContextAnchorResolver(layer: layer),
    ),
  );
  if (memory_reads.activePersonaKeyOrGlobal(layer) != activePersonaKey) {
    await PartnerRunnerPool.shared.release(
      activePersonaKey,
      activeSessionId,
      expectedRunner: runner,
    );
    return const _LightweightAssembly.blocked('partner-changed');
  }
  // **把这份 runner 记到模块级**（2026-11-16 裁定四）：收件箱触发点要用它
  // 起一轮。提交路径每次提交都重新装配一个 runner，唤醒路径则命中这份缓存
  // 不再重跑装配（S-9）；两处读的都是「最近一次可用的那个」。
  if (revision != RouterSettings.changeRevision.value) {
    await PartnerRunnerPool.shared.release(activePersonaKey, activeSessionId, expectedRunner:runner);
    return const _LightweightAssembly.blocked('not-configured');
  }
  _activeRunner = runner;
  _activeRunnerPersonaKey = activePersonaKey;
  return _LightweightAssembly.ready(runner);
}

/// 无条件刷新主对话通知器与域事件总线（绝不因外部触达表面缺失而被跳过）。
void _notifyMainConversationUpdated({
  required String personaKey,
  required String sessionId,
  required String source,
}) {
  lightweightTurnCompletedNotifier.value += 1;
  PartnerDomainEventBus.shared.emit(
    PartnerConversationUpdatedEvent(
      sessionId: sessionId,
      personaKey: personaKey,
      source: source,
      occurredAt: TestableClock.now(),
    ),
  );
}
Future<ExternalDeliveryRoute> _deliverExternalMessage({
  required String text,
  List<String> emotions = const <String>[],
  required bool streamed,
  required MethodChannelPresentBridge? bridge,
  bool screenLockedOrOff = false,
  bool forceOverlayIfAvailable = false,
  bool hasPendingProposal = false,
  ExternalBubbleCategory? bubbleCategory,
}) => deliverExternalMessage(
  text: text,
  emotions: emotions,
  streamed: streamed,
  bridge: bridge,
  screenLockedOrOff: screenLockedOrOff,
  forceOverlayIfAvailable: forceOverlayIfAvailable,
  hasPendingProposal: hasPendingProposal,
  bubbleCategory: bubbleCategory,
);

/// 原生轻量层提交的入口与实现。
Future<void> handleLightweightSubmit(String text) async {
  _lightweightBusy = true;
  try {
    await handleLightweightSubmitInner(text);
  } finally {
    _lightweightBusy = false;
  }
}
Future<void> handleLightweightSubmitInner(String text) async {
  final persona = _currentLightweightPersona;
  final input = InputRef.capture(
    persona: persona,
    scope: PartnerSessionIds.mainConversationFor(persona),
    localTime: TestableClock.now(),
  );
  final MethodChannelPresentBridge? bridge = boot.presentBridge;
  await safeSetComposerPhaseStatus(bridge, kStatusConnectingPhrase);
  final PartnerConversationRunner? runner = await _ensureLightweightRunner(
    forceRetry: true,
  );
  if (runner == null) {
    await safeSetComposerPhaseStatus(bridge, null);
    final String? reason = _lastLightweightBlockedReason;
    if (reason != null) {
      await _deliverExternalMessage(
        text: reason == 'not-configured'
            ? '还没配置模型。去 App 里的「设置与我的」填一下端点、模型和密钥。'
            : '我还不能说话（$reason）。',
        streamed: false,
        bridge: bridge,
        forceOverlayIfAvailable: true,
      );
    }
    return;
  }
  final StatusPhraseDebouncer phaseDebouncer = StatusPhraseDebouncer(
    onEmit: (String? phrase) {
      unawaited(safeSetComposerPhaseStatus(bridge, phrase));
    },
    clock: TestableClock.now,
  );
  void syncPhase() {
    phaseDebouncer.push(runner.phaseStatusNotifier.value);
  }
  bool streamed = false;
  if (bridge != null && bridge.composerExpanded) {
    runner.onStreamDelta = (String prefix) {
      final InlineEmotionEncoding partial = InlineEmotionEncoder.encode(
        prefix,
        pack: AppRuntimeContainer.instance.presenceCoordinator?.pack,
      );
      if (partial.text.isEmpty) return;
      streamed = true;
      unawaited(
        bridge
            .composerStreamDelta(partial.text, emotions: partial.emotions)
            .catchError((Object _) {}),
      );
    };
  } else {
    runner.onStreamDelta = null;
  }
  runner.phaseStatusNotifier.addListener(syncPhase);
  PartnerReply reply;
  try {
    reply = await PartnerRunnerPool.shared.send(
      runner,
      PartnerUtterance(
        text: text,
        at: input.localTime,
        inputRef: input,
        handleExternalReachabilityExternally: true,
      ),
    );
  } finally {
    runner.phaseStatusNotifier.removeListener(syncPhase);
    phaseDebouncer.clear();
    phaseDebouncer.dispose();
    runner.onStreamDelta = null;
    await safeSetComposerPhaseStatus(bridge, null);
    AppRuntimeContainer.instance.presenceCoordinator?.onTurnCompleted();
  }
  AppLogger.instance.i(
    '轻量层回复 ok=${reply.ok} code=${reply.errorCode ?? 'none'} '
    '${reply.writeBackLogFields}',
    tag: LogTag.router,
  );
  final String mainSessionId = PartnerSessionIds.mainConversationFor(
    runner.personaKey,
  );
  // 铁律：主对话历史刷新与域事件广播必须在任何外部表面投递之前无条件执行，
  // 绝不因原生悬浮窗返回 no-surface 丢弃主对话更新。
  _notifyMainConversationUpdated(
    personaKey: runner.personaKey,
    sessionId: mainSessionId,
    source: 'lightweight_submit',
  );
  await syncLightweightConfirmSummary(
    AppRuntimeContainer.instance.partnerDataLayer,
    personaKey: runner.personaKey,
    sessionId: mainSessionId,
    fallbackProposalIds: reply.proposalIds,
  );
  if (reply.superseded || reply.absorbed || reply.cancelled) {
    return;
  }
  final InlineEmotionEncoding inline = InlineEmotionEncoder.encode(
    reply.text,
    pack: AppRuntimeContainer.instance.presenceCoordinator?.pack,
  );
  if (inline.textFallbackIds.isNotEmpty || inline.droppedIds.isNotEmpty) {
    AppLogger.instance.d(
      '行内表情降级 glyphs=${inline.emotions.length} '
      'labels=${inline.textFallbackIds.join(",")} '
      'dropped=${inline.droppedIds.join(",")}',
      tag: LogTag.ui,
    );
  }
  if (!reply.ok && inline.text.trim().isEmpty && reply.proposalIds.isEmpty) {
    await _deliverExternalMessage(
      text: '这次请求没有完成，请检查模型配置或网络后再试。',
      streamed: streamed,
      bridge: bridge,
      forceOverlayIfAvailable: bridge?.composerExpanded ?? false,
    );
  } else if (inline.text.trim().isNotEmpty) {
    await _deliverExternalMessage(
      text: inline.text,
      emotions: inline.emotions,
      hasPendingProposal: reply.proposalIds.isNotEmpty,
      streamed: streamed,
      bridge: bridge,
      forceOverlayIfAvailable: bridge?.composerExpanded ?? false,
    );
    dispatchEmotionIds(inline.markerIds);
  } else if (reply.proposalIds.isNotEmpty) {
    await _deliverExternalMessage(
      text: '有一项请求需要你在对话里确认。',
      hasPendingProposal: true,
      streamed: streamed,
      bridge: bridge,
      forceOverlayIfAvailable: bridge?.composerExpanded ?? false,
    );
  }
}

/// 收件箱唤醒的轻量层起轮实现。
Future<void> wakeFromInboxLightweight() async {
  final PartnerConversationRunner? runner = await _ensureLightweightRunner();
  if (runner == null) {
    return;
  }
  if (_lightweightBusy || runner.busySnapshot.isUserTurnBusy) return;
  _lightweightBusy = true;
  final MethodChannelPresentBridge? bridge = boot.presentBridge;
  final StatusPhraseDebouncer phaseDebouncer = StatusPhraseDebouncer(
    onEmit: (String? phrase) {
      unawaited(safeSetComposerPhaseStatus(bridge, phrase));
    },
    clock: TestableClock.now,
  );
  final pending = AttentionInbox.instance.pendingItems;
  if (pending.isNotEmpty) {
    phaseDebouncer.push(agentEventPhrase(pending.first));
  }
  void syncPhase() {
    phaseDebouncer.push(runner.phaseStatusNotifier.value);
  }
  runner.phaseStatusNotifier.addListener(syncPhase);
  PartnerReply reply;
  try {
    reply = await runner.send(
      PartnerUtterance.system(
        at: TestableClock.now(),
        handleExternalReachabilityExternally: true,
      ),
    );
  } finally {
    _lightweightBusy = false;
    runner.phaseStatusNotifier.removeListener(syncPhase);
    phaseDebouncer.clear();
    phaseDebouncer.dispose();
    await safeSetComposerPhaseStatus(bridge, null);
    AppRuntimeContainer.instance.presenceCoordinator?.onTurnCompleted();
  }
  AppLogger.instance.i(
    '收件箱起轮（轻量层）回复 ok=${reply.ok} code=${reply.errorCode ?? 'none'} '
    'chars=${reply.text.trim().length} silent=${reply.silent} '
    'hidden=${reply.hiddenReply} cancelled=${reply.cancelled}',
    tag: LogTag.router,
  );
  if (!reply.ok || reply.cancelled) return;
  final String mainSessionId = PartnerSessionIds.mainConversationFor(
    runner.personaKey,
  );
  // 铁律：只要有落库回复或新提案，无论外部悬浮窗是否存在或是否走 hiddenReply，
  // 先无条件刷新主对话通知器与域事件总线。
  if (!reply.silent || reply.proposalIds.isNotEmpty) {
    _notifyMainConversationUpdated(
      personaKey: runner.personaKey,
      sessionId: mainSessionId,
      source: 'inbox_wake',
    );
    await syncLightweightConfirmSummary(
      AppRuntimeContainer.instance.partnerDataLayer,
      personaKey: runner.personaKey,
      sessionId: mainSessionId,
      fallbackProposalIds: reply.proposalIds,
    );
  }
  if (await handleCareInboxReply(reply, bridge)) {
    return;
  }
  if (reply.hiddenReply) return;
  final String body = reply.text.trim();
  if (!reply.silent && body.isNotEmpty) {
    final InlineEmotionEncoding inline = InlineEmotionEncoder.encode(
      reply.text,
      pack: AppRuntimeContainer.instance.presenceCoordinator?.pack,
    );
    if (await consumeReminderReply(reply, inline)) return;
    await _deliverExternalMessage(
      text: inline.text,
      emotions: inline.emotions,
      hasPendingProposal: reply.proposalIds.isNotEmpty,
      bubbleCategory: externalBubbleCategoryFor(reply),
      streamed: false,
      bridge: bridge,
    );
    dispatchEmotionIds(inline.markerIds);
  } else if (!reply.silent && reply.proposalIds.isNotEmpty) {
    await _deliverExternalMessage(
      text: '有一项请求需要你在对话里确认。',
      hasPendingProposal: true,
      streamed: false,
      bridge: bridge,
    );
  }
}

/// 源码级测试逐字钉着这两个旧名字；公开函数承载真体，这里只保留最小别名。
Future<PartnerConversationRunner?> _ensureLightweightRunner({
  bool forceRetry = false,
}) => ensureLightweightRunner(forceRetry: forceRetry);
Future<_LightweightAssembly> _assembleLightweightRunner() =>
    assembleLightweightRunner();

/// 把收件箱起轮触发点交给轻量层（进程级一条链，后装配者负责起轮）。
///
/// **两个调用者**：宿主连上后的启动注意力链，与对话页 dispose
/// （页面关掉后链不能还指向已经卸载的页面）。
///
/// 判忙口径只有一条：轻量层正在跑一轮。修前这里还带着 `activeRunner == null`——
/// 那等于「还没跑过一轮就永远叫不醒」，正好把 S-9 的懒装配堵死在门外：
/// 触发点自己不会来，懒装配也就永远没机会发生。
///
/// [onWake] 由 main.dart 注入：进程级触发点只认这一条链，唤醒实现见 wakeFromInboxLightweight。
void ensureLightweightAttentionTurnTrigger({
  required Future<void> Function() onWake,
}) {
  AttentionTurnTrigger.ensureStarted(
    inbox: AttentionInbox.instance,
    isBusy: () async => _lightweightBusy,
    hasUrgentObservation: () => ObservationSegmentInbox.instance.hasUrgent,
    personaKeyOf: () => _activeRunnerPersonaKey,
    onWake: onWake,
  );
}
