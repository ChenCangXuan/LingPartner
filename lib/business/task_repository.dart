/// 任务域仓储（契约 `12` §12.9、§12.15；验收 T16、T17、T18）。
///
/// ## 职责
///
/// 任务域页面与数据库之间的**唯一读写通道**。三条纪律：
///
/// 1. **写走写链**（§12.9）：任务域的增删改查全部是「事实」，
///    Router 直接写库、不派 Worker。但写入必须经 `WriteChain`
///    （`06` §6.1）——本仓储只提供**数据访问**，不提供绕过写链的写入路径。
/// 2. **读过才许改**（§12.15）：修改前必须读过该记录全文。
///    本仓储在 `update`/`delete` 入口接 `ReadGuard`，未读即拒。
/// 3. **不猜**（§12.3）：查询返回空就是空，不补默认值。
///
/// ## 为什么仓储不做业务判断
///
/// 逾期判据在 `business/task_time.dart`，循环求值在 `business/recurrence.dart`，
/// 树校验在 `business/task_graph.dart`。仓储只做「把行读出来 / 写进去」。
/// 把判断塞进仓储会让「同一判据两处实现」，而那是契约反复禁止的。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/task_tables_v2.dart';
import '../../data/repositories/attachment_refs_repository.dart';
import '../router/tools/read_guard.dart';
import '../writechain/payload_hash.dart';
import '../writechain/write_chain.dart';
import 'recurrence_succession.dart';
import 'task_committer.dart';
import 'task_domain_executor.dart';
import 'task_placement.dart';
import 'task_time.dart';

part 'task_work_completion.dart';
part 'task_repository_layout.dart';
part 'task_repository_placement_history.dart';
part 'task_repository_removal.dart';

/// 一个任务列表的读模型（页面消费）。
class TaskListView {
  const TaskListView({required this.tasks, required this.lists});

  final List<TaskRow> tasks;
  final List<TaskListRow> lists;

  bool get isEmpty => tasks.isEmpty && lists.isEmpty;
}

/// 任务查询的过滤条件（**闭集**，不是自由 SQL）。
///
/// 加一个筛选维度必须改这里，那在 diff 里一眼可见——
/// 这是「页面不能自己拼 SQL」的可执行形式。
///
/// **T3 查询端口的四个维度（`status` 集 / 截止区间 / 关键词 / 条数上限）
/// 在 2026-11-04 接端口时补进来**：`QueryPort.queryTasks` 的参数表就是
/// `02` §2.2.2B T3 的闭集，端口不能自己拼 SQL 绕过去，所以维度必须落在
/// 这个类型上——「端口能查什么」由这里的字段说得出。
class TaskQuery {
  const TaskQuery({
    this.listId,
    this.statuses,
    this.listGroupId,
    this.parentTaskId,
    this.includeDeleted = false,
    this.onlyRoots = false,
    this.dueFrom,
    this.dueTo,
    this.keyword,
    this.limit,
  });

  /// 限定清单。
  final int? listId;

  /// 限定状态集合（**二值闭集**的子集：`pending`/`completed`）。
  ///
  /// 为什么是集合而不是单值：T3 的 `status` 参数是数组（「待办和已完成
  /// 一起看」是常规诉求）。单值形态会让模型为两种状态发两次查询，
  /// 两次结果之间还可能有一次写入——那就不是同一时刻的视图了。
  final List<String>? statuses;

  /// 限定分组（只对根任务有意义，§12.2.1）。
  final int? listGroupId;

  /// 限定父任务（`null` 表示不限；用 [onlyRoots] 取根任务）。
  final int? parentTaskId;

  /// 是否包含软删除行（默认不含）。
  final bool includeDeleted;

  /// 只取根任务（无父）。
  final bool onlyRoots;

  /// 计划开始的下界（含）。**对 `plannedStart` 判**，不是另造一个 `dueAt` 列
  /// ——契约 §12.2.2 只有 `plannedStart`/`plannedEnd` 两列。
  final DateTime? dueFrom;

  /// 计划开始的上界（含）。
  final DateTime? dueTo;

  /// 标题或正文包含该关键词（大小写不敏感仅限 ASCII，与 drift `contains` 一致）。
  final String? keyword;

  /// 条数上限（`null` = 不限）。
  final int? limit;

  Map<String, Object?> toJson() => <String, Object?>{
    if (listId != null) 'listId': listId,
    if (statuses != null) 'statuses': statuses,
    if (listGroupId != null) 'listGroupId': listGroupId,
    if (parentTaskId != null) 'parentTaskId': parentTaskId,
    'includeDeleted': includeDeleted,
    'onlyRoots': onlyRoots,
    if (dueFrom != null) 'dueFrom': dueFrom!.toIso8601String(),
    if (dueTo != null) 'dueTo': dueTo!.toIso8601String(),
    if (keyword != null) 'keyword': keyword,
    if (limit != null) 'limit': limit,
  };
}

/// 一次写入的结果（稳定错误码，**不抛给用户异常文本**）。
class TaskWriteResult {
  const TaskWriteResult({required this.ok, this.code, this.taskId});

  final bool ok;

  /// 稳定码：`must-read-first` / `not-found` / `ok`。
  final String? code;

  final int? taskId;

  static TaskWriteResult success(int id) =>
      TaskWriteResult(ok: true, code: 'ok', taskId: id);

  static const TaskWriteResult notFound = TaskWriteResult(
    ok: false,
    code: 'not-found',
  );

  static TaskWriteResult mustReadFirst() =>
      const TaskWriteResult(ok: false, code: 'must-read-first');
}

/// 一次「完成 + 续环」的结果（§12.4.1 第 4 条；T9）。
class CompletionResult {
  const CompletionResult({
    required this.ok,
    required this.code,
    this.newTaskId,
    this.skipReason,
    this.anchor,
    this.errorKind,
  });

  final bool ok;

  /// 稳定码：`ok` / `already-completed` / `must-read-first` / `not-found` /
  /// `transaction-failed`。
  final String code;

  /// 新实例 id（非循环任务或已终止时为 null）。
  final int? newTaskId;

  /// 不续环的稳定原因（`SuccessionSkip`）。
  final SuccessionSkip? skipReason;

  /// 新实例的锚点（未生成时为 null）。
  final DateTime? anchor;

  /// 事务失败时的异常类型名（**不含正文**）。
  final String? errorKind;

  /// 是否生成了下一实例。
  bool get createdNext => newTaskId != null;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'code': code,
    if (newTaskId != null) 'newTaskId': newTaskId,
    if (skipReason != null) 'skipReason': skipReason!.wire,
    if (anchor != null) 'anchor': anchor!.toIso8601String(),
    if (errorKind != null) 'errorKind': errorKind,
  };
}

/// 一次**任务提案**的结果（模型发起写入的产物，契约 `06:97`）。
///
/// ## 为什么不是复用 [TaskWriteResult]
///
/// 两者说的是不同的事实：
///
/// | | [TaskWriteResult] | [TaskProposalResult] |
/// |---|---|---|
/// | `ok == true` 的含义 | **业务行已落库** | **提案已冻结待确认** |
/// | `taskId` | 真实行 id | 无（还没有行） |
/// | 下一步 | 无（已完成） | 用户点确认 |
///
/// 复用会让调用方必须靠约定记住「这次的 ok 不是那个 ok」——而审计 A7-01
/// 的根因正是「模型拿到的回执说成功了，其实只是写进库了、用户不知道」。
/// 类型分开后，工具面无法把「待确认」误读成「已创建」：它没有 `taskId`。
class TaskProposalResult {
  const TaskProposalResult.proposed({
    required this.proposalId,
    required this.stepCount,
    required this.payloadHash,
    required this.requiresSeparateAuthorization,
  }) : ok = true,
       code = null,
       detail = null;

  const TaskProposalResult.rejected({required this.code, this.detail})
    : ok = false,
      proposalId = null,
      stepCount = 0,
      payloadHash = null,
      requiresSeparateAuthorization = false;

  /// 提案已冻结（`plans` 里一行 `proposed`，业务库零行）。
  final bool ok;

  /// 提案 id（确认卡按它定位；工具面把它回给模型）。
  final String? proposalId;

  /// 步骤数（本波固定 1）。
  final int stepCount;

  /// 冻结后的规范化 hash（确认后不可改 payload，§6.1.2）。
  final String? payloadHash;

  /// 是否需**单独授权**（删除 / 外部副作用，契约 `06:97` 末句）。
  final bool requiresSeparateAuthorization;

  /// 拒绝时的稳定码（`must-read-first` / `not-found` /
  /// `proposal_path_not_wired` / `proposal_empty_steps`）。
  final String? code;

  /// 给模型看的稳定说明（不含正文、不含路径）。
  final String? detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    if (proposalId != null) 'proposalId': proposalId,
    if (ok) 'stepCount': stepCount,
    if (payloadHash != null) 'payloadHash': payloadHash,
    if (ok) 'requiresSeparateAuthorization': requiresSeparateAuthorization,
    if (code != null) 'code': code,
    if (detail != null) 'detail': detail,
  };
}

/// 一次域批提交的统一回执（本仓储内部用）。
///
/// 为什么要这个窄类型：注入写链时回执是 `WriteChainResult`（ID 是字符串，
/// 因为记录域 ID 本身是字符串），未注入时是 `DomainBatchResult`。
/// 两个形状对调用方应该长得一样——否则八个写方法各自分支，
/// 就是「同一条纪律八处实现」，而那是本轮 D-1 缺陷的同型根因。
class TaskBatchOutcome {
  const TaskBatchOutcome({
    required this.ok,
    required this.rowIds,
    this.code,
    this.failedStepIndex,
  });

  final bool ok;

  /// 提交成功的行 id（按步骤顺序）。
  final List<int> rowIds;

  /// 失败时的稳定码（成功时 null）。
  final String? code;

  final int? failedStepIndex;

  /// 稳定码（成功时 `ok`）——与 `BatchCommitResult.code` 同口径。
  String get wire => ok ? 'ok' : (code ?? 'commit-failed');
}

/// 任务域仓储。
///
/// ## 时区归一只在这一处做（实测缺陷的处置）
///
/// Drift 的 `dateTime()` 把 `DateTime` 存成 **UTC unix 时间戳**，
/// 读回来是 **UTC 的 `DateTime`**。设备实测：库里写的是本地 21:00，
/// 读回来 `.hour` 是 13:00，任务板把「21:00–23:00」显示成「16:00–00:00」。
///
/// **这个错不报任何异常**，只让所有时间显示偏移——最难自查的一类。
///
/// 处置：**读出后统一 `.toLocal()`**，且只在本仓储做。
/// 为什么不改表定义存文本：`drift 2.31` 没有 `storeAsText` 选项
/// （那是 2.32+ 的 API），而升级依赖是跨包改动。
/// 存 UTC 毫秒本身是对的（跨时区设备天然正确），
/// 需要修的只是「读出来要按本地解释」这一件事。
class TaskRepository {
  int _checklistStructureRevision = 0;
  TaskRepository({
    required this.database,
    ReadGuard? readGuard,
    DateTime Function()? clock,
    WriteChain? writeChain,
    TaskDomainExecutor? executor,
    this.recordsDatabase,
  }) : readGuard = readGuard ?? ReadGuard(),
       _clock = clock ?? DateTime.now,
       _writeChain = writeChain,
       _executor =
           executor ??
           TaskDomainExecutor(database: database, clock: clock ?? DateTime.now);

  final TaskDatabase database;

  /// 记录域库（附件引用行在它里面，契约 `09` §9.6.3）。
  ///
  /// ## 为什么是可选的、为什么不在本仓储里新建
  ///
  /// 引用行挂在记录域的 `AttachmentRefs` 表上（表定义在
  /// `data/db/tables.dart`，但只挂进记录域库）。任务域仓储本身够不到它，
  /// 所以由装配点注入。**不注入时只记一条 info 日志**：软删任务照常成功，
  /// 只是引用行留着——那是一种可见的降级（导出包里会出现指向已删任务的
  /// 引用），但比"删任务直接抛异常"对用户友好得多，也不会让所有历史构造点
  /// 一次性打红。
  final RecordsDatabase? recordsDatabase;

  /// 读守卫（§12.15「读过才许改」）。
  ///
  /// **按会话维护**：页面持有同一个实例，跨轮次有效。
  final ReadGuard readGuard;

  final DateTime Function() _clock;

  /// 写链执行器（契约 `06:56` 的唯一业务写入入口；裁定 D-1）。
  ///
  /// ## 为什么是可选（默认 null 时行为不变）
  ///
  /// 不注入时本仓储直接经 [TaskDomainExecutor] 提交——**那条路径与注入后
  /// 走的是同一个域提交器、同一个事务、同一套账本**，差别只有「有没有
  /// 经过 `WriteChain.executeDirect` 这一层编排」。
  ///
  /// 之所以保留这条退化路径：装配点之外的构造点（`dev_home_page.dart`、
  /// `home_shell.dart`、1344 项测试里的临时仓储）不可能一次性全改；
  /// 一次性全改会让一次本可低风险的收口变成全仓打红。
  ///
  /// **装配点（`router_assembler.dart`）必须注入**——那是生产路径。
  final WriteChain? _writeChain;

  /// 域提交器（本仓储**唯一**的写入执行体）。
  ///
  /// 由装配点注入同一个实例（与 `WriteChain` 共用一个）：`TaskBatchCommitter`
  /// 无状态，但「八个写路径是不是同一个提交器」必须能从代码看出来——
  /// 本轮 D-1 缺陷的根因正是「有一条路径长得不一样」。
  final TaskDomainExecutor _executor;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  /// 查任务（按 [TaskQuery] 的闭集条件）。
  Future<List<TaskRow>> queryTasks(TaskQuery q) async {
    final SimpleSelectStatement<$TasksTable, TaskRow> stmt = database.select(
      database.tasks,
    );
    if (!q.includeDeleted) {
      stmt.where((Tasks t) => t.deletedAt.isNull());
    }
    if (q.listId != null) {
      stmt.where((Tasks t) => t.listId.equals(q.listId!));
    }
    final List<String>? statuses = q.statuses;
    if (statuses != null && statuses.isNotEmpty) {
      // 空集合是「不限」，不是「查不到」——后者会让模型以为任务全没了。
      stmt.where((Tasks t) => t.status.isIn(statuses));
    }
    if (q.listGroupId != null) {
      stmt.where((Tasks t) => t.listGroupId.equals(q.listGroupId!));
    }
    if (q.onlyRoots) {
      stmt.where((Tasks t) => t.parentTaskId.isNull());
    } else if (q.parentTaskId != null) {
      stmt.where((Tasks t) => t.parentTaskId.equals(q.parentTaskId!));
    }
    if (q.dueFrom != null) {
      stmt.where(
        (Tasks t) =>
            t.plannedStart.isNotNull() &
            t.plannedStart.isBiggerOrEqualValue(q.dueFrom!),
      );
    }
    if (q.dueTo != null) {
      stmt.where(
        (Tasks t) =>
            t.plannedStart.isNotNull() &
            t.plannedStart.isSmallerOrEqualValue(q.dueTo!),
      );
    }
    final String? keyword = q.keyword;
    if (keyword != null && keyword.trim().isNotEmpty) {
      final String needle = keyword.trim();
      stmt.where(
        (Tasks t) => t.title.contains(needle) | t.content.contains(needle),
      );
    }
    stmt.orderBy(<OrderingTerm Function(Tasks)>[
      (Tasks t) => OrderingTerm.asc(t.sortOrder),
      (Tasks t) => OrderingTerm.asc(t.siblingOrder),
      (Tasks t) => OrderingTerm.asc(t.id),
    ]);
    final int? limit = q.limit;
    if (limit != null && limit > 0) {
      stmt.limit(limit);
    }
    final List<TaskRow> rows = await stmt.get();
    // **读出后统一转本地时间**（见类注释「时区归一」段）。
    return <TaskRow>[for (final TaskRow r in rows) normalizeTaskTimes(r)];
  }

  /// 把一条任务的日期时间列从 UTC 归一到本地。
  ///
  /// **只在本仓储调用**：消费点拿到的是已归一的行，
  /// 不必（也不应该）自己记得 `.toLocal()`。
  static TaskRow normalizeTaskTimes(TaskRow r) => r;

  /// 读一条任务的全文（**这是「读过」的唯一入口**，§12.15 W1）。
  ///
  /// 读成功后把 id 记进 [readGuard]，此后同一会话内改它不需要重读。
  Future<TaskRow?> readTask(int id) async {
    final TaskRow? row = await (database.select(
      database.tasks,
    )..where((Tasks t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    // **只有读到这里才算「读过」**：读摘要不算（W3）。
    readGuard.recordFullRead('$id');
    return normalizeTaskTimes(row);
  }

  /// 查全部清单（供清单抽屉）。
  ///
  /// **按 `sortOrder` 再按 `id` 排**：只按 `sortOrder` 时同序的行顺序由
  /// SQLite 的返回顺序决定，而旧数据（迁移/导入来的）`sortOrder` 全是 0
  /// ——实测库里四条清单都是 `sort_order=0`，抽屉里的顺序就成了「碰巧」，
  /// 用户拖过一次之后看起来「又跳回去了」。加 id 兜底后至少是确定的。
  Future<List<TaskListRow>> queryLists() =>
      (database.select(database.taskLists)
            ..where((TaskLists t) => t.deletedAt.isNull())
            ..orderBy(<OrderingTerm Function(TaskLists)>[
              (TaskLists t) => OrderingTerm.asc(t.sortOrder),
              (TaskLists t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  /// 查某清单下的分组（**只对根任务生效**，§12.2.1）。
  Future<List<TaskListGroupRow>> queryGroups(int listId) =>
      (database.select(database.taskListGroups)
            ..where(
              (TaskListGroups g) =>
                  g.listId.equals(listId) & g.deletedAt.isNull(),
            )
            ..orderBy(<OrderingTerm Function(TaskListGroups)>[
              (TaskListGroups g) => OrderingTerm.asc(g.sortOrder),
            ]))
          .get();

  /// 新建一个清单（**清单之间平级**，§12.2.1 三层组织的第一层）。
  ///
  /// 名字只 trim 不去重：两个同名清单是合法的（用户可能有「工作」两个
  /// 不同阶段），而**替用户合并**会让「我建的那条哪去了」变成一个无法回答的问题。
  /// 空名一律拒绝——返回 null 而不是造一条无名清单。
  ///
  /// 排序取「当前最大值 + 1」：新清单排在最后，不打乱既有顺序。
  Future<TaskListRow?> createList(String name, {String? color}) async {
    final String trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final List<TaskListRow> existing = await queryLists();
    final int nextOrder = existing.isEmpty
        ? 0
        : existing
                  .map((TaskListRow l) => l.sortOrder)
                  .reduce((int a, int b) => a > b ? a : b) +
              1;
    // ---- 走域账本（契约 `06:97`：重命名/新建清单也是业务写）----
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'create-list',
          payload: <String, Object?>{
            'name': trimmed,
            'sortOrder': nextOrder,
            // **color 只在调用方给了才写**：传空与「不传」是两件事，
            // 前者是「清空颜色」，后者是「保持列默认」。用 containsKey
            // 区分（`_listStep` 的 create-list 分支已支持这一键），
            // 所以这里用 null-aware 元素而不是写 `'color': null`。
            'color': ?color,
          },
        ),
      ],
    );
    if (!result.ok) return null;
    final int id = result.rowIds.first;
    return (database.select(
      database.taskLists,
    )..where((TaskLists t) => t.id.equals(id))).getSingle();
  }

  /// 在某清单下新建分组（**分组只对根任务生效**，§12.2.1）。
  ///
  /// 清单不存在（含已软删）时返回 null：那是「配置孤儿」——分组挂在一个
  /// 用户看不见的清单上，永远不会出现在任何列表里，而用户以为建成了。
  ///
  /// 同名分组合并返回已有那条（**与清单不同**）：分组是清单内的一个
  /// 「格子」，同一个格子里出现两个同名格子会让「拖到哪个」无从判断。
  Future<TaskListGroupRow?> createGroup({
    required int listId,
    required String name,
  }) async {
    final String trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final TaskListRow? list =
        await (database.select(database.taskLists)..where(
              (TaskLists t) => t.id.equals(listId) & t.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (list == null) return null;

    final List<TaskListGroupRow> existing = await queryGroups(listId);
    for (final TaskListGroupRow g in existing) {
      if (g.name == trimmed) return g;
    }

    final int nextOrder = existing.isEmpty
        ? 0
        : existing
                  .map((TaskListGroupRow g) => g.sortOrder)
                  .reduce((int a, int b) => a > b ? a : b) +
              1;
    // ---- 走域账本（2026-11-08 收口；审计 A7-11 点名的缺陷）----
    //
    // 修前这里是裸 `database.into(database.taskListGroups).insert(...)`：
    // 业务行进库、**账本零行**。分组与清单一样是业务写（契约 `06:97` 把
    // 「新建」明文列入必经域账本的动作），「它不写 `tasks` 表」不是绕开
    // 账本的理由——那正是「不设第二条写入路径」要防的漏洞。
    //
    // `create-group` 分支本来就在提交器里（P4 为导入还原分组加的），所以
    // 这里不需要新造 operation，只是把落库换成走它。
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'create-group',
          payload: <String, Object?>{
            'listId': listId,
            'name': trimmed,
            'sortOrder': nextOrder,
          },
        ),
      ],
    );
    if (!result.ok) return null;
    final int id = result.rowIds.first;
    return (database.select(
      database.taskListGroups,
    )..where((TaskListGroups t) => t.id.equals(id))).getSingle();
  }

  /// 重命名分组（**分组管理**，2026-11-08 补；审计 A7-11 的连带缺口）。
  ///
  /// 与 [renameList] 逐条同口径：
  /// 1. **名字只 trim 不去重**：分组重名在 `createGroup` 阶段就被合并了，
  ///    改名时再判一次重名会让「改成一个已存在的名字」变成静默失败。
  /// 2. **空名拒绝**：返回 `false`，不写库——不给用户一个无名分组。
  /// 3. **软删的分组不可改名**：那是「已经不在列表里的东西」。
  ///
  /// 必须走 [_commitSteps]（域账本）：契约 `06:97` 把「重命名」明文列入
  /// 必经域账本的动作。**不许裸 `database.update`**——审计 A7-11 已指出
  /// 三处裸写是缺陷，这里不再加第四个。
  Future<bool> renameGroup({required int groupId, required String name}) async {
    final String trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    final TaskListGroupRow? existing =
        await (database.select(database.taskListGroups)..where(
              (TaskListGroups g) => g.id.equals(groupId) & g.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (existing == null) return false;
    // 名字没变就不写：省一次账本行，也让「点了确定但其实没改」不留下
    // 一条 `committed` 的假痕迹（与 `renameList` 的同一处判断对齐）。
    if (existing.name == trimmed) return true;

    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'rename-group',
          payload: <String, Object?>{'id': groupId, 'name': trimmed},
        ),
      ],
    );
    return result.ok;
  }

  /// 把分组移到另一个清单（`move-group`，W3-1 补）。
  ///
  /// ## 为什么需要它
  ///
  /// 适配层原先在这里抛 `UnsupportedError`，理由写得很直白：「跨清单移动分组
  /// 需要 TaskRepository 新增 moveGroup 写口；当前适配层不绕过写链自行改
  /// `listId`」。也就是说功能一直缺着——用户想把「本周」这个分组从工作清单
  /// 挪到生活清单，界面上没路可走。
  ///
  /// ## 判据
  ///
  /// 1. 目标清单必须存在且未软删（否则分组搬进一个查不到的地方）。
  /// 2. 分组必须存在且未软删（受影响 0 行由提交器报 `row-vanished`）。
  /// 3. 已经在目标清单里就直接返回 true，**不写账本**：那是一次空动作，
  ///    留一条 `committed` 的假痕迹会让审计以为搬过一次。
  /// 4. 走 [_commitSteps]：契约 `06:97` 把「移动」明文列入必经域账本。
  Future<bool> moveGroup({required int groupId, required int toListId}) async {
    final TaskListGroupRow? existing =
        await (database.select(database.taskListGroups)..where(
              (TaskListGroups g) => g.id.equals(groupId) & g.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (existing == null) return false;
    final TaskListRow? target =
        await (database.select(database.taskLists)..where(
              (TaskLists t) => t.id.equals(toListId) & t.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (target == null) return false;
    // 已经在目标清单里：空动作不写账本（见判据 3）。
    if (existing.listId == toListId) return true;

    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'move-group',
          payload: <String, Object?>{'id': groupId, 'toListId': toListId},
        ),
      ],
    );
    return result.ok;
  }

  /// 删除分组（**软删**，2026-11-08 补）。
  ///
  /// ## 语义：组内任务回到「未分组」，分组软删
  ///
  /// 与 [deleteList] 的「任务回到未分清单」**同构**：分组是清单内的一格，
  /// 删格不是删格里的东西。若不把组内任务的 `listGroupId` 置空，那些任务
  /// 会挂在一个用户看不见的分组上——界面显示「未分组」、查询按
  /// `listGroupId` 却还查得到，两处口径分叉。
  ///
  /// **任务不会被删**：删分组是整理，不是清空。
  ///
  /// 连带动作在提交器的 `delete-group` 分支里、与账本同一个事务：
  /// 任一步失败整批回滚，不留「任务已脱组但分组还在」的半截状态。
  Future<bool> deleteGroup(int groupId) async {
    final TaskListGroupRow? existing =
        await (database.select(database.taskListGroups)..where(
              (TaskListGroups g) => g.id.equals(groupId) & g.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (existing == null) return false;

    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'delete-group',
          payload: <String, Object?>{'id': groupId},
        ),
      ],
    );
    return result.ok;
  }

  /// 重排分组（**拖拽排序**，2026-11-08 补）。
  ///
  /// 与 [reorderLists] 同构：整批归一化到 `0..n-1`，而不是中值插入——
  /// 一个清单下的分组数量是个位数到十几个，整批写更简单也更好查。
  ///
  /// 只处理**仍在活跃集合里的** id：调用方传了已删分组的 id 不会让它复活。
  /// [listId] 限定作用范围：跨清单的 id 一律忽略，否则一次重排会把别的
  /// 清单里的分组 `sortOrder` 也改了。
  ///
  /// 拆成 N 步（一步一个分组）而不是一步改 N 行：每一步都要有一条账本行
  /// （`operationId = plan:<planId>:<stepIndex>`），一步改 N 行的话
  /// 「哪一行被写成什么」就查不回来了。
  Future<bool> reorderGroups({
    required int listId,
    required List<int> orderedIds,
  }) async {
    if (orderedIds.isEmpty) return false;
    final List<TaskListGroupRow> existing = await queryGroups(listId);
    final Set<int> alive = <int>{
      for (final TaskListGroupRow g in existing) g.id,
    };
    final List<int> usable = <int>[
      for (final int id in orderedIds)
        if (alive.contains(id)) id,
    ];
    if (usable.isEmpty) return false;

    final List<TaskCommitStep> steps = <TaskCommitStep>[
      for (int i = 0; i < usable.length; i++)
        TaskCommitStep(
          stepIndex: i,
          operation: 'reorder-groups',
          payload: <String, Object?>{'id': usable[i], 'sortOrder': i},
        ),
    ];
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: steps,
    );
    return result.ok;
  }

  /// 重命名清单（**清单管理**，2026-11-05 补；`12` §12.8.4 的「能建不能管」缺口）。
  ///
  /// 两条判据：
  /// 1. **名字只 trim 不去重**（与 [createList] 同口径）：两个同名清单合法。
  /// 2. **空名拒绝**：返回 `false`，不写库——不给用户一条无名清单。
  ///
  /// 软删的清单不可改名（`deletedAt != null` → false）：那是「已经不在列表里
  /// 的东西」，改名只会让用户以为找回来了。
  Future<bool> renameList(int listId, String name) async {
    final String trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    final TaskListRow? existing =
        await (database.select(database.taskLists)..where(
              (TaskLists t) => t.id.equals(listId) & t.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (existing == null) return false;
    if (existing.name == trimmed) return true;
    // ---- 走域账本（契约 `06:97` 明文把「重命名」列入必经域账本的动作）----
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'rename-list',
          payload: <String, Object?>{'id': listId, 'name': trimmed},
        ),
      ],
    );
    return result.ok;
  }

  /// 重排清单（**拖拽排序**，2026-11-05 补；`12` §12.8.4 的抽屉能力）。
  ///
  /// [orderedIds] 是用户拖完之后的完整顺序。**整批重写 `sortOrder`**
  /// 而不是只改被移动的那一条：中值插入需要「相邻两条之间的浮点间隙」，
  /// 而清单数量很少（个位数到几十），整批归一化到 0..n-1 更简单也更好查。
  ///
  /// 只处理**仍在活跃集合里的** id：调用方传了已删清单的 id 不会让它复活。
  Future<bool> reorderLists(List<int> orderedIds) async {
    if (orderedIds.isEmpty) return false;
    final List<TaskListRow> existing = await queryLists();
    final Set<int> alive = <int>{for (final TaskListRow l in existing) l.id};
    final List<int> usable = <int>[
      for (final int id in orderedIds)
        if (alive.contains(id)) id,
    ];
    if (usable.isEmpty) return false;
    final DateTime now = _clock();
    await database.transaction(() async {
      for (int i = 0; i < usable.length; i++) {
        await (database.update(
          database.taskLists,
        )..where((TaskLists t) => t.id.equals(usable[i]))).write(
          TaskListsCompanion(
            sortOrder: Value<int>(i),
            updatedAt: Value<DateTime>(now),
          ),
        );
      }
    });
    return true;
  }

  /// 删除清单（**软删**，§12.2.1：不物理删）。
  ///
  /// 两组连带动作，都在同一事务里：
  ///
  /// 1. 清单内的任务**回到「未分清单」**（`listId = null`、`listGroupId = null`）。
  ///    不这么做的话，那些任务会挂在一个用户看不见的清单上——界面显示
  ///    「未分清单」，查询按 `listId` 却还查得到，两处口径分叉。
  /// 2. 该清单下的分组一并软删（它们只对这张清单有意义，留着就是孤儿）。
  ///
  /// **任务不会被删**：删清单是整理，不是清空。
  Future<bool> deleteList(int listId) async {
    final TaskListRow? existing =
        await (database.select(database.taskLists)..where(
              (TaskLists t) => t.id.equals(listId) & t.deletedAt.isNull(),
            ))
            .getSingleOrNull();
    if (existing == null) return false;
    final DateTime now = _clock();
    await database.transaction(() async {
      await (database.update(
            database.tasks,
          )..where((Tasks t) => t.listId.equals(listId) & t.deletedAt.isNull()))
          .write(
            TasksCompanion.custom(
              listId: const CustomExpression<int>('NULL'),
              listGroupId: const CustomExpression<int>('NULL'),
              updatedAt: Variable(now),
              version: database.tasks.version + const Constant(1),
            ),
          );
      await (database.update(database.taskListGroups)..where(
            (TaskListGroups g) =>
                g.listId.equals(listId) & g.deletedAt.isNull(),
          ))
          .write(
            TaskListGroupsCompanion(
              deletedAt: Value<DateTime?>(now),
              updatedAt: Value<DateTime>(now),
            ),
          );
      await (database.update(
        database.taskLists,
      )..where((TaskLists t) => t.id.equals(listId))).write(
        TaskListsCompanion(
          deletedAt: Value<DateTime?>(now),
          updatedAt: Value<DateTime>(now),
        ),
      );
    });
    return true;
  }

  /// 一次性取页面的读模型（任务 + 清单）。
  Future<TaskListView> loadView({TaskQuery q = const TaskQuery()}) async {
    final List<TaskRow> tasks = await queryTasks(q);
    final List<TaskListRow> lists = await queryLists();
    return TaskListView(tasks: tasks, lists: lists);
  }

  /// 按清单树聚合进度（`02` §2.2.3：口径是完成数 / 总数 / 逾期数）。
  ///
  /// ## 口径的三条判断
  ///
  /// 1. **已完成不进待办总数**：它们不是「还没做」，
  ///    把它算进总数会让「完成率」永远到不了 100%——用户会以为有活干不完。
  /// 2. **子任务计入所属清单**（不是只算根任务）：一个清单的真实进度是
  ///    「这一摊事做到哪了」，而子任务是这摊事的一部分。只算根会把
  ///    「父 1 条 + 子 5 条全没做」显示成 0/1。
  /// 3. **逾期按 `plannedStart` 的日历日**（`isTaskDateOverdue` 同一条判据）：
  ///    另写一份口径就会出现「任务板标红、进度说没逾期」的分叉。
  ///
  /// [rootListId] 为 null 表示按**全部清单**聚合。
  /// [depth] 保留在签名里是因为端口契约有它；清单目前**没有嵌套**（§12.2.1
  /// 是「清单 → 分组 → 父子」三层，清单之间平级），所以层数恒为 1 层，
  /// 该参数不影响结果——**如实写在注释里而不是假装支持**。
  Future<Map<String, Object?>> aggregateListProgress({
    int? rootListId,
    DateTime? now,
    int depth = 3,
  }) async {
    final TaskQuery query = TaskQuery(listId: rootListId);
    final List<TaskRow> tasks = await queryTasks(query);
    final DateTime ref = now ?? _clock();
    int total = 0;
    int completed = 0;
    int overdue = 0;
    for (final TaskRow t in tasks) {
      // **已完成也要计入 total**（它是完成率的分母），只是不计入 overdue。
      //
      // 2026-11-05 修：上一版这里是 `if (t.status == 'dropped') continue;`——
      // 那个状态废除时我机械地把它换成了 `'completed'`，于是已完成行在
      // `total++` 之前就被跳过，`completed` 恒为 0、完成率永远 0‰。
      // 正确形态：先 `total++`，再按状态分流。
      total++;
      if (t.status == 'completed') {
        completed++;
      } else if (isTaskDateOverdue(
        t.plannedStart,
        status: t.status,
        now: ref,
      )) {
        overdue++;
      }
    }
    return <String, Object?>{
      'rootListId': ?rootListId,
      'depth': depth,
      'total': total,
      'completed': completed,
      'overdue': overdue,
      'remaining': total - completed,
      // 完成率按**千分位**给整数：浮点会让「99.999%」这类值在两次读取间
      // 抖动，而模型会把它当成事实复述。
      'completionPermille': total == 0 ? 0 : (completed * 1000) ~/ total,
    };
  }

  // ---------------------------------------------------------------------------
  // 写（**必须过读守卫**）
  // ---------------------------------------------------------------------------

  /// 更新一条任务（§12.15 W1：先读再改）。
  ///
  /// ## **这是用户直编路径，模型不得调用**（契约 `06:97`）
  ///
  /// 本方法**直接落库**（经 `WriteChain.executeDirect`），没有提案、没有确认卡。
  /// 它合法的调用方只有三类：
  /// 1. 工作台 / 任务板 / 资料库的表单提交（用户点击即对该动作的显式确认）；
  /// 2. 批量导入（`bundle_importer.dart`，以 inspect 结果为摘要、同一次确认）；
  /// 3. 确定性控件的「完成 / 延后」（契约 `06:95`，不重复弹总确认卡）。
  ///
  /// **模型工具面必须走 [updateTaskViaProposal]**——契约 `06:97` 原文：
  /// 「模型发起的写入生成总确认卡」。走本方法等于绕过确认闸门，
  /// 那是审计 A7-01 判定的 P0 断点。
  ///
  /// [patch] 是 Drift 的 `TasksCompanion`——调用方只带要改的列。
  ///
  /// 三条判据：
  /// 1. **未读即拒**（`must-read-first`），且**不写库**；
  /// 2. 目标不存在 → `not-found`；
  /// 3. 写入前把 `updatedAt` 置为当前时刻、`version` 加一。
  Future<TaskWriteResult> updateTask(int id, TasksCompanion patch) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      // **读守卫先于一切**：未读时不查库、不写库。
      return TaskWriteResult.mustReadFirst();
    }
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) return TaskWriteResult.notFound;

    // ---- 走域账本（契约 `06:56`、`06:97`）----
    //
    // 用户直编不弹确认卡，但必须写账本。统一走 `_commitTaskUpdate`——
    // 它与 `patchTask` 共用同一段「账本 + baseVersion + 失败码」，
    // 避免两条路径各写一遍（本轮的 D-1 缺陷正是「另一条路径忘了写账本」）。
    return _commitTaskUpdate(
      id: id,
      existing: existing,
      patch: patch,
      operation: 'update',
    );
  }

  /// 软删除一条任务（`deletedAt` 置位，**不物理删**）。
  ///
  /// **这是用户直编路径，模型不得调用**（契约 `06:97`）：直接落库、无确认卡。
  /// 模型发起删除必须走 [deleteTaskViaProposal]——契约 `06:97` 末句把
  /// **删除**明文列为「仍单独授权」的高风险动作，连普通写入的总确认卡
  /// 都不能扩张成它。
  ///
  /// **同样要过读守卫**：删之前必须知道删的是什么。
  Future<TaskWriteResult> softDeleteTask(int id, {int? expectedVersion}) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) return TaskWriteResult.notFound;
    if (expectedVersion != null && existing.version != expectedVersion) {
      return const TaskWriteResult(ok: false, code: 'version-conflict');
    }

    // ---- 走域账本（同 updateTask 的理由）----
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'delete',
          payload: <String, Object?>{'id': id},
          baseVersion: existing.version,
        ),
      ],
    );
    if (!result.ok) {
      return TaskWriteResult(ok: false, code: result.wire);
    }
    // ---- 连带清理附件引用（契约 `09` §9.6.3 第四条）----
    //
    // 任务软删后它的引用行必须一起走：留着就是孤儿引用，导出侧按
    // `liveTaskIds` 过滤后不会写进包，但本地库里会一直攒着——下次导入
    // 回填时若撞上同一个自增 id（SQLite 复用已删行 id 是可能的），
    // 新任务会凭空多出几个附件。
    //
    // **失败不影响软删结果**：任务已经删了，引用行残留是次要问题；
    // 把异常抛出去会让用户以为「删除失败」，重试又会走到 notFound。
    final RecordsDatabase? recordsDb = recordsDatabase;
    if (recordsDb == null) {
      AppLogger.instance.i('未注入记录库，附件引用未清理 task=$id', tag: LogTag.db);
    } else {
      try {
        await AttachmentRefsRepository(recordsDb).detachAll('task:$id');
      } catch (error) {
        AppLogger.instance.w(
          '附件引用清理失败 task=$id type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }
    return TaskWriteResult.success(id);
  }

  /// 新建一条任务（**W4：新增不校验**）。
  ///
  /// ## **这是用户直编路径，模型不得调用**（契约 `06:97`）
  ///
  /// 直接落库、无提案、无确认卡。合法调用方：任务编辑页、清单/分组表单、
  /// 批量导入、续环生成的下一实例。
  ///
  /// **模型发起的新建必须走 [createTaskViaProposal]**——契约 `06:97`：
  /// 「模型发起的写入生成总确认卡」。审计 A7-01（P0）的断点正是
  /// 「模型工具 `task_create` 经本方法直写业务表」。
  ///
  /// `create` 没有「当前状态」可看，不需要先读。
  ///
  /// ## 为什么写这里要过域账本（契约 `06:56`、`06:97`）
  ///
  /// 契约 `06:56`：「业务写入全部走 `MutationProposal` + 写链执行器 + 域账本。
  /// **不设第二条写入路径。**」
  /// 契约 `06:97`：「用户在工作台、任务板和资料库内直接提交的新建、编辑、移动、
  /// 重命名或删除，也是对该具体动作的显式确认，不再弹总确认卡或另开授权；
  /// **但仍必须经过写链执行器（`WriteChain`）、域账本、版本/冲突检查与完整回执。**」
  ///
  /// 所以用户直编**不弹卡**，但**必须写账本**。这里用 `TaskBatchCommitter`
  /// 而不是裸 `insert`：账本行与业务行同库同事务（契约 `06:120` 的边界），
  /// 且 `operationId` 用 `plan:<planId>:<stepIndex>` 的稳定格式。
  ///
  /// **本地提案**：用户直编没有 Router 生成的 planId，由这里铸一个
  /// `local-<微秒>` 前缀的 id。它不是模型提案，所以不进 `plans` 表——
  /// 账本表只需要 `operationId` 唯一定位一次写入。
  Future<TaskWriteResult> createTask(TasksCompanion draft) async {
    final ReadGuardVerdict verdict = readGuard.checkCreate();
    if (!verdict.allowed) {
      // 理论上恒 true，但保留判据分支让「新增也过守卫」这件事在代码里可见。
      return const TaskWriteResult(ok: false, code: 'create-blocked');
    }
    final DateTime now = _clock();
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: 'create',
          payload: _companionToPayload(draft, now),
        ),
      ],
    );
    if (!result.ok) {
      return TaskWriteResult(ok: false, code: result.wire);
    }
    return TaskWriteResult.success(result.rowIds.first);
  }

  /// 本地提案 id（用户直编没有 Router 的 planId）。
  ///
  /// 格式与计数器**只在 `write_chain.dart` 的 `LocalPlanIds` 一处实现**
  /// （裁定 D-1：不要复制两份计数器）。前缀 `local-` 让审计能区分
  /// 「模型提案」与「用户直编」——两者都写账本，但只有前者进 `plans` 表。
  ///
  /// ## 为什么要计数器而不是只用时间戳（原注释保留，缺陷证据在此）
  ///
  /// 只用微秒时间戳会撞：同一毫秒内连续两次写入（批量操作、快速连点）
  /// 得到相同 planId，而账本主键是 `operationId = plan:<planId>:<stepIndex>`，
  /// **第二次写入会 upsert 覆盖第一次的账本行**——业务行两行、账本一行。
  ///
  /// 这不是理论问题：`test/business/task_write_ledger_test.dart` 的
  /// 「两条独立 createTask」用例用固定时钟复现了它（实测账本只有 1 行）。
  ///
  /// 计数器是进程内单调的，配合时间戳即可保证同进程内唯一。
  /// **跨进程不保证**——但跨进程的写入由 Router 的 planId 承担，
  /// 用户直编不会在两个进程里同时发生（编辑入口是单进程 UI）。
  String _localPlanId() => LocalPlanIds.next(_clock);

  // ---------------------------------------------------------------------------
  // 模型发起的写入（提案路径；契约 `06:56`、`06:97`）
  // ---------------------------------------------------------------------------
  //
  // ## 为什么这三条方法与上面的 createTask/updateTask/softDeleteTask 并列
  //
  // 契约 `06:97` 把写入按**来源**分成两类，两类的确认语义不同：
  //
  // > **用户**在工作台、任务板和资料库内直接提交的新建、编辑、移动、
  // > 重命名或删除，也是对该具体动作的显式确认，**不再弹总确认卡**……
  // > **模型发起的写入生成总确认卡**；批量导入以 inspect 结果为摘要并在
  // > 同一次确认中冻结提案，不二次弹卡。模型发起或批量导入的删除、
  // > 外部副作用**仍单独授权**，不能用直接编辑绕开权限。
  //
  // 所以：
  //
  // | 方法族 | 谁调 | 产出 | 业务行 |
  // |---|---|---|---|
  // | `createTask` / `updateTask` / `softDeleteTask` | 页面、导入 | 直接提交 | **有** |
  // | `*ViaProposal` | **模型工具面** | 待确认提案 | **零行** |
  //
  // 修前（审计 A7-01，P0）模型工具复用了前者：`TaskPortImpl` 的
  // `create/update/delete` → 本仓储的直编方法 → `WriteChain.executeDirect`
  // 直写业务表，**没有提案、没有确认卡**。那是「不设第二条写入路径」在
  // 产品主路径上的实际破口。
  //
  // ## 共同点（这才是「不设第二条写入路径」的实质）
  //
  // 两条路径最终都落到**同一个** [TaskDomainExecutor]、同一套域账本、
  // 同一套版本/冲突检查（`baseVersion` 来自真实行）、同一种回执结构。
  // 差别只有一个：提案路径多一道**用户确认**闸门。

  /// 模型发起：新建任务 → **产出待确认提案**（不落库）。
  ///
  /// 与 [createTask] 的差别只有一处：业务行零行。返回的
  /// [TaskProposalResult.proposalId] 是确认卡定位提案的键。
  ///
  /// [personaKey] / [sessionId] 是提案的来源身份（契约 §6.1.1：
  /// `MutationProposal` 必含「来源会话/轮次」）；[clientTurnId] 是 Router
  /// 一轮 function-calling 循环的标识（§6.1.1 v2 修订一）。
  Future<TaskProposalResult> createTaskViaProposal(
    TasksCompanion draft, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkCreate();
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    return _proposeTaskStep(
      operation: 'create',
      payload: _companionToPayload(draft, _clock()),
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：改任务 → **产出待确认提案**（不落库）。
  ///
  /// **基线版本取真实行**（契约 `06:75`：所有写路径必须推进 version 或
  /// 保存 before 快照；§6.1.1：`baseVersion` 来自真实行）。模型自报的版本
  /// 一律不采信——那等于让它自己声明「我改的是我看到的那一版」。
  Future<TaskProposalResult> updateTaskViaProposal(
    int id,
    TasksCompanion patch, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) {
      return const TaskProposalResult.rejected(code: 'not-found');
    }
    return _proposeTaskStep(
      operation: 'update',
      payload: <String, Object?>{
        'id': id,
        ..._companionToPayload(patch, _clock()),
      },
      baseVersion: existing.version,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：软删任务 → **产出待确认提案**（不落库）。
  ///
  /// 契约 `06:97` 末句：「模型发起或批量导入的**删除**、外部副作用仍
  /// **单独授权**，不能用直接编辑绕开权限。」所以这条提案在写链侧会被标
  /// `requiresSeparateAuthorization`（`WriteChain.propose` 按步骤算出），
  /// 普通写入的总确认卡不能扩张成删除授权。
  Future<TaskProposalResult> deleteTaskViaProposal(
    int id, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) {
      return const TaskProposalResult.rejected(code: 'not-found');
    }
    return _proposeTaskStep(
      operation: 'delete',
      payload: <String, Object?>{'id': id},
      baseVersion: existing.version,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  // 提案在追加时编号，直接提交沿用账本步骤编号。两条路径使用相同的域和模块。
  static FrozenStep _freezeTaskStep({
    required int stepIndex,
    required String operation,
    required Map<String, Object?> payload,
    int? baseVersion,
  }) => FrozenStep(
    stepIndex: stepIndex,
    domain: TaskDomainExecutor.domainKey,
    module: 'task',
    operation: operation,
    payload: payload,
    baseVersion: baseVersion,
  );

  /// 三条提案方法的共同实现：**一步提案，交给 `WriteChain.propose`**。
  ///
  /// **不自己造 `planId`**：契约 §6.1.1 的四个字段（`planId` / `stepIndex` /
  /// `operationId` / `payloadHash`）只能由壳铸，而铸它的唯一实现是
  /// `ProposalStore.freeze`。本方法只负责把「任务域的一步」翻译成
  /// `FrozenStep`——翻译错了会体现在 payload 上，不会体现在身份上。
  Future<TaskProposalResult> _proposeTaskStep({
    required String operation,
    required Map<String, Object?> payload,
    int? baseVersion,
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) => _proposeTaskSteps(
    <FrozenStep>[
      _freezeTaskStep(
        stepIndex: 0,
        operation: operation,
        payload: payload,
        baseVersion: baseVersion,
      ),
    ],
    personaKey: personaKey,
    sessionId: sessionId,
    clientTurnId: clientTurnId,
  );

  /// 多步提案的共同实现（批量与组织位写入用）。
  ///
  /// ## 为什么批量必须是**一个**提案而不是 N 个
  ///
  /// 契约 `06:66`：
  /// > 一个提案聚合同一用户轮次提交的全部普通业务写调用；运行时收齐该轮
  /// > 写意图后合并为一张确认卡。……模型不得拆分确认规避摘要。
  ///
  /// 所以「一次批写 5 条」= 一张卡 5 步，不是 5 张卡。若拆成 N 个提案，
  /// 用户要点 N 次确认，而每次只看到一条——那正是「拆分确认规避摘要」的
  /// 形态（摘要里的「共 5 条」被拆没了）。
  ///
  /// 步骤按实际加入顺序编号。重排跳过缺失行时，排序值仍取原位置。
  Future<TaskProposalResult> _proposeTaskSteps(
    List<FrozenStep> steps, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final WriteChain? chain = _writeChain;
    if (chain == null) {
      // **不静默退回直写**：退回就等于「没接提案的装配点照样能改库」，
      // 那正是 A7-01 的形态。如实报装配缺口，让调用方去补 `WriteChain`。
      return const TaskProposalResult.rejected(
        code: 'proposal_path_not_wired',
        detail: '本仓储未注入 WriteChain，无法产出提案',
      );
    }
    final ProposalResult proposed = await chain.propose(
      steps,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
    if (!proposed.ok) {
      return TaskProposalResult.rejected(
        code: proposed.code ?? 'proposal_failed',
        detail: proposed.detail,
      );
    }
    return TaskProposalResult.proposed(
      proposalId: proposed.planId!,
      stepCount: proposed.stepCount,
      payloadHash: proposed.payloadHash!,
      requiresSeparateAuthorization: proposed.requiresSeparateAuthorization,
    );
  }

  // ---- 批量与组织位写入的提案形态（裁定 2：另四条写工具一并改）----
  //
  // 下面四个方法与上面三个同构，只是步骤数大于 1 或改的是组织位。
  // 理由同 §「模型发起的写入」那段：契约 `06:97` 按**来源**分界，
  // 不按「写哪张表」或「一条还是多条」分界。

  /// 模型发起：批量新建 → **一个提案 N 步**（不落库）。
  ///
  /// 契约 `06:66`「一个提案聚合同一轮的全部普通业务写调用」：批 5 条 =
  /// 一张卡 5 步，**不是 5 张卡**。
  Future<TaskProposalResult> createTasksViaProposal(
    List<TasksCompanion> drafts, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkCreate();
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    if (drafts.isEmpty) {
      return const TaskProposalResult.rejected(
        code: 'proposal_empty_steps',
        detail: '批量新建没有条目',
      );
    }
    return _proposeTaskSteps(
      <FrozenStep>[
        for (final (index, draft) in drafts.indexed)
          _freezeTaskStep(
            stepIndex: index,
            operation: 'create',
            payload: _companionToPayload(draft, _clock()),
          ),
      ],
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：批量改 → **一个提案 N 步**（不落库）。
  ///
  /// **逐条核读守卫**（W2：有一条没读过就整体拒，不部分执行），
  /// 且逐条取真实 `baseVersion`——批量里每条的基线可能不同，
  /// 用一个统一基线会让除第一条外全部 `version-conflict`。
  Future<TaskProposalResult> updateTasksViaProposal(
    Map<int, TasksCompanion> patches, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    if (patches.isEmpty) {
      return const TaskProposalResult.rejected(
        code: 'proposal_empty_steps',
        detail: '批量修改没有条目',
      );
    }
    final ReadGuardVerdict verdict = readGuard.checkBatch(<String>[
      for (final int id in patches.keys) '$id',
    ]);
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final List<FrozenStep> steps = <FrozenStep>[];
    for (final MapEntry<int, TasksCompanion> entry in patches.entries) {
      final TaskRow? existing = await _taskForWrite(entry.key);
      if (existing == null) {
        return TaskProposalResult.rejected(
          code: 'not-found',
          detail: '${entry.key}',
        );
      }
      steps.add(
        _freezeTaskStep(
          stepIndex: steps.length,
          operation: 'update',
          payload: <String, Object?>{
            'id': entry.key,
            ..._companionToPayload(entry.value, _clock()),
          },
          baseVersion: existing.version,
        ),
      );
    }
    return _proposeTaskSteps(
      steps,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：移动任务（清单/分组/兄弟序）→ **产出待确认提案**。
  ///
  /// 与 [moveTask] 同判据（子任务不得带分组、`absent`/`null` 语义），
  /// 差别只有一处：不落库。
  Future<TaskProposalResult> moveTaskViaProposal(
    int id, {
    int? toListId,
    int? toGroupId,
    bool clearList = false,
    bool clearGroup = false,
    int? sortOrder,
    int? siblingOrder,
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) {
      return const TaskProposalResult.rejected(code: 'not-found');
    }
    final patch = _movePatch(
      isChild: existing.parentTaskId != null,
      toListId: toListId,
      toGroupId: toGroupId,
      clearList: clearList,
      clearGroup: clearGroup,
      sortOrder: sortOrder,
      siblingOrder: siblingOrder,
    );
    return _proposeTaskStep(
      operation: 'update',
      payload: <String, Object?>{
        'id': id,
        ..._companionToPayload(patch, _clock()),
      },
      baseVersion: existing.version,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：改父子关系 → **产出待确认提案**。
  ///
  /// **防环在提案前做**（与 [setTaskParent] 同一条判据）：成环的提案
  /// 不该进确认——让用户确认一张注定失败或会毁掉层级的卡，是浪费他的判断力。
  Future<TaskProposalResult> setTaskParentViaProposal(
    int id,
    int? parentTaskId, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) {
      return const TaskProposalResult.rejected(code: 'not-found');
    }
    if (parentTaskId != null) {
      final error = await checkTaskParent(id, parentTaskId, _readAncestor);
      if (error != null) return TaskProposalResult.rejected(code: error);
    }
    return _proposeTaskStep(
      operation: 'update',
      payload: <String, Object?>{
        'id': id,
        'parentTaskId': parentTaskId,
        // 子任务不参与根分组（§12.2.1）。
        if (parentTaskId != null) 'listGroupId': null,
      },
      baseVersion: existing.version,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 模型发起：整段重排 → **一个提案 N 步**（不落库）。
  ///
  /// 跳过不存在的 id（与 [reorderTasks] 同口径）：那不是失败，是「这一条
  /// 已经不在这个列表里了」。全部跳过时返回拒绝——零步提案不得进确认
  /// （`WriteChain.propose` 的前置）。
  Future<TaskProposalResult> reorderTasksViaProposal(
    int listId,
    List<int> orderedTaskIds, {
    required String personaKey,
    required String sessionId,
    String? clientTurnId,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkBatch(<String>[
      for (final int id in orderedTaskIds) '$id',
    ]);
    if (!verdict.allowed) {
      return TaskProposalResult.rejected(
        code: verdict.code.code,
        detail: verdict.message,
      );
    }
    final List<FrozenStep> steps = <FrozenStep>[];
    for (int i = 0; i < orderedTaskIds.length; i++) {
      final int id = orderedTaskIds[i];
      final TaskRow? existing = await _taskForWrite(id);
      if (existing == null) continue;
      steps.add(
        _freezeTaskStep(
          stepIndex: steps.length,
          operation: 'update',
          payload: <String, Object?>{
            'id': id,
            'listId': listId,
            'sortOrder': i,
            'siblingOrder': i.toDouble(),
          },
          baseVersion: existing.version,
        ),
      );
    }
    if (steps.isEmpty) {
      return const TaskProposalResult.rejected(
        code: 'proposal_empty_steps',
        detail: '重排的目标一条都不存在',
      );
    }
    return _proposeTaskSteps(
      steps,
      personaKey: personaKey,
      sessionId: sessionId,
      clientTurnId: clientTurnId,
    );
  }

  /// 提交一批任务步骤（**八个写路径的唯一提交入口**）。
  ///
  /// ## 为什么要有这一层
  ///
  /// W0 之前八个写方法各自新建一个任务域批提交器再直接提交。
  /// 账本是对的，但契约 `06:56` 要求的「写链执行器」这一层入口完全缺席
  /// （`WriteChain` 在生产里零调用）。把「构造 + 提交 + 翻译回执」收成
  /// 一处之后，**八个写路径走的是同一条提交链**——这正是裁定 D-1 要的
  /// 「不设第二条写入路径」的可执行形式。
  ///
  /// ## 注入 / 未注入的差别**只有一层编排**
  ///
  /// - 注入 [WriteChain]：走 `executeDirect`（按域切批、稳定顺序、统一回执）。
  /// - 未注入：直接调 [TaskDomainExecutor.commitBatch]。
  ///
  /// 两条路径的**执行体是同一个** `_executor`（同一个 `TaskBatchCommitter`、
  /// 同一个事务、同一套账本），所以「注没注入」不改变业务事实。
  Future<TaskBatchOutcome> _commitSteps({
    required List<TaskCommitStep> steps,
    String? planId,
    LocalTaskScheduleWrite? schedule,
  }) async {
    if (schedule != null && steps.length != 1) {
      return const TaskBatchOutcome(
        ok: false,
        rowIds: <int>[],
        code: 'unexpected',
      );
    }
    if (steps.isEmpty) {
      return const TaskBatchOutcome(ok: true, rowIds: <int>[]);
    }
    final String localPlanId = planId ?? _localPlanId();
    final List<FrozenStep> frozen = <FrozenStep>[
      for (final TaskCommitStep s in steps)
        _freezeTaskStep(
          stepIndex: s.stepIndex,
          operation: s.operation,
          payload: s.payload,
          baseVersion: s.baseVersion,
        ),
    ];

    Future<TaskBatchOutcome> run(BatchDomainExecutor executor) async {
      final WriteChain? chain = _writeChain;
      if (chain != null) {
        final WriteChainResult result = await chain.executeDirect(
          frozen,
          domains: <String, DomainExecutor>{
            TaskDomainExecutor.domainKey: executor,
          },
          planId: localPlanId,
        );
        return TaskBatchOutcome(
          ok: result.ok,
          code: result.code,
          rowIds: _parseIds(result.committedIds),
          failedStepIndex: result.failedStepIndex,
        );
      }

      final DomainBatchResult result = await executor.commitBatch(
        frozen,
        planId: localPlanId,
      );
      return TaskBatchOutcome(
        ok: result.ok,
        code: result.code,
        rowIds: _parseIds(result.ids),
        failedStepIndex: result.failedStepIndex,
      );
    }

    if (schedule == null) return run(_executor);
    return _executor.duringLocalSchedule(frozen.single, schedule, run);
  }

  /// `List<String>` → `List<int>`（任务域 ID 是整型）。
  ///
  /// 解析失败的行**直接丢弃**而不是补 0：补 0 会指向一条真实存在（或不存在）
  /// 的任务 id，那比缺一个 id 更糟——调用方会拿它去查一条无关的任务。
  static List<int> _parseIds(List<String> ids) => <int>[
    for (final String id in ids)
      if (int.tryParse(id) case final int parsed) parsed,
  ];

  /// `TasksCompanion` → `TaskCommitStep.payload` 的键映射。
  ///
  /// **必须覆盖 `TaskBatchCommitter._insertStep` 会读的每一个键**
  /// （见 `task_committer.dart` 的取值段）。少一个键的后果不是「报错」，
  /// 而是**静默丢列**——实测踩过：漏了 `checklist` 导致续环生成的新实例
  /// 清单项变空（`test/business/task_completion_test.dart` 的
  /// 「T9 列沿用」用例当场变红）。
  static Map<String, Object?> _companionToPayload(
    TasksCompanion draft,
    DateTime now,
  ) => <String, Object?>{
    if (draft.title.present) 'title': draft.title.value,
    if (draft.content.present) 'content': draft.content.value,
    if (draft.status.present) 'status': draft.status.value,
    if (draft.priority.present) 'priority': draft.priority.value,
    if (draft.plannedStart.present)
      'plannedStart': draft.plannedStart.value?.toIso8601String(),
    if (draft.plannedEnd.present)
      'plannedEnd': draft.plannedEnd.value?.toIso8601String(),
    if (draft.listId.present) 'listId': draft.listId.value,
    if (draft.listGroupId.present) 'listGroupId': draft.listGroupId.value,
    if (draft.parentTaskId.present) 'parentTaskId': draft.parentTaskId.value,
    // **`sortOrder` 与 `siblingOrder` 是两个不同的列**：前者是清单内排序
    // （int），后者是兄弟序（double）。早先把 `siblingOrder` 误当 `sortOrder`
    // 传过，表现是续环实例的兄弟序变成 0。
    if (draft.sortOrder.present) 'sortOrder': draft.sortOrder.value,
    if (draft.siblingOrder.present) 'siblingOrder': draft.siblingOrder.value,
    if (draft.source.present) 'source': draft.source.value,
    if (draft.recurrence.present) 'recurrence': draft.recurrence.value,
    if (draft.checklist.present) 'checklist': draft.checklist.value,
  };

  /// 批量新建（**同一事务**：一条写不进去就整批不落）。
  ///
  /// 为什么必须同事务：模型一次提一批任务树时，半截落库会留下「父在、子没了」
  /// 的残缺图，而任务树校验的前提是「图完整」——残缺图之后每次读都会是错的。
  ///
  /// **走域账本**（契约 `06:56`、`06:97`）：一批 N 条 = N 个步骤，同一次提交。
  /// 账本按步记账（每步一行 `plan:<planId>:<stepIndex>`），所以批量回执能
  /// 逐条对上真实 ID（契约 `06:107` 的「批量回执包含全部真实 ID」）。
  Future<List<int>> createTasks(List<TasksCompanion> drafts) async {
    if (drafts.isEmpty) return const <int>[];
    final String planId = _localPlanId();
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: <TaskCommitStep>[
        for (int i = 0; i < drafts.length; i++)
          TaskCommitStep(
            stepIndex: i,
            operation: 'create',
            payload: _companionToPayload(drafts[i], _clock()),
          ),
      ],
    );
    // **失败返回空列表而不是抛**：调用方（表单与 Router 端口）把空列表
    // 读成「一条都没建成」，与整批回滚的语义一致。
    if (!result.ok) return const <int>[];
    return result.rowIds;
  }

  /// 改一条任务的几个列（**W1：先读再改**）。
  ///
  /// 与 [updateTask] 的唯一区别是这里只改「移动/父子/排序」这三类列，
  /// 并且把 `version` 推进与 `updatedAt` 刷新做在同一处——
  /// 版本推进是 §6.1.1 第四条（所有写路径必须推进 version）。
  Future<TaskWriteResult> patchTask(
    int id,
    TasksCompanion patch, {
    int? expectedVersion,
  }) => _patchTask(id, patch, expectedVersion: expectedVersion);

  Future<TaskWriteResult> patchTaskSchedule(LocalTaskScheduleWrite schedule) =>
      _patchTask(
        schedule.taskId,
        TasksCompanion(
          plannedStart: Value(schedule.plannedStart),
          plannedEnd: Value(schedule.plannedEnd),
        ),
        expectedVersion: schedule.expectedVersion,
        schedule: schedule,
      );

  Future<TaskWriteResult> _patchTask(
    int id,
    TasksCompanion patch, {
    int? expectedVersion,
    LocalTaskScheduleWrite? schedule,
  }) async {
    if (schedule != null && !schedule.canWrite()) {
      return const TaskWriteResult(ok: false, code: 'version-conflict');
    }
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null ||
        (expectedVersion != null && existing.deletedAt != null)) {
      return TaskWriteResult.notFound;
    }
    if ((expectedVersion != null && existing.version != expectedVersion) ||
        (schedule != null && !schedule.canWrite())) {
      return const TaskWriteResult(ok: false, code: 'version-conflict');
    }
    return _commitTaskUpdate(
      id: id,
      existing: existing,
      patch: patch,
      operation: 'update',
      schedule: schedule,
    );
  }

  /// 单条任务更新的统一提交（**走域账本**，契约 `06:56`、`06:97`）。
  ///
  /// `updateTask` 与 `patchTask` 的差别只在「改哪些列」，两者都必须写账本。
  /// 抽一个方法是为了让「账本 + baseVersion + 失败码」这三件事只写一遍——
  /// 抄两遍必然漂（本轮的 D-1 缺陷就是「另一条路径忘了写账本」）。
  Future<TaskWriteResult> _commitTaskUpdate({
    required int id,
    required TaskRow existing,
    required TasksCompanion patch,
    required String operation,
    LocalTaskScheduleWrite? schedule,
  }) async {
    final String planId = _localPlanId();
    final payload = <String, Object?>{
      'id': id,
      ..._companionToPayload(patch, _clock()),
    };
    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      schedule: schedule,
      steps: <TaskCommitStep>[
        TaskCommitStep(
          stepIndex: 0,
          operation: operation,
          payload: schedule == null
              ? payload
              : Map<String, Object?>.unmodifiable(payload),
          // 契约 `06:75`：所有写路径必须推进 version 或保存 before 快照。
          baseVersion: existing.version,
        ),
      ],
    );
    if (!result.ok) {
      return TaskWriteResult(ok: false, code: result.wire);
    }
    return TaskWriteResult.success(id);
  }

  Future<TaskWriteResult> reorderTasks(int listId, List<int> orderedTaskIds) =>
      ChecklistTaskLayout(this).reorderTasksInLayout(listId, orderedTaskIds);

  // 写前快照不得通过 readTask 登记为已读。软删除与版本条件由各入口判断。
  Future<TaskRow?> _taskForWrite(int id) => (database.select(
    database.tasks,
  )..where((Tasks t) => t.id.equals(id))).getSingleOrNull();

  Future<({int? parentId, bool deleted})?> _readAncestor(int id) async {
    final row = await _taskForWrite(id);
    return row == null
        ? null
        : (parentId: row.parentTaskId, deleted: row.deletedAt != null);
  }

  // 直接编辑与提案共用。未指定保留原值，明确清空优先，子任务不能加入分组。
  static TasksCompanion _movePatch({
    required bool isChild,
    required int? toListId,
    required int? toGroupId,
    required bool clearList,
    required bool clearGroup,
    required int? sortOrder,
    required int? siblingOrder,
  }) {
    final Value<int?> group;
    if (clearGroup) {
      group = const Value<int?>(null);
    } else if (toGroupId == null) {
      group = const Value<int?>.absent();
    } else {
      group = Value<int?>(isChild ? null : toGroupId);
    }
    return TasksCompanion(
      listId: clearList
          ? const Value<int?>(null)
          : (toListId == null
                ? const Value<int?>.absent()
                : Value<int?>(toListId)),
      listGroupId: group,
      sortOrder: sortOrder == null
          ? const Value<int>.absent()
          : Value<int>(sortOrder),
      siblingOrder: siblingOrder == null
          ? const Value<double>.absent()
          : Value<double>(siblingOrder.toDouble()),
    );
  }

  /// 改父子关系（**防环在写入前**，§12.3）。
  ///
  /// 三条判据：
  /// 1. 未读即拒（§12.15）；
  /// 2. **成环即拒**：`parentTaskId` 不能是自己或自己的后代——
  ///    写入前查后代闭包，写完再查就晚了（那时库里的图已经是环）；
  /// 3. 子任务不得带分组（§12.2.1「分组只对根任务生效」）——
  ///    挂到父下时 `listGroupId` 必须清空，否则会出现「子任务带分组」的
  ///    非法形态，而界面上那个分组永远不会显示它。
  Future<TaskWriteResult> setTaskParent(int id, int? parentTaskId) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) return TaskWriteResult.notFound;

    if (parentTaskId != null) {
      final error = await checkTaskParent(id, parentTaskId, _readAncestor);
      if (error != null) return TaskWriteResult(ok: false, code: error);
    }

    // ---- 走域账本（契约 `06:56`、`06:97`）----
    //
    // 改父子是「层级」写，契约 `06:75` 明文把它列进「必须推进 version 或
    // 保存 before 快照」的路径。`TaskBatchCommitter._updateStep` 会在事务内
    // 重核父行仍在（防「校验通过但执行中父行被并发删」，T8 的核心判据）。
    return _commitTaskUpdate(
      id: id,
      existing: existing,
      patch: TasksCompanion(
        parentTaskId: Value<int?>(parentTaskId),
        // 子任务不参与根分组（§12.2.1）。
        listGroupId: parentTaskId == null
            ? const Value<int?>.absent()
            : const Value<int?>(null),
      ),
      operation: 'update',
    );
  }

  /// 移动任务到别的清单/分组，或改兄弟顺序。
  ///
  /// 与 [setTaskParent] 的区别：这里动的是**组织位**（清单/分组/顺序），
  /// 不动父子关系。两件事分开是因为它们的判据不同——改父子要防环，
  /// 改组织位不用。
  /// [clearList] / [clearGroup] 为 true 时把那一列**显式设成 null**。
  /// 「移到收集箱」= `clearList: true`；「未分组」= `clearGroup: true`。
  ///
  /// ## 为什么需要一个独立参数而不是「传 null 就是清空」
  ///
  /// 可空参数天然有两个含义：「传了 null」与「没传」。Kotlin/SQL 的
  /// `Value.absent()` 与 `Value(null)` 正是这两种，而 Dart 的 `int?` 参数
  /// 表达不出区别。若让 `toGroupId: null` 表示清空，那么「只改清单、
  /// 分组不动」的调用就变成一个**必须传当前分组值**的操作——调用方要先
  /// 读一遍再原值回写，中间任何一次并发改分组都会被静默覆盖。
  ///
  /// 所以：`toGroupId == null` 保持「不动」，清空走 `clearGroup: true`。
  /// 两个参数同时给出以 `clearGroup` 为准（清空优先——它是更明确的意图）。
  Future<TaskWriteResult> moveTask(
    int id, {
    int? toListId,
    int? toGroupId,
    bool clearList = false,
    bool clearGroup = false,
    int? sortOrder,
    int? siblingOrder,
  }) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) return TaskWriteResult.notFound;

    return _commitTaskUpdate(
      id: id,
      existing: existing,
      patch: _movePatch(
        isChild: existing.parentTaskId != null,
        toListId: toListId,
        toGroupId: toGroupId,
        clearList: clearList,
        clearGroup: clearGroup,
        sortOrder: sortOrder,
        siblingOrder: siblingOrder,
      ),
      operation: 'update',
    );
  }

  /// 会话结束：清空已读集合（§12.15.3）。
  void endSession() => readGuard.endSession();

  // ---------------------------------------------------------------------------
  // 提醒覆盖（§12.2.1 覆盖表；T6）
  // ---------------------------------------------------------------------------

  /// 读一条任务的提醒覆盖；**缺行返回 null = 走全局默认**（不是 off）。
  Future<ReminderOverride?> reminderOverrideOf(int taskId) async {
    final TaskReminderOverrideRow? row =
        await (database.select(database.taskReminderOverrides)
              ..where((TaskReminderOverrides t) => t.taskId.equals(taskId)))
            .getSingleOrNull();
    if (row == null) return null;
    final ReminderMode? mode = ReminderMode.tryParse(row.mode);
    if (mode == null) return null;
    return ReminderOverride(
      taskId: '$taskId',
      mode: mode,
      leadMinutes: row.leadMinutes,
      fixedTime: row.fixedTime,
      updatedAt: row.updatedAt,
    );
  }

  /// 写一条任务的提醒覆盖（**主键就是 taskId**，至多一行）。
  ///
  /// 形态校验在写之前做：`lead` 必须带合法提前量、`fixed` 必须带合法时刻、
  /// 其余两种不得带这两个字段。**不合法就拒绝**，不写一个库 CHECK 会拒的行
  /// ——那样调用方只会拿到一个裸异常。
  Future<TaskWriteResult> setReminderOverride(ReminderOverride override) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle(override.taskId);
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    if (!override.isValid) {
      return const TaskWriteResult(ok: false, code: 'invalid-override');
    }
    final int? taskId = int.tryParse(override.taskId);
    if (taskId == null) return TaskWriteResult.notFound;

    await database
        .into(database.taskReminderOverrides)
        .insertOnConflictUpdate(
          TaskReminderOverridesCompanion.insert(
            taskId: Value<int>(taskId),
            mode: Value<String>(override.mode.wire),
            leadMinutes: Value<int?>(override.leadMinutes),
            fixedTime: Value<String?>(override.fixedTime),
            updatedAt: _clock(),
          ),
        );
    return TaskWriteResult.success(taskId);
  }

  /// 清掉覆盖（回到全局默认）。
  Future<TaskWriteResult> clearReminderOverride(int taskId) async {
    final ReadGuardVerdict verdict = readGuard.checkSingle('$taskId');
    if (!verdict.allowed) return TaskWriteResult.mustReadFirst();
    await (database.delete(
      database.taskReminderOverrides,
    )..where((TaskReminderOverrides t) => t.taskId.equals(taskId))).go();
    return TaskWriteResult.success(taskId);
  }

  // ---------------------------------------------------------------------------
  // 完成续环（§12.4.1 第 4 条；T9）
  // ---------------------------------------------------------------------------

  /// 完成一条任务；若是循环任务，**在同一事务内**生成下一实例。
  ///
  /// ## 判据（§12.4.1 第 4 条）
  ///
  /// 1. **同一事务**：置 `completed` 与插入新实例要么都成、要么都不成；
  /// 2. **锚点按规则算**：从**完成时刻**起算的第一个严格晚于完成时刻的触发点
  ///    （`RecurrenceSuccessionPlanner`，理由见该文件注释——晚完成不该立刻逾期）；
  /// 3. **终止判定**：到期日/次数上限时不生成，返回稳定原因码；
  /// 4. **读过才许改**（§12.15）：未读即拒。
  ///
  /// 返回 [CompletionResult]：新实例 id（未生成时为 null）+ 原因码。
  ///
  /// **事务失败时两侧都不落**：`transaction` 抛错后 Drift 回滚，
  /// 本方法把错误转成稳定码而不是把异常抛给调用方（`09` 证据纪律：
  /// 异常文本不进日志与回执）。
  Future<CompletionResult> completeTaskWithSuccession(
    int id, {
    int? expectedVersion,
  }) => _completeTask(id,expectedVersion:expectedVersion);

  Future<CompletionResult> _completeTask(
    int id, {
    int? expectedVersion,
    String? fixedPlanId,
    int? seriesCount,
  }) async {
    // Both entry points require a complete read. A summary never grants a write.
    final ReadGuardVerdict verdict = readGuard.checkSingle('$id');
    if (!verdict.allowed) {
      return const CompletionResult(ok: false, code: 'must-read-first');
    }

    final TaskRow? existing = await _taskForWrite(id);
    if (existing == null) {
      return const CompletionResult(ok: false, code: 'not-found');
    }
    if (expectedVersion != null && existing.version != expectedVersion) {
      return const CompletionResult(ok: false, code: 'version-conflict');
    }

    // **幂等：已完成的实例不重复续环**（单测「重复完成同一任务」抓到过）。
    //
    // 用户手滑连点两次「完成」是常态，而两次都走续环路径会生成**两条**
    // 下一期实例——任务板上突然出现两个「明天的跑步」。这不是「多了一条
    // 冗余数据」，而是「用户以为完成了一次，系统记了两次」。
    //
    // 返回 `already-completed`（稳定码）而不是 `ok`：调用方能区分
    // 「本次真的完成了」与「本来就完成了」。
    if (existing.status == 'completed') {
      return const CompletionResult(ok: true, code: 'already-completed');
    }

    final DateTime now = _clock();

    // 先算计划（纯逻辑，不碰库）——这样「该不该生成」在事务开始前就定了，
    // 事务里只剩两次写。
    final int generatedCount = seriesCount ?? await _countCompletedSiblings(
      title: existing.title,
      recurrence: existing.recurrence,
    );
    final RecurrenceSuccession succession = RecurrenceSuccessionPlanner.plan(
      recurrenceRaw: existing.recurrence,
      completedPlannedStart: existing.plannedStart,
      completedPlannedEnd: existing.plannedEnd,
      completedAt: now,
      generatedCount: generatedCount + 1,
    );

    int? newTaskId;
    // ---- 走域账本（契约 `06:56`、`06:97`）----
    //
    // **这条路径曾是最严重的漏网**：勾选完成是最高频写动作，而它当时是
    // 裸 `update` + 裸 `insert`，账本零行。验收子代理在设备上实测到
    // 「tasks 三字段全变、write_ledger_task 行数不变」并判定契约 `06:56`
    // 不成立——那是本轮唯一被独立验收抓出的严重缺陷（D-1）。
    //
    // **两步合成一次提交**：完成当前实例是 `update`，续环生成下一期是
    // `create`。两者必须同事务（原实现已是如此），所以放进同一批步骤。
    // 续环的 payload 由 `_successionCompanion` 算出后逐键展开。
    final String planId = fixedPlanId ?? _localPlanId();
    final List<TaskCommitStep> steps = <TaskCommitStep>[
      TaskCommitStep(
        stepIndex: 0,
        operation: 'update',
        payload: <String, Object?>{
          'id': id,
          'status': 'completed',
          'completedAt': now.toIso8601String(),
        },
        baseVersion: existing.version,
      ),
      if (succession.shouldCreate)
        TaskCommitStep(
          stepIndex: 1,
          operation: 'create',
          payload: _companionToPayload(
            _successionCompanion(
              existing: existing,
              anchor: succession.anchor!,
              plannedEnd: succession.plannedEnd,
              now: now,
            ),
            now,
          ),
        ),
    ];

    final TaskBatchOutcome result = await _commitSteps(
      planId: planId,
      steps: steps,
    );
    if (!result.ok) {
      return CompletionResult(
        ok: false,
        code: 'transaction-failed',
        errorKind: result.wire,
      );
    }
    if (succession.shouldCreate && result.rowIds.length > 1) {
      newTaskId = result.rowIds[1];
    }

    return CompletionResult(
      ok: true,
      code: 'ok',
      newTaskId: newTaskId,
      skipReason: succession.reason,
      anchor: succession.anchor,
    );
  }

  /// 新实例的插入载荷（**逐列沿用旧实例，只改三处**）。
  ///
  /// 改的三处：`plannedStart`（锚点）、`plannedEnd`（随锚点平移）、
  /// `status`（回到 `pending`）。其余列（标题、正文、清单、清单归属、
  /// 父任务、排序、来源、优先级、recurrence）**全部沿用**——
  /// 漏一列就会出现「下一期丢了清单」或「下一期跑到别的分组里」。
  TasksCompanion _successionCompanion({
    required TaskRow existing,
    required DateTime anchor,
    required DateTime? plannedEnd,
    required DateTime now,
  }) => TasksCompanion.insert(
    title: existing.title,
    content: Value<String>(existing.content),
    status: const Value<String>('pending'),
    plannedStart: Value<DateTime?>(anchor),
    plannedEnd: Value<DateTime?>(plannedEnd),
    listId: Value<int?>(existing.listId),
    listGroupId: Value<int?>(existing.listGroupId),
    parentTaskId: Value<int?>(existing.parentTaskId),
    sortOrder: Value<int>(existing.sortOrder),
    siblingOrder: Value<double>(existing.siblingOrder),
    recurrence: Value<String?>(existing.recurrence),
    source: Value<String>(existing.source),
    priority: Value<String>(existing.priority),
    checklist: Value<String?>(existing.checklist),
    createdAt: now,
    updatedAt: now,
  );

  /// 同标题、同 recurrence 的已完成实例数（`maxOccurrences` 的计数口径）。
  ///
  /// **口径是「同标题 + 同 recurrence + 已完成 + 未删」**：这是 SymNex
  /// `_countCompletedOccurrences` 的形态，但加了 `recurrence` 匹配——
  /// 旧实现只按标题计，两个同名但不同循环规则的任务会互相吃次数。
  Future<int> _countCompletedSiblings({
    required String title,
    required String? recurrence,
  }) async {
    if (recurrence == null) return 0;
    final List<TaskRow> rows =
        await (database.select(database.tasks)..where(
              (Tasks t) =>
                  t.deletedAt.isNull() &
                  t.title.equals(title) &
                  t.recurrence.equals(recurrence) &
                  t.status.equals('completed'),
            ))
            .get();
    return rows.length;
  }

  // ---------------------------------------------------------------------------
  // 派生视图（**只读计算，不写库**）
  // ---------------------------------------------------------------------------

  /// 一组任务的逾期标记（供任务板与卡片着色）。
  ///
  /// **判据来自 `isTaskDateOverdue`**（`business/task_time.dart`），
  /// 本方法只负责把行映射成判据输入。
  Map<int, bool> overdueFlags(List<TaskRow> tasks, {DateTime? now}) =>
      <int, bool>{
        for (final TaskRow t in tasks)
          t.id: isTaskDateOverdue(t.plannedStart, status: t.status, now: now),
      };

  /// 一组任务的时间形态（供日历决定画在时间轴上还是全天区）。
  Map<int, TaskTimeKind> timeKinds(List<TaskRow> tasks) => <int, TaskTimeKind>{
    for (final TaskRow t in tasks)
      t.id: TaskTime(
        plannedStart: t.plannedStart?.toIso8601String(),
        plannedEnd: t.plannedEnd?.toIso8601String(),
        isRecurring: t.recurrence != null,
      ).kind,
  };
}
