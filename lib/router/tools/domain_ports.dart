/// Router 工具面的壳侧领域端口（契约 `02` §2.2.2B 的 T1/T2/T3/T4/T5/T7/T8/T9）。
///
/// **这一文件只声明接口，不含任何数据库、文件、网络实现**。真实实现由 `数据`(05)、
/// `写链`(06)、`业务`(12)、`在场`(07) 各包接入；工具面拿到的永远是窄接口。
/// 这么切的理由不是分层洁癖：Router 的能力边界（RW-2）必须由类型系统说得出——
/// 工具能调到的方法就是这几条，调不到别的东西。
///
/// 两条贯穿全文件的纪律：
///
/// 1. **写须先读（C16，`12` §12.15）**。四条规则逐条落成可执行判据：
///    - W1 改之前必须 `read` 过该记录全文（摘要不算，W3）；
///    - W2 批量逐条校验，有一条没读过就整体拒（不部分执行）；
///    - W4 新增不校验（没有「当前状态」可看）；
///    - 已读集合按会话维护，会话结束清空（§12.15.3）。
///    落点是 [ReadLedger] 与 [WriteContext]：工具层先查一遍（省一次往返，也让
///    「未读即拒」在端口被调用之前就成立），端口实现**必须再查一遍**——
///    `must-read-first` 是领域纪律，不是某个调用方的礼貌。
/// 2. **失败以 [DomainFailure] 表达**，携带稳定码。工具层把它转成
///    [ToolResult.fail]（模型可见），不冒到注册表那层的 `tool_error:`。
library;

import 'dart:async';

import '../input_ref.dart';

/// 领域记录的 JSON 投影。
///
/// 端口返回 JSON 安全的形状（`Map` / `List` / 标量），不是 drift 行对象：
/// 工具结果要直接进模型上下文，行对象带类型名与内部字段会污染 transcript。
typedef DomainRecord = Map<String, Object?>;

/// 写纪律的域号（已读集合按域分桶，任务 `t-1` 与记录 `t-1` 不互相豁免）。
abstract final class ReadDomains {
  static const String task = 'task';
  static const String record = 'record';
  static const String memory = 'memory';
  static const String reminder = 'reminder';
  static const String routine = 'routine';

  static const List<String> all = <String>[
    task,
    record,
    memory,
    reminder,
    routine,
  ];
}

/// 领域失败：只带稳定码。
///
/// 码串里不得出现路径、SQL、正文（`09` 证据纪律）——它直接进模型上下文。
final class DomainFailure implements Exception {
  const DomainFailure(this.code, [this.detail]);

  /// 稳定码，形如 `must-read-first`、`not_found:task`。
  final String code;

  /// 可选的机器可读补充（id 列表之类），同样不得含用户正文。
  final String? detail;

  @override
  String toString() => detail == null ? code : '$code:$detail';
}

/// 已读集合（C16 的可执行载体）。
///
/// 按会话维护：**这就是会话级对象**，不跨会话持久（§12.15.3——跨会话的
/// 「我记得我读过」是模型的错觉，不是事实）。
final class ReadLedger {
  ReadLedger({this.sessionId = 'default'});

  /// 会话号（进审计，不进模型上下文）。
  final String sessionId;

  final Map<String, Set<String>> _read = <String, Set<String>>{};

  /// 记一次「已读全文」。
  ///
  /// 一般情形：摘要调用方**不许**用它（W3）——把只看了摘要的记录算成读过，
  /// 「先读后写」就只剩形式。
  ///
  /// 唯一例外是 T11 的 routine_list：T11 没有单项读工具，摘要不进已读集合
  /// 则 routine_cancel 的 must-read-first 永不可达（见 routine_tools.dart
  /// 的文件头说明）。
  void markRead(String domain, String id) {
    (_read[domain] ??= <String>{}).add(id);
  }

  void markReadAll(String domain, Iterable<String> ids) {
    final Set<String> bucket = _read[domain] ??= <String>{};
    for (final String id in ids) {
      bucket.add(id);
    }
  }

  bool hasRead(String domain, String id) => _read[domain]?.contains(id) ?? false;

  /// 未读的子集（W2 用它构造拒绝消息）。
  List<String> missing(String domain, Iterable<String> ids) => <String>[
        for (final String id in ids)
          if (!hasRead(domain, id)) id,
      ];

  bool allRead(String domain, Iterable<String> ids) =>
      missing(domain, ids).isEmpty;

  /// 已读条目数（审计与测试用）。
  int get count =>
      _read.values.fold<int>(0, (int acc, Set<String> s) => acc + s.length);

  void reset() => _read.clear();
}

/// 一次写调用的上下文。
///
/// 每个写端口方法都带它，这让「先读再写」出现在**方法签名**上而不是注释里：
/// 实现方拿不到一个没有已读证明的写请求，也就没法悄悄跳过这道校验。
final class WriteContext {
  const WriteContext({
    required this.domain,
    required this.targetIds,
    required this.ledger,
    this.batchLimit = maxBatchWrites,
  });

  /// 单次批量修改上限（§12.15.4：100 条）。
  ///
  /// 理由不是性能，是确认卡失效——500 条的改法用户看不完，确认这道闸门等于没有。
  static const int maxBatchWrites = 100;

  final String domain;

  /// 本次要改的 id 集合（新增为空集，W4 不校验）。
  final List<String> targetIds;

  final ReadLedger ledger;

  final int batchLimit;

  /// 批量是否超限。
  bool get batchOverLimit => targetIds.length > batchLimit;

  /// 目标是否都已读过。
  bool get allTargetsRead => ledger.allRead(domain, targetIds);

  /// 未读的 id 列表（供错误消息）。
  List<String> get unreadTargets => ledger.missing(domain, targetIds);

  /// 校验 W2 + 批量上限；违反即抛 [DomainFailure]。
  ///
  /// 新增类写调用请用 [WriteContext.forCreate]（不校验读取）。
  void enforceReadFirst() {
    if (targetIds.isEmpty) return; // W4：新增不校验
    if (batchOverLimit) {
      throw const DomainFailure('batch_over_limit');
    }
    final List<String> unread = unreadTargets;
    if (unread.isNotEmpty) {
      throw DomainFailure('must-read-first', unread.join(','));
    }
  }

  /// 新增用的上下文（W4）。
  static WriteContext forCreate(String domain, ReadLedger ledger) =>
      WriteContext(domain: domain, targetIds: const <String>[], ledger: ledger);
}

/// T1 任务域（契约 §2.2.2B T1；表形状参照 `lib/data/db/tables.dart` 的 `Tasks`）。
///
/// 任务字段闭集（`05` 章）：`id` `listId` `title` `note` `status`(`todo|doing|done|cancelled`)
/// `priority`(0..3) `dueAt` `plannedStart` `plannedEnd` `parentTaskId` `siblingOrder`
/// `checklist` `recurrence` `archivedAt` `deletedAt`。软删，不物理删。
abstract class TaskPort {
  /// 读单条全文。返回 null 表示不存在或已删除。
  ///
  /// **这条是「已读」的唯一来源之一**：实现方在返回全文后，调用链要把它记进
  /// [ReadLedger]（工具层已经记，见 `task_tools.dart`）。
  Future<DomainRecord?> readTask(String taskId);

  Future<List<DomainRecord>> readTasks(List<String> taskIds);

  /// 清单与分组树（`TaskLists` / `TaskListGroups`）。
  Future<List<DomainRecord>> readLists();

  Future<DomainRecord?> readList(String listId);

  Future<DomainRecord> createTask(
    DomainRecord fields, {
    required WriteContext context,
  });

  Future<List<DomainRecord>> createTasks(
    List<DomainRecord> items, {
    required WriteContext context,
  });

  Future<DomainRecord> updateTask(
    String taskId,
    DomainRecord patch, {
    required WriteContext context,
  });

  Future<List<DomainRecord>> updateTasks(
    List<DomainRecord> patches, {
    required WriteContext context,
  });

  /// 删除 = 软删（写 `deletedAt`）。审计链要能回答「这条去哪了」。
  Future<DomainRecord> deleteTask(String taskId, {required WriteContext context});

  /// 移动清单 / 分组，或改兄弟顺序。
  Future<DomainRecord> moveTask(
    String taskId, {
    String? toListId,
    String? toGroupId,
    int? sortOrder,
    required WriteContext context,
  });

  Future<DomainRecord> setTaskParent(
    String taskId,
    String? parentTaskId, {
    required WriteContext context,
  });

  /// 整段重排（一次给全有序 id，避免逐条改时的顺序竞态）。
  Future<DomainRecord> reorderTasks(
    String listId,
    List<String> orderedTaskIds, {
    required WriteContext context,
  });
}

/// T2 记录域（契约 §2.2.2B T2）。
///
/// 记录是全局实体（C2/D5：无 persona 列）。字段闭集见 `Records` 表：
/// `id` `typeKey` `title` `bodyMd` `fieldsJson` `contentSha256` `folder`。
abstract class RecordPort {
  Future<DomainRecord?> readRecord(String recordId);

  Future<List<DomainRecord>> readRecords(List<String> recordIds);

  /// 类型清单（`RecordTypes`，含 schemaJson）。
  Future<List<DomainRecord>> readRecordTypes();

  Future<DomainRecord> createRecord(
    DomainRecord fields, {
    required WriteContext context,
  });

  Future<List<DomainRecord>> createRecords(
    List<DomainRecord> items, {
    required WriteContext context,
  });

  Future<DomainRecord> updateRecord(
    String recordId,
    DomainRecord patch, {
    required WriteContext context,
  });

  Future<List<DomainRecord>> updateRecords(
    List<DomainRecord> patches, {
    required WriteContext context,
  });

  Future<void> deleteRecord(String recordId, {required WriteContext context});
}

/// T3 查询（契约 §2.2.2B T3：只读）。
///
/// **只读是类型约束**：这里没有任何写方法。§2.2.3 的查询边界（查多少、
/// 聚合到什么粒度）由实现方执行，接口只把参数摊开。
abstract class QueryPort {
  /// 按状态 / 日期 / 清单 / 关键词查任务。
  ///
  /// [full] 为真时返回全文并**计入已读集合**（W1/W3：摘要不进已读集）。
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
  });

  /// 按类型 / 文件夹 / 全文查记录。
  Future<List<DomainRecord>> queryRecords({
    String? typeKey,
    String? folder,
    String? keyword,
    bool full = false,
    int limit = 50,
    DateTime? createdFrom,
    DateTime? createdTo,
  });

  /// 按清单树聚合进度（§2.2.3：聚合口径是完成数 / 总数 / 逾期数）。
  Future<DomainRecord> aggregateListProgress({
    String? rootListId,
    DateTime? now,
    int depth = 3,
  });

  /// 查某工作区某天的新增落盘（方案 P2-c；契约 `05` §5.1.6）。
  ///
  /// **这是"不惊动 Worker 就能答状态"的落点**：一次查询就够，不必派活。
  ///
  /// **三态必须原样透传**，不许合并：
  /// - [WorkspaceActivityState.has] 有内容
  /// - [WorkspaceActivityState.none] **确定没有**（空结果是确定结论）
  /// - [WorkspaceActivityState.unknown] **查不到**（根不可读、脚本缺失、超时）
  ///
  /// 把 `unknown` 说成 `none` 就是「拿错结论自信回答」——那比不回答更糟。
  Future<WorkspaceActivityReport> queryWorkspaceActivity({
    String? workspaceKey,
    String? date,
  });
}

/// 工作区当日活动的三态（**不许合并**，见 [QueryPort.queryWorkspaceActivity]）。
enum WorkspaceActivityState {
  /// 有内容。
  has,

  /// **确定没有**：查过了，这个区那天真的没有新增落盘。这是结论，不是失败。
  none,

  /// **查不到**：根不可读 / 脚本缺失 / 超时。**不等于没有**。
  unknown,
}

/// 工作区当日活动的执行器（方案 P2-c）。
///
/// **为什么是函数类型而不是一个类**：实现方（装配层）只需要一个入口，
/// 而 Router 侧不该知道它背后是跑脚本、查宿主、还是读缓存。
/// 三态映射由实现方负责（`tools/ledger_day.py` 的退出码 0/20/其余）。
typedef WorkspaceActivityRunner =
    Future<WorkspaceActivityReport> Function({
      String? workspaceKey,
      String? date,
    });

/// 一次工作区当日活动查询的结果。
class WorkspaceActivityReport {
  const WorkspaceActivityReport({
    required this.state,
    required this.workspaceKey,
    required this.date,
    this.asOf,
    this.count = 0,
    this.totalBytes = 0,
    this.files = const <Map<String, Object?>>[],
    this.reason,
  });

  final WorkspaceActivityState state;
  final String workspaceKey;
  final String date;

  /// 查询时刻（回答必须带「截至 HH:MM」，因为并发写入可能正在进行）。
  final String? asOf;
  final int count;
  final int totalBytes;

  /// 每个文件：`path` / `bytes` / `mtime` / `entry_id` / `writing`。
  final List<Map<String, Object?>> files;

  /// `unknown` 时的原因（稳定码，不含用户正文）。
  final String? reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'state': state.name,
    'workspaceKey': workspaceKey,
    'date': date,
    if (asOf != null) 'asOf': asOf,
    'count': count,
    'totalBytes': totalBytes,
    'files': files,
    if (reason != null) 'reason': reason,
  };
}

/// T4 提醒排程（契约 §2.2.2B T4：只经求值器，`12` §12.4）。
///
/// 关键设计：Router **不写 occurrence 行**，只写「规则」。
/// §12.4.1 原文：「模型只能通过任务/提醒业务写链改变事实，不能直接指挥排程」。
/// 所以这里的写方法是覆盖项（`default|lead|fixed|off`），排程由 [planOccurrences]
/// 这个确定性求值器派生——工具面无法用一次调用「硬塞一个时刻」。
abstract class ReminderPort {
  /// 当前排程（求值器的只读视图）。
  Future<List<DomainRecord>> readSchedule({
    required String fromIso,
    required String toIso,
    String? taskId,
  });

  /// 求值器：按任务时间事实 + 覆盖 + 全局默认产出排程槽。
  ///
  /// 幂等纪律（§12.4.1）：调用方先取消旧排程再重算，每个触发点只允许一条槽。
  Future<List<DomainRecord>> planOccurrences({
    required List<String> taskIds,
    required String fromIso,
    required String toIso,
  });

  /// 写任务的提醒覆盖（`kind`：`default|lead|fixed|off`）。
  Future<DomainRecord> setTaskReminderOverride(
    String taskId, {
    required String kind,
    int? leadMinutes,
    String? fixedTime,
    required WriteContext context,
  });

  Future<void> clearTaskReminderOverride(String taskId, {required WriteContext context});

  /// 全局默认（`ReminderDefaults`：`timedLeadMinutes` 0=准点、`alldayTime` 'HH:mm'）。
  Future<DomainRecord> readDefaults();

  Future<DomainRecord> updateDefaults(
    DomainRecord defaults, {
    required WriteContext context,
  });
}

/// T5 记忆读写（契约 §2.2.2B T5；`04` 章）。
///
/// 写记忆**只能经巩固管线**：Router 提交候选，不直接写 MD 对象。
/// 这里把这条约束表达成方法名——没有 `writeEpisode(...)` 这种直达对象文件的口子。
abstract class MemoryPort {
  Future<List<DomainRecord>> searchMemory({
    required String query,
    List<String>? types,
    int limit = 8,
    DateTime? now,
  });

  /// 读单个心智对象全文（episode / belief / impression_relation / ...）。
  Future<DomainRecord?> readMemoryObject(String objectId);

  /// 常驻索引（MEMORY.md 的投影，§4.4.4）。
  Future<List<DomainRecord>> readResidentIndex({String? personaKey});

  /// 提交候选给巩固管线。返回的是**受理凭据**，不是已落库对象。
  ///
  /// 这一点必须在类型上表达：巩固是异步的，把「受理」当成「已写入」会让
  /// Router 向用户报出一个还不存在的事实。
  Future<DomainRecord> submitMemoryCandidate({
    required String type,
    required DomainRecord payload,
    required List<String> sources,
    required WriteContext context,
  });
}

/// T7 时钟（契约 §2.2.2B T7：确定性）。
///
/// 单独一个端口，而不是让每个时间工具自己去读系统时钟：
/// 求值器与时间工具必须能共用**同一个**注入时刻，否则「同一 `now` 两次调用
/// 结果逐字节相同」这条判据在跨工具时就不成立。
abstract class ClockPort {
  /// 当前时刻（UTC）。
  DateTime nowUtc();

  /// 伙伴的默认 UTC 偏移分钟（`+08:00` → 480）。时区换算的缺省落点。
  int defaultOffsetMinutes();
}

/// 生产时钟。
///
/// 这是 `lib/router/tools/` 里**唯一**允许读系统时钟的地方，而且只读时钟本身
/// （无 IO、无网络）。`compute` 沙箱不碰它——沙箱的时刻一律由调用参数注入。
final class SystemClockPort implements ClockPort {
  const SystemClockPort();

  @override
  DateTime nowUtc() => DateTime.now().toUtc();

  @override
  int defaultOffsetMinutes() => DateTime.now().timeZoneOffset.inMinutes;
}

/// T8 派活控制器（契约 §2.2.2B T8、§2.5.1、§2.7）。
///
/// 这 9 条工具是 **控制平面**，不是 DSH 工具（§2.5.5：我们的 Router 在 Dart 里，
/// 壳侧函数经 wire RPC 驱动 DSH）：
/// `session/create` / `session/prompt`（`mode` 闭集只有 `queue|steer`）/
/// `session/cancel` / `workspace/archiveSession` / `session/list` / `session/page`。
///
/// **必须显式降级的缺口**（§2.5.5，不得假装有）：
/// - `inject`（只补上下文不唤醒）在 wire 面不存在 → [sendAssignmentRequest]
///   的 `contextOnly` 意图必须降级为 `queue` 并在返回值里如实标 `delivery`。
/// - 全双工架构已物理移除阻塞式等待，改由状态通知与节点唤醒回报。
abstract class AssignmentPort {
  /// §2.7：同步建账、异步建会话；**不得等 Worker 出结果**（RW-7）。
  ///
  /// 返回 `{outcome: created|reused|key-busy|capacity, sessionId?, ...}`（§2.7.3）。
  ///
  /// [host] 是派活目标宿主（契约 `02` §2.4.1）：缺省取当前活跃连接的宿主。
  /// 三处必须同一台宿主——工具入参、落库 `worker_assignments.host_id`、
  /// 工作区登记行 `partner_workspaces.host_id`；不一致时返回
  /// `host_workspace_mismatch`，不静默改选。
  /// [kind]：`local`（手机 Worker，壳内执行）| `remote`（远程 Worker，宿主会话），
  /// 缺省 `remote`（契约 `02` §2.4.1 的参数表）。
  ///
  /// [model]：显式指定模型（§2.4.4 的三级策略第一级）。**两端都已接线**：
  /// - 手机 Worker：进程内真钉住，返回体给 `modelApplied` 布尔值；
  /// - 远程 Worker：建会话之后、投递之前调 `session/selectModel`，provider 由
  ///   `session/modelCatalog` 反查（模型 id 唯一命中才取）。
  ///
  /// **没生效不中止投递**：找不到 provider / 同名多个 / 目录读不到 / `selectModel`
  /// 抛错 / 选中结果与请求不一致，这五种情形一律只把 `model_applied` 记 0，
  /// 活照常按会话默认模型跑起来。远程派活的返回体里 `modelApplied` 是 **null**
  /// （投递不 await，此刻还没定），真实结论用 `inspect_assignment` 查
  /// `modelApplied` 与 `modelRequested`（0 与 null 严格分开：0 = 请求了没生效，
  /// null = 没请求过）。
  ///
  /// [effort]：推理档位（§2.4.4 第二、三条）。**必须与 [model] 同时给**——只给
  /// 档位没有模型可依附，实现方应返回 `bad_argument`。档位与模型在同一次
  /// `session/selectModel` 里送达，但**分开记**：`effortApplied` 与
  /// `modelApplied` 是两个三态值，一次调用可能只成一半。
  /// [maxRounds]：手机 Worker 的执行轮次预算上限（契约 `06` 的 Worker 轮数）。
  /// **只对 `kind = 'local'` 有意义**：远程会话的轮数由宿主 agent preset 决定，
  /// 这一层管不到，传了也只落在本地行上。
  ///
  /// 缺省（null）沿用 Worker 自己的默认 12——这是「没提要求」与「要求 12」两种
  /// 不同事实，不要在这里补默认值把它们抹平。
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
  });

  /// §2.8 三种请求模式的落点。[intent]：`nextTurn`(queue) | `intervene`(steer)
  /// | `contextOnly`(wire 无 inject → 降级 queue，返回值如实标 delivery)。
  /// 对已终态（completed/failed/stopped）派活调用时原地重开续办并递增 `reopenCount`。
  Future<DomainRecord> sendAssignmentRequest({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  });

  /// §2.8.5 把一条**已排在** `next-turn` 的消息提升为插队
  /// （`session/updateQueue{kind:'steer'}`）。
  ///
  /// 这条能力存在的理由：投递方发现「刚才那条排到整轮之后」时得能自救，
  /// 而不是等目标把手上这一整轮（可能是半小时）做完。
  ///
  /// 回执 outcome 闭集：`promoted`（附 `verified`）/ `nothing-queued`（队列里没有
  /// 可提升的）/ `steer-unavailable`（轮次已结束或条目已被取走）/ `not-found` /
  /// `host-unreachable`。**只承诺「已从排队挪到插队队列」，不承诺「模型已读到」**：
  /// 宿主 pre-step 拒绝时已 `claim` 的消息可能不落地，壳侧无法感知。
  ///
  /// [assignmentId]：工作线 id 或电脑端 sessionId。
  /// [requestId] / [itemId]：二选一，缺省取该会话 `next-turn` 队首一条。
  Future<DomainRecord> promoteQueuedMessage({
    required String assignmentId,
    String? requestId,
    String? itemId,
  });

  /// §2.13.1 六步停止（顺序不可换，且不得杀引擎）。
  Future<DomainRecord> stopAssignment(String assignmentId);

  /// 一键中止全部在途（本机与/或远程）派活，并立刻清空所有待触发超时唤醒定时器。
  Future<DomainRecord> stopAllAssignments({
    String? reason,
    bool includeLocal = true,
    bool includeRemote = true,
  });

  /// 对派活成果执行验收：`approve` 标记通过并联动通知关联任务；`rework`/`reject`
  /// 附带反馈意见原地重开续办。
  Future<DomainRecord> reviewAssignment({
    required String assignmentId,
    required String decision,
    String? feedback,
  });

  Future<List<DomainRecord>> listAssignments({
    String? activity,
    bool includeArchived = false,
    DateTime? now,
  });

  Future<DomainRecord?> inspectAssignment(String assignmentId);

  /// §2.13.3 归档六步。
  Future<DomainRecord> archiveAssignment(String assignmentId);
}

/// 可选能力：把调度入口核对过的用户原话身份交给真实派工实现。
abstract interface class InputBoundAssignmentPort {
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
  });
}

/// T9 触达（契约 §2.2.2B T9；经触达仲裁 `07` §7.13）。
///
/// 仲裁必须在端口侧：工具面只表达「我要发」，能不能发、走哪个信道、
/// 是否被抑制窗口挡下，是 `07` 的判定。工具层不得自行决定绕过。
abstract class OutreachPort {
  /// 主动气泡（亮屏信道，§7.7）。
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
  });

  /// 系统通知（灭屏/回落信道，§7.8）。
  Future<DomainRecord> sendNotification({
    required String title,
    required String body,
    String? channelKey,
    String? dedupeKey,
  });

  /// 排锁屏唤醒（精确闹钟 → `PartnerWakeActivity`，§7.8.8）。
  Future<DomainRecord> scheduleWake({
    required DateTime at,
    required String reason,
    String? taskId,
    DateTime? now,
  });
}
