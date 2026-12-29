import 'package:dsh_client/dsh_client.dart'
    show DshClient, WorkspaceUploadedFile;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:uuid/uuid.dart';

import 'dart:async';

import '../router/session_registry.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../data/partner_data_layer.dart';
import '../data/db/databases.dart' show WorkerAssignmentRow;
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../present/report_inbox_feed.dart' show ReportInboxFeed;
import '../present/speak_deadline_watch.dart' show SpeakDeadlineWatch;
import '../remote/host_link.dart'
    show HostLinkError, HostLinkErrorKind, HostLinkState;
import '../router/tools/domain_ports.dart';
import '../router/tools/session_tools.dart' show HostSessionViewSource;
import '../router/tools/host_kit_probe.dart'
    show HostKitProbePort, HostKitSnapshot, kHostKitAppVersion;
import '../router/tools/worker_assignment_port.dart';
import '../services/file_library/chat_attachment_service.dart';
import '../router/input_ref.dart';
import 'assignment_service.dart';
import 'bound_action_dispatcher.dart';
import 'assignment_work_binding.dart';
import 'work_delivery_material_reader.dart';
import 'work_delivery_support.dart';
import 'delivery_selector.dart'
    show DeliveryMode, PlacementInspection, PromotionAttempt;
import 'model_default_guard.dart';
import 'model_selection_port.dart';
import 'partner_workspace_store.dart';
import 'dsh_session_port.dart';
import 'execution_port.dart';
import 'host_kit_probe_impl.dart';
import 'phone/phone_worker_assembly.dart' show PhoneWorkerRuntime;
import 'work_legacy_linkage.dart';
import 'worker_prompt.dart';

/// 运行态 App 版本（`PackageInfo.version`，启动期 prime 进来；D74）。
///
/// 装配是**同步**的，`PackageInfo.fromPlatform()` 是异步的，所以启动链先读一次
/// 写进这个同步缓存；Worker 端口装配时同步取用。
String? _runtimeAppVersion;

/// 配套包判定用的 App 版本：prime 过就用运行态，没 prime 回落编译期常量。
String runtimeAppVersion() => _runtimeAppVersion ?? kHostKitAppVersion;

/// 启动期写入运行态版本（`lib/main.dart` 的启动链调用）。
///
/// 空串不写：宁可保持兜底常量，也不要把「空版本」当成真实版本去判兼容。
void primeRuntimeAppVersion(String version) {
  final String trimmed = version.trim();
  if (trimmed.isEmpty) return;
  _runtimeAppVersion = trimmed;
}

/// 清掉运行态版本，回到兜底常量（只给单测用）。
@visibleForTesting
void resetRuntimeAppVersionForTesting() {
  _runtimeAppVersion = null;
}

/// 默认工作区的引擎身份串缓存，**按 personaKey 分桶**（契约 `02` §2.4.1、§2.7.1）。
///
/// 装配是**同步**的，而默认区要查登记表（异步），所以启动链先查一次写进这里；
/// 四个生产调用点因此不必各自加实参，也不会出现「有的点带了区、有的没带」。
///
/// 为什么按 personaKey 分桶而不是一个全局值：不同伙伴的默认区是不同的登记行，
/// 共用一个值会让 A 伙伴的派活落进 B 伙伴的区——而 `02` §2.4.1 的值空间是唯一的。
final Map<String, String> _defaultWorkspaceByPersona = <String, String>{};

/// 取某伙伴的默认区身份串；没有、空串、纯空白一律当「没有区」。
///
/// 装配时用它做 [buildAssignmentPort] 的默认值来源（显式实参优先）。
String? defaultWorkspaceIdFor(String personaKey) {
  final String? cached = _defaultWorkspaceByPersona[personaKey];
  if (cached == null) return null;
  final String trimmed = cached.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// 启动期与登记/删除之后刷新某伙伴的默认区缓存（`lib/main.dart` 启动链调用）。
///
/// 取不到默认区**必须删掉旧值**：用户删了默认区、或改登记指向另一个区时，
/// 留着旧值会让派活继续往一个已经不存在的区里落（引擎侧退回 ungrouped）。
///
/// 读库失败只记日志、不改缓存：这是启动链上的调用，让它把 App 拖死在本批目标之外
/// （契约 `02` §1.3.2：宿主/存储的局部不可用不该让对话起不来）。
///
/// 为什么这里自己 catch 而不抛出：四个调用点都不带 try，漏一处就是启动崩溃。
Future<void> primeDefaultWorkspaceId(
  PartnerDataLayer layer,
  String personaKey,
) async {
  try {
    final WorkspaceEntry? entry = await PartnerWorkspaceStore(
      db: layer.partnerDatabase,
    ).findDefault(personaKey);
    final String engineId = entry == null ? '' : entry.engineWorkspaceId.trim();
    if (engineId.isEmpty) {
      _defaultWorkspaceByPersona.remove(personaKey);
      return;
    }
    _defaultWorkspaceByPersona[personaKey] = engineId;
  } catch (_) {
    AppLogger.instance.w(
      '默认区缓存刷新失败（persona=$personaKey），沿用上次已知值',
      tag: LogTag.worker,
    );
  }
}

/// 清掉默认区缓存（只给单测用）。
@visibleForTesting
void resetDefaultWorkspaceIdForTesting() {
  _defaultWorkspaceByPersona.clear();
}

/// 把 T8 派活族装成一个可注入 `RouterAssembler` 的端口（契约 `02` §2.2.2B）。
///
/// ## 为什么这个函数不在 `lib/router/`
///
/// 验收 RW-2 有一条**源码级反向断言**（`main`）：
/// `lib/router/` 下的任何文件都不得出现 `import '../engine/`、
/// `import '../skills/`、`package:dsh_client/`——「Router 无执行能力」。
///
/// 而 Worker 会话端口必须拿一个活着的 DSH client（`DshClient`），
/// 那个类型只能从 `package:dsh_client/` 来。**把构造放进 `lib/router/`
/// 会直接违反这条判据**，而它是对的：Router 本体不该知道引擎怎么连。
///
/// 所以构造放在 `lib/worker/`（Worker 自己的地盘），
/// 由**调用方**（`lib/main.dart` 与对话页）建好后注入 `assemble(assignments:)`。
///
/// ## 为什么远程宿主不可用时返回 null 而不是抛
///
/// 「宿主没连上」是常态：用户可能还没配置宿主，或者宿主暂时不可达。
/// 若让装配整体失败，连**对话**都不能用了，而对话根本不依赖 Worker
/// （契约 `01` §1.3.2：宿主不可达时对话、任务、记忆照常可用）。
///
/// 返回 null 后 `buildRouterToolRegistry` 会装 `AbsentAssignmentPort`，
/// 模型调派活工具时得到稳定码 `no_port:T8`——诚实失败，不是假装能用。
///
/// ## client 从哪来
///
/// 由**装配层**从 `RemoteSessionPort.client` 取（契约 `01` §1.2.1、§1.6.1）：
/// 连接成功后该 getter 返回活着的 `DshClient`，未连接时为 null。
///
/// 这里**不自己连**：`RouterAssembler.assemble` 的 `factory()` 是**同步**的
/// （`build()` 要立即返回 `RouterService`），而建连是异步的。代价是首次装配
/// 时若宿主刚配上但还没连上，Worker 端口仍为缺席——下一轮对话重新装配时会拿到
/// client，功能不会永久不可用。
AssignmentPort buildAssignmentPort(
  PartnerDataLayer layer, {
  String personaKey = PartnerPersonaKeys.dafeiyu,
  AssignmentWorkIdentityPort? workIdentity,

  /// UI/轻量层已绑定的会话。无会话的应用入口沿用该伙伴主对话。
  String? trustedDispatcherSessionId,
  DshClient? client,

  /// 实时读取当前远程客户端（优先于静态 [client] 快照）。
  ///
  /// 运行器会被池化复用；启动或配对时先装配、随后才连上电脑的场景下，
  /// 静态快照会把端口永久锁死在「未连接」，每次派活都在本地直接报不可达。
  DshClient? Function()? clientProvider,

  /// 实时读取当前活跃连接的宿主 id（未指定工作区时如实记下实际落到的宿主）。
  String? Function()? activeHostIdProvider,

  /// App 版本的取值入口；不传就走 [runtimeAppVersion]（运行态优先、常量兜底）。
  String Function()? appVersion,

  /// **默认工作区的引擎身份串**（契约 `02` §2.7.1）。
  ///
  /// 由调用方从登记表取默认区的真实身份串注入。**不得传 `'default'`**：
  /// 引擎里不存在该 id，传它会让 `session/create` 退回裸 cwd 分支、会话进
  /// ungrouped（`workspaces_api.dart`）。
  ///
  /// 未提供（null）时**不再是「没有区」**：改用 [defaultWorkspaceIdFor] 里
  /// 启动期缓存的那一行（[primeDefaultWorkspaceId] 写进来的）。两处都拿不到
  /// （用户从没登记默认区）才落 `'default'` 并标
  /// `workspace_backfill_state='unresolved'`，如实记录「没落进区」。
  String? defaultWorkspaceId,

  /// 语义层仓储（契约 `05` §5.1.6）。
  PartnerWorkspaceStore? workspaceStore,

  /// 宿主链路状态流（`RemoteSessionPort.stateChanges`，保留供装配层透传）。
  Stream<HostLinkState>? remoteStateChanges,

  /// 实时读取宿主链路状态流（宿主配置重建后切到新端口的流）。
  Stream<HostLinkState>? Function()? remoteStateChangesProvider,

  /// 无报告收工收敛的两个注入点（观察器按 sessionId 查在途行、再转调收敛）。
  ///
  /// 不传则由本函数刚建好的 [store] 派生；传了就按调用方的实现走。
  /// 能力经 [convergeHooksOf] 挂到返回的端口上，供观察器装配时取用——
  /// 观察器不直接摸 store，避免数据层端口再开一个口子。
  Future<WorkerAssignmentRow?> Function(String sessionId)? liveWorklineOf,
  Future<bool> Function(String assignmentId)? onConvergeWithoutReport,

  /// 宿主会话实时视图（判活用；`HostSessionViewSource`）。
  ///
  /// 接上之后，`send_assignment_request` 判活先问它「这场会话此刻在跑吗」，
  /// 答不出才回落 wire 端口的 `isRunning` 与库里的 `activity`。不传则这条链
  /// 退化为「只看库」，即修复前的老行为（插话判活可能滞后）。
  HostSessionViewSource? hostSessionView,

  /// 原生手开会话的来源身份；由宿主装配注入时发送账本区分原生来源。
  String Function()? nativeSourceOf,
}) {
  DshClient? currentClient() =>
      clientProvider != null ? clientProvider() : client;
  final bool hasClientSource = clientProvider != null || client != null;
  final String? suppliedOrigin = trustedDispatcherSessionId?.trim();
  final String originSessionId =
      suppliedOrigin == null || suppliedOrigin.isEmpty
      ? PartnerSessionIds.mainConversationFor(personaKey)
      : suppliedOrigin;
  final String Function() effectiveAppVersion = appVersion ?? runtimeAppVersion;
  final WorkDeliverySupport? workDelivery = workIdentity == null
      ? null
      : WorkDeliverySupport(
          filesDir: layer.filesDir,
          recordsDatabase: () => layer.recordsDatabase,
          remoteFiles: DshAuthorizedSessionFileReader(clientOf: currentClient),
        );
  final AssignmentWorkBinding? workBinding = workIdentity == null
      ? null
      : AssignmentWorkBinding(
          database: layer.partnerDatabase,
          identity: workIdentity,
          current: () => workIdentity.current() != null,
          clock: DateTime.now,
          taskDatabase: layer.taskDatabase,
          delivery: workDelivery,
        );
  final LegacyWorkLinkage? legacyWorkLinkage = LegacyWorkLinkage.forLayer(
    layer,
    binding: workBinding,
    clock: DateTime.now,
  );

  Future<List<({String name, String path, int bytes})>> uploadWorkspaceFiles(
    DshClient live,
    String workerSessionId,
    List<PendingWorkspaceFile> pending, {
    bool requiredBatch = false,
  }) async {
    final String? placement = live.supportsScopedUpload ? 'scoped' : null;
    final List<({String name, String path, int bytes})> uploaded =
        <({String name, String path, int bytes})>[];
    for (final PendingWorkspaceFile file in pending) {
      try {
        final List<int> data = await file.readBytes();
        if (!identical(live, currentClient())) {
          throw const DispatchPrerequisiteFailure('source-changed');
        }
        if (!requiredBatch && data.isEmpty) continue;
        if (requiredBatch &&
            (data.isEmpty ||
                file.sizeBytes != null && data.length != file.sizeBytes)) {
          throw const DispatchPrerequisiteFailure('attachment-unreadable');
        }
        final WorkspaceUploadedFile result = await live.uploadWorkspaceFile(
          workerSessionId,
          data,
          name: file.name,
          placement: placement,
        );
        if (requiredBatch &&
            (result.bytes != data.length || result.path.trim().isEmpty)) {
          throw const DispatchPrerequisiteFailure('attachment-incomplete');
        }
        uploaded.add((
          name: result.name,
          path: result.path,
          bytes: result.bytes,
        ));
      } on DispatchPrerequisiteFailure {
        rethrow;
      } catch (error) {
        AppLogger.instance.w(
          '远程工作区附件上传失败 type=${error.runtimeType}',
          tag: 'Worker',
        );
        if (requiredBatch) {
          throw const DispatchPrerequisiteFailure('attachment-upload-failed');
        }
      }
    }
    return uploaded;
  }

  final String? resolvedDefaultWorkspaceId =
      defaultWorkspaceId ?? defaultWorkspaceIdFor(personaKey);

  final WorkerAssignmentStore store = WorkerAssignmentStore(
    db: layer.partnerDatabase,
  );
  final PartnerWorkspaceStore workspaces =
      workspaceStore ?? PartnerWorkspaceStore(db: layer.partnerDatabase);
  final WorkerSessionPort sessions = hasClientSource
      ? _LiveWorkerSessionPort(currentClient)
      : const _AbsentWorkerSessionPort();
  final AssignmentService service = AssignmentService(
    store: store,
    sessions: sessions,
    clock: DateTime.now,
    reportContract: WorkerPromptBuilder.reportContractText(),
    defaultWorkspaceId: resolvedDefaultWorkspaceId,
    workspaceStore: workspaces,
    applyModel: !hasClientSource
        ? null
        : (String sessionId, String modelId, String? effort) async {
            final DshClient? live = currentClient();
            if (live == null) {
              return ModelApplyOutcome(
                modelApplied: false,
                effortApplied: effort == null ? null : false,
              );
            }
            final ModelSelectionResolver resolver = ModelSelectionResolver(
              listCatalog: live.listModels,
              selectModel:
                  (
                    String sid,
                    String provider,
                    String model,
                    String? reasoningEffort,
                  ) => live.setModelResult(
                    sid,
                    provider: provider,
                    model: model,
                    reasoningEffort: reasoningEffort,
                  ),
              defaultGuard: DshModelDefaultGuard(live),
            );
            return resolver.apply(
              sessionId: sessionId,
              modelId: modelId,
              effort: effort,
            );
          },
    currentClient: currentClient,
    uploadFirstAttachments: !hasClientSource
        ? null
        : (String workerSessionId, List<PendingWorkspaceFile> files) async {
            final live = currentClient();
            if (live == null) {
              throw const DispatchPrerequisiteFailure('source-changed');
            }
            return uploadWorkspaceFiles(
              live,
              workerSessionId,
              files,
              requiredBatch: true,
            );
          },
    uploadSubmittedAttachments: !hasClientSource
        ? null
        : (String workerSessionId, List<PendingWorkspaceFile> files) async {
            final DshClient? live = currentClient();
            if (live == null) return const [];
            return uploadWorkspaceFiles(live, workerSessionId, files);
          },
    sessionIdFactory: () => 'asg-${DateTime.now().microsecondsSinceEpoch}',
    requestIdFactory: () => '$kPartnerRpcPrefix${const Uuid().v4()}',
    onDispatched:
        ({required String workerSessionId, String? dispatcherSessionId}) {
          final PartnerSessionRegistry registry = PartnerSessionRegistry.shared;
          registry.registerDispatcher(
            workerSessionId: workerSessionId,
            dispatcherSessionId: dispatcherSessionId ?? originSessionId,
          );
          unawaited(
            registry.persistSession(
              db: layer.partnerDatabase,
              sessionId: workerSessionId,
              engineSessionId: workerSessionId,
            ),
          );
        },
  );
  final WorkerAssignmentPort port = WorkerAssignmentPort(
    store: store,
    service: service,
    sessions: sessions,
    clock: DateTime.now,
    boundDispatcher: BoundActionDispatcher(layer.partnerDatabase),
    nativeSourceOf: nativeSourceOf,
    trustedDispatcherSessionId: originSessionId,
    remoteAvailable: currentClient() != null,
    remoteAvailableProvider: () => currentClient() != null,
    activeHostIdProvider: activeHostIdProvider,
    onLocalTerminalReport: ReportInboxFeed.deliverLocalReport,
    remoteStateChanges: remoteStateChanges,
    remoteStateChangesProvider: remoteStateChangesProvider,
    mirrorStore: HostSessionMirrorStore(db: layer.partnerDatabase),
    hostKitProbe: !hasClientSource
        ? null
        : _LiveHostKitProbe(currentClient, appVersion: effectiveAppVersion),
    modelResolverProvider: !hasClientSource
        ? null
        : () {
            final DshClient? live = currentClient();
            if (live == null) return null;
            return ModelSelectionResolver(
              listCatalog: live.listModels,
              selectModel:
                  (
                    String sid,
                    String provider,
                    String model,
                    String? reasoningEffort,
                  ) => live.setModelResult(
                    sid,
                    provider: provider,
                    model: model,
                    reasoningEffort: reasoningEffort,
                  ),
              defaultGuard: DshModelDefaultGuard(live),
            );
          },
    onAssignmentCreated: workBinding == null
        ? null
        : ({
            required String assignmentId,
            required InputRef inputRef,
            required String requestId,
          }) => workBinding.bindPersisted(
            assignmentId: assignmentId,
            inputRef: inputRef,
            requestId: requestId,
          ),
    legacyWorkLinkage: legacyWorkLinkage,
    sessionRunningProbe: hostSessionView?.runningOf,
    localExecutorAliveOf: (String assignmentId) =>
        PhoneWorkerRuntime.current?.hasExecutor(assignmentId) ?? false,
    queuePendingInstruction: (String assignmentId, String text) =>
        PhoneWorkerRuntime.current?.queuePendingInstruction(assignmentId, text),
    onCancelOverdueTimers: () =>
        SpeakDeadlineWatch.shared?.cancelAllPendingOverdueTimers(),
    onLinkedTaskApproved: (String taskId, String assignmentId) async {
      final DateTime now = DateTime.now();
      final guarded = await legacyWorkLinkage?.completeLinkedTaskIfBound(
        assignmentId: assignmentId,
        taskId: taskId,
        persona: personaKey,
        at: now,
      );
      if (guarded != null) return guarded.linkedTaskUpdated;
      return completeLegacyUnboundLinkedTask(
        layer.taskDatabase,
        taskId,
        sourceId: assignmentId,
        at: now,
      );
    },
  )..personaKey = personaKey;

  // 观察器要用的是同一个 store：查行与收敛必须落在同一份连接上，
  // 否则「查到在途 → 收敛」之间会跨连接，CAS 就失去意义。
  _convergeHooksByPort[port] = WorkerLineConvergeHooks(
    liveWorklineOf:
        liveWorklineOf ??
        ((String sessionId) async {
          final WorkerAssignmentRow? row = await store.findBySessionId(
            sessionId,
          );
          if (row == null || row.archivedAt != null) return null;
          return row;
        }),
    onConvergeWithoutReport:
        onConvergeWithoutReport ?? store.markConvergedWithoutReport,
  );
  return port;
}

/// 无报告收工收敛的两个能力（A-6 的注入点）。
///
/// 从装配层的同一个 store 派生：按 sessionId 查未归档行，转调 store 的
/// 收敛方法。观察器只拿这两个闭包，不直接依赖 store 实例。
class WorkerLineConvergeHooks {
  const WorkerLineConvergeHooks({
    required this.liveWorklineOf,
    required this.onConvergeWithoutReport,
  });

  final Future<WorkerAssignmentRow?> Function(String sessionId) liveWorklineOf;
  final Future<bool> Function(String assignmentId) onConvergeWithoutReport;
}

/// 端口 → 收敛能力。用 Expando 挂弱键：端口被替换后旧条目随对象一起回收，
/// 不另建一张需要手工清理的注册表（Dart 没有 WeakMap，Expando 才是弱键容器）。
final Expando<WorkerLineConvergeHooks> _convergeHooksByPort =
    Expando<WorkerLineConvergeHooks>();

/// 取某个装配端口对应的无报告收敛能力；非本文件装配的端口返回 null。
WorkerLineConvergeHooks? convergeHooksOf(AssignmentPort port) =>
    _convergeHooksByPort[port];

/// 每次调用按当前活着的 `DshClient` 实时路由，避免把早期空连接锁死在端口里。
class _LiveWorkerSessionPort implements WorkerSessionPort, ExecutionPort {
  const _LiveWorkerSessionPort(this._clientOf);

  final DshClient? Function() _clientOf;

  WorkerSessionPort _delegate() {
    final DshClient? live = _clientOf();
    return live == null
        ? const _AbsentWorkerSessionPort()
        : DshWorkerSessionPort.fromClient(live);
  }

  @override
  Future<void> createSession(String sessionId, {String? workspaceId}) =>
      _delegate().createSession(sessionId, workspaceId: workspaceId);

  @override
  Future<void> prompt(
    String sessionId,
    String message, {
    required String requestId,
    DeliveryMode mode = DeliveryMode.queue,
  }) =>
      _delegate().prompt(sessionId, message, requestId: requestId, mode: mode);

  @override
  Future<PlacementInspection> inspectPlacement(
    String sessionId,
    String requestId,
  ) => _delegate().inspectPlacement(sessionId, requestId);

  @override
  Future<PromotionAttempt> promoteQueued(
    String sessionId, {
    String? itemId,
    String? requestId,
  }) => _delegate().promoteQueued(
    sessionId,
    itemId: itemId,
    requestId: requestId,
  );

  @override
  Future<void> cancel(String sessionId) => _delegate().cancel(sessionId);

  @override
  Future<bool> awaitIdle(String sessionId, {required Duration timeout}) =>
      _delegate().awaitIdle(sessionId, timeout: timeout);

  @override
  Future<bool> archive(String sessionId) => _delegate().archive(sessionId);

  @override
  Future<LookupResult> lookup(ActionKey action) {
    final WorkerSessionPort delegate = _delegate();
    return delegate is ExecutionPort
        ? (delegate as ExecutionPort).lookup(action)
        : const UnverifiedExecutionPort().lookup(action);
  }
}

/// 每次探针读取都取当前活着的 `DshClient`；未连宿主时回 null 交回不可达路径。
class _LiveHostKitProbe implements HostKitProbePort {
  const _LiveHostKitProbe(this._clientOf, {required this.appVersion});

  final DshClient? Function() _clientOf;
  final String Function() appVersion;

  @override
  Future<HostKitSnapshot?> read() async {
    final DshClient? live = _clientOf();
    if (live == null) return null;
    return DshHostKitProbe(live, appVersion: appVersion).read();
  }
}

/// 未连远程宿主时的远程会话占位端口：保证 `buildAssignmentPort` 在离线时
/// 仍可装配出本地手机 Worker（`kind=local`），远程派活调用则诚实抛不可达。
class _AbsentWorkerSessionPort implements WorkerSessionPort, ExecutionPort {
  const _AbsentWorkerSessionPort();

  static HostLinkError _unreachable() =>
      const HostLinkError(HostLinkErrorKind.unreachable, '远程宿主未连接');

  @override
  Future<void> createSession(String sessionId, {String? workspaceId}) async =>
      throw _unreachable();

  @override
  Future<void> prompt(
    String sessionId,
    String message, {
    required String requestId,
    DeliveryMode mode = DeliveryMode.queue,
  }) async => throw _unreachable();

  @override
  Future<PlacementInspection> inspectPlacement(
    String sessionId,
    String requestId,
  ) async => throw _unreachable();

  @override
  Future<PromotionAttempt> promoteQueued(
    String sessionId, {
    String? itemId,
    String? requestId,
  }) async => throw _unreachable();

  @override
  Future<void> cancel(String sessionId) async => throw _unreachable();

  @override
  Future<bool> awaitIdle(String sessionId, {required Duration timeout}) async =>
      false;

  @override
  Future<bool> archive(String sessionId) async => throw _unreachable();

  @override
  Future<LookupResult> lookup(ActionKey action) async =>
      const LookupResult.indeterminate('host-unreachable');
}
