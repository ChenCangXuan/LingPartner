/// 双端统一根事项聚合器与看板直操动作门面（契约 `02`、`08` §8.19、`09`）。
///
/// 职责拆分（均位于 `lib/worker/mission_board/`）：
/// - `mission_board_models.dart`：`SessionRuntimeMetric`、`RootMissionItem`、`MissionBoardSnapshot`、`MissionActionResult`（由本文件 `export`）；
/// - `mission_board_metrics.dart`：提问去重、报告折叠、运行时指标推算与活动态/进度文案归一化；
/// - `mission_board_lineage.dart`：2.5 层联邦树血缘与换壳等价类索引；
/// - `mission_board_snapshot_builder.dart`：看板快照聚合、上板筛选与分桶排序；
/// - `mission_board_actions.dart`：确认验收、打回修改、隐藏切换、级联停止与直接结项动作。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart'
    show
        DshCarrierRefusedException,
        DshClient,
        DshHttpException,
        DshRemoteException,
        PromptMode;

import '../core/work/work_types.dart' show Mutation, MutationStatus, WorkKey;
import '../core/partner/companion_profile.dart';
import '../core/partner/persona_keys.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_data_layer.dart';
import '../remote/host_ask_bridge.dart' show HostAskEntry;
import '../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../router/conversation_runner.dart' show PartnerConversationRunner;
import '../router/session_registry.dart' show PartnerSessionIds;
import '../router/tools/domain_ports.dart' show AssignmentPort;
import '../router/tools/session_tools.dart' show HostSessionViewSource;
import '../ui/partner/partner_context_anchor.dart' show PartnerContextAnchor;
import 'assignment_assembly.dart' show buildAssignmentPort;
import 'assignment_request_claim.dart';
import 'bound_action_dispatcher.dart';
import 'assignment_work_binding.dart'
    show
        AssignmentWorkBinding,
        AssignmentWorkBindingRecovery,
        AssignmentWorkIdentityPort;
import 'delivery_selector.dart' show DeliveryPlacement;
import 'dsh_execution_port.dart' show DshExecutionPort;
import 'dsh_session_port.dart' show DshWorkerSessionPort;
import 'execution_port.dart';
import 'mission_board/linked_work_snapshot.dart';
import 'mission_board/mission_ack_sync.dart';
import 'mission_board/mission_board_actions.dart';
import 'mission_board/mission_board_metrics.dart';
import 'mission_board/mission_board_models.dart';
import 'mission_board/mission_board_snapshot_builder.dart';
import 'stopped_unreported_tracker.dart';
import 'work_delivery_material_reader.dart';
import 'work_delivery_support.dart';
import 'work_coordination_proof.dart';
import 'work_legacy_linkage.dart';
import 'work_query.dart';
import 'work_runtime.dart' show WorkCoordination, WorkRuntimeCoordination;

export 'mission_board/linked_work_snapshot.dart'
    show VerifiedWorkView, VerifiedWorkViewState;
export 'mission_board/mission_ack_sync.dart';
export 'mission_board/mission_board_models.dart';

part 'mission_board_aggregator_grant.dart';
part 'mission_board_aggregator_legacy.dart';

/// 双端根事项聚合与看板直操引擎。
class MissionBoardAggregator {
  MissionBoardAggregator({
    this.partnerDb,
    this.taskDb,
    this.workView,
    this.asyncWorkView,
    this.workBinding,
    WorkerAssignmentStore? assignmentStore,
    HostSessionMirrorStore? mirrorStore,
    AssignmentPort? Function()? assignmentPortOf,
    Future<void> Function(String sessionId, String text)? sendRemotePrompt,
    Future<void> Function(
      String sessionId,
      String text, {
      required String requestId,
    })?
    sendFastTrackPrompt,
    bool Function() Function(String? host)? bindPromptSource,
    Future<void> Function(String sessionId)? cancelRemoteSession,
    List<HostAskEntry> Function()? pendingAsksProvider,
    Map<String, SessionRuntimeMetric> Function()? sessionMetricsProvider,
    StoppedUnreportedRecord? Function(String sessionId)?
    stoppedUnreportedLookup,
    bool? Function(String sessionId)? sessionRunningProbe,
    this.execution,
    MissionControlSyncCoordinator? ackCoordinator,
    String Function()? activePersonaKey,
    String Function()? activeConversationSessionId,
    DateTime Function()? clock,
    LegacyWorkLinkage? legacyWorkLinkage,
    BoundActionDispatcher? boundDispatcher,
  }) : _clock = clock ?? DateTime.now,
       _hostRunningProbe = sessionRunningProbe,
       _assignmentStore =
           assignmentStore ??
           (partnerDb != null
               ? WorkerAssignmentStore(db: partnerDb, clock: clock)
               : null),
       _mirrorStore =
           mirrorStore ??
           (partnerDb != null
               ? HostSessionMirrorStore(db: partnerDb, clock: clock)
               : null),
       _pendingAsksProvider =
           pendingAsksProvider ?? _defaultPendingAsksProvider,
       _runtimeMetricsProvider = sessionMetricsProvider,
       _activePersonaKey =
           activePersonaKey ?? (() => PartnerPersonaKeys.dafeiyu),
       _conversationSessionIdProvider = activeConversationSessionId {
    _snapshotBuilder = MissionBoardSnapshotBuilder(
      clock: _clock,
      ackCoordinator: ackCoordinator,
      stoppedUnreportedLookup: stoppedUnreportedLookup,
    );
    final LegacyWorkLinkage? effectiveLegacyLinkage =
        legacyWorkLinkage ??
        (partnerDb != null &&
                taskDb != null &&
                (workView != null || asyncWorkView != null)
            ? LegacyWorkLinkage(
                partnerDatabase: partnerDb!,
                taskDatabase: taskDb!,
                resolveView: asyncWorkView,
                currentGrant: workView,
                clock: _clock,
              )
            : null);
    _actions = MissionBoardActions(
      partnerDb: partnerDb,
      taskDb: taskDb,
      clock: _clock,
      assignmentStore: _assignmentStore,
      mirrorStore: _mirrorStore,
      resolveAssignmentPort: assignmentPortOf,
      remotePromptSender: sendRemotePrompt,
      fastTrackPromptSender: sendFastTrackPrompt,
      bindPromptSource: bindPromptSource,
      remoteSessionCanceler: cancelRemoteSession,
      activePersonaKey: _activePersonaKey,
      completeLinkedTask: completeLinkedTask,
      recordActionReceipt: recordActionReceipt,
      execution: execution,
      ackCoordinator: ackCoordinator,
      legacyWorkLinkage: effectiveLegacyLinkage,
      pendingAsksProvider: _pendingAsksProvider,
      boundDispatcher:
          boundDispatcher ??
          (partnerDb == null ? null : BoundActionDispatcher(partnerDb!)),
    );
  }

  /// 基于运行态 [PartnerDataLayer] 构造生产可用聚合器（供看板、待处理中心与详情页复用）。
  factory MissionBoardAggregator.forLayer(
    PartnerDataLayer layer, {
    VerifiedWorkView? Function()? workView,
    AssignmentWorkIdentityPort? workIdentity,
    DshClient? Function()? clientOf,
    String? Function()? activeHostIdProvider,
    HostSessionViewSource? hostSessionView,
    bool? Function(String sessionId)? sessionRunningProbe,
    List<HostAskEntry> Function()? pendingAsksProvider,
    Map<String, SessionRuntimeMetric> Function()? sessionMetricsProvider,
    StoppedUnreportedRecord? Function(String sessionId)?
    stoppedUnreportedLookup,
    DateTime Function()? clock,
  }) {
    String resolvePersona() =>
        CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        layer.personaKeys.first;

    final delivery = workIdentity == null
        ? null
        : WorkDeliverySupport(
            filesDir: layer.filesDir,
            recordsDatabase: () => layer.recordsDatabase,
            remoteFiles: DshAuthorizedSessionFileReader(
              clientOf: () => clientOf?.call(),
            ),
          );
    final binding = workIdentity == null
        ? null
        : AssignmentWorkBinding(
            database: layer.partnerDatabase,
            identity: workIdentity,
            current: () => workIdentity.current() != null,
            clock: clock ?? DateTime.now,
            taskDatabase: layer.taskDatabase,
            delivery: delivery,
          );
    final legacyWorkLinkage = LegacyWorkLinkage.forLayer(
      layer,
      binding: binding,
      clock: clock ?? DateTime.now,
    );

    AssignmentPort? resolvePort() => buildAssignmentPort(
      layer,
      clientProvider: clientOf,
      personaKey: resolvePersona(),
      workIdentity: workIdentity,
      activeHostIdProvider: activeHostIdProvider,
      hostSessionView: hostSessionView,
    );

    return MissionBoardAggregator(
      partnerDb: layer.partnerDatabase,
      workView: workView == null
          ? null
          : () {
              final scope = workView();
              if (scope == null ||
                  CompanionProfileStore.resolveActiveKey(layer.personaKeys) !=
                      scope.scope.persona) {
                return null;
              }
              return scope;
            },
      asyncWorkView: binding == null
          ? null
          : () => binding.resolveView(persona: resolvePersona()),
      taskDb: layer.taskDatabase,
      assignmentPortOf: resolvePort,
      bindPromptSource: (expected) {
        final client = clientOf?.call();
        final host = activeHostIdProvider?.call()?.trim();
        return () =>
            client != null &&
            identical(client, clientOf?.call()) &&
            host == activeHostIdProvider?.call()?.trim() &&
            (expected == null || expected == host);
      },
      sendFastTrackPrompt:
          (String sessionId, String text, {required String requestId}) async {
            final DshClient? client = clientOf?.call();
            if (client == null) {
              throw const MissionSubmissionNotStarted();
            }
            final host = activeHostIdProvider?.call()?.trim();
            final persona = resolvePersona();
            bool current() =>
                identical(client, clientOf?.call()) &&
                host == activeHostIdProvider?.call()?.trim() &&
                persona == resolvePersona();
            try {
              await client.prompt(
                sessionId,
                text,
                requestId: requestId,
                mode: PromptMode.queue,
              );
            } on DshRemoteException {
              rethrow;
            } on DshHttpException {
              rethrow;
            } on DshCarrierRefusedException {
              rethrow;
            } catch (_) {
              throw const UnconfirmedSubmission();
            }
            if (!current()) throw const UnconfirmedSubmission();
            final DeliveryPlacement placement;
            try {
              placement = (await DshWorkerSessionPort.fromClient(
                client,
              ).inspectPlacement(sessionId, requestId)).placement;
            } catch (_) {
              throw const UnconfirmedSubmission();
            }
            if (!current() ||
                placement == DeliveryPlacement.unknown ||
                placement == DeliveryPlacement.absent) {
              throw const UnconfirmedSubmission();
            }
          },
      cancelRemoteSession: (String sessionId) async {
        final DshClient? client = clientOf?.call();
        if (client == null) {
          throw StateError('电脑端当前未连接，暂时无法发送停止指令');
        }
        await client.cancel(sessionId);
      },
      pendingAsksProvider: pendingAsksProvider,
      sessionMetricsProvider: sessionMetricsProvider,
      stoppedUnreportedLookup:
          stoppedUnreportedLookup ?? StoppedUnreportedRegistry.shared.lookup,
      sessionRunningProbe: sessionRunningProbe ?? hostSessionView?.runningOf,
      execution: clientOf == null
          ? null
          : DshExecutionPort.dynamicClient(clientOf),
      activePersonaKey: resolvePersona,
      workBinding: binding,
      clock: clock,
      legacyWorkLinkage: legacyWorkLinkage,
    );
  }

  /// 桌面自开会话自动上板条件 ③：运行时长下限（90 秒）。
  static const Duration kAutoBoardMinRuntime = kMissionAutoBoardMinRuntime;

  /// 桌面自开会话自动上板条件 ③：工具/步骤数下限（4 步）。
  static const int kAutoBoardMinSteps = kMissionAutoBoardMinSteps;

  final PartnerDatabase? partnerDb;
  final VerifiedWorkView? Function()? workView;
  final Future<VerifiedWorkViewResolution> Function()? asyncWorkView;
  final AssignmentWorkBinding? workBinding;
  final TaskDatabase? taskDb;
  final DateTime Function() _clock;
  WorkQuery? _lastWorkQuery;

  /// Work-page query resolved by the latest snapshot load.
  ///
  /// The cockpit keeps legacy approvals and deliveries on the aggregator while
  /// reading work rows through this query. It is cleared when no current grant
  /// exists, so a revoked view cannot reuse the previous query.
  WorkQuery? get lastWorkQuery => _lastWorkQuery;

  /// Bind or move explicit open ownership items through the authenticated
  /// assignment binding. Without a current verified grant this fails closed.
  Future<Mutation> bindWorkOwner(
    WorkKey key, {
    required String actionId,
    required String leadId,
    required int expectedOwnerGeneration,
    required int acceptedRev,
    required int expectedRecordVersion,
    Iterable<String> itemRefs = const <String>[],
  }) async {
    final binding = workBinding;
    if (binding == null) {
      return const Mutation(MutationStatus.denied, 0, reason: 'revoked');
    }
    final resolved = await binding.runtimeFor(persona: key.scope.persona);
    if (resolved == null || resolved.runtime.scope != key.scope) {
      return const Mutation(MutationStatus.denied, 0, reason: 'revoked');
    }
    return resolved.bindOwner(
      key,
      actionId: actionId,
      leadId: leadId,
      expectedOwnerGeneration: expectedOwnerGeneration,
      acceptedRev: acceptedRev,
      expectedRecordVersion: expectedRecordVersion,
      itemRefs: itemRefs,
    );
  }

  /// Opens the durable coordination port for one work revision from the same
  /// authenticated assignment binding used by work ownership. No port is
  /// returned when the binding, proven account link or live work state cannot
  /// be proven.
  Future<WorkCoordination?> coordinationForWork(
    WorkKey key, {
    required int revision,
    required int recordVersion,
  }) async {
    final binding = workBinding;
    final database = partnerDb;
    if (binding == null || database == null) return null;
    final resolved = await binding.runtimeFor(persona: key.scope.persona);
    if (resolved == null || resolved.runtime.scope != key.scope) return null;
    final link = resolved.runtime.provenLink;
    if (link == null) return null;
    return resolved.runtime.coordinationFor(
      key,
      expectedRevision: revision,
      expectedRecordVersion: recordVersion,
      trusted: DurableCoordinationSource(database: database, link: link),
    );
  }

  /// 宿主实时活跃态查询口（`runningOf` 原值）；不注入即不做权威对账。
  final bool? Function(String sessionId)? _hostRunningProbe;
  final WorkerAssignmentStore? _assignmentStore;
  final HostSessionMirrorStore? _mirrorStore;
  final List<HostAskEntry> Function() _pendingAsksProvider;
  final Map<String, SessionRuntimeMetric> Function()? _runtimeMetricsProvider;
  final ExecutionPort? execution;
  final String Function() _activePersonaKey;

  /// 撤销窗口跨越伙伴切换时，旧看板动作不可作用到新伙伴。
  String get activePersonaKey => _activePersonaKey();
  final String Function()? _conversationSessionIdProvider;

  late final MissionBoardSnapshotBuilder _snapshotBuilder;
  late final MissionBoardActions _actions;

  static List<HostAskEntry> _defaultPendingAsksProvider() =>
      HostAskCoordination.instance.currentEntries;

  /// 进入任务详情页后同步推进已读水位线（优先委托聚合器，缺省直写进程级协调器）。
  static Future<void> markMissionViewed(
    RootMissionItem mission, {
    MissionBoardAggregator? aggregator,
  }) async {
    if (aggregator != null) {
      await aggregator.markMissionRead(mission);
      return;
    }
    final String key =
        (mission.canonicalTargetSessionId?.trim().isNotEmpty == true)
        ? mission.canonicalTargetSessionId!.trim()
        : ((mission.rootSessionId?.trim().isNotEmpty == true)
              ? mission.rootSessionId!.trim()
              : mission.id);
    if (key.isEmpty) return;
    await MissionControlSyncCoordinator.shared.applyAck(
      MissionAck(
        rootSessionId: key,
        uptoReportSeq: mission.latestReportSeq,
        action: MissionAckAction.read,
        origin: MissionAckOrigin.cockpit,
        at: DateTime.now(),
        assignmentId: mission.assignmentId,
        missionTitle: mission.title,
      ),
    );
  }

  /// 读取数据库与实时提问队列，产出最新 [MissionBoardSnapshot]。
  Future<MissionBoardSnapshot> loadSnapshot({
    String? personaKey,
    bool includeArchived = false,
  }) => _loadSnapshot(
    personaKey: personaKey,
    includeArchived: includeArchived,
    includeWork: true,
  );

  /// Loads legacy approvals, deliveries and running sessions without projecting
  /// work rows. The cockpit reads those rows from [lastWorkQuery] instead.
  Future<MissionBoardSnapshot> loadSnapshotWithoutWork({
    String? personaKey,
    bool includeArchived = false,
  }) => _loadSnapshot(
    personaKey: personaKey,
    includeArchived: includeArchived,
    includeWork: false,
  );

  Future<MissionBoardSnapshot> _loadSnapshot({
    required String? personaKey,
    required bool includeArchived,
    required bool includeWork,
  }) async {
    _lastWorkQuery = null;
    final current = workView;
    if (current != null) {
      final grant = current();
      if (grant == null) return MissionBoardSnapshot.empty;
      VerifiedWorkView currentGrant() {
        final latest = current();
        if (latest == null || latest.scope != grant.scope) {
          return VerifiedWorkView(
            grant.scope,
            grant.source,
            sessions: const {},
            assignments: const {},
            labels: const {},
            canRead: (_) => false,
            stillAuthorized: () => false,
          );
        }
        return latest;
      }

      if (!identical(currentGrant(), grant) ||
          (grant.stillAuthorized?.call() ?? true) == false) {
        return MissionBoardSnapshot.empty;
      }
      return _loadResolvedGrant(
        grant,
        personaKey: personaKey,
        includeArchived: includeArchived,
        current: currentGrant,
        includeWork: includeWork,
      );
    }
    var hiddenAssignments = const <String>{};
    if (asyncWorkView != null) {
      final resolution = await asyncWorkView!();
      hiddenAssignments = resolution.hiddenAssignments;
      final grant = resolution.grant;
      if (grant != null) {
        if ((grant.stillAuthorized?.call() ?? true) == false) {
          return MissionBoardSnapshot.empty;
        }
        return _loadResolvedGrant(
          grant,
          personaKey: personaKey,
          includeArchived: includeArchived,
          current: () =>
              identical(resolution.grant, grant) &&
                  (grant.stillAuthorized?.call() ?? true)
              ? grant
              : null,
          includeWork: includeWork,
        );
      }
    }
    return _loadLegacySnapshot(
      personaKey: personaKey,
      includeArchived: includeArchived,
      hiddenAssignments: hiddenAssignments,
      localOnly: asyncWorkView != null,
    );
  }

  /// 纯函数聚合入口：无 IO、无全局依赖，供生产与单测共用。
  ///
  /// [sessionRunningProbe] 覆盖装配时注入的宿主实时活跃态查询口，供单测按例
  /// 指定观测结果；不传则沿用构造期注入的那一份。
  MissionBoardSnapshot aggregate({
    required List<WorkerAssignmentRow> assignments,
    required List<HostSessionMirrorRow> mirrors,
    required List<HostSessionReportRow> reports,
    required List<HostAskEntry> pendingAsks,
    Map<String, List<WorkerAskRow>> openWorkerAsksByAssignment =
        const <String, List<WorkerAskRow>>{},
    Map<String, SessionRuntimeMetric> sessionMetrics =
        const <String, SessionRuntimeMetric>{},
    bool? Function(String sessionId)? sessionRunningProbe,
    DateTime? now,
  }) => _snapshotBuilder.aggregate(
    assignments: assignments,
    mirrors: mirrors,
    reports: reports,
    pendingAsks: pendingAsks,
    openWorkerAsksByAssignment: openWorkerAsksByAssignment,
    sessionMetrics: sessionMetrics,
    sessionRunningProbe: sessionRunningProbe ?? _hostRunningProbe,
    now: now,
  );

  // ---------------------------------------------------------------------------
  // 统一看板直操动作（确认完成 / 打回修改 / 隐藏切换 / 停止 / 结项）
  // ---------------------------------------------------------------------------

  /// 确认验收通过：置 `approved`、若绑定 `linkedTaskId` 联动勾销清单任务、并写零 Token 回执。
  Future<MissionActionResult> approveMission(RootMissionItem item) =>
      _actions.approveMission(item);

  /// 0 秒快车道直发电脑端修改意见或下一步指令（解析最新换壳根，带 `dshp:remote-user:<uuid>`）。
  Future<MissionActionResult> sendFastTrackInstruction(
    RootMissionItem item,
    String instruction, {
    bool isRetry = false,
  }) => _actions.sendFastTrackInstruction(item, instruction, isRetry: isRetry);

  /// 兼容旧调用点：等价委托至 [sendFastTrackInstruction]。
  Future<MissionActionResult> reworkMission(
    RootMissionItem item,
    String feedback,
  ) => _actions.reworkMission(item, feedback);

  /// 出错卡「我知道了」：推进水位线忽略当前报错并下板。
  Future<MissionActionResult> acknowledgeFailedMission(RootMissionItem item) =>
      _actions.acknowledgeFailedMission(item);

  /// 出错卡「重试」：直发快车道重试指令并翻回运行态。
  Future<MissionActionResult> retryFailedMission(RootMissionItem item) =>
      _actions.retryFailedMission(item);

  /// 单卡标为已读（推进 `MissionAck` 水位线）。
  Future<bool> markMissionRead(
    RootMissionItem item, {
    MissionAckOrigin origin = MissionAckOrigin.cockpit,
  }) => _actions.markMissionRead(item, origin: origin);

  /// 段尾「全部已读」（批量推进 `MissionAck` 水位线）。
  Future<int> markAllRead(
    List<RootMissionItem> items, {
    MissionAckOrigin origin = MissionAckOrigin.cockpit,
  }) => _actions.markAllRead(items, origin: origin);

  /// 切换单条根事项是否在掌控主看板隐藏（`muted_on_board`）。
  Future<bool> setMutedOnBoard(RootMissionItem item, bool muted) =>
      _actions.setMutedOnBoard(item, muted);

  /// 停止运行中的根事项（先并发停全部活跃子会话 → 再停根会话 → 标记根与子镜像
  /// `human_abort` 级联停止整棵项目树），并写零 Token 回执。
  Future<MissionActionResult> stopMission(RootMissionItem item) =>
      _actions.stopMission(item);

  /// 在掌控看板上直接标记事项已完成并结项下板。
  Future<MissionActionResult> markMissionCompleted(RootMissionItem item) =>
      _actions.markMissionCompleted(item);

  /// 联动勾销关联清单任务并广播 [LinkedTaskApprovedEvent]（供验收通过与轻任务自动完结共用）。
  static Future<bool> completeLinkedTask(
    TaskDatabase taskDb,
    String taskId, {
    required String sourceId,
    DateTime? at,
    LegacyWorkLinkage? legacyWorkLinkage,
    String? persona,
  }) async {
    if (legacyWorkLinkage != null) {
      final guarded = await legacyWorkLinkage.completeLinkedTaskIfBound(
        assignmentId: sourceId,
        taskId: taskId,
        persona: persona ?? '',
        at: at,
      );
      if (guarded != null) return guarded.linkedTaskUpdated;
    }
    return completeLegacyUnboundLinkedTask(
      taskDb,
      taskId,
      sourceId: sourceId,
      at: at,
    );
  }

  /// 记录一条零 Token 界面直操静默状态回执（仅写入 `<partner_senses>` 静默感知缓冲并通知刷新，
  /// 绝不冒充 `role: 'user'` 写入主对话 `session_history`，绝不触发模型调用）。
  Future<bool> recordActionReceipt({
    required String summary,
    PartnerContextAnchor? anchor,
    Map<String, Object?>? extraMeta,
  }) async {
    final PartnerDatabase? db = partnerDb;
    if (db == null) return false;
    final String persona = _activePersonaKey();
    final String sessionId =
        _conversationSessionIdProvider?.call() ??
        PartnerSessionIds.mainConversationFor(persona);
    return PartnerConversationRunner.recordUiActionReceiptToHistory(
      db: db,
      personaKey: persona,
      sessionId: sessionId,
      summary: summary,
      contextAnchor: anchor,
      extraMeta: extraMeta,
      at: _clock(),
    );
  }
}
