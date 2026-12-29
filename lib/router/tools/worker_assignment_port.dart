/// T8 派活端口的真实实现门面（契约 `02` §2.2.2B T8、§2.7–§2.13；RW-5 Router 侧收口）。
///
/// 职责拆分（均位于 `lib/router/tools/assignment/`）：
/// - `assignment_host_resolver.dart`：宿主解析、宿主配套包三态核对与模型/档位钉住探针；
/// - `assignment_create_flow.dart`：`createAssignment`、本地/远程分发与异步触发；
/// - `assignment_request_flow.dart`：`sendAssignmentRequest`、终态原地重开/回滚与判活；
/// - `assignment_lifecycle_actions.dart`：`stopAssignment`、`stopAllAssignments`、`reviewAssignment`、`archiveAssignment`；
/// - `assignment_query_service.dart`：`listAssignments`、`inspectAssignment` 与记录视图转换。
library;

import 'dart:async';

import '../../core/partner/persona_keys.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../remote/host_link.dart';
import '../../worker/bound_action_dispatcher.dart';
import '../../worker/assignment_service.dart';
import '../../worker/assignment_work_binding.dart'
    show AssignmentWorkBindingResult;
import '../../worker/execution_port.dart';
import '../../worker/local/agent_types.dart' as agent;
import '../../worker/model_selection_port.dart';
import '../../worker/partner_workspace_store.dart';
import '../../worker/work_legacy_linkage.dart';
import '../input_ref.dart';
import 'assignment/assignment_create_flow.dart';
import 'assignment/assignment_host_resolver.dart';
import 'assignment/assignment_lifecycle_actions.dart';
import 'assignment/assignment_query_service.dart';
import 'assignment/assignment_request_flow.dart';
import 'domain_ports.dart';
import 'host_kit_probe.dart';

export 'assignment/assignment_create_flow.dart' show LocalReportWakeSink;

/// 声明了模型但钉不住时的稳定码（配置缺失/不可读，不假装已应用）。
const String kModelNotPinned = 'model-not-pinned';

/// 伙伴投递的 `requestId` 前缀（与桌面端 `concurrency_guard.mjs::PARTNER_MARKER` 对齐）。
const String kPartnerRpcPrefix = 'dshp:partner:';

/// T8 派活端口的真实实现。
class WorkerAssignmentPort implements AssignmentPort, InputBoundAssignmentPort {
  WorkerAssignmentPort({
    required this.store,
    required this.service,
    required this.sessions,
    required this.clock,
    String? trustedDispatcherSessionId,
    this.remoteAvailable = true,
    this.remoteAvailableProvider,
    this.activeHostIdProvider,
    this.workspaceId = 'default',
    Duration? staleThreshold,
    this.modelPinProbe,
    this.onLocalTerminalReport,
    this.hostKitProbe,
    this.modelResolverProvider,
    HostSessionMirrorStore? mirrorStore,
    this.remoteStateChanges,
    this.remoteStateChangesProvider,
    this.abortSignals,
    this.execution,
    this.sessionRunningProbe,
    this.localExecutorAliveOf,
    this.queuePendingInstruction,
    this.boundDispatcher,
    this.nativeSourceOf,
    this.onLinkedTaskApproved,
    this.onCancelOverdueTimers,
    PartnerWorkspaceStore? workspaceStore,
    this.onAssignmentCreated,
    this.legacyWorkLinkage,
  }) : _staleThreshold = _clampStaleThreshold(staleThreshold),
       _injectedMirrorStore = mirrorStore,
       _injectedWorkspaceStore = workspaceStore {
    _hostResolver = AssignmentHostResolver(
      store: store,
      workspaceStoreOf: () => this.workspaceStore,
      isRemoteAvailableOf: () => _isRemoteAvailable,
      activeHostIdProvider: activeHostIdProvider,
      hostKitProbe: hostKitProbe,
      modelPinProbe: modelPinProbe,
    );
    _createFlow = AssignmentCreateFlow(
      store: store,
      service: service,
      clock: clock,
      hostResolver: _hostResolver,
      personaKeyOf: () => personaKey,
      trustedDispatcherSessionId: trustedDispatcherSessionId,
      modelNotPinnedCode: kModelNotPinned,
      onLocalTerminalReport: onLocalTerminalReport,
      modelResolverProvider: modelResolverProvider,
      onAssignmentCreated: onAssignmentCreated,
    );
    _requestFlow = AssignmentRequestFlow(
      store: store,
      service: service,
      sessions: sessions,
      clock: clock,
      isRemoteAvailableOf: () => _isRemoteAvailable,
      createFlow: _createFlow,
      rpcPrefix: kPartnerRpcPrefix,
      personaKeyOf: () => personaKey,
      sessionRunningProbe: sessionRunningProbe,
      localExecutorAliveOf: localExecutorAliveOf,
      queuePendingInstruction: queuePendingInstruction,
      boundDispatcher: boundDispatcher,
      nativeSourceOf: nativeSourceOf,
    );
    _lifecycleActions = AssignmentLifecycleActions(
      store: store,
      sessions: sessions,
      clock: clock,
      mirrorStoreOf: () => this.mirrorStore,
      personaKeyOf: () => personaKey,
      sendAssignmentRequest: sendAssignmentRequest,
      abortSignals: abortSignals,
      execution: execution,
      localExecutorAliveOf: localExecutorAliveOf,
      onLinkedTaskApproved: onLinkedTaskApproved,
      onCancelOverdueTimers: onCancelOverdueTimers,
      legacyWorkLinkage: legacyWorkLinkage,
    );
    _queryService = AssignmentQueryService(
      store: store,
      clock: clock,
      mirrorStoreOf: () => this.mirrorStore,
      personaKeyOf: () => personaKey,
      staleThresholdOf: () => _staleThreshold,
    );
  }

  final WorkerAssignmentStore store;
  final AssignmentService service;

  /// wire 端口（`DshWorkerSessionPort` 或测试假实现）。
  final WorkerSessionPort sessions;

  final DateTime Function() clock;

  /// 远程宿主链路当前是否可达（`client != null`）。为 false 时 `kind=local` 仍照常执行，
  /// `kind=remote` 诚实报 `host-unreachable`。
  final bool remoteAvailable;

  /// 实时读取远程宿主是否可用（避免装配时宿主尚未建连而永久锁死为不可达）。
  final bool Function()? remoteAvailableProvider;

  /// 实时读取当前活跃连接的宿主 id（未指定工作区时如实记下实际落到的宿主）。
  final String? Function()? activeHostIdProvider;

  bool get _isRemoteAvailable =>
      remoteAvailableProvider?.call() ?? remoteAvailable;

  /// 历史保留字段：仅用于兼容既有装配调用，不再参与工作区寻址判断。
  final String workspaceId;

  /// 测试注入用：判断这个模型 id 是否真的能钉住；为空时读真实路由配置。
  final Future<bool> Function(String modelId)? modelPinProbe;

  /// 手机本地 Worker 终态/异常报告唤醒入口（生产由 `ReportInboxFeed.deliverLocalReport` 注入）。
  final LocalReportWakeSink? onLocalTerminalReport;

  /// 宿主配套包三态探针（契约 `00` §0.4、`06` §6.2.9 归口段）。为空时放行。
  final HostKitProbePort? hostKitProbe;

  /// 远程模型目录实时反查器：派活指定 `model` 时同步校验模型是否存在，避免静默降级硬跑。
  final ModelSelectionResolver? Function()? modelResolverProvider;
  final Future<AssignmentWorkBindingResult> Function({
    required String assignmentId,
    required InputRef inputRef,
    required String requestId,
  })?
  onAssignmentCreated;

  /// 本地执行中止表（测试注入点；生产靠 `PhoneWorkerRuntime.current` 兜底）。
  final Map<String, agent.AbortSignal>? abortSignals;
  final ExecutionPort? execution;

  /// 远端链路状态流。
  final Stream<HostLinkState>? remoteStateChanges;

  /// 实时读取远端链路状态流（宿主配置重建后自动切到新端口的流）。
  final Stream<HostLinkState>? Function()? remoteStateChangesProvider;

  /// 实时判活探针：目标会话此刻是否在跑。
  final bool? Function(String sessionId)? sessionRunningProbe;

  /// 本机工作线的进程内判活口（测试注入点；生产靠 `PhoneWorkerRuntime.current`
  /// 的 `hasExecutor` 兜底）。为空即「查不到执行器」——本机线按没在跑处理。
  final bool Function(String assignmentId)? localExecutorAliveOf;

  /// 没投出去的消息暂存口（生产靠 `PhoneWorkerRuntime.queuePendingInstruction`）。
  final void Function(String assignmentId, String text)?
  queuePendingInstruction;
  final BoundActionDispatcher? boundDispatcher;
  final String Function()? nativeSourceOf;

  /// 验收通过（`review_assignment(approve)`）且行带 `linkedTaskId` 时的联动钩子。
  final Future<bool> Function(String taskId, String assignmentId)?
  onLinkedTaskApproved;

  /// 已绑定统一工作时的授权核对与清单回执服务。
  final LegacyWorkLinkage? legacyWorkLinkage;

  /// 清空全部待触发超时唤醒定时器的钩子（`stop_all_assignments` 与全部任务结案时调用）。
  final void Function()? onCancelOverdueTimers;

  HostSessionMirrorStore? _injectedMirrorStore;

  /// 宿主会话镜像只读仓储（查镜像与血缘用）。
  HostSessionMirrorStore get mirrorStore =>
      _injectedMirrorStore ??= HostSessionMirrorStore(db: store.db);

  PartnerWorkspaceStore? _injectedWorkspaceStore;

  /// 工作区登记表（只读）：解析「区 id / 区名 / 磁盘路径」三种说法都要用它。
  PartnerWorkspaceStore get workspaceStore =>
      _injectedWorkspaceStore ??= PartnerWorkspaceStore(db: store.db);

  /// 本端口只服务单 persona（装配时由调用方给定）。多 persona 时每 persona 一个实例。
  String personaKey = PartnerPersonaKeys.dafeiyu;

  // ---------------------------------------------------------------------------
  // stale 阈值（契约 `02` §2.4.6）
  // ---------------------------------------------------------------------------

  /// 默认 30 分钟（契约 `02` §2.4.6）。
  static const Duration kDefaultStaleThreshold = Duration(minutes: 30);

  /// 可配下界 5 分钟。
  static const Duration kMinStaleThreshold = Duration(minutes: 5);

  /// 可配上界 120 分钟。
  static const Duration kMaxStaleThreshold = Duration(minutes: 120);

  Duration _staleThreshold;

  /// 当前 stale 阈值。
  Duration get staleThreshold => _staleThreshold;

  /// 设 stale 阈值。超出 [kMinStaleThreshold]–[kMaxStaleThreshold] 一律夹到边界。
  set staleThreshold(Duration value) {
    _staleThreshold = _clampStaleThreshold(value);
  }

  static Duration _clampStaleThreshold(Duration? value) {
    final Duration raw = value ?? kDefaultStaleThreshold;
    if (raw < kMinStaleThreshold) return kMinStaleThreshold;
    if (raw > kMaxStaleThreshold) return kMaxStaleThreshold;
    return raw;
  }

  late final AssignmentHostResolver _hostResolver;
  late final AssignmentCreateFlow _createFlow;
  late final AssignmentRequestFlow _requestFlow;
  late final AssignmentLifecycleActions _lifecycleActions;
  late final AssignmentQueryService _queryService;

  // ---------------------------------------------------------------------------
  // AssignmentPort 实现（委托至协作者）
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord> createAssignment({
    required String title,
    required String description,
    String? instructions,
    String? kind,
    String? model,
    String? effort,
    String? continuityKey,
    String? workspace,
    String? host,
    String? linkedTaskId,
    DateTime? now,
    int? maxRounds,
    String? noteId,
  }) => _createFlow.createAssignment(
    title: title,
    description: description,
    instructions: instructions,
    kind: kind,
    model: model,
    effort: effort,
    continuityKey: continuityKey,
    workspace: workspace,
    host: host,
    linkedTaskId: linkedTaskId,
    now: now,
    maxRounds: maxRounds,
    noteId: noteId,
  );

  @override
  Future<DomainRecord> createAssignmentWithInput({
    required String title,
    required String description,
    required InputRef? inputRef,
    String? instructions,
    String? kind,
    String? model,
    String? effort,
    String? continuityKey,
    String? workspace,
    String? host,
    String? linkedTaskId,
    DateTime? now,
    int? maxRounds,
    String? noteId,
  }) => _createFlow.createAssignment(
    title: title,
    description: description,
    inputRef: inputRef,
    instructions: instructions,
    kind: kind,
    model: model,
    effort: effort,
    continuityKey: continuityKey,
    workspace: workspace,
    host: host,
    linkedTaskId: linkedTaskId,
    now: now,
    maxRounds: maxRounds,
    noteId: noteId,
  );

  @override
  Future<DomainRecord> sendAssignmentRequest({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  }) => _requestFlow.sendAssignmentRequest(
    assignmentId: assignmentId,
    text: text,
    intent: intent,
    requestId: requestId,
  );

  @override
  Future<DomainRecord> promoteQueuedMessage({
    required String assignmentId,
    String? requestId,
    String? itemId,
  }) => _requestFlow.promoteQueuedMessage(
    assignmentId: assignmentId,
    requestId: requestId,
    itemId: itemId,
  );

  @override
  Future<DomainRecord> stopAssignment(String assignmentId) =>
      _lifecycleActions.stopAssignment(assignmentId);

  @override
  Future<DomainRecord> stopAllAssignments({
    String? reason,
    bool includeLocal = true,
    bool includeRemote = true,
  }) => _lifecycleActions.stopAllAssignments(
    reason: reason,
    includeLocal: includeLocal,
    includeRemote: includeRemote,
  );

  @override
  Future<DomainRecord> reviewAssignment({
    required String assignmentId,
    required String decision,
    String? feedback,
  }) => _lifecycleActions.reviewAssignment(
    assignmentId: assignmentId,
    decision: decision,
    feedback: feedback,
  );

  @override
  Future<List<DomainRecord>> listAssignments({
    String? activity,
    bool includeArchived = false,
    DateTime? now,
  }) => _queryService.listAssignments(
    activity: activity,
    includeArchived: includeArchived,
    now: now,
  );

  @override
  Future<DomainRecord?> inspectAssignment(String assignmentId) =>
      _queryService.inspectAssignment(assignmentId);

  @override
  Future<DomainRecord> archiveAssignment(String assignmentId) =>
      _lifecycleActions.archiveAssignment(assignmentId);
}
