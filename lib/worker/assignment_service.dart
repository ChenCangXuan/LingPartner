/// `create_assignment` 的编排（契约 `02` §2.7；RW-7 的纯编排面）。
///
/// **同步建账、异步建会话。** 这是「派活非阻塞」的全部含义：
///
/// | 阶段 | 动作 | 阻塞调用者？ |
/// |---|---|---|
/// | 1 | 校验参数、解析 continuity key、过并发准入 | 是 |
/// | 2 | **单个本地事务**：写 Worker 行、占住会话 id | 是 |
/// | 3 | 返回 `{outcome, sessionId, title, activity}` | **是，此处返回** |
/// | 4 | 异步：`session/create` → `prompt(首条消息)` | 否 |
///
/// **不做什么**：不得在 `create_assignment` 里等待 Worker 出结果。它只负责把工作
/// 放下去。这条是 RW-7 的判据本体——如果这个类里出现「等结果」的 await，
/// 那条验收就废了。
///
/// 落库由注入的 [AssignmentStorePort] 承担。表定义在契约里缺失（见 `docs/STATE.md`
/// 包 04 债 #1），所以本文件只用端口表达所需字段，不含 Drift 代码。
library;

import '../core/logging/app_logger.dart';
import '../router/session_registry.dart';
import '../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import 'assignment_store_port.dart';
import 'continuity_key.dart';
import 'delivery_selector.dart';
// 只借 `ModelApplyOutcome` 这一个值类型：`applyModel` 的返回体就是它，
// 两列（模型 / 档位）分开表达。本文件不碰模型目录、不碰 selectModel。
import 'model_selection_port.dart' show ModelApplyOutcome;
import 'partner_request_id.dart';
import 'partner_workspace_store.dart';
import 'first_message_composer.dart';

export 'assignment_store_port.dart';
export 'first_message_composer.dart';

typedef SubmittedAttachmentUploader =
    Future<List<({String name, String path, int bytes})>> Function(
      String workerSessionId,
      List<PendingWorkspaceFile> files,
    );

/// 首派前置核实失败。仅携带稳定错误码，不含用户正文、路径或文件名。
final class DispatchPrerequisiteFailure implements Exception {
  const DispatchPrerequisiteFailure(this.code);
  final String code;
}

/// 派活参数（§2.7.1 的闭集）。
class CreateAssignmentRequest {
  const CreateAssignmentRequest({
    required this.personaKey,
    required this.title,
    required this.description,
    this.instructions,
    this.continuityKey,
    this.workspace,
    this.dispatcherSessionId,
    this.isCancelledBeforeCommit,
    this.model,
    this.effort,
    this.isLocal = false,
  });

  /// 是否为手机本地 Worker（`kind='local'`）。
  ///
  /// 手机本地 Worker 运行在 App 进程内，无宿主文件系统工作区概念；
  /// 置为 true 时跳过电脑宿主工作区校验（`2a`/`2b`），不落无效宿主默认区。
  final bool isLocal;

  final String personaKey;

  /// ≤80 字符。
  final String title;

  /// ≤600 字符。**不是报告**：说清这条 Assignment 要做什么、交付什么。
  final String description;

  /// 具体指令正文，随首条消息投给 Worker。
  final String? instructions;

  /// 续用同一个 Worker 的别名（§2.9）。非空才有意义。
  final String? continuityKey;

  /// **引擎工作区身份串（`engine_workspace_id`）**，不是目录路径、也不是人起的区名。
  ///
  /// 契约 `02` §2.7.1「值空间唯一」：工具入参、连续性判读、`assignments.workspace_id`
  /// 落库值**三者必须是同一个字符串**。人起的区名（语义层 `key`）只在装配层
  /// 解析一次，之后全链路只传身份串。
  ///
  /// 传目录路径会让 `session/create` 走裸 `cwd` 分支 → 会话进 ungrouped
  /// （`workspaces_api.dart`）；传区名会让连续性判读误判冲突
  /// （`ContinuityKeyResolver` 严格字符串相等）。
  /// null 表示未指定，空串表示明确不挂项目。
  final String? workspace;

  /// 原始派活方会话，建账和异步回报都用这个来源，不随当前界面改变。
  final String? dispatcherSessionId;

  /// 只检查下一次建账是否还应开始。开始提交以后不撤销已完成的工作线。
  final bool Function()? isCancelledBeforeCommit;

  /// 显式指定的模型 id（契约 `02` §2.4.4 三级选模策略**第一级**）。
  ///
  /// 只是一个 id，**不含 provider**：provider 由宿主模型目录反查（唯一命中才取），
  /// 见 `model_selection_port.dart`。null 表示没请求模型（走第三级「跟随会话
  /// 默认」——契约明令此时一步都不许调 `selectModel`）。
  final String? model;

  /// 推理档位 id（契约 `02` §2.4.4），**必须与 [model] 一起给**。
  ///
  /// 档位是模型选择的**附属项，不是第二级策略**：同一串档位 id 在不同模型上
  /// 含义不同，离开具体模型没有意义，所以「只给 effort 不给 model」在工具
  /// 入参层就被挡成 `bad_argument`，本类不替它猜一个模型。
  ///
  /// null = 没请求档位（`effort_applied` 落 NULL，与「请求了但没生效」的 0
  /// 严格分开）。
  final String? effort;

  /// 参数上限（§2.7.1）。
  static const int titleLimit = 80;
  static const int descriptionLimit = 600;

  /// 校验。返回 null 表示合法。
  ///
  /// 契约 §2.7.3 末段：「参数非法**抛错**（不是返回码）」——所以这里返回错误码由
  /// 调用方抛，本函数不抛（便于一次报全部问题）。
  List<String> validate() {
    final List<String> errors = <String>[];
    if (personaKey.trim().isEmpty) errors.add('missing_persona');
    if (title.trim().isEmpty) {
      errors.add('missing_title');
    } else if (title.length > titleLimit) {
      errors.add('title_too_long:${title.length}>$titleLimit');
    }
    if (description.trim().isEmpty) {
      errors.add('missing_description');
    } else if (description.length > descriptionLimit) {
      errors.add('description_too_long:${description.length}>$descriptionLimit');
    }
    if (continuityKey != null && continuityKey!.trim().isEmpty) {
      // 非空约束（§2.7.1「continuity_key 非空」）。
      errors.add('empty_continuity_key');
    }
    return errors;
  }
}

/// 派活结果（§2.7.3 的返回结构）。
class AssignmentOutcome {
  const AssignmentOutcome({
    required this.outcome,
    this.assignmentId,
    this.sessionId,
    this.title,
    this.description,
    this.activity,
    this.workspaceId,
    this.code,
    this.retryable = false,
    this.activeCount,
    this.limit,
    this.message,
    this.modelRequested,
    this.effortRequested,
    this.dispatcherSessionId,
  });

  /// `created` / `reused` / `key-busy` / `capacity`。
  final String outcome;

  /// **行 id**（`assignments.id`）——后续 stop / inspect / archive / 投递的键。
  ///
  /// 与 [sessionId] 是**两个不同的身份**（`05` §5.1.5）：`sessionId` 是 DSH 会话，
  /// `assignments.id` 是伙伴库里的派活行。首版把两者混用，导致所有后续调用
  /// `not-found`——这类错在只测纯逻辑时看不出来，必须集成测试咬。
  final String? assignmentId;

  /// DSH 会话 id。
  final String? sessionId;

  final String? title;
  final String? description;
  final String? activity;

  /// 本次派活落的**引擎工作区身份串**（契约 `02` §2.7.1）。
  ///
  /// 一路带到 `dispatch`：建会话时传给 `session/create` 的 `workspaceId`，
  /// 该区的 `path` 才成为会话 cwd。为 null 表示本次未指定区（落默认区）。
  final String? workspaceId;

  /// `assignment-capacity`（只有 capacity 时非空）。
  final String? code;

  final bool retryable;

  final int? activeCount;
  final int? limit;
  final String? message;

  /// 本次派活请求的模型 id（契约 `02` §2.4.4 第一级）。null = 没请求。
  ///
  /// **带出来是为了让上层不必再读一次库**：端口层拿到 outcome 就要决定
  /// 返回体里写什么，而请求是「建行那一刻的事实」，此时还没落定生效与否。
  final String? modelRequested;

  /// 本次派活请求的推理档位 id（契约 `02` §2.4.4）。null = 没请求档位。
  ///
  /// 与 [modelRequested] 同理由：端口层拿到 outcome 就要决定返回体与落库写什么，
  /// 此时生效与否还没落定。**两件事分开带**，不合成一个字段。
  final String? effortRequested;

  /// 发起本次派活的伙伴/用户侧会话 id（内部投递阶段取用）。
  final String? dispatcherSessionId;

  bool get succeeded => outcome == 'created' || outcome == 'reused';

  Map<String, Object?> toJson() => <String, Object?>{
    'outcome': outcome,
    if (assignmentId != null) 'assignmentId': assignmentId,
    if (sessionId != null) 'sessionId': sessionId,
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (activity != null) 'activity': activity,
    if (code != null) 'code': code,
    if (retryable) 'retryable': true,
    if (activeCount != null) 'activeCount': activeCount,
    if (limit != null) 'limit': limit,
    if (message != null) 'message': message,
    if (modelRequested != null) 'modelRequested': modelRequested,
    if (effortRequested != null) 'effortRequested': effortRequested,
  };

  /// 从 continuity 判定转换。
  static AssignmentOutcome fromContinuity(ContinuityDecision decision) {
    if (decision.outcome == ContinuityOutcome.reuse) {
      return AssignmentOutcome(
        outcome: 'reused',
        sessionId: decision.holder!.sessionId,
        activity: decision.holder!.activity,
      );
    }
    return AssignmentOutcome(
      outcome: 'key-busy',
      retryable: true,
      message: decision.message,
    );
  }
}

/// DSH 侧端口（建会话、投递、取消、判活、归档）。
///
/// **接口形状按 wire 的真实能力定，不按「我们希望它有什么」定**：
/// - `session/prompt` 的 `mode` 只有 `queue` / `steer`，**没有 inject**；
/// - 没有 `whenIdle`，所以 `awaitIdle` 是「有界等待 + 超时返回 false」，
///   **超时不是成功**（`02` §2.13.1 第 5 步）；
/// - 归档端点是 `workspace/archiveSession`（`02` §2.13.4），不是 `session/archive`。
abstract class WorkerSessionPort {
  /// `session/create`（带壳侧预生成的 sessionId）。
  ///
  /// [workspaceId] 是**引擎工作区身份串**：传它则 `session/create` 带
  /// `workspaceId`，该区的 `path` 成为会话 cwd（契约 `02` §2.7.1、`09` §9.8.6
  /// 约束 3 的远程腿）。为 null 时退回该端口的构造期默认值。
  Future<void> createSession(String sessionId, {String? workspaceId});

  /// `session/prompt`。
  ///
  /// [mode] 由 `DeliverySelector` 决定后传入——**不得在实现里硬编码**，
  /// 否则 §2.8.3 的判活选择器就白写了。
  Future<void> prompt(
    String sessionId,
    String message, {
    required String requestId,
    DeliveryMode mode = DeliveryMode.queue,
  });

  /// 读一次会话投影，核实这条 `requestId` 实际落在哪条收件箱队列。
  ///
  /// **回执不许推断**：发完之后必须用这个方法看一眼真实落点，再按
  /// [DeliveryPlacement] 判档。投影读不到时返回 [DeliveryPlacement.unknown]，
  /// 调用方据此回落成 `verified: false` 的推断回执，不得假装核实过。
  ///
  /// [itemId] 非空表示这条还在两条队列里，宿主给它的 inbox 条目 id 就是它
  /// （[promoteQueued] 提升时要用）。
  Future<PlacementInspection> inspectPlacement(
    String sessionId,
    String requestId,
  );

  /// 把一条还排在 `next-turn` 的条目提升为插队（`session/updateQueue{kind:'steer'}`）。
  ///
  /// 定位优先级：显式 [itemId] → 显式 [requestId] → 该会话 `next-turn` 队首一条。
  /// 宿主侧的两个前置是「条目仍在 `next-turn`」与「轮次仍在跑」，否则它回
  /// `session/steer-unavailable` / `session/queue-item-not-found`（照抛，由调用方分档）。
  ///
  /// 返回被提升条目的 `source.rpcId`（宿主没带时为空），供提升后回读投影核实；
  /// [PromotionAttempt.queued] 为 false 表示 `next-turn` 里没有可提升的条目。
  Future<PromotionAttempt> promoteQueued(
    String sessionId, {
    String? itemId,
    String? requestId,
  });

  /// `session/cancel`：取消当前 turn，**保留 pending inbox**（§2.13.1 第 4 步）。
  Future<void> cancel(String sessionId);

  /// 等 run 落定，**有界**。
  ///
  /// 壳侧没有 `whenIdle`，只能用 `session/follow` 的 `agent/status` 派生态 +
  /// 超时兜底。**超时返回 false**——它的语义是「不确定停没停」，调用方必须
  /// 落 `needs-repair` 而不是当成功。
  Future<bool> awaitIdle(String sessionId, {required Duration timeout});

  /// `workspace/archiveSession`。
  ///
  /// 能力不可用时**抛错不返回 false**（§2.13.3 步 2「不假装成功」）。
  /// 返回 false 只表示「DSH 说会话仍有活动」。
  Future<bool> archive(String sessionId);
}

/// 派活方登记函数类型（具名参数防 id 顺序传反）。
typedef DispatcherRegistrar = void Function({
  required String workerSessionId,
  required String? dispatcherSessionId,
});

/// 派活服务（[create] 同步写库，[dispatch] 异步建会话与投递）。
class AssignmentService {
  AssignmentService({
    required this.store,
    required this.sessions,
    required this.clock,
    required this.reportContract,
    required this.sessionIdFactory,
    required this.requestIdFactory,
    /// **默认工作区的引擎身份串**（契约 `02` §2.7.1）。
    ///
    /// 请求未指定区时用它。**不得用 `'default'` 字面量**：引擎里不存在 id 为
    /// `'default'` 的工作区，传它会让 `session/create` 无处可去、只能退回裸 cwd
    /// 分支（会话进 ungrouped）。装配层负责从登记表取默认区的真实身份串注入。
    ///
    /// 为 null 时表示「本实例不知道默认区」——此时未指定区的派活仍会写
    /// `'default'` 并把 `workspace_backfill_state` 置 `unresolved`，如实记录
    /// 「这条没落进区」而不是假装正常。
    this.defaultWorkspaceId,
    this.workspaceStore,
    this.applyModel,
    this.uploadPendingAttachments,
    this.uploadSubmittedAttachments,
    this.uploadFirstAttachments,
    this.currentClient,
    DispatcherRegistrar? onDispatched,
  }) : onDispatched = onDispatched ?? _registerToShared;

  /// 动态连接在等待建账、选模或上传时可能更换。首派全程绑定同一个客户端。
  final Object? Function()? currentClient;

  /// 已指定的模型必须由宿主确认生效。可选档位结果单独记录。
  final Future<ModelApplyOutcome> Function(
    String sessionId,
    String modelId,
    String? effort,
  )?
  applyModel;

  /// 将发起对话中暂存的用户附件经远程工作区通道上传并返回工作区路径。
  final Future<List<({String name, String path, int bytes})>> Function(
    String workerSessionId,
    String? dispatcherSessionId,
  )?
  uploadPendingAttachments;

  /// 仅使用提交的文件。首派有必需材料时应在首次失败后停止上传。
  final SubmittedAttachmentUploader? uploadSubmittedAttachments;
  final SubmittedAttachmentUploader? uploadFirstAttachments;

  /// 默认登记落点：进程级共享 registry（`PartnerSessionRegistry.shared`）。
  ///
  /// ## 为什么默认值是它，而不是 null
  ///
  /// RW-21/RW-22/RW-24 三条验收共同的根因是 `registerSelfBuilt` **全仓零生产
  /// 调用**。把登记做成「可选、默认不做」，等于把这个缺陷写进默认路径——
  /// 下一个装配点照样会忘记接。默认必须做正确的事：派活一成立就登记，
  /// 注入只用于测试替换。
  ///
  /// ## 派活方从哪来（三级回落，每一级都说得清）
  ///
  /// 1. `request.dispatcherSessionId`——装配层**显式注入**，最可信；
  /// 2. `PartnerSessionRegistry.shared.currentDispatcherSession`——正在跑的那
  ///    一轮对话所属的会话（`PartnerConversationRunner` 在轮次内登记的）；
  /// 3. 主对话——唯一全局出口，也是「没有更具体信息时」唯一安全的落点。
  ///
  /// **不回落成 null（=不登记）**：漏登记会让触达/报告把自建会话误判成
  /// `unknown`，那正是要修的缺陷形态。
  ///
  /// ## 为什么在 `lib/worker/` 里 import `lib/router/`
  ///
  /// 方向是 执行侧 → 编排侧的**类型**（`PartnerSessionRegistry` 是纯数据
  /// 结构的登记表，不含路由判断，也不 import 引擎）。四层判据里被禁止的是
  /// `lib/router/` → `lib/engine/`（Router 无执行能力），本方向不受限；
  /// 同目录的 `consolidation_assembly.dart` 早已这样引用 router 的纯逻辑。
  static void _registerToShared({
    required String workerSessionId,
    required String? dispatcherSessionId,
  }) {
    final PartnerSessionRegistry registry = PartnerSessionRegistry.shared;
    registry.registerDispatcher(
      workerSessionId: workerSessionId,
      dispatcherSessionId: resolveDispatcherSessionId(dispatcherSessionId),
    );
  }

  /// 派活方会话的**唯一解析实现**（三级回落）。
  ///
  /// 「显式传入 → 轮次内会话 → 主对话」。**三处共用**（本文件两处 + 落库一处）：
  ///
  /// | 消费方 | 用它做什么 |
  /// |---|---|
  /// | `_registerToShared` | 内存登记（报告归属即时生效） |
  /// | `create` 的 `insertWorkerRow` | **落库**（重启后仍在） |
  ///
  /// 两处各写一份必然分叉——而分叉的表现是「内存说归 A、库里说归 B」，
  /// 重启一次报告的去处就变了，且没有任何报错。
  ///
  /// **永远不返回 null**：`mainConversation` 是兜底，不是可选项。
  /// 返回 null 会让「这条 Worker 没归属」变成一个合法状态，而它不该存在。
  static String resolveDispatcherSessionId(
    String? explicit, {
    String? personaKey,
  }) {
    final PartnerSessionRegistry registry = PartnerSessionRegistry.shared;
    final String? resolved = explicit ?? registry.currentDispatcherSession;
    if (resolved != null && resolved.isNotEmpty) return resolved;
    final String key = personaKey?.trim() ?? '';
    return key.isEmpty
        ? PartnerSessionIds.mainConversation
        : PartnerSessionIds.mainConversationFor(key);
  }

  final AssignmentStorePort store;
  final WorkerSessionPort sessions;
  final DateTime Function() clock;

  /// 默认工作区的引擎身份串（见构造参数说明）。null = 本实例不知道默认区。
  final String? defaultWorkspaceId;

  /// 语义层仓储（契约 `05` §5.1.6）。null = 不校验区存在性。
  ///
  /// 注入后，显式指定的 `workspace` 必须在登记表里；否则拒派
  /// （`unregistered_workspace`）。**为什么必须拒**：引擎里不存在的 id 会让
  /// `session/create` 退回裸 cwd 分支、会话进 ungrouped——那正是「产物落在
  /// 不知道哪」的根因，宁可派不出去也不要静默落到错的地方。
  final PartnerWorkspaceStore? workspaceStore;

  /// 报告契约段（由 `worker_prompt.dart` 提供）。
  final String reportContract;

  /// 壳侧生成稳定身份（§2.14.3）：sessionId 与 requestId 都必须由壳生成。
  final String Function() sessionIdFactory;
  final String Function() requestIdFactory;

  /// 派活成立后的登记回调（**RW-24 的生产注册点**）。
  ///
  /// **不在 `dispatch` 里调**：登记必须在 `create` 返回**之前**完成——
  /// 否则「create 已返回、报告已到」的窗口里归属是未知的，而那正是
  /// 一条报告可能被投到错误会话的时刻。
  final DispatcherRegistrar onDispatched;

  /// 建账（同步三步）。**不等待 Worker 产出。**
  Future<AssignmentOutcome> create(CreateAssignmentRequest request) async {
    if (request.isCancelledBeforeCommit?.call() == true) {
      return const AssignmentOutcome(outcome: 'cancelled');
    }
    // ---- 1. 参数校验 ----
    final List<String> errors = request.validate();
    if (errors.isNotEmpty) {
      // 契约 §2.7.3：参数非法抛错，不是返回码。
      throw ArgumentError('create_assignment 参数非法: ${errors.join(', ')}');
    }

    // 空串是由调用方明确选择的无项目，不能在本次投递后半段重新套用默认值。
    final noProject = request.workspace == '';
    if (!request.isLocal &&
        !noProject &&
        request.workspace?.trim().isEmpty == true) {
      throw ArgumentError('invalid_workspace');
    }
    String? targetWorkspace = request.isLocal
        ? 'local'
        : noProject
        ? null
        : request.workspace ?? defaultWorkspaceId;
    if (!request.isLocal && !noProject && workspaceStore != null) {
      if (targetWorkspace != null) {
        final known = await workspaceStore!.findByEngineId(
          request.personaKey,
          targetWorkspace,
        );
        if (known == null || request.workspace == null && !known.isDefault) {
          throw ArgumentError('unregistered_workspace:$targetWorkspace');
        }
      } else {
        final entries = await workspaceStore!.listFor(request.personaKey);
        if (entries.isNotEmpty) {
          final selected = entries
              .where((entry) => entry.isDefault)
              .singleOrNull;
          if (selected == null) throw ArgumentError('no_workspace_selected');
          targetWorkspace = selected.engineWorkspaceId;
        }
      }
    }
    final workspaceId = targetWorkspace ?? 'default';
    ContinuityDecision? continuity;
    if (request.continuityKey != null) {
      final KeyHolderSnapshot? holder = await store.findKeyHolder(
        personaKey: request.personaKey,
        continuityKey: request.continuityKey!,
      );
      continuity = ContinuityKeyResolver.resolve(
        holder: holder,
        workspaceId: workspaceId,
      );
      if (continuity.outcome == ContinuityOutcome.workspaceConflict) {
        throw StateError(continuity.message ?? 'continuity_key 跨 workspace 冲突');
      }
      if (continuity.outcome == ContinuityOutcome.keyBusy) {
        return AssignmentOutcome.fromContinuity(continuity);
      }
    }

    // 前置探测可异步等待；停止后不能再进入第一笔写入或投递。
    if (request.isCancelledBeforeCommit?.call() == true) {
      return const AssignmentOutcome(outcome: 'cancelled');
    }
    // ---- 3. 单事务写 Worker 行 ----
    final String sessionId =
        continuity?.holder?.sessionId ?? sessionIdFactory();
    // **派活方会话要落库**（契约 `05` §5.1.5）：补这一列之前，那个事实只在
    // `PartnerSessionRegistry` 的内存三级回落里，重启即丢。
    //
    // 取值顺序与 `onDispatched` **完全一致**（显式 → 轮次内 → 主对话），
    // 否则「落库的归属」与「内存里报告的归属」会分叉——那比没有更糟。
    //
    // 三处共用同一个解析实现 [resolveDispatcherSessionId]，不各写一遍。
    final String originSessionId = resolveDispatcherSessionId(
      request.dispatcherSessionId,
      personaKey: request.personaKey,
    );
    final String assignmentId = await store.insertWorkerRow(
      personaKey: request.personaKey,
      sessionId: sessionId,
      title: request.title,
      description: request.description,
      continuityKey: request.continuityKey,
      originSessionId: originSessionId,
      // 落库用**解析后**的值（含默认区兜底），不是 `request.workspace`——
      // 否则「实例知道默认区」时落库仍是 null，store 会误标 unresolved。
      // 手机本地 Worker（isLocal）无电脑工作区概念，固定落 'local'，避免误标 unresolved。
      workspaceId: targetWorkspace,
      // 请求的模型随行落库（契约 `02` §2.4.4 第一级）。这里只记「要的是哪个」，
      // 生效与否等 `dispatch` 里施加完再写第二笔。
      modelRequested: request.model,
      // 档位与模型**同一次请求**送下去（契约 `02` §2.4.4 第二条），落库也同批：
      // 记的是「请求了什么」，生效与否等 `dispatch` 里施加完再写第二笔。
      effortRequested: request.effort,
    );

    // ---- 5. 登记派活方（RW-24 的生产注册点）----
    //
    // **必须在返回之前**：`create` 一返回，Worker 就可能开始产出报告；
    // 归属登记晚一步，那个窗口里的报告就没有确定的去处。
    onDispatched(
      workerSessionId: sessionId,
      // 写库等待期间可能有别的轮次进入或退出；登记必须与落库相同。
      dispatcherSessionId: originSessionId,
    );

    // ---- 6. 立刻返回（此处之后的一切都不阻塞调用者）----
    return AssignmentOutcome(
      outcome: continuity?.outcome == ContinuityOutcome.reuse
          ? 'reused'
          : 'created',
      // 两个身份都带回：`assignmentId` 供后续工具用，`sessionId` 供 wire 用。
      assignmentId: assignmentId,
      sessionId: sessionId,
      title: request.title,
      description: request.description,
      activity: 'working',
      // 区要一路带到 `dispatch`：建会话时用它传 `workspaceId`
      // （`session/create` 带 workspaceId 才让该区 path 成为 cwd；裸 cwd 会进 ungrouped）。
      // 取**解析后**的值：实例知道默认区时，未指定区也应落到默认区的身份串。
      workspaceId: targetWorkspace,
      modelRequested: request.model,
      effortRequested: request.effort,
      dispatcherSessionId: originSessionId,
    );
  }

  String firstRequestId(String assignmentId) => enforcePartnerRequestId(
    assignmentId: assignmentId,
    rawRequestId: requestIdFactory(),
  );

  /// 创建时已经解析了目标。指定条件失效时停止首派，保留同一个投递号供对账。
  Future<void> dispatch({
    required AssignmentOutcome created,
    required String? instructions,
    String? requestId,
    List<PendingWorkspaceFile> requiredFiles = const [],
    Future<ModelApplyOutcome> Function()? selectConfirmedModel,
    bool Function()? stillCurrent,
    Future<void> Function()? beforePrompt,
  }) async {
    final sessionId = created.sessionId!;
    final assignmentId = created.assignmentId!;
    final rid = requestId ?? firstRequestId(assignmentId);
    if (rid !=
        enforcePartnerRequestId(
          assignmentId: assignmentId,
          rawRequestId: rid,
        )) {
      throw const DispatchPrerequisiteFailure('invalid-request-id');
    }
    void checkConnection() {
      if (stillCurrent?.call() == false) {
        throw const DispatchPrerequisiteFailure('source-changed');
      }
    }

    checkConnection();
    await _phase(
      'create',
      sessionId,
      () => sessions.createSession(sessionId, workspaceId: created.workspaceId),
    );
    checkConnection();
    final requestedModel = created.modelRequested;
    final effort = created.effortRequested;
    if (requestedModel != null) {
      ModelApplyOutcome outcome;
      try {
        if (selectConfirmedModel == null && applyModel == null) {
          throw const DispatchPrerequisiteFailure('model-unavailable');
        }
        outcome = selectConfirmedModel != null
            ? await selectConfirmedModel()
            : await applyModel!(sessionId, requestedModel, effort);
      } catch (_) {
        outcome = ModelApplyOutcome(
          modelApplied: false,
          effortApplied: effort == null ? null : false,
        );
      }
      await store.setModelOutcome(
        assignmentId,
        applied: outcome.modelApplied,
        effortApplied: outcome.effortApplied,
      );
      if (!outcome.modelApplied) {
        throw const DispatchPrerequisiteFailure('model-not-applied');
      }
    }

    checkConnection();
    String? message = instructions;
    final submitted = uploadFirstAttachments ?? uploadSubmittedAttachments;
    final pending = uploadPendingAttachments;
    if (requiredFiles.isNotEmpty || pending != null) {
      try {
        if (submitted == null && pending == null) {
          throw const DispatchPrerequisiteFailure(
            'attachment-upload-unavailable',
          );
        }
        final uploaded = requiredFiles.isNotEmpty && submitted != null
            ? await submitted(sessionId, requiredFiles)
            : await pending!(sessionId, created.dispatcherSessionId);
        if (requiredFiles.isNotEmpty &&
            (uploaded.length != requiredFiles.length ||
                uploaded.map((f) => f.path.trim()).toSet().length !=
                    uploaded.length ||
                uploaded.indexed.any((entry) {
                  final (index, item) = entry;
                  final expected = requiredFiles[index].sizeBytes;
                  return item.name.trim().isEmpty ||
                      item.path.trim().isEmpty ||
                      item.bytes <= 0 ||
                      expected != null && item.bytes != expected;
                }))) {
          throw const DispatchPrerequisiteFailure('attachment-incomplete');
        }
        if (uploaded.isNotEmpty) {
          message = FirstMessageComposer.withUploadedAttachments(
            instructions: message,
            uploaded: uploaded,
          );
        }
      } on DispatchPrerequisiteFailure {
        rethrow;
      } catch (_) {
        if (requiredFiles.isNotEmpty) {
          throw const DispatchPrerequisiteFailure('attachment-upload-failed');
        }
        // 兼容旧的可选补充材料。没有本轮必需附件时才可忽略。
      }
    }

    checkConnection();
    final body = FirstMessageComposer.compose(
      instructions: message,
      reportContract: reportContract,
      modelId: requestedModel,
    );
    if (beforePrompt != null) await beforePrompt();
    checkConnection();
    await _phase(
      'prompt',
      sessionId,
      () => sessions.prompt(sessionId, body, requestId: rid),
    );
  }

  /// 投递分步留痕：只记步骤名、会话 id 与宿主码/错误类型，不记异常正文。
  Future<void> _phase(
    String phase,
    String sessionId,
    Future<void> Function() body,
  ) async {
    try {
      await body();
    } catch (error) {
      final String? hostCode = _hostCodeOf(error);
      AppLogger.instance.w(
        '派活投递分步失败 phase=$phase session=$sessionId '
        'type=${error.runtimeType} code=${hostCode ?? "unknown"}',
        tag: LogTag.worker,
      );
      rethrow;
    }
  }

  /// 从异常里按鸭子类型读宿主错误码（`lib/worker` 不依赖 wire 包）。
  static String? _hostCodeOf(Object error) {
    try {
      final Object? code = (error as dynamic).code;
      if (code is String && code.isNotEmpty) return code;
    } catch (_) {}
    return null;
  }
}
