/// 十四在用族（T1–T15，T6 退役空号）注册表的组装（契约
/// `docs/spec/06-工具面.md` §6.2 全表；验收 RW-25）。
///
/// `buildRouterToolRegistry()` 是工具面的**唯一装配点**，两条纪律在这上面：
///
/// 1. **零参可调用**。非退役族必须始终齐全（RW-25 的判据是「每个在用族各有可调用实现」），
///    所以端口未接入时不删工具、不缩清单，而是装上 [AbsentTaskPort] 这类
///    「缺席端口」——它的每个方法抛 `no_port:<族号>`。这样：
///    - `specs` 与 `families` 在任何装配状态下都稳定（清单是契约面，不能随接线变动）；
///    - 调用得到一个诚实的稳定码，而不是假成功；
///    - 未接线是**可测试**的事实（有专门用例断言缺席端口不会假装写成功）。
/// 2. **闭集**。这里出现的族只有 T1–T15 去 T6；`RouterToolFamilies.all` 与
///    `registry.families` 必须相等（退役族除外），测试逐条断言。加一族属于契约变更
///    （要先改 `docs/spec/06-工具面.md` §6.2.1）。
///
/// T6 `compute` 已退役：族号保留在闭集里当空号，但不再挂任何工具。
library;

import '../../core/compute/compute_sandbox.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../remote/model_catalog_port.dart';
import '../../remote/session_tool_port.dart';
import '../model_cooldown_store.dart';
import '../session_rotation.dart' show PartnerActivityClock;
import '../tool_api.dart';
import 'assignment_tools.dart';
import 'context_tools.dart';
import 'diary_tools.dart';
import 'domain_ports.dart';
import 'host_question_ports.dart';
import 'host_question_tools.dart';
import 'memory_tools.dart';
import 'model_tools.dart';
import 'outreach_tools.dart';
import 'person_tools.dart';
import 'portrait_tools.dart';
import 'query_tools.dart';
import 'record_tools.dart';
import 'reminder_tools.dart';
import 'routine_tools.dart';
import 'session_tools.dart';
import 'task_tools.dart';
import 'time_tools.dart';

// 端口类型随注册表一起转出：装配层要写 `SessionPort? sessions` / `PersonPort? persons`
// 这两个形参，再各自 import 一次工具层文件只会让装配层的 import 清单越铺越长。
// 这里转出的就是注册表签名里出现的类型，不多不少。
export '../../remote/model_catalog_port.dart' show ModelCatalogPort;
export '../../remote/session_tool_port.dart' show SessionToolPort;
export '../model_cooldown_store.dart' show ModelCooldownStore;
export 'context_tools.dart'
    show AbsentContextPort, ContextPort, ContextToolNames;
export 'diary_tools.dart' show AbsentDiaryPort, DiaryPort, DiaryToolNames;
export 'host_question_ports.dart'
    show HostAskPendingView, HostQuestionOutcome, HostQuestionPort;
export 'host_question_tools.dart' show HostQuestionToolNames;
export 'model_tools.dart' show AbsentModelCatalogPort, ModelToolNames;
export 'person_tools.dart' show PersonPort, AbsentPersonPort, PersonToolPortImpl;
export 'portrait_tools.dart'
    show AbsentPortraitPort, PortraitPort, PortraitToolPortImpl;
export 'routine_tools.dart'
    show AbsentRoutinePort, RoutinePort, RoutineToolNames;
export 'session_tools.dart' show SessionPort, AbsentSessionPort;

/// 组装十四在用族（T1–T15，T6 退役空号）注册表。所有端口都可省略（省略即装缺席实现）。
RouterToolRegistry buildRouterToolRegistry({
  TaskPort? tasks,
  RecordPort? records,
  QueryPort? query,
  ReminderPort? reminders,
  MemoryPort? memory,
  ClockPort? clock,
  AssignmentPort? assignments,
  /// T8 伙伴代答端口。省略时回落进程级持有器 [HostQuestionPorts.current]，
  /// 仍未装则用缺席实现（`no_port:T8`）。装配层只需在启动时装一次，
  /// 两个 assemble 调用点都不用改签名。
  HostQuestionPort? hostQuestions,
  OutreachPort? outreach,
  /// T10 会话管理端口。省略即装 `AbsentSessionPort`（`no_port:T10`）。
  ///
  /// **由调用方注入，不在这里构造**：真实实现要包宿主会话接口，
  /// 而工具层不碰传输层（RW-2 的反向断言）。
  SessionPort? sessions,
  /// T10 的**只读**镜像视图来源（v1.6 起已移除三态控制权，仅补全工作线与镜像信息）。
  HostSessionMirrorStore? sessionMirrors,
  /// 观察器与审批桥的同步取值口（v1.1-W4，契约 `02` §2.8.6 的七键里
  /// `running` / `waitingChildren` / `pendingAsksCount` 三键的来源）。
  ///
  /// **由调用方注入，不在这里构造**：它背后是宿主会话观察器（要开 `DshClient.watch`）
  /// 与审批桥，都在传输层，工具层不碰。省略时三键如实给 null / false / 0。
  HostSessionViewSource? sessionHostView,
  /// T14 人物关系端口。省略即装 `AbsentPersonPort`（`no_port:T14`）。
  PersonPort? persons,
  /// T12 模型目录端口。省略即装 `AbsentModelCatalogPort`（`no_port:T12`）。
  ///
  /// **与 T10 同：由调用方注入**——目录来自宿主 `session/modelCatalog`，
  /// 工具层不碰 DSH 客户端。
  ModelCatalogPort? models,
  /// T12 的本机冷却表（D59-COOL）：`list_worker_models` 的 `cooldownUntil`
  /// 从这里读。**装配层必须把与 `HttpRouterModelClient` 同一个实例传进来**，
  /// 否则工具面看到的是另一张空表，「观察到限流」这条链路就断了。
  /// 省略即无名观察源，`cooldownUntil` 恒 null（键仍在）。
  ModelCooldownStore? cooldowns,
  /// T13 画像端口。省略即装 `AbsentPortraitPort`（`no_port:T13`）。
  ///
  /// 与 T14 同：数据在手时装配层自己造（见 `RouterAssembler`），
  /// 只有拿不到数据层的调用方（如测试）才让它缺省。
  PortraitPort? portraits,
  /// T11 重复任务端口。省略即装 `AbsentRoutinePort`（`no_port:T11`）。
  RoutinePort? routines,
  /// T13 日记端口。省略即装 `AbsentDiaryPort`（`no_port:T13`）。
  DiaryPort? diaries,
  /// T15 上下文工作台端口。省略即装 `AbsentContextPort`（`no_port:T15`）。
  ContextPort? context,
  /// 深夜窗口 `awakeSinceEvening` 上一轮活动时刻读取口；缺省走
  /// [PartnerActivityClock.shared.previousActivityForCurrentTurn]，
  /// 避免被当前轮发言时刻覆写导致「静默一整晚后 03:00 首句」恒判 `true`。
  DateTime? Function()? lastUserActivityReader,
  ReadLedger? ledger,
  // computeLimits 是死形参：T6 退役后没有工具消费它；保留只为不动 test/router/tools/fake_ports.dart 与 spec §6.6.2 记录的签名。
  ComputeSandboxLimits? computeLimits,
}) {
  final ReadLedger readLedger = ledger ?? ReadLedger();
  final ClockPort effectiveClock = clock ?? const SystemClockPort();
  final DateTime? Function() effectiveActivityReader =
      lastUserActivityReader ??
      () => PartnerActivityClock.shared.previousActivityForCurrentTurn;
  return RouterToolRegistry(<RouterTool>[
    ...buildTaskTools(
      port: tasks ?? const AbsentTaskPort(),
      ledger: readLedger,
      clock: effectiveClock,
      lastUserActivityReader: effectiveActivityReader,
    ),
    ...buildRecordTools(
      port: records ?? const AbsentRecordPort(),
      ledger: readLedger,
    ),
    ...buildQueryTools(port: query ?? const AbsentQueryPort(), ledger: readLedger),
    ...buildReminderTools(
      port: reminders ?? const AbsentReminderPort(),
      ledger: readLedger,
      clock: effectiveClock,
      lastUserActivityReader: effectiveActivityReader,
    ),
    ...buildMemoryTools(port: memory ?? const AbsentMemoryPort(), ledger: readLedger),
    ...buildTimeTools(
      clock: effectiveClock,
      lastUserActivityReader: effectiveActivityReader,
    ),
    ...buildAssignmentTools(port: assignments ?? const AbsentAssignmentPort()),
    ...buildHostQuestionTools(
      port: hostQuestions ?? HostQuestionPorts.current ?? const AbsentHostQuestionPort(),
    ),
    ...buildOutreachTools(port: outreach ?? const AbsentOutreachPort()),
    ...buildSessionTools(
      port: sessions ?? const AbsentSessionPort(),
      ledger: readLedger,
      mirrorStore: sessionMirrors,
      hostSessionView: sessionHostView,
    ),
    ...buildPersonTools(
      port: persons ?? const AbsentPersonPort(),
      ledger: readLedger,
    ),
    ...buildModelTools(port: models, cooldowns: cooldowns),
    ...buildPortraitTools(port: portraits ?? const AbsentPortraitPort()),
    ...buildRoutineTools(
      port: routines ?? const AbsentRoutinePort(),
      ledger: readLedger,
    ),
    ...buildDiaryTools(port: diaries ?? const AbsentDiaryPort()),
    ...buildContextTools(port: context ?? const AbsentContextPort()),
  ]);
}

/// 注册表自校验：非退役族齐全、退役族为空、闭集、无重名。
///
/// 装配错了要在启动期炸出来，而不是等模型调到第 30 个工具才发现少了一族。
/// 返回的问题描述列表为空表示通过。
///
/// **为什么必须跳过 [RouterToolFamilies.retired]**：`registry.families` 是从
/// `specs` 派生的（没有工具就没有这个族），T6 永远不出现。若照旧对 `all`
/// 逐族查「在不在」，T6 会恒报 `missing_family:T6`——那不是装配错，是设计。
/// 退役族的正确判据是**反向**的：它必须不在 `families` 里。
List<String> validateRouterRegistry(RouterToolRegistry registry) {
  final List<String> problems = <String>[];
  final Set<String> families = registry.families;

  // 每族工具数（一次遍历，族内计数）。
  final Map<String, int> perFamily = <String, int>{};
  for (final ToolSpec spec in registry.specs) {
    perFamily[spec.family] = (perFamily[spec.family] ?? 0) + 1;
  }

  for (final String family in RouterToolFamilies.all) {
    final bool retired = RouterToolFamilies.isRetired(family);
    final bool present = families.contains(family);
    if (retired) {
      // 退役族：族号仍在闭集里，但一个工具都不许有。
      if (present || (perFamily[family] ?? 0) > 0) {
        problems.add('retired_family_in_use:$family');
      }
      continue;
    }
    if (!present) {
      problems.add('missing_family:$family');
      continue;
    }
    if ((perFamily[family] ?? 0) == 0) {
      problems.add('empty_family:$family');
    }
  }
  for (final String family in families) {
    if (!RouterToolFamilies.isKnown(family)) {
      problems.add('unknown_family:$family');
    }
  }
  final List<String> names = <String>[
    for (final ToolSpec spec in registry.specs) spec.name,
  ];
  if (names.toSet().length != names.length) {
    problems.add('duplicate_tool_name');
  }
  return problems;
}

// ---------------------------------------------------------------------------
// 缺席端口
// ---------------------------------------------------------------------------

/// 每个方法都抛 `no_port:<族>` 的端口占位。
///
/// 为什么不返回空集合：空集合是**假成功**——模型查到 0 条任务，会当成
/// 「今天没安排」汇报给用户。稳定码让它知道这条能力还没接上，该派 Worker 或该等实现。
class AbsentTaskPort implements TaskPort {
  const AbsentTaskPort();

  Never _absent() => throw const DomainFailure('no_port:T1');

  @override
  Future<DomainRecord?> readTask(String taskId) => _absent();

  @override
  Future<List<DomainRecord>> readTasks(List<String> taskIds) => _absent();

  @override
  Future<List<DomainRecord>> readLists() => _absent();

  @override
  Future<DomainRecord?> readList(String listId) => _absent();

  @override
  Future<DomainRecord> createTask(
    DomainRecord fields, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> createTasks(
    List<DomainRecord> items, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> updateTask(
    String taskId,
    DomainRecord patch, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> updateTasks(
    List<DomainRecord> patches, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> deleteTask(
    String taskId, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> moveTask(
    String taskId, {
    String? toListId,
    String? toGroupId,
    int? sortOrder,
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> setTaskParent(
    String taskId,
    String? parentTaskId, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> reorderTasks(
    String listId,
    List<String> orderedTaskIds, {
    required WriteContext context,
  }) =>
      _absent();
}

class AbsentRecordPort implements RecordPort {
  const AbsentRecordPort();

  Never _absent() => throw const DomainFailure('no_port:T2');

  @override
  Future<DomainRecord?> readRecord(String recordId) => _absent();

  @override
  Future<List<DomainRecord>> readRecords(List<String> recordIds) => _absent();

  @override
  Future<List<DomainRecord>> readRecordTypes() => _absent();

  @override
  Future<DomainRecord> createRecord(
    DomainRecord fields, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> createRecords(
    List<DomainRecord> items, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> updateRecord(
    String recordId,
    DomainRecord patch, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> updateRecords(
    List<DomainRecord> patches, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<void> deleteRecord(String recordId, {required WriteContext context}) =>
      _absent();
}

class AbsentQueryPort implements QueryPort {
  const AbsentQueryPort();

  Never _absent() => throw const DomainFailure('no_port:T3');

  @override
  Future<List<DomainRecord>> queryTasks({
    List<String>? status,
    String? dueFrom,
    String? dueTo,
    String? listId,
    String? groupId,
    String? keyword,
    bool full = false,
    int limit = 50,
    DateTime? now,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> queryRecords({
    String? typeKey,
    String? folder,
    String? keyword,
    bool full = false,
    int limit = 50,
    DateTime? createdFrom,
    DateTime? createdTo,
  }) =>
      _absent();

  @override
  Future<DomainRecord> aggregateListProgress({
    String? rootListId,
    DateTime? now,
    int depth = 3,
  }) =>
      _absent();

  /// 未装配查询端口时返回 **`unknown` 而不是空报告**（方案 P2-c）。
  ///
  /// 为什么不能返回 `none`：那会让伙伴把「端口没接」说成「今天没干活」。
  /// `unknown` 带稳定码，伙伴只能说「查不到」——诚实失败优于自信撒谎。
  @override
  Future<WorkspaceActivityReport> queryWorkspaceActivity({
    String? workspaceKey,
    String? date,
  }) async => WorkspaceActivityReport(
    state: WorkspaceActivityState.unknown,
    workspaceKey: workspaceKey ?? '',
    date: date ?? '',
    reason: 'no_port:T3',
  );
}

class AbsentReminderPort implements ReminderPort {
  const AbsentReminderPort();

  Never _absent() => throw const DomainFailure('no_port:T4');

  @override
  Future<List<DomainRecord>> readSchedule({
    required String fromIso,
    required String toIso,
    String? taskId,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> planOccurrences({
    required List<String> taskIds,
    required String fromIso,
    required String toIso,
  }) =>
      _absent();

  @override
  Future<DomainRecord> setTaskReminderOverride(
    String taskId, {
    required String kind,
    int? leadMinutes,
    String? fixedTime,
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<void> clearTaskReminderOverride(
    String taskId, {
    required WriteContext context,
  }) =>
      _absent();

  @override
  Future<DomainRecord> readDefaults() => _absent();

  @override
  Future<DomainRecord> updateDefaults(
    DomainRecord defaults, {
    required WriteContext context,
  }) =>
      _absent();
}

class AbsentMemoryPort implements MemoryPort {
  const AbsentMemoryPort();

  Never _absent() => throw const DomainFailure('no_port:T5');

  @override
  Future<List<DomainRecord>> searchMemory({
    required String query,
    List<String>? types,
    int limit = 8,
    DateTime? now,
  }) =>
      _absent();

  @override
  Future<DomainRecord?> readMemoryObject(String objectId) => _absent();

  @override
  Future<List<DomainRecord>> readResidentIndex({String? personaKey}) => _absent();

  @override
  Future<DomainRecord> submitMemoryCandidate({
    required String type,
    required DomainRecord payload,
    required List<String> sources,
    required WriteContext context,
  }) =>
      _absent();
}

class AbsentAssignmentPort implements AssignmentPort {
  const AbsentAssignmentPort();

  Never _absent() => throw const DomainFailure('no_port:T8');

  @override
  Future<DomainRecord> createAssignment({
    required String title,
    required String description,
    String? instructions,
    String? continuityKey,
    String? kind,
    String? model,
    String? effort,
    String? workspace,
    String? host,
    String? linkedTaskId,
    DateTime? now,
    int? maxRounds,
    String? noteId,
  }) =>
      _absent();

  @override
  Future<DomainRecord> sendAssignmentRequest({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  }) =>
      _absent();

  @override
  Future<DomainRecord> promoteQueuedMessage({
    required String assignmentId,
    String? requestId,
    String? itemId,
  }) => _absent();

  @override
  Future<DomainRecord> stopAssignment(String assignmentId) => _absent();

  @override
  Future<DomainRecord> stopAllAssignments({
    String? reason,
    bool includeLocal = true,
    bool includeRemote = true,
  }) =>
      _absent();

  @override
  Future<DomainRecord> reviewAssignment({
    required String assignmentId,
    required String decision,
    String? feedback,
  }) =>
      _absent();

  @override
  Future<List<DomainRecord>> listAssignments({
    String? activity,
    bool includeArchived = false,
    DateTime? now,
  }) =>
      _absent();

  @override
  Future<DomainRecord?> inspectAssignment(String assignmentId) => _absent();

  @override
  Future<DomainRecord> archiveAssignment(String assignmentId) => _absent();
}

class AbsentOutreachPort implements OutreachPort {
  const AbsentOutreachPort();

  Never _absent() => throw const DomainFailure('no_port:T9');

  @override
  Future<DomainRecord> sendBubble({
    required String text,
    String? sessionId,
    List<DomainRecord>? actions,
    int priority = 0,
    String? dedupeKey,
    String? category,
    String? taskId,
    String? occurrenceId,
    int? durationMs,
    bool important = false,
  }) =>
      _absent();

  @override
  Future<DomainRecord> sendNotification({
    required String title,
    required String body,
    String? channelKey,
    String? dedupeKey,
  }) =>
      _absent();

  @override
  Future<DomainRecord> scheduleWake({
    required DateTime at,
    required String reason,
    String? taskId,
    DateTime? now,
  }) =>
      _absent();
}

// ---------------------------------------------------------------------------
// 传输层适配（T10）
// ---------------------------------------------------------------------------

/// 把 `lib/remote` 的会话端口接到 Router 侧的 [SessionPort]。
///
/// 为什么要有这一层：`lib/remote` 不许 import `lib/router`（反向依赖会让
/// 传输层被工具面绑架），所以 [SessionToolPort] 不能直接 implements
/// [SessionPort]。桥只做两件事：转发五个方法、把传输层的稳定码异常翻译成
/// 工具层的 [DomainFailure]——失败码过了这一步才是工具面认得的形状。
///
/// ## 归档成功之后要补一笔账（契约 `02` §2.8.4）
///
/// 宿主侧归档只改宿主自己的会话集合，回执里那个 `archivedAt` 是**壳侧拿本机
/// 时钟现编的串**（`session/archive` 只回集合，不回时间）。伙伴库
/// `partner_sessions.archived_at` 谁都不写，于是「这条会话什么时候被归档」
/// 在壳这边没有记录——而报告来源标注恰恰只认这一列。
///
/// 故把「归档后记账」做成注入回调 [onArchived]：桥不 import 数据库（工具层
/// 不碰 `lib/data/db`），由装配层把 `PartnerSessionRegistry.markArchived` 接进来。
///
/// **记账失败不算归档失败**：宿主已经归档了，回执也已确认，这时把一次成功
/// 报成失败会让调用方重试一次注定 `bad_argument:sessionId` 的归档。
/// 回调抛什么都吞掉，只记一行类型。**归档本身失败时一次都不调**——
/// 没归档成功就写归档时间，等于在库里编造事实。
final class SessionToolPortBridge implements SessionPort {
  const SessionToolPortBridge(this._port, {this.onArchived});

  final SessionToolPort _port;

  /// 归档成功（宿主已确认）之后补写伙伴库的钩子（见类注释）。
  final Future<void> Function(String sessionId)? onArchived;

  Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on SessionHostGatewayException catch (error) {
      throw DomainFailure(error.code, error.detail);
    }
  }

  @override
  Future<DomainRecord> listSessions({
    required String scope,
    required int limit,
    String? cursor,
  }) => _guard(
    () => _port.listSessions(scope: scope, limit: limit, cursor: cursor),
  );

  @override
  Future<DomainRecord?> readSession(
    String sessionId, {
    required int fromSeq,
    required int maxMessages,
    required bool includeToolResults,
  }) => _guard(
    () => _port.readSession(
      sessionId,
      fromSeq: fromSeq,
      maxMessages: maxMessages,
      includeToolResults: includeToolResults,
    ),
  );

  @override
  Future<DomainRecord> archiveSession(
    String sessionId, {
    required String confirmTitle,
  }) async {
    final DomainRecord archived = await _guard(
      () => _port.archiveSession(sessionId, confirmTitle: confirmTitle),
    );
    final Future<void> Function(String sessionId)? hook = onArchived;
    if (hook != null) {
      try {
        await hook(sessionId);
      } catch (error) {
        // 只记会话 id 与类型：不记标题、不记异常正文（日志纪律）。
        AppLogger.instance.w(
          '归档记账失败 session=$sessionId type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    return archived;
  }
}
