/// 注意力供给链（W5-1 第 3 笔 3c 从 `lib/main.dart` 下沉）。
///
/// 这里只承载「把收件箱里的条目喂给谁」的装配与两个派生状态：
/// 承诺补投、报告回收、沉默兜底、起轮触发。真正的判据仍在各自领域文件里，
/// 本文件不复制判据，也不反向依赖入口文件。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient, AgentProjections;

import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/partner_data_layer.dart';
import '../../data/session_history_store.dart';
import '../../data/partner_steward_prefs_store.dart';
import '../../worker/mission_board/mission_ack_store.dart';
import '../../present/partner_notification_center.dart';
import '../../present/report_inbox_feed.dart';
import '../../present/report_source_label.dart';
import '../../present/steward_turn_gate.dart';
import '../../present/steward_undelivered_ledger.dart';
import '../../present/speak_deadline_watch.dart';
import '../../remote/host_link.dart' show HostLinkState;
import '../../remote/remote_session_port.dart' show RemoteSessionPort;
import '../../router/attention_inbox.dart';
import '../../router/event_batch.dart' show AttentionKind, ReportSettlement;
import '../../data/db/token_usage_store.dart';
import '../../data/partner_progress_cadence_store.dart';
import '../../router/metered_model_client.dart';
import '../../router/process_model_client.dart';
import '../../router/speak_promise_ledger.dart'
    show SpeakPromise, SpeakPromiseLedger;
import '../../worker/host_kit_sync.dart';
import '../../worker/host_ask_debounce.dart' show HostAskPendingCounter;
import '../../worker/host_session_observer.dart' show HostSessionObserver;
import '../../worker/report_ingest.dart';
import '../../worker/report_traffic_budget.dart';
import '../../worker/startup_reconcile.dart';
import '../../worker/work_delivery_bridge.dart';
import '../../worker/work_delivery_material_reader.dart';
import '../../worker/work_delivery_support.dart';
import '../../worker/work_follow_up_cycle.dart';
import '../../worker/work_follow_up_outreach.dart';
import '../../worker/work_legacy_linkage.dart';
import 'app_runtime_container.dart';
import 'lightweight_runner.dart' as lightweight_runner;
import 'steward/steward_decision.dart';
import 'steward/steward_gate.dart';
import 'steward/steward_settings.dart';
import 'memory_reads.dart' as memory_reads;
import 'prefs_watchers.dart' as prefs_watchers;

part 'attention_idle_watch.dart';

/// 空闲预过滤接线句柄（真身见同库 attention_idle_watch.dart 中的 [IdleCheckWatch]）。
///
/// 句柄与停止回调成对：装配点建好后交给这里持有，停机时由
/// [stopIdleCheckWatch] 一并摘掉，不复制第二份运行状态。
IdleCheckWatch? _idleCheckWatch;
void Function()? _idleCheckStopper;
StreamSubscription<WorklineUpdatedEvent>? _overdueResetSub;

IdleCheckWatch? get idleCheckWatch => _idleCheckWatch;
set idleCheckWatch(IdleCheckWatch? value) => _idleCheckWatch = value;

/// 由装配点注入「停下真身」的回调；句柄与回调成对，不复制第二份运行状态。
void registerIdleCheckStopper(void Function() stopper) =>
    _idleCheckStopper = stopper;

void stopIdleCheckWatch() {
  _idleCheckWatch = null;
  final void Function()? stopper = _idleCheckStopper;
  _idleCheckStopper = null;
  stopper?.call();
}

bool get idleCheckWatchAttached => _idleCheckWatch != null;

WorkFollowUpCycle? _productionWorkFollowUpCycle;
PartnerDatabase? _productionWorkFollowUpDb;
WorkDeliveryBridge? _productionWorkFollowUpBridge;

/// Installs the process-level delivery bridge once per live partner database.
/// Every later event still rechecks the active connection and verified source.
void ensureProductionWorkDeliveryBridge(
  PartnerDataLayer layer, {
  DshClient? Function()? currentClient,
  DateTime Function()? clock,
}) {
  final DateTime Function() now = clock ?? DateTime.now;
  final installed = workDeliveryBridgeOf(layer.partnerDatabase);
  if (installed != null) {
    unawaited(installed.processPending().catchError((Object _) {}));
    ensureProductionWorkFollowUpCycle(layer, clock: now);
    return;
  }
  final container = AppRuntimeContainer.instance;
  final identity = container.assignmentWorkIdentity;
  DshClient? liveClient() =>
      currentClient?.call() ?? container.remoteSessionPort?.client;
  WorkDeliveryBridge.install(
    database: layer.partnerDatabase,
    support: WorkDeliverySupport(
      filesDir: layer.filesDir,
      recordsDatabase: () => layer.recordsDatabase,
      remoteFiles: DshAuthorizedSessionFileReader(clientOf: liveClient),
    ),
    identity: identity,
    current: () =>
        container.remoteSessionPort?.isHostConnected == true ||
        identity.current() != null,
    clock: now,
  );
  ensureProductionWorkFollowUpCycle(layer, clock: now);
}

/// Installs one independent follow-up cycle for the current bridge. It never
/// sends from memory: every tick reopens verified work from durable bindings.
void ensureProductionWorkFollowUpCycle(
  PartnerDataLayer layer, {
  DateTime Function()? clock,
}) {
  final PartnerDatabase database = layer.partnerDatabase;
  final WorkDeliveryBridge? bridge = workDeliveryBridgeOf(database);
  if (bridge == null) return;
  final WorkFollowUpCycle? existing = _productionWorkFollowUpCycle;
  if (existing != null &&
      existing.isRunning &&
      identical(_productionWorkFollowUpDb, database) &&
      identical(_productionWorkFollowUpBridge, bridge)) {
    return;
  }
  stopProductionWorkFollowUpCycle();
  final DateTime Function() now = clock ?? DateTime.now;
  final OutreachOwnerDisplayPort display = OutreachOwnerDisplayPort(
    database: database,
    clock: now,
  );
  final WorkFollowUpCycle cycle = WorkFollowUpCycle(
    clock: now,
    tick: (DateTime at) => bridge.runFollowUpTick(now: at, display: display),
    onReport: (WorkFollowUpCycleReport report) {
      if (report.actions == 0 && report.failed == 0) return;
      AppLogger.instance.d(
        '主动跟进周期 works=${report.works} actions=${report.actions} '
        'confirmed=${report.confirmed} unknown=${report.unknown} '
        'rejected=${report.rejected} failed=${report.failed}',
        tag: LogTag.worker,
      );
    },
  );
  _productionWorkFollowUpCycle = cycle;
  _productionWorkFollowUpDb = database;
  _productionWorkFollowUpBridge = bridge;
  cycle.start();
}

void stopProductionWorkFollowUpCycle() {
  _productionWorkFollowUpCycle?.stop();
  _productionWorkFollowUpCycle = null;
  _productionWorkFollowUpDb = null;
  _productionWorkFollowUpBridge = null;
}

bool get productionWorkFollowUpCycleRunning =>
    _productionWorkFollowUpCycle?.isRunning ?? false;

/// 从盘上重读管家接管的两个开关，推给进程级判据。
///
/// 启动时读一次、设置页改完再读一次，**不轮询**：这两个开关只有设置页能改。
/// 读失败保持出厂口径（汇总开、静止 5 分钟），不因为偏好文件坏掉就停止汇报。
Future<void> refreshStewardSettings(StewardGate gate) async {
  try {
    final PartnerStewardPrefsStore store = PartnerStewardPrefsStore();
    final bool? summarize = await store.readSummarizeHostTasks();
    final int? minutes = await store.readSilenceMinutes();
    gate.applySettings(
      StewardSettings(
        summarizeHostTasks:
            summarize ?? StewardSettings.defaults.summarizeHostTasks,
        silenceWindow: Duration(
          minutes: minutes ?? kPartnerStewardSilenceDefaultMinutes,
        ),
      ),
    );
  } catch (error) {
    AppLogger.instance.w(
      '管家开关读取失败，按出厂口径运行 ${AppLogger.summarizeError(error)}',
      tag: LogTag.router,
    );
  }
}

StreamSubscription<MissionAckUpdatedEvent>? _stewardSignalSub;

/// 把「电脑桌面有人在说话 / 有人在叫停」接到管家判据上。
///
/// 信号来自宿主实时推送的水位线确认（`missionAcks`）：桌面发出消息时带
/// `followup`，点停止时带 `stop`，来源都是 `desktopSync`。手机自己发出的
/// 消息不算「人工在场」——那本来就是伙伴在代发。
///
/// **只订阅一次**：重连会重复调用装配函数，重复订阅会让同一个信号被记两遍。
void bindStewardSignals(StewardGate gate) {
  if (_stewardSignalSub != null) return;
  _stewardSignalSub = PartnerDomainEventBus.shared
      .on<MissionAckUpdatedEvent>()
      .listen((MissionAckUpdatedEvent event) {
        final String sessionId = event.rootSessionId.trim();
        if (sessionId.isEmpty) return;
        // 只认电脑桌面来的信号：手机自己发的消息本来就是伙伴在代发，不算在场。
        // 来源与动作都走既有的规范解析，不在本文件另造一份字符串对照表。
        if (MissionAckOrigin.parseOrDefault(event.origin) !=
            MissionAckOrigin.desktopSync) {
          return;
        }
        final MissionAckAction action = MissionAckAction.parseOrDefault(
          event.action,
        );
        if (action == MissionAckAction.followup) {
          gate.noteHumanMessage(sessionId);
        } else if (action == MissionAckAction.stop) {
          gate.noteHumanAborted(sessionId);
        } else if (action == MissionAckAction.approve) {
          gate.noteApprovalAnswered(sessionId);
        }
      });
}

/// 摘掉管家信号订阅（停机用）。
void stopStewardSignals() {
  unawaited(_stewardSignalSub?.cancel() ?? Future<void>.value());
  _stewardSignalSub = null;
}

/// 沉默上限的构建期覆盖：生产 15 分钟，`--dart-define` 可覆盖用于取证。
const int kSilenceSecondsOverride = int.fromEnvironment(
  'PARTNER_SILENCE_SECONDS',
);

/// 覆盖值 <= 0 时回默认；越界留 WARN 并回默认，不把配错混进建连兜底。
Duration get silenceLimitFromEnvironment {
  if (kSilenceSecondsOverride <= 0) return kDefaultSilenceLimit;
  final Duration value = Duration(seconds: kSilenceSecondsOverride);
  if (value < kMinSilenceLimit || value > kMaxSilenceLimit) {
    AppLogger.instance.w(
      '沉默上限越界，兜底未按覆盖值启动 '
      'seconds=$kSilenceSecondsOverride 允许区间=300–3600',
      tag: LogTag.router,
    );
    return kDefaultSilenceLimit;
  }
  return value;
}

/// 把收件箱起轮触发点交给轻量层，[onWake] 由入口注入（真身 3d 才搬）。
void ensureLightweightAttentionTurnTrigger({
  required Future<void> Function() onWake,
}) => lightweight_runner.ensureLightweightAttentionTurnTrigger(onWake: onWake);

/// 断开时 activeHostId 可能来自配置，必须同时核对持有连接的客户端。
String? activeReportHost(RemoteSessionPort? port, DshClient? client) =>
    port != null &&
        client != null &&
        port.state == HostLinkState.connected &&
        identical(port.client, client)
    ? port.activeHostId
    : null;

/// 宿主连上后启动四条注意力供给链。
/// [onWake] 只用于起轮那条链（按回调注入，避免反向 import 入口文件）；
/// [turnGate] 必须由装配点传进来：`resetShared()` 后重建的链同样要带上闸门。
void startAttentionFeeds(
  DshClient client,
  PartnerDataLayer layer, {
  required Future<void> Function() onWake,
  DshClient? Function()? currentClient,
  bool resetExisting = false,
  StewardTurnGate? turnGate,
}) {
  if (resetExisting) {
    ReportInboxFeed.resetShared();
  }
  DshClient? resolveClient() {
    if (currentClient != null) return currentClient();
    return AppRuntimeContainer.instance.remoteSessionPort?.client ?? client;
  }

  ensureProductionWorkDeliveryBridge(layer, currentClient: resolveClient);

  // 管家接管的进程级判据入口：收件箱回收链与空闲核查共用同一份在场表，
  // 两处各建一份会出现「收件箱说人在场、看板说已接管」的自相矛盾。
  final StewardGate steward = StewardGate.ensure();
  unawaited(refreshStewardSettings(steward));
  bindStewardSignals(steward);

  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
  );
  // **人格之间共享同一份流量预算**：预算按「一拍」计，不按人格计。各造一份
  // 会让实际开销变成「人格数 × 每拍上限」，同时加 4 秒窗防止相邻拍互相清零。
  final ReportTrafficBudget sharedBudget = ReportTrafficBudget(
    minTickWindow: const Duration(seconds: 4),
  );
  // A 态没投出去的报告只记 `(hostId, sessionId)` 的未投递区间，转 C 态后
  // 按区间从库补读重算富摘要——**一条都不压内存队列**（修前那份队列重连即丢）。
  // 一份账本全人格共用：会话 id 全局唯一，按人格各建一份只会重复读同一个键。
  final Map<String, StewardUndeliveredReplay> replays =
      <String, StewardUndeliveredReplay>{};
  // 每人格一条回收链：回收游标按人格分份，共用一个桶会互相越过。
  // 电脑端用户自开会话（非伙伴派发）不进伙伴收件箱、不唤醒大模型（双轨通知裁定二）。
  int feedIndex = 0;
  final LegacyWorkLinkage? legacyWorkLinkage = LegacyWorkLinkage.forLayer(
    layer,
    identity: AppRuntimeContainer.instance.assignmentWorkIdentity,
    clock: DateTime.now,
  );
  for (final String feedPersonaKey in layer.personaKeys) {
    final ReportIngest ingest = ReportIngest(
      store: store,
      hostIdOf: () => activeReportHost(
        AppRuntimeContainer.instance.remoteSessionPort,
        resolveClient(),
      ),
      generationOf: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.generation,
      lookup: DshStartupSessionLookup.dynamic(
        resolveClient,
        directory: () =>
            AppRuntimeContainer.instance.remoteSessionPort?.sessionDirectory,
      ),
      personaKey: feedPersonaKey,
      // 只处理本链人格的行：不过滤时每条链都扫全部人格的会话（N 倍流量）。
      personaScope: feedPersonaKey,
      // 闸门与过滤同批放开（方案 2134 A2）：电脑自开会话不再被物理挡在门外。
      // 两处行过滤都由这一个开关控制（提前返回与逐会话探测），一起打开；
      // 探测面仍由下面两条边界按住：静置一小时以上的会话不探、首扫只翻一页。
      includeUnmanagedSessions: true,
      unmanagedIdleCutoff: const Duration(hours: 1),
      unmanagedInitialMaxPages: 1,
      budget: sharedBudget,
      label: 'attention#${feedIndex++}',
      legacyWorkLinkage: legacyWorkLinkage,
      onAutoCompleteLinkedTask: (taskId, assignmentId) =>
          completeLegacyUnboundLinkedTask(
            layer.taskDatabase,
            taskId,
            sourceId: assignmentId,
            at: DateTime.now(),
          ),
    );
    final StewardUndeliveredReplay undelivered = replays.putIfAbsent(
      feedPersonaKey,
      () => StewardUndeliveredReplay.forProduction(
        db: layer.partnerDatabase,
        gate: steward,
        inbox: AttentionInbox.instance,
        turnGate: turnGate,
        personaKey: feedPersonaKey,
        ledger: StewardUndeliveredLedger(),
        hostIdOf: () =>
            AppRuntimeContainer.instance.remoteSessionPort?.activeHostId ?? '',
      ),
    );
    ReportInboxFeed.ensureStarted(
      personaKey: feedPersonaKey,
      inbox: AttentionInbox.instance,
      dataScope: ReportInboxFeed.dataScopeOf(layer.partnerDatabase),
      ownershipOf: (IngestResult result) =>
          ReportIngest.resolveOwnership(store, result),
      staleUnmanagedCutoff: const Duration(hours: 2),
      // 非派发会话的投递前过滤：这一刻该走哪个出口由管家判据说了算。
      // 终态先把这一轮排进待静默集合，人工在场时先压着，静止满窗再放。
      stewardGate: (String sessionId, {required bool terminal}) {
        if (terminal) steward.noteTurnSettled(sessionId);
        return steward.decide(
          sessionId: sessionId,
          eventClass: terminal
              ? StewardEventClass.terminal
              : StewardEventClass.progress,
        );
      },
      undelivered: undelivered,
      turnGate: turnGate,
      drain: () async {
        if (resolveClient() == null) return const <IngestResult>[];
        return ingest.drainForDelivery();
      },
      drainSessions: (Set<String> sessionIds) async {
        if (resolveClient() == null) return const <IngestResult>[];
        return ingest.drainForDelivery(targetSessionIds: sessionIds);
      },
      reportStateOf: (String assignmentId) async {
        final WorkerAssignmentRow? row = await store.findById(assignmentId);
        return row?.latestReportState;
      },
      sourceLabelOf: reportSourceLabelFrom(layer.partnerDatabase),
      // 摘要类调用同样计账（P2 闭集里的 `context_summary`）：装饰器只旁听
      // 用量，取不到通道或没有库时原样返回，重连摘要照旧按原路降级。
      modelClientOf: () => meterProcessClient(
        ensure: () => ProcessModelClient.ensure(
          RouterSettings(secrets: KeystoreSecretStore()),
        ),
        store: TokenUsageStore(layer.partnerDatabase),
        caller: TokenUsageCaller.contextSummary,
      ),
      onReconnectWindowAsync: () async {
        final DshClient? live = resolveClient();
        if (live == null) return;
        await flushPendingProgressNudgeMinutes(live);
      },
    );
  }
  ensureProductionSpeakDeadlineWatch(layer);
  ensureLightweightAttentionTurnTrigger(onWake: onWake);
}

/// 旧精简目录只能提示“可能在等子任务”。只读目标投影，不激活会话，不刷新全库。
Future<bool> _hasLiveChild(DshClient client, String id) async {
  final projection = await client.projections(id);
  final children = projection?.subagentCatalog;
  if (children == null || children.isEmpty) return false;
  if (children.any((entry) => entry.running == true)) return true;
  // 老协议没有 running；至多补读最近一条未标态子任务的计时投影。
  final unknown = children.where((entry) => entry.running == null).lastOrNull;
  if (unknown == null) return false;
  final timing = (await client.projections(unknown.id))?.subagentTiming;
  return timing?.activeSince != null;
}

/// 生产唯一的 [SpeakDeadlineWatch] 装配入口（`attention_feeds` 与对话页桥共用）。
///
/// 统一收口：`blocked / waiting-human` 与未决提问停表、远程宿主离线停表、
/// 宿主实测 `running || waitingChildren` 保活校验以及工作线变更自动清表。
SpeakDeadlineWatch ensureProductionSpeakDeadlineWatch(
  PartnerDataLayer layer, {
  AttentionInbox? inbox,
}) {
  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
  );
  final HostSessionMirrorStore mirrors = HostSessionMirrorStore(
    db: layer.partnerDatabase,
  );
  Future<List<ActiveAssignmentSnapshot>> readActiveAssignments() async {
    final String personaKey = memory_reads.activePersonaKeyOrGlobal(layer);
    final List<WorkerAssignmentRow> rows = await store.listForPersona(
      personaKey,
      includeArchived: false,
    );
    final HostSessionObserver? observer =
        prefs_watchers.hostSessionObserverInstance;
    final List<ActiveAssignmentSnapshot> out = <ActiveAssignmentSnapshot>[];
    for (final WorkerAssignmentRow row in rows) {
      if (row.activity != 'working' || row.stopState != 'running') continue;
      if (row.archivedAt != null || row.dispatchFailureCode != null) continue;
      if (row.latestReportState == 'completed' ||
          row.latestReportState == 'failed') {
        continue;
      }
      final String sessionId = row.sessionId.trim();
      final String? successor = row.handedOffToSessionId?.trim();
      // 已迁移的行会同时把两个字段改成新会话，只跳过仍指向旧会话的行。
      if (successor != null && successor.isNotEmpty && successor != sessionId) {
        continue;
      }
      final bool remote = row.kind == 'remote';
      final work = remote ? observer?.activeWorkOf(sessionId) : null;
      final port = remote
          ? AppRuntimeContainer.instance.remoteSessionPort
          : null;
      final generation = port?.generation;
      final verify =
          remote &&
          work == null &&
          (observer?.needsChildCheck(sessionId) ?? false);
      DateTime? childVerifiedAt;
      bool currentBinding() =>
          personaKey == memory_reads.activePersonaKeyOrGlobal(layer) &&
          (!remote ||
              (identical(
                    port,
                    AppRuntimeContainer.instance.remoteSessionPort,
                  ) &&
                  port?.generation == generation &&
                  identical(
                    observer,
                    prefs_watchers.hostSessionObserverInstance,
                  ) &&
                  HostAskPendingCounter.shared.valueOf(sessionId) == 0));
      final bool hasOpenAsk =
          row.latestReportState == 'waiting-human' ||
          row.latestReportState == 'blocked' ||
          (remote && HostAskPendingCounter.shared.valueOf(sessionId) > 0) ||
          (await store.openAsks(row.id)).isNotEmpty;
      // 计时锚点严格取真实汇报落库时刻；没有汇报才是任务创建时刻。
      // **不回落 updated_at**：它是行写入时刻，任何状态变更都会前移，用它计时
      // 等于把「宿主动了一下」当成「汇报过了」，档位永远升不上去。
      final bool hasReported =
          row.latestReportAt != null && row.latestReportAt!.trim().isNotEmpty;
      final DateTime baseline =
          DateTime.tryParse(row.latestReportAt ?? '') ??
          DateTime.tryParse(row.createdAt) ??
          DateTime.now();
      HostSessionReportRow? report;
      if (sessionId.isNotEmpty) {
        try {
          report = await mirrors.latestReportForSession(sessionId);
        } catch (error) {
          AppLogger.instance.w(
            '读取工作线最新报告失败 type=${error.runtimeType}',
            tag: LogTag.router,
          );
        }
        if (report != null && report.personaKey != personaKey) report = null;
      }
      final String progressSignature = assignmentProgressSignature(
        state: row.latestReportState,
        summary: report?.summary ?? row.latestReportSummary,
        planJson: report?.planJson,
        blocker: report?.blocker,
        proofJson: report?.proofJson ?? row.proofJson,
        workpadJson: row.workpadJson,
      );
      out.add(
        ActiveAssignmentSnapshot(
          id: row.id,
          kind: row.kind,
          title: row.title,
          baselineAt: baseline,
          progressSignature: progressSignature,
          waitingUser: hasOpenAsk,
          sessionId: sessionId.isEmpty ? null : sessionId,
          hasReported: hasReported,
          runningConfirmed: !remote || work != null,
          verifyWaitingChild: !verify
              ? null
              : () async {
                  if (!currentBinding()) return false;
                  final client = port?.client;
                  if (client == null ||
                      !await _hasLiveChild(client, sessionId)) {
                    return false;
                  }
                  childVerifiedAt = observer?.lastSyncedAt;
                  return childVerifiedAt != null && currentBinding();
                },
          stillActive: () =>
              currentBinding() &&
              (!remote ||
                  observer?.activeWorkOf(sessionId) != null ||
                  (childVerifiedAt != null &&
                      observer?.lastSyncedAt == childVerifiedAt &&
                      observer?.needsChildCheck(sessionId) == true)),
          runningSubagentCount: work?.runningSubagents ?? 0,
          waitingChildren: work?.waitingChildren ?? verify,
        ),
      );
    }
    return out;
  }

  final SpeakDeadlineWatch watch = SpeakDeadlineWatch.ensureStarted(
    inbox: inbox ?? AttentionInbox.instance,
    personaKey: memory_reads.activePersonaKeyOrGlobal(layer),
    personaKeyReader: () => memory_reads.activePersonaKeyOrGlobal(layer),
    // 同一份在途快照已包含所有停表条件，避免每拍读两遍库。
    activeAssignmentsReader: readActiveAssignments,
    isRemoteHostOnline: () {
      final port = AppRuntimeContainer.instance.remoteSessionPort;
      if (port == null) return false;
      return port.state == HostLinkState.connected;
    },
    // 周期跟随的轻推档位每拍现读：与宿主读同一个偏好键，两边阈值才同步缩放。
    progressNudgeMinutesReader: () =>
        PartnerProgressCadenceStore().readProgressNudgeMinutes(),
    lastSpokeAt: () => lastSpokenAtFromHistory(
      PartnerSessionHistoryStore(layer.partnerDatabase),
      sessionId: memory_reads.activeMainConversationId(layer),
    ),
    silenceLimit: silenceLimitFromEnvironment,
    promises: ensureProductionSpeakPromiseLedger(
      database: layer.partnerDatabase,
      personaKey: memory_reads.activePersonaKeyOrGlobal(layer),
      personaKeyReader: () => memory_reads.activePersonaKeyOrGlobal(layer),
    ),
    silenceLimitReader: silenceLimitReaderFromPrefs(
      fallback: () => silenceLimitFromEnvironment,
    ),
  );
  _overdueResetSub?.cancel();
  _overdueResetSub = PartnerDomainEventBus.shared
      .on<WorklineUpdatedEvent>()
      .listen((WorklineUpdatedEvent _) {
        unawaited(watch.refreshPendingAssignments());
      });
  return watch;
}

/// 把「到点未兑现」的承诺投进收件箱（锁屏卡 `wake:` 动作的落点）。
///
/// 入队只负责唤醒，不销账。只有伙伴产生可见回复后，`onSettled` 才把承诺标记为
/// 已交付；历史保存、静默或拒收都不算送到。失败时释放去重键，由看门狗按退避
/// 重新领取，因此锁屏动作与定时轮询不会重复入队，也不会因进程退出漏投。
Future<void> offerDuePromises(
  String action, {
  SpeakPromiseLedger? promises,
  AttentionInbox? inbox,
  DateTime Function()? clock,
}) async {
  try {
    final SpeakPromiseLedger ledger = promises ?? SpeakPromiseLedger.instance;
    final AttentionInbox targetInbox = inbox ?? AttentionInbox.instance;
    final DateTime Function() now = clock ?? DateTime.now;
    final SpeakDeadlineWatch? shared = SpeakDeadlineWatch.shared;
    if (shared != null &&
        identical(shared.promises, ledger) &&
        identical(shared.inbox, targetInbox)) {
      final int offered = await shared.offerDuePromisesNow();
      AppLogger.instance.i(
        '锁屏动作补投承诺 action=$action offered=$offered',
        tag: LogTag.router,
      );
      return;
    }
    final List<SpeakPromise> due = await ledger.due(now());
    int offered = 0;
    if (due.isNotEmpty) {
      // 与看门狗同一策略：一次只补投最早的一条，其余留在账本等下一轮，
      // 不把多条承诺塞进同一轮，也不额外制造模型请求。
      final SpeakPromise promise = due.first;
      final String? owner = promise.personaKey.trim().isEmpty
          ? (ledger.personaKey.isEmpty ? null : ledger.personaKey)
          : promise.personaKey.trim();
      final bool accepted = targetInbox.offer(
        promiseAttentionItem(
          promise: promise,
          arrivedAt: now(),
          personaKey: owner,
          onSettled: (ReportSettlement outcome) async {
            if (outcome == ReportSettlement.expressed) {
              await ledger.markKept(promise.id, at: now(), personaKey: owner);
              return;
            }
            targetInbox.forget(promiseAttentionId(promise), personaKey: owner);
          },
        ),
      );
      if (accepted) offered = 1;
    }
    AppLogger.instance.i(
      '锁屏动作补投承诺 action=$action offered=$offered due=${due.length}',
      tag: LogTag.router,
    );
  } catch (error) {
    AppLogger.instance.w(
      '锁屏动作补投承诺失败 type=${error.runtimeType}',
      tag: LogTag.router,
    );
  }
}
