/// 旧工程 task UI 层 → 本工程 `TaskRepository` 的适配层（契约 `12` §12.1）。
/// 所有写入均经 `TaskRepository` 公开方法，不自写 SQL。
library;

import '../../core/domain/task/task_schedule_shift.dart';
import 'package:drift/drift.dart'
    show
        BooleanExpressionOperators,
        ComparableExpr,
        HasResultSet,
        Insertable,
        Join,
        JoinedSelectStatement,
        OrderClauseGenerator,
        OrderingTerm,
        Selectable,
        TableUpdate,
        TableUpdateQuery,
        Value,
        innerJoin;

import '../../core/logging/app_logger.dart';
import '../../business/logical_day.dart';
import '../../business/task_domain_executor.dart' show LocalTaskScheduleWrite;
import '../../business/task_repository.dart';
import '../db/databases.dart';
import 'attachment_refs_repository.dart';
import '../db/task_tables_v2.dart';


part 'tasks_repository_checklist.dart';

/// 旧名适配器。**类名不能改**：迁入的 UI 层按 `TasksRepository` 调用。

/// 撤销/重做快照的数据载体（2026-11-10 迁入）。
///
/// ## 为什么定义在适配层而不是 UI 层
///
/// 它是**数据层契约**：三张表的全量行。定义在 UI 层会让适配层反向依赖 UI。
///
/// ## 为什么不含 `matters` / `edges`
///
/// 旧工程的旧版本快照含事件容器与阻塞边，那两个概念本工程不存在
/// （任务只有父子层级，没有 DAG）。
class TaskUndoRestoreSnapshot {
  const TaskUndoRestoreSnapshot({
    required this.tasks,
    required this.taskLists,
    required this.taskListGroups,
  });

  final List<TaskRow> tasks;
  final List<TaskListRow> taskLists;
  final List<TaskListGroupRow> taskListGroups;
}

class TasksRepository {
  TasksRepository(this._inner, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final TaskRepository _inner;
  final DateTime Function() _clock;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  /// 映射：[TaskRepository.readTask]（顺带记入读守卫，后续写它不会报
  /// `must-read-first`）。
  Future<TaskRow?> getById(int id) => _inner.readTask(id);

  /// 映射：[TaskRepository.queryTasks] 的 `statuses` 闭集——`status` 是二值闭集，
  /// 「活跃 = 非 completed」即只取 `pending`；软删行由 `queryTasks` 默认排除。
  ///
  /// 降级：旧实现返回**全部未删任务（含已完成）**，这里不含已完成——
  /// 父级选择器与兄弟序计算看不到已完成行。
  Future<List<TaskRow>> activeTasks() =>
      _inner.queryTasks(const TaskQuery(statuses: <String>['pending']));

  /// 映射：[TaskRepository.queryTasks] 取不加状态条件的全集（= 旧 `getAll`）。
  Future<List<TaskRow>> getAll() => _inner.queryTasks(const TaskQuery());

  // ---------------------------------------------------------------------------
  // 写（全部经仓储的写路径：写链 + 读守卫 + 版本推进）
  // ---------------------------------------------------------------------------

  /// 映射：[TaskRepository.patchTask]；版本校验本工程在提交器内按**库内当前
  /// version** 做，这里只把 [expectedVersion] 做前置短路（第三位可省略，
  /// 迁入的调用点大多只传两个实参）。
  Future<bool> updateWithVersion(
    TaskRow current,
    Insertable<TaskRow> modified, [
    int? expectedVersion,
  ]) async {
    if (expectedVersion != null && expectedVersion != current.version) {
      return false;
    }
    return _patchOk(
      current.id,
      _toCompanion(modified),
      expectedVersion: expectedVersion,
    );
  }

  /// 映射：[TaskRepository.createTasks]（单元素批），返回第一个 id；
  /// 整批失败时本工程返回空列表，这里返回 0（= 没建成）。
  Future<int> insert(Insertable<TaskRow> entity) async {
    final List<int> ids = await _inner.createTasks(<TasksCompanion>[
      _toCompanion(entity),
    ]);
    return ids.isEmpty ? 0 : ids.first;
  }

  /// 映射：[TaskRepository.patchTask]（id 从 `TaskRow.id` 或 companion 的 id 取）。
  Future<bool> update(Insertable<TaskRow> entity) async {
    final int? id = _idOf(entity);
    if (id == null) return false;
    return _patchOk(id, _toCompanion(entity));
  }

  /// 映射：[TaskRepository.setTaskParent] + 一次 `patchTask(siblingOrder)`。
  /// 旧工程第三位实参是 `order`（落点中点序，double）；本工程 `setTaskParent`
  /// 没有该参数，故先改父子、再补写兄弟序以还原落点。`index`（整数落点）
  /// 由适配层换算成中点序，等价可达。
  Future<void> setParentTask(
    int taskId,
    int? parentId, {
    int? index,
    double? order,
  }) async {
    TaskWriteResult result = await _inner.setTaskParent(taskId, parentId);
    if (!result.ok && result.code == 'must-read-first') {
      await _inner.readTask(taskId);
      result = await _inner.setTaskParent(taskId, parentId);
    }
    // 环 / 父行不存在时本工程返回稳定码（旧工程抛异常），此处只放弃本次写入。
    if (!result.ok) {
      // **不静默放弃**（2026-11-10）：`moveTaskTo` 只看这个方法的返回 void，
      // 写失败时它仍返回 true，页面提示「已移动」而库里没变。
      // 记下稳定错误码，让「拖了没反应」在日志里可查。
      AppLogger.instance.w(
        'setParentTask 被拒 taskId=$taskId parentId=$parentId code=${result.code}',
        tag: LogTag.db,
      );
      return;
    }
    final double? target =
        order ?? await _orderForIndex(parentId, taskId, index);
    if (target == null) return;
    await _patchOk(taskId, TasksCompanion(siblingOrder: Value<double>(target)));
  }

  /// 映射：[TaskRepository.moveTask]（`clearList: true` 表达「移到收集箱」）。
  /// 旧语义「根任务改清单时携带整棵子树」由适配层补：按 `parentTaskId` 收集
  /// 后代，逐个 moveTask（本工程 moveTask 只动一行）。清单不存在时零写入
  /// （旧实现同样返回 false）。
  Future<void> setTaskList(int taskId, int? listId) async {
    final TaskRow? task = await _inner.readTask(taskId);
    if (task == null) return;
    if (listId != null) {
      final List<TaskListRow> lists = await _inner.queryLists();
      if (!lists.any((TaskListRow l) => l.id == listId)) return;
    }
    final List<int> ids = <int>[taskId];
    if (task.parentTaskId == null) {
      ids.addAll(_descendantIds(await getAll(), taskId));
    }
    for (final int id in ids) {
      await _moveToList(id, listId);
    }
  }

  /// 映射：[TaskRepository.moveTask]（`clearGroup: true` 表达「未分组」）。
  /// 只对根任务生效（§12.2.1）：子任务写入即清空分组（旧实现同）；分组不存在
  /// 时零写入。
  /// 映射：[TaskRepository.moveTask]（`clearGroup: true` 表达「未分组」）。
  ///
  /// 返回 `bool`：拷入的调用点用它判断「只有顶层任务可以设置根分组」
  /// 并给用户提示。所以这里必须把成败传出去，不能一律 void。
  Future<bool> setTaskListGroup(int taskId, int? groupId) async {
    final TaskRow? task = await _inner.readTask(taskId);
    if (task == null) return false;
    if (task.parentTaskId != null) {
      await _moveToGroup(taskId, null);
      return false;
    }
    if (groupId != null) {
      final int? listId = task.listId;
      if (listId == null) return false;
      final List<TaskListGroupRow> groups = await _inner.queryGroups(listId);
      if (!groups.any((TaskListGroupRow g) => g.id == groupId)) return false;
    }
    await _moveToGroup(taskId, groupId);
    return true;
  }

  /// 映射：[TaskRepository.completeTaskWithSuccession]（已完成分支走
  /// `patchTask(status: pending)` 还原旧 toggle 的「取消完成」语义）。
  Future<int?> toggleComplete(int id) async {
    final TaskRow? task = await _inner.readTask(id);
    if (task == null) return null;
    if (task.status == 'completed') {
      await _patchOk(
        id,
        const TasksCompanion(status: Value<String>('pending')),
      );
      return null;
    }
    return completeAndRecur(id);
  }

  /// 映射：[TaskRepository.completeTaskWithSuccession]，返回续环生成的新实例 id。
  Future<int?> completeAndRecur(int id) async =>
      (await completeWithReceipt(id)).newTaskId;

  /// 只完成，绝不把已经完成的任务反向打开。
  Future<CompletionResult> completeWithReceipt(int id, {int? expectedVersion}) async {
    CompletionResult result = await _inner.completeTaskWithSuccession(id, expectedVersion: expectedVersion);
    if (!result.ok && result.code == 'must-read-first') {
      await _inner.readTask(id);
      result = await _inner.completeTaskWithSuccession(id, expectedVersion: expectedVersion);
    }
    return result;
  }

  /// 降级：本工程没有 watch 流，用 `queryTasks` 包成单值流。
  ///
  /// **响应式**（2026-11-10 修）：watch `tasks` 表，任何写入（新建/编辑/
  /// 删除/完成/改期）都会重跑分桶并推新值。
  ///
  /// 返回 `Map<String, List<TaskRow>>`（旧看板的 8 个桶），不是扁平列表。
  ///
  /// ## 为什么是「watch 全表 + 重跑分桶」而不是 watch 一个现成查询
  ///
  /// 分桶（逾期/今日/本周/本月/更远/未安排/已完成）是**纯日期计算**，
  /// drift 只能 watch「SQL 查询」、watch 不了「计算」。所以 watch 一张
  /// 覆盖全部任务的基础查询，每次变化时把结果喂给同一个 `_bucketed`——
  /// 分桶口径一行不改，只是触发时机从「建流时一次」变成「表变就重算」。
  Stream<Map<String, List<TaskRow>>> watchBucketed(
    DateTime logicalToday,
    Object? settings,
  ) {
    final Selectable<TaskRow> q = db.select(db.tasks)
      ..where((Tasks t) => t.deletedAt.isNull());
    // `distinct` 去重：drift 在多表 join 时可能对同一状态重发。
    return q
        .watch()
        .asyncMap((_) => _bucketed(logicalToday, settings))
        .distinct((a, b) => identical(a, b));
  }

  /// 结束日期包含当天。用下一天零点作开区间终点，避免漏掉末秒的小数部分。
  /// Drift 监听 tasks 表，任务移出查询范围时仍会重发。只取日期范围内的行；
  /// 有排期的任务只记在计划日，未排期的已完成任务只记在完成日。
  Stream<List<TaskRow>> watchByDateRangeMerged(DateTime start, DateTime end) {
    final DateTime from = LogicalDay.calendarDateOf(start);
    final DateTime last = LogicalDay.calendarDateOf(end);
    final DateTime until = DateTime(last.year, last.month, last.day + 1);
    final query = db.select(db.tasks)
      ..where((t) => t.deletedAt.isNull())
      ..where(
        (t) =>
            (t.plannedStart.isBiggerOrEqualValue(from) &
                t.plannedStart.isSmallerThanValue(until)) |
            (t.plannedStart.isNull() &
                t.status.equals('completed') &
                t.completedAt.isBiggerOrEqualValue(from) &
                t.completedAt.isSmallerThanValue(until)),
      )
      ..orderBy([
        (t) => OrderingTerm.asc(t.sortOrder),
        (t) => OrderingTerm.asc(t.siblingOrder),
        (t) => OrderingTerm.asc(t.id),
      ]);
    return query.watch().map(
      (rows) =>
          rows.map(TaskRepository.normalizeTaskTimes).toList(growable: false),
    );
  }

  Stream<Map<DateTime, int>> watchDailyCountByMonthMerged(
    int year,
    int month,
  ) => watchByDateRangeMerged(
    DateTime(year, month),
    DateTime(year, month + 1, 0),
  ).map(_dailyCount);

  Stream<Map<DateTime, int>> watchDailyCountByYearMerged(int year) =>
      watchByDateRangeMerged(
        DateTime(year),
        DateTime(year, 12, 31),
      ).map(_dailyCount);

  Stream<List<TaskRow>> watchUndated() {
    final query = db.select(db.tasks)
      ..where(
        (t) =>
            t.deletedAt.isNull() &
            t.status.equals('pending') &
            t.plannedStart.isNull(),
      )
      ..orderBy([
        (t) => OrderingTerm.asc(t.sortOrder),
        (t) => OrderingTerm.asc(t.siblingOrder),
        (t) => OrderingTerm.asc(t.id),
      ]);
    return query.watch().map(
      (rows) =>
          rows.map(TaskRepository.normalizeTaskTimes).toList(growable: false),
    );
  }

  /// 映射：循环 `patchTask(plannedStart)`，保留各任务原有 HH:mm 时刻
  /// （旧 DAO 的批量平移口径）。
  ///
  /// `date == null`（= 取消排期）时**逐条写 `Value<DateTime?>(null)`**。
  ///
  /// ## 2026-11-10 修正：原先这里直接 `return 0` 不写
  ///
  /// 原注释的理由是「本工程写链把 `plannedStart: null` 当『不动』，
  /// 清空表达不出来」。**这个前提经查证是错的**：
  ///
  /// `TaskRepository._companionToPayload` 里写的是
  /// `if (draft.plannedStart.present) 'plannedStart': draft.plannedStart.value?...`，
  /// 即**只要 `Value` 是 present 就写入，`Value(null)` 会落成 SQL NULL**。
  /// 它区分的是「present 与否」，不是「value 是否为 null」。
  ///
  /// 这条错误认知的代价：用户在表单里清空日期，保存后日期又回来
  /// （用户报的「改完不生效」之一）。
  Future<int> batchUpdatePlannedStart(List<int> ids, DateTime? date) async {
    int updated = 0;
    for (final id in ids) {
      if (await movePlannedStartWithReceipt(id, date)) updated++;
    }
    return updated;
  }

  Future<bool> movePlannedStartWithReceipt(
    int id,
    DateTime? date, {
    int? expectedVersion,
    bool keepSpan = false,
  }) async {
    final row = await _inner.readTask(id);
    if (row == null || row.deletedAt != null) return false;
    final moved = date == null ? null : shiftTaskSchedule(date, row.plannedStart, row.plannedEnd);
    return _patchOk(
      id, TasksCompanion(
        plannedStart: Value(moved?.start),
        plannedEnd: keepSpan && moved?.end != null ? Value(moved!.end) : const Value.absent(),
      ),
      expectedVersion: expectedVersion,
    );
  }

  /// 把资料库文件挂到一条任务 / 记录上（契约 `09` §9.6.3）。
  ///
  /// ## 锚的换算
  ///
  /// 引用表的 `record_id` 有两种形态：记录侧直接用记录 id，任务侧是
  /// `task:<本机任务 id>`。调用方传进来的是**裸 id** 加一个 `module`，
  /// 换算在本层做——**仓储不猜前缀**（它只认最终锚串），否则「模块名到锚串」
  /// 的映射会有两个实现，早晚不一致。
  ///
  /// ## 记录域库从哪来
  ///
  /// 本适配器只持有 [TaskRepository]，而引用表挂在记录域库上。不另开一个
  /// 构造参数：`TaskRepository` 已经为「软删任务连带清理引用」持有一份
  /// （装配点注入），从那里取即可——**同一个 `PartnerDataLayer` 的同一个
  /// 库实例**，不会出现两条连接到同一个 SQLite 文件的怪相。
  ///
  /// 未注入记录库时返回 `false` 并留一条 warn：**不抛**。抛出去会让任务
  /// 表单的「挂文件」整条流程崩掉，而这只是一种能力缺失。
  Future<bool> linkFile({
    required String fileId,
    required String module,
    required String recordId,
  }) async {
    final RecordsDatabase? recordsDb = _inner.recordsDatabase;
    if (recordsDb == null) {
      AppLogger.instance.w(
        'linkFile 未注入记录库 file=$fileId module=$module '
        'record=$recordId',
        tag: LogTag.db,
      );
      return false;
    }
    return AttachmentRefsRepository(recordsDb).attach(
      recordId: module == 'task' ? 'task:$recordId' : recordId,
      attachmentId: fileId,
    );
  }

  /// 映射：[TaskRepository.createGroup]（旧签名是位置参数 `(listId, name)`）。
  Future<TaskListGroupRow?> createGroup(int listId, String name) =>
      _inner.createGroup(listId: listId, name: name);

  // ---------------------------------------------------------------------------
  // 内部：写路径适配
  // ---------------------------------------------------------------------------

  /// 经 `patchTask` 写一次；`must-read-first` 时补一次全文读再重试一次。
  ///
  /// 补读是**真读**（`readTask` 记入读守卫），不是绕过守卫——契约 `12` §12.15
  /// 要求「读过才许改」，迁入的 UI 大多拿着流里的行直接改。
  Future<bool> _patchOk(int id, TasksCompanion patch, {int? expectedVersion}) =>
      _writeAfterRead(id, () =>
          _inner.patchTask(id, patch, expectedVersion: expectedVersion));

  Future<bool> updateScheduleWithVersion(LocalTaskScheduleWrite schedule) =>
      _writeAfterRead(schedule.taskId, () => _inner.patchTaskSchedule(schedule));

  Future<bool> _writeAfterRead(
    int id,
    Future<TaskWriteResult> Function() write,
  ) async {
    final first = await write();
    if (first.ok || first.code != 'must-read-first') return first.ok;
    await _inner.readTask(id);
    return (await write()).ok;
  }

  /// 把 `Insertable<TaskRow>`（`TaskRow` 或 `TasksCompanion`）统一成伴随类。
  static TasksCompanion _toCompanion(Insertable<TaskRow> entity) {
    if (entity is TasksCompanion) return entity;
    if (entity is TaskRow) return entity.toCompanion(false);
    throw ArgumentError.value(entity, 'entity', '只支持 TaskRow 或 TasksCompanion');
  }

  static int? _idOf(Insertable<TaskRow> entity) {
    if (entity is TaskRow) return entity.id;
    if (entity is TasksCompanion) {
      return entity.id.present ? entity.id.value : null;
    }
    return null;
  }

  /// 经 `moveTask` 改清单归属；`listId == null` 走 `clearList`（本工程区分
  /// 「传 null」与「没传」，可空实参表达不出这个区别）。
  Future<void> _moveToList(int id, int? listId) async {
    TaskWriteResult result = await _inner.moveTask(
      id,
      toListId: listId,
      clearList: listId == null,
    );
    if (!result.ok && result.code == 'must-read-first') {
      await _inner.readTask(id);
      result = await _inner.moveTask(
        id,
        toListId: listId,
        clearList: listId == null,
      );
    }
  }

  /// 经 `moveTask` 改分组归属；`groupId == null` 走 `clearGroup`。
  Future<void> _moveToGroup(int id, int? groupId) async {
    TaskWriteResult result = await _inner.moveTask(
      id,
      toGroupId: groupId,
      clearGroup: groupId == null,
    );
    if (!result.ok && result.code == 'must-read-first') {
      await _inner.readTask(id);
      result = await _inner.moveTask(
        id,
        toGroupId: groupId,
        clearGroup: groupId == null,
      );
    }
  }

  /// 按 `parentTaskId` 收集后代 id（旧 `TaskOrganization.descendantIds` 的等价物：
  /// 本文件不 import UI 层 domain，避免数据层反向依赖表现层）。
  static List<int> _descendantIds(List<TaskRow> all, int rootId) {
    final Map<int, List<int>> children = <int, List<int>>{};
    for (final TaskRow t in all) {
      final int? parent = t.parentTaskId;
      if (parent == null) continue;
      children.putIfAbsent(parent, () => <int>[]).add(t.id);
    }
    final List<int> out = <int>[];
    final List<int> queue = <int>[rootId];
    final Set<int> seen = <int>{rootId};
    while (queue.isNotEmpty) {
      final int current = queue.removeLast();
      for (final int childId in children[current] ?? const <int>[]) {
        if (seen.add(childId)) {
          out.add(childId);
          queue.add(childId);
        }
      }
    }
    return out;
  }

  /// 整数落点 → 同父兄弟间的中点序（与旧工程拖拽落点同一算法）。
  Future<double?> _orderForIndex(int? parentId, int taskId, int? index) async {
    if (index == null) return null;
    final List<TaskRow> siblings =
        (await getAll())
            .where((TaskRow t) => t.id != taskId && t.parentTaskId == parentId)
            .toList()
          ..sort(
            (TaskRow a, TaskRow b) => a.siblingOrder.compareTo(b.siblingOrder),
          );
    if (siblings.isEmpty) return 0;
    final int at = index < 0
        ? 0
        : (index > siblings.length ? siblings.length : index);
    final double? prev = at > 0 ? siblings[at - 1].siblingOrder : null;
    final double? next = at < siblings.length
        ? siblings[at].siblingOrder
        : null;
    if (prev == null && next == null) return 0;
    if (prev == null) return next! - 1;
    if (next == null) return prev + 1;
    return (prev + next) / 2;
  }

  // ---------------------------------------------------------------------------
  // 内部：读侧聚合（纯函数，不写库、不拼 SQL）
  // ---------------------------------------------------------------------------

  Future<Map<String, List<TaskRow>>> _bucketed(
    DateTime logicalToday,
    Object? settings,
  ) async {
    final List<TaskRow> all = await _inner.queryTasks(const TaskQuery());
    final LogicalDaySettings effective = settings is LogicalDaySettings
        ? settings
        : LogicalDay.currentSettings;
    final DateTime logicalDayStart = LogicalDay.calendarDateOf(logicalToday);
    final ({DateTime dayStart, DateTime dayEnd}) bounds =
        LogicalDay.boundaryForLogicalDate(
          logicalDayStart,
          dayStartHour: effective.effectiveStartHour,
        );
    final DateTime now = _clock().toLocal();
    final DateTime weekStart = LogicalDay.weekStartOf(logicalDayStart);
    final DateTime weekEndExclusive = weekStart.add(const Duration(days: 7));
    final DateTime monthEndExclusive = DateTime(
      logicalDayStart.year,
      logicalDayStart.month + 1,
      1,
    );

    final List<TaskRow> overdue = <TaskRow>[];
    final List<TaskRow> today = <TaskRow>[];
    final List<TaskRow> thisWeek = <TaskRow>[];
    final List<TaskRow> thisMonth = <TaskRow>[];
    final List<TaskRow> further = <TaskRow>[];
    final List<TaskRow> unscheduled = <TaskRow>[];
    final List<TaskRow> completed = <TaskRow>[];
    final List<TaskRow> completedThisWeek = <TaskRow>[];

    for (final TaskRow t in all) {
      if (t.status == 'completed') {
        completed.add(t);
        final DateTime? doneAt = t.completedAt;
        if (doneAt != null &&
            !doneAt.isBefore(weekStart) &&
            doneAt.isBefore(weekEndExclusive)) {
          completedThisWeek.add(t);
        }
        continue;
      }
      final DateTime? planned = t.plannedStart;
      if (planned == null) {
        unscheduled.add(t);
      } else {
        final DateTime localPlanned = planned.toLocal();
        final bool allday =
            localPlanned.hour == 0 &&
            localPlanned.minute == 0 &&
            localPlanned.second == 0;
        final String bucket;
        if (allday) {
          bucket = _bucketOf(
            LogicalDay.calendarDateOf(localPlanned),
            dayStart: logicalDayStart,
            dayEnd: logicalDayStart.add(const Duration(days: 1)),
            weekEndExclusive: weekEndExclusive,
            monthEndExclusive: monthEndExclusive,
          );
        } else if (localPlanned.isBefore(now)) {
          bucket = 'overdue';
        } else if (!localPlanned.isBefore(bounds.dayStart) &&
            localPlanned.isBefore(bounds.dayEnd)) {
          bucket = 'today';
        } else {
          final DateTime plannedLogicalDay = LogicalDay.logicalTodayAt(
            localPlanned,
            effective,
          );
          bucket = _bucketOf(
            plannedLogicalDay,
            dayStart: logicalDayStart,
            dayEnd: logicalDayStart.add(const Duration(days: 1)),
            weekEndExclusive: weekEndExclusive,
            monthEndExclusive: monthEndExclusive,
          );
        }
        switch (bucket) {
          case 'overdue':
            overdue.add(t);
          case 'today':
            today.add(t);
          case 'thisWeek':
            thisWeek.add(t);
          case 'thisMonth':
            thisMonth.add(t);
          default:
            further.add(t);
        }
      }
    }

    overdue.sort(_compareOpen);
    today.sort(_compareOpen);
    thisWeek.sort(_compareOpen);
    thisMonth.sort(_compareOpen);
    further.sort(_compareOpen);
    unscheduled.sort(_compareOpen);
    completed.sort(_compareCompleted);
    completedThisWeek.sort(_compareCompleted);

    return <String, List<TaskRow>>{
      'overdue': overdue,
      'today': today,
      'thisWeek': thisWeek,
      'thisMonth': thisMonth,
      'further': further,
      'unscheduled': unscheduled,
      'completed': completed,
      'completedThisWeek': completedThisWeek,
    };
  }

  static Map<DateTime, int> _dailyCount(List<TaskRow> rows) {
    final counts = <DateTime, int>{};
    for (final row in rows) {
      final day = LogicalDay.calendarDateOf(
        row.plannedStart ?? row.completedAt!,
      );
      counts[day] = (counts[day] ?? 0) + 1;
    }
    return counts;
  }

  /// 到期分桶（与旧 `classifyBucket` 同序：逾期 → 今日 → 本周 → 本月 → 更远）。
  static String _bucketOf(
    DateTime planned, {
    required DateTime dayStart,
    required DateTime dayEnd,
    required DateTime weekEndExclusive,
    required DateTime monthEndExclusive,
  }) {
    if (planned.isBefore(dayStart)) return 'overdue';
    if (planned.isBefore(dayEnd)) return 'today';
    if (planned.isBefore(weekEndExclusive)) return 'thisWeek';
    if (planned.isBefore(monthEndExclusive)) return 'thisMonth';
    return 'further';
  }

  /// 未完成桶的排序：清单序 → 兄弟序 → 计划开始 → 创建时间倒序
  /// （旧实现另有「今日加权」，本工程无可用的加权器，未复刻）。
  static int _compareOpen(TaskRow a, TaskRow b) {
    final int bySort = a.sortOrder.compareTo(b.sortOrder);
    if (bySort != 0) return bySort;
    final int bySibling = a.siblingOrder.compareTo(b.siblingOrder);
    if (bySibling != 0) return bySibling;
    final DateTime? aStart = a.plannedStart;
    final DateTime? bStart = b.plannedStart;
    if (aStart != null && bStart != null) {
      final int byStart = aStart.compareTo(bStart);
      if (byStart != 0) return byStart;
    } else if (aStart != null) {
      return -1;
    } else if (bStart != null) {
      return 1;
    }
    return b.createdAt.compareTo(a.createdAt);
  }

  /// 已完成桶的排序：完成时间倒序，同刻按创建时间倒序（旧口径）。
  static int _compareCompleted(TaskRow a, TaskRow b) {
    final DateTime? aDone = a.completedAt;
    final DateTime? bDone = b.completedAt;
    if (aDone != null && bDone != null) {
      final int byDone = bDone.compareTo(aDone);
      if (byDone != 0) return byDone;
      return b.createdAt.compareTo(a.createdAt);
    }
    if (aDone != null) return -1;
    if (bDone != null) return 1;
    return b.createdAt.compareTo(a.createdAt);
  }

  // ---------------------------------------------------------------------------
  // 第二批适配（2026-11-10，清编译错误时补齐）
  //
  // 这批方法在 C 档任务书里没列（当时只按 task UI 的**直接**调用统计），
  // 但清单抽屉、分组管理、专注面板与日历动作都在用。全部映射到本工程已有方法。
  // ---------------------------------------------------------------------------

  /// 映射：`queryLists()`。旧工程叫 `watchLists`（流），本工程只有一次性查询。
  ///
  /// **响应式**（2026-11-10 修）：watch `task_lists` 表。
  Stream<List<TaskListRow>> watchLists() {
    final Selectable<TaskListRow> q = db.select(db.taskLists)
      ..orderBy(<OrderClauseGenerator<$TaskListsTable>>[
        ($TaskListsTable t) => OrderingTerm.asc(t.sortOrder),
        ($TaskListsTable t) => OrderingTerm.asc(t.id),
      ]);
    return q.watch();
  }

  /// 映射：`queryGroups(listId)`，改成响应式（2026-11-10）。
  Stream<List<TaskListGroupRow>> watchGroups(int listId) {
    final Selectable<TaskListGroupRow> q = db.select(db.taskListGroups)
      ..where((TaskListGroups t) => t.listId.equals(listId))
      ..orderBy(<OrderClauseGenerator<$TaskListGroupsTable>>[
        ($TaskListGroupsTable t) => OrderingTerm.asc(t.sortOrder),
        ($TaskListGroupsTable t) => OrderingTerm.asc(t.id),
      ]);
    return q.watch();
  }

  /// 遍历所有清单的 `queryGroups`（全局分组视图）。
  ///
  /// ## 2026-11-27（W3-1 §4.6）：从假流改成真流
  ///
  /// 修前 `async* { ... yield all; }`——订阅时查一次就结束。分组管理页
  /// 里改名、删组、拖排序之后，页面上的分组还是旧名字，得退出去再进。
  ///
  /// 现在同时 watch `task_lists` 与 `task_list_groups` 两张表：分组本身
  /// 变化要推，清单被删（连带分组不可见）也要推。用 `Selectable.watch()`
  /// 的多表写法——drift 的 `watch` 只认这条 select 涉及的表的更新通知，
  /// 所以这里显式 join 一次，而不是两个流手工合并（合并会漏掉竞态窗口）。
  Stream<List<TaskListGroupRow>> watchAllGroups() {
    final JoinedSelectStatement<HasResultSet, dynamic> q = db
        .select(db.taskListGroups)
        .join(<Join<HasResultSet, dynamic>>[
          innerJoin(
            db.taskLists,
            db.taskLists.id.equalsExp(db.taskListGroups.listId),
          ),
        ]);
    return q.watch().asyncMap((_) async {
      final List<TaskListRow> lists = await _inner.queryLists();
      final List<TaskListGroupRow> all = <TaskListGroupRow>[];
      for (final TaskListRow l in lists) {
        all.addAll(await _inner.queryGroups(l.id));
      }
      return all;
    });
  }

  /// 映射：`queryTasks()` 过滤未完成，改成响应式（2026-11-10）。
  Stream<List<TaskRow>> watchActiveTasks() {
    final Selectable<TaskRow> q = db.select(db.tasks)
      ..where((Tasks t) => t.deletedAt.isNull())
      ..where((Tasks t) => t.status.equals('pending'));
    return q.watch();
  }

  /// 映射：`TaskRepository.renameGroup(groupId:, name:)`。
  ///
  /// 旧签名是**位置参数** `renameGroup(int groupId, String newName)`，
  /// 拷入的调用点按位置传，所以这里必须保持位置参数（不能"顺手"改成命名）。
  Future<bool> renameGroup(int groupId, String newName) =>
      _inner.renameGroup(groupId: groupId, name: newName);

  /// 映射：`createGroup(listId:, name:)` 后按 index 重排。
  ///
  /// 旧工程有「插入到第 N 位」语义；本工程 `createGroup` 只追加。
  /// 这里建完再调 `reorderGroups` 把它挪到目标位——**两次写**，
  /// 中间失败会留下「建好了但位置不对」，不是丢数据。
  Future<TaskListGroupRow?> insertGroupAt(
    int listId,
    String name,
    int index,
  ) async {
    final TaskListGroupRow? created = await _inner.createGroup(
      listId: listId,
      name: name,
    );
    if (created == null) return null;
    final List<TaskListGroupRow> groups = await _inner.queryGroups(listId);
    final List<int> order = <int>[for (final TaskListGroupRow g in groups) g.id]
      ..remove(created.id);
    final int at = index.clamp(0, order.length);
    order.insert(at, created.id);
    await _inner.reorderGroups(listId: listId, orderedIds: order);
    return created;
  }

  /// 映射：`reorderGroups(listId:, orderedIds:)` 的一次调用。
  ///
  /// 旧签名是 `moveGroup(listId, groupId, newIndex)`；本工程是整段重排，
  /// 所以这里先查当前顺序、把该组挪位、再整段提交。
  Future<bool> moveGroup(int groupId, int toListId) async {
    // **语义与旧工程一致**：把分组挪到另一张清单（不是挪排序位）。
    //
    // 2026-11-27（W3-1 §4.7①）：原先这里抛 `UnsupportedError`，理由是
    // 「跨清单移动需要 TaskRepository 新增写口」。那个写口现在补上了
    // （`TaskRepository.moveGroup`，走 `move-group` 域账本步），所以这里
    // 只做转调——**仍然不自己写 SQL**：落库唯一路径是写链（契约 `06`）。
    return _inner.moveGroup(groupId: groupId, toListId: toListId);
  }

  /// 映射：`deleteGroup(groupId)`。
  Future<bool> deleteGroup(int groupId) => _inner.deleteGroup(groupId);

  /// 映射：`TaskRepository.reorderGroups(listId:, orderedIds:)`。
  ///
  /// 旧签名 `reorderGroups(int listId, List<int> orderedIds)` 是位置参数且返回 void；
  /// 这里保持位置参数，返回 void 以匹配调用点 `await ...reorderGroups(a, b);`。
  Future<void> reorderGroups(int listId, List<int> orderedIds) async {
    await _inner.reorderGroups(listId: listId, orderedIds: orderedIds);
  }

  Future<TaskListRow?> createList(String name, {String? color}) =>
      _inner.createList(name, color: color);

  Future<bool> renameList(int listId,String name)=>_inner.renameList(listId,name);

  /// 映射：`deleteList(listId)`。
  Future<bool> deleteList(int listId) => _inner.deleteList(listId);

  /// 映射：`TaskRepository.reorderLists(orderedIds)`。
  ///
  /// 返回写链的实际结果；拒绝提交时界面保留数据库顺序。
  Future<bool> reorderLists(List<int> orderedIds) =>
      _inner.reorderLists(orderedIds);

  /// 映射：`softDeleteTask(id)`。旧名 `softDelete`，返回 void。
  ///
  /// **降级**：本工程软删走写链并返回 `TaskWriteResult`；失败时这里只记日志
  /// （旧签名没有返回位可传）。调用方拿不到失败原因——这是签名差异的硬限制。
  ///
  /// **必须补读重试**（2026-11-11 实测缺陷）：`softDeleteTask` 要过读守卫
  /// （契约 `12` §12.15 W1「读过才许改」），而清单页的行是从流里拿的、
  /// 没经过 `readTask`，于是每次删除都撞 `must-read-first`，静默失败——
  /// 用户看到的现象是「点确认删除，任务不消失」。与 [_patchOk] 同一处理：
  /// 补一次**真读**（会记入读守卫）再重试一次，不是绕过守卫。
  Future<void> softDelete(int id) async {
    await softDeleteWithReceipt(id);
  }

  Future<TaskWriteResult> softDeleteWithReceipt(int id, {int? expectedVersion}) async {
    TaskWriteResult r = await _inner.softDeleteTask(id, expectedVersion: expectedVersion);
    if (!r.ok && r.code == 'must-read-first') {
      await _inner.readTask(id);
      r = await _inner.softDeleteTask(id, expectedVersion: expectedVersion);
    }
    if (!r.ok) {
      AppLogger.instance.w(
        'TaskRepository 软删失败 code=${r.code} id=$id',
        tag: LogTag.db,
      );
    }
    return r;
  }

  /// 按 id 观察单个任务（任务详情页）。
  ///
  /// ## 2026-11-27（W3-1 §4.6）：从假流改成真流
  ///
  /// 修前是 `async* { yield await _inner.readTask(id); }`——详情页打开后
  /// 别处改了这条任务（比如专注结算累加了 `focusSeconds`），页面不会更新。
  ///
  /// **这里刻意不加读守卫**：`readTask` 的 must-read-first 补偿在
  /// `softDelete` 里做（先补读一次再重试），流上再补一遍会让「读到即算
  /// 读过」，把守卫本来要拦的那次写也一起放过。详情页只是展示，不需要
  /// 记一次全量读。
  Stream<TaskRow?> watchById(int id) {
    // 用 `tableUpdates` 而不是 `q.watch()` 起这条流：后者会进 drift 的
    // `StreamQueryStore` 缓存，取消订阅后要等一个 `Timer.run` 才清缓存
    // （drift 源码 `stream_queries.dart` 的 `markAsClosed` 明写这是为了
    // 少发重复语句）。widget 树 dispose 后那个 Timer 还在，Flutter 测试
    // 立刻判 `A Timer is still pending` 并挂住整轮。
    //
    // `tableUpdates` 是 broadcast 流，数据库 close 时自己收尾，不留定时器。
    return _watchTaskRow(id);
  }

  /// 先推当前行，再跟着 `tasks` 表的变化推新行。
  ///
  /// 首帧必须自己读一次：`tableUpdates` 只在**变化时**发事件，
  /// 详情页打开时如果没人改这条任务，光靠它一帧都收不到。
  Stream<TaskRow?> _watchTaskRow(int id) async* {
    yield await _inner.readTask(id);
    yield* db
        .tableUpdates(TableUpdateQuery.onTable(db.tasks))
        .asyncMap((Set<TableUpdate> _) => _inner.readTask(id));
  }

  /// 映射：**无等价方法**。
  ///
  /// 旧工程专注结算 `settleFocus` 会同时写 `focus_sessions` 与任务的
  /// `focusSeconds/focusSessions`（双落点）。本工程的双落点在
  /// `FocusSessionStore`（`lib/data/db/focus_session_store.dart`），
  /// 那需要 `PartnerDatabase`，本适配层只持有 `TaskRepository`。
  ///
  /// 所以这里**抛 UnsupportedError 而不是静默返回**：静默会让「专注落库
  /// 没发生」变成一件看不见的事。合成路径见
  /// `lib/business/focus_controller.dart`（本工程已有专注控制器）。
  Future<void> settleFocus({
    required int taskId,
    required int seconds,
    required String sessionId,
  }) {
    throw UnsupportedError(
      'settleFocus 请走本工程 FocusController（双落点在 FocusSessionStore），'
      '不要经任务仓储适配层',
    );
  }

  // ---------------------------------------------------------------------------
  // 撤销/重做专用（2026-11-10）
  //
  // **这是本适配层唯一直接接触数据库的两处**，理由见
  // `TaskUndoRestoreSnapshot` 的文档：撤销是"整库对账回放"，
  // 不是业务写操作，`TaskRepository` 没有对应接口。
  //
  // 代价：绕过了写链与域账本。所以登记为技术债，且只在用户主动撤销时触发。
  // ---------------------------------------------------------------------------

  /// 只读暴露数据库句柄（**仅供撤销栈做全量快照**）。
  TaskDatabase get db => _inner.database;

  /// 回放一份全量快照（撤销/重做）。
  ///
  /// ## 语义
  ///
  /// 快照是「变更发生前」的三张表全量行。回放 = 把当前库**对账**到快照：
  /// - 快照里有的行 → upsert（按 id）；
  /// - 当前有、快照没有的行 → 软删（不硬删，保留审计痕迹）。
  ///
  /// ## 为什么是 upsert 而不是「清空重建」
  ///
  /// 清空重建会换掉所有 id，界面上正在看的任务瞬间全部变成"新任务"
  /// （动画重放、滚动位置丢失、引用关系断裂）。按 id upsert 保住 id 稳定。
  ///
  /// ## 已知风险
  ///
  /// 绕过写链：不做版本冲突检查。撤销是用户主动动作且紧接着自己上一次写，
  /// 冲突窗口极小；但**并发 AI 写入时会互相覆盖**。这条记在
  /// `docs/decisions/MIGRATION-task-ui-wave3.md` 的技术债里。
  Future<void> restoreTaskSnapshot(TaskUndoRestoreSnapshot snap) async {
    await db.transaction(() async {
      // ---- 任务 ----
      final Map<int, TaskRow> want = <int, TaskRow>{
        for (final TaskRow t in snap.tasks) t.id: t,
      };
      for (final TaskRow row in snap.tasks) {
        final bool exists =
            await (db.select(
              db.tasks,
            )..where((Tasks t) => t.id.equals(row.id))).getSingleOrNull() !=
            null;
        if (exists) {
          await (db.update(db.tasks)..where((Tasks t) => t.id.equals(row.id)))
              .write(_taskRowToCompanion(row));
        } else {
          await db.into(db.tasks).insert(_taskRowToCompanion(row));
        }
      }
      final List<TaskRow> currentTasks = await db.select(db.tasks).get();
      for (final TaskRow cur in currentTasks) {
        if (!want.containsKey(cur.id) && cur.deletedAt == null) {
          await (db.update(
            db.tasks,
          )..where((Tasks t) => t.id.equals(cur.id))).write(
            TasksCompanion(deletedAt: Value<DateTime?>(DateTime.now())),
          );
        }
      }

      // ---- 清单 ----
      final Map<int, TaskListRow> wantLists = <int, TaskListRow>{
        for (final TaskListRow l in snap.taskLists) l.id: l,
      };
      for (final TaskListRow row in snap.taskLists) {
        final bool exists =
            await (db.select(
              db.taskLists,
            )..where((TaskLists t) => t.id.equals(row.id))).getSingleOrNull() !=
            null;
        if (exists) {
          await (db.update(db.taskLists)
                ..where((TaskLists t) => t.id.equals(row.id)))
              .write(_listRowToCompanion(row));
        } else {
          await db.into(db.taskLists).insert(_listRowToCompanion(row));
        }
      }
      final List<TaskListRow> currentLists = await db
          .select(db.taskLists)
          .get();
      for (final TaskListRow cur in currentLists) {
        if (!wantLists.containsKey(cur.id) && cur.deletedAt == null) {
          await (db.update(
            db.taskLists,
          )..where((TaskLists t) => t.id.equals(cur.id))).write(
            TaskListsCompanion(deletedAt: Value<DateTime?>(DateTime.now())),
          );
        }
      }

      // ---- 分组 ----
      final Map<int, TaskListGroupRow> wantGroups = <int, TaskListGroupRow>{
        for (final TaskListGroupRow g in snap.taskListGroups) g.id: g,
      };
      for (final TaskListGroupRow row in snap.taskListGroups) {
        final bool exists =
            await (db.select(db.taskListGroups)
                  ..where((TaskListGroups t) => t.id.equals(row.id)))
                .getSingleOrNull() !=
            null;
        if (exists) {
          await (db.update(db.taskListGroups)
                ..where((TaskListGroups t) => t.id.equals(row.id)))
              .write(_groupRowToCompanion(row));
        } else {
          await db.into(db.taskListGroups).insert(_groupRowToCompanion(row));
        }
      }
      final List<TaskListGroupRow> currentGroups = await db
          .select(db.taskListGroups)
          .get();
      for (final TaskListGroupRow cur in currentGroups) {
        if (!wantGroups.containsKey(cur.id) && cur.deletedAt == null) {
          await (db.update(
            db.taskListGroups,
          )..where((TaskListGroups t) => t.id.equals(cur.id))).write(
            TaskListGroupsCompanion(
              deletedAt: Value<DateTime?>(DateTime.now()),
            ),
          );
        }
      }
    });
  }

  /// 行 → 完整 Companion（含 id，供 insert 保 id 用）。
  static TasksCompanion _taskRowToCompanion(TaskRow r) => TasksCompanion(
    id: Value<int>(r.id),
    title: Value<String>(r.title),
    content: Value<String>(r.content),
    createdAt: Value<DateTime>(r.createdAt),
    updatedAt: Value<DateTime>(r.updatedAt),
    deletedAt: Value<DateTime?>(r.deletedAt),
    source: Value<String>(r.source),
    version: Value<int>(r.version),
    status: Value<String>(r.status),
    completedAt: Value<DateTime?>(r.completedAt),
    priority: Value<String>(r.priority),
    sortOrder: Value<int>(r.sortOrder),
    plannedStart: Value<DateTime?>(r.plannedStart),
    plannedEnd: Value<DateTime?>(r.plannedEnd),
    listId: Value<int?>(r.listId),
    listGroupId: Value<int?>(r.listGroupId),
    parentTaskId: Value<int?>(r.parentTaskId),
    siblingOrder: Value<double>(r.siblingOrder),
    checklist: Value<String?>(r.checklist),
    recurrence: Value<String?>(r.recurrence),
    focusSeconds: Value<int>(r.focusSeconds),
    focusSessions: Value<int>(r.focusSessions),
    lastFocusSessionId: Value<String?>(r.lastFocusSessionId),
  );

  static TaskListsCompanion _listRowToCompanion(TaskListRow r) =>
      TaskListsCompanion(
        id: Value<int>(r.id),
        name: Value<String>(r.name),
        sortOrder: Value<int>(r.sortOrder),
        color: Value<String?>(r.color),
        createdAt: Value<DateTime>(r.createdAt),
        updatedAt: Value<DateTime>(r.updatedAt),
        deletedAt: Value<DateTime?>(r.deletedAt),
      );

  static TaskListGroupsCompanion _groupRowToCompanion(TaskListGroupRow r) =>
      TaskListGroupsCompanion(
        id: Value<int>(r.id),
        listId: Value<int>(r.listId),
        name: Value<String>(r.name),
        sortOrder: Value<int>(r.sortOrder),
        color: Value<String?>(r.color),
        createdAt: Value<DateTime>(r.createdAt),
        updatedAt: Value<DateTime>(r.updatedAt),
        deletedAt: Value<DateTime?>(r.deletedAt),
      );
}
