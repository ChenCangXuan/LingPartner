/// 任务域提交器（契约 `12` §12.3 处置规则 3、`06` §6.1.5；验收 T8）。
///
/// ## 契约原文（§12.3 处置规则 3）
///
/// > **落库后不得吞异常、不得静默放平层级。** 校验前移的原因正是 SymNex 的
/// > 历史教训：R6.1b 之前成环与深度只靠落库后 `setParentTask` 抛异常兜住，
/// > 那时任务行已写入，整批标 failed 留下半截数据。新工程只允许前置校验
/// > 这一道闸；落库阶段再出现层级异常**按写链失败处理并如实回报**，
/// > 不降级为「平铺写入」。
///
/// ## T8 的判据到底在测什么
///
/// 前置校验（`TaskGraphValidator`）能挡住「图本身有问题」。但有一类竞态它
/// **挡不住**：校验通过的那一刻父任务还在，落库执行中它被别的路径删掉了。
/// 此时若实现「查不到父就当成无父」，任务会被静默**放平成根任务**——
/// 用户看到的是「我的子任务跑到最外层去了」，而且没有任何错误提示。
///
/// 所以本文件的判据是三条：
///
/// | # | 判据 | 执行形式 |
/// |---|---|---|
/// | 1 | 层级异常**整批失败**，不部分写入 | 单事务 + 抛错即回滚 |
/// | 2 | **不静默放平**：父不在就失败，不改 `parentTaskId=null` 继续写 | 无任何「兜底置 null」分支 |
/// | 3 | **如实回报**：稳定错误码 + 失败步骤下标 + 受影响行数 | `BatchCommitResult` |
///
/// ## 为什么这个文件不做前置校验
///
/// §12.3 的三段管线（键归一 → 批内解析 → 提交）里，校验归
/// `TaskGraphValidator`（纯内存、零写入）。本文件只负责**提交**。
/// 把校验塞进提交器会让「校验发生在确认之前」这条纪律失效——
/// 那时事务已经开了。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../data/db/databases.dart';
import '../../data/db/task_tables_v2.dart';
import '../../writechain/payload_hash.dart' show CanonicalJson;
import 'write_ledger_ids.dart';

part 'task_commit_values.dart';

/// 提交失败的稳定码闭集（§12.3 处置规则 3 的「如实回报」）。
///
/// **它必须比「失败」更具体**：用户与 Agent 都要能回答「哪一步、为什么」。
/// 一个笼统的 `failed` 会让「父任务被并发删掉」与「数据库写不进去」
/// 长得一样，而两者的处置完全不同（前者重试即可，后者是 bug）。
enum TaskCommitFailure {
  /// 父任务在落库时已不存在（并发删除）。
  parentVanished('parent-vanished'),

  /// 父任务在落库时已被软删除。
  parentDeleted('parent-deleted'),

  /// 父任务链在落库时成环（并发改动导致）。
  hierarchyCycle('hierarchy-cycle'),

  /// 落库时超出深度上限。
  hierarchyTooDeep('hierarchy-too-deep'),

  /// 更新步的基线版本不符（并发改过）。
  versionConflict('version-conflict'),

  /// 目标行在落库时已不存在。
  rowVanished('row-vanished'),

  /// 其他未归类异常（**只带异常类型名，不带正文**）。
  unexpected('unexpected');

  const TaskCommitFailure(this.wire);

  final String wire;

  /// 是否「重试可能成功」（并发类为 true，数据损坏类为 false）。
  bool get retryable =>
      this == parentVanished ||
      this == parentDeleted ||
      this == hierarchyCycle ||
      this == versionConflict ||
      this == rowVanished;

  static const List<String> allWires = <String>[
    'parent-vanished',
    'parent-deleted',
    'hierarchy-cycle',
    'hierarchy-too-deep',
    'version-conflict',
    'row-vanished',
    'unexpected',
  ];
}

/// 一个待提交的步骤（§6.1.5 的 `FrozenStep` 在任务域的最小投影）。
///
/// **为什么不直接吃 `FrozenStep`**：那个类型带 `refs` / `skippedReason` /
/// `baseVersion` 等引擎侧语义，任务域提交器用不到全部。用一个窄类型让
/// 「提交器需要什么」在签名里可见——它不该偷偷读 payload 之外的东西。
class TaskCommitStep {
  const TaskCommitStep({
    required this.stepIndex,
    required this.operation,
    required this.payload,
    this.baseVersion,
    this.readBackHash,
    this.placeholderMapJson,
  });

  final int stepIndex;

  /// 操作类型（**闭集十一值**，见 [allOperations]）。
  ///
  /// 前三个（`create`/`update`/`delete`）作用于 `tasks` 表；
  /// `create-list`/`rename-list` 作用于 `task_lists` 表；
  /// `create-group`/`rename-group`/`delete-group`/`reorder-groups`/
  /// `move-group` 作用于 `task_list_groups` 表（前一个是 P4 导入还原，
  /// 接着三个是 2026-11-08 补的分组管理，`move-group` 是 2026-11-27 补的
  /// 「分组跨清单移动」——移动分组要改 `list_id`，同样是业务写，不能因为
  /// 它只改一列就绕开账本）；
  /// `set-reminder` 作用于 `task_reminder_overrides` 表（P4 补：导入要还原
  /// 提醒覆盖，且**只从任务域读**）。
  ///
  /// **为什么把清单操作塞进同一个闭集**：契约 `06:97` 要求「用户在工作台、
  /// 任务板和资料库内直接提交的新建、编辑、移动、**重命名**或删除，仍必须
  /// 经过写链执行器、域账本」。清单重命名也是业务写，不能因为它不写 `tasks`
  /// 表就绕开账本——那正是「不设第二条写入路径」要防的漏洞。
  final String operation;

  final Map<String, Object?> payload;

  /// 更新步的基线版本（创建步为空）。
  final int? baseVersion;

  /// 读回快照的 sha256（**可选**，契约 `06:107` 的「读回快照」）。
  ///
  /// 为什么是可选：当前没有任何调用方算它，两列恒 NULL（如实记录债）。
  /// 加这个字段是为了让「账本里那两列怎么填」在签名里可见，
  /// 而不是永远只有一个 `_writeLedger` 内部的隐式约定。
  ///
  /// **加字段不改语义**：为 null 时账本行仍写 NULL，与 W0 之前逐字节相同。
  final String? readBackHash;

  /// 占位映射（批内 `taskRef` → 真实 id）的 JSON（**可选**）。
  ///
  /// 契约 `06:107`：「批量回执必须包含全部真实 ID 与占位映射并持久化」。
  /// 当前调用方都不产占位映射（没有「先写占位再回填」的两阶段），
  /// 所以恒 NULL；有值时原样写入，不解析、不校验。
  final String? placeholderMapJson;

  bool get isCreate => operation == 'create';
  bool get isUpdate => operation == 'update';
  bool get isDelete => operation == 'delete';

  /// 作用于 `task_lists` 表的步骤。
  bool get isListOperation =>
      operation == 'create-list' || operation == 'rename-list';

  /// 作用于 `task_list_groups` 表的步骤（P4：导入还原分组）。
  ///
  /// **2026-11-08 扩到四值**：此前只有 `create-group`，于是分组「能建不能管」
  /// ——重命名/删除/重排三条用户动作没有可用的写链分支，仓储只能裸
  /// `database.update`（审计 A7-11 点名的缺陷形态）。四个 operation 落在
  /// 同一张表，共用 [_groupStep] 的分派。
  /// **2026-11-27 扩到五值**：补 `move-group`（W3-1 §4.7①）。跨清单移动
  /// 分组原先没有写链分支，适配层只能抛 `UnsupportedError`——功能整个缺着。
  /// 这个 getter 与 [allOperations] 必须同步扩：commit 入口的闭集守卫走的是
  /// 这五个 is* 判定，漏改这里会让 `move-group` 在入口就被判 `unexpected`。
  bool get isGroupOperation =>
      operation == 'create-group' ||
      operation == 'rename-group' ||
      operation == 'delete-group' ||
      operation == 'reorder-groups' ||
      operation == 'move-group';

  /// 作用于 `task_reminder_overrides` 表的步骤（P4：导入还原提醒覆盖）。
  ///
  /// **它仍属任务域**：覆盖表在 `dshpartner_task` 库里（§12.2.1），
  /// 所以账本与业务行可以在同一个事务里提交。全局默认值不在这里——
  /// 那份归伙伴域 MD（`personas/<key>/reminder_defaults.yaml`），
  /// 导入不读、也不写它（P4 的「无 G 式切换」）。
  bool get isReminderOperation => operation == 'set-reminder';

  static const List<String> allOperations = <String>[
    'create',
    'update',
    'delete',
    'create-list',
    'rename-list',
    'create-group',
    // ---- 2026-11-08 追加（P4 分组管理：重命名/删除/重排）----
    //
    // 加这三个的理由与 `create-list`/`rename-list` 同构：契约 `06:97` 把
    // 「重命名、删除、移动」明文列入必须经写链与域账本的动作，而分组
    // 重命名/删除正是用户会做的事。此前它们无分支可走，仓储只能裸写。
    'rename-group',
    'delete-group',
    'reorder-groups',
    // ---- 2026-11-27 追加（W3-1：分组跨清单移动）----
    //
    // 移动分组只改一列 `list_id`，但它仍是「移动」这一类业务写：用户看到
    // 的是分组从 A 清单消失、出现在 B 清单。给它开一条裸写后门，等于承认
    // 「改一列的写可以不走账本」——那条口子会立刻被下一个人复用。
    'move-group',
    'set-reminder',
  ];
}

/// 一次提交的结果（**如实回报**）。
class BatchCommitResult {
  const BatchCommitResult({
    required this.ok,
    required this.committedRowIds,
    this.failure,
    this.failedStepIndex,
    this.affectedRowIds = const <int>[],
    this.errorKind,
  });

  final bool ok;

  /// 提交成功的行 id（**与步骤一一对应，顺序稳定**）。
  final List<int> committedRowIds;

  /// 失败码（成功时为 null）。
  final TaskCommitFailure? failure;

  /// 失败发生在哪一步（成功时为 null）。
  final int? failedStepIndex;

  /// 失败时**已经被写入但被回滚**的行 id（供诊断核对，不影响库）。
  ///
  /// 它存在的意义：让「回滚真的发生了」这件事在回执里可见。
  /// 只报 `ok=false` 的话，调用方无法区分「什么都没写」与「写了又删」。
  final List<int> affectedRowIds;

  /// 异常类型名（**不含正文**，`09` 证据纪律）。
  final String? errorKind;

  /// 稳定错误码（供回执直接透传）。
  String get code => failure?.wire ?? 'ok';

  Map<String, Object?> toJson() => <String, Object?>{
    'ok': ok,
    'code': code,
    'committedRowIds': committedRowIds,
    if (failedStepIndex != null) 'failedStepIndex': failedStepIndex,
    if (affectedRowIds.isNotEmpty) 'affectedRowIds': affectedRowIds,
    if (errorKind != null) 'errorKind': errorKind,
  };
}

/// 任务域提交器（§12.3 处置规则 3 的执行体）。
///
/// **唯一写入口**：任务批的落库只能经本类。它把「前置校验通过」这件事
/// 当作输入前提，但仍**在事务内重新核对层级**——因为校验与提交之间
/// 存在时间窗，而那正是 T8 要构造的负例。
class TaskBatchCommitter {
  TaskBatchCommitter({
    required this.database,
    this.maxDepth = 8,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final TaskDatabase database;

  /// 深度上限（与 `TaskGraphLimits.standard.maxDepth` 同源）。
  final int maxDepth;
  // A plan-scoped, version-pinned capability supplied only by a local
  // receipt. No tool payload or external command can request an undelete.
  final _restores = <String, Map<int, int>>{};
  Future<T> duringChecklistUndo<T>(
    String plan,
    Map<int, int> versions,
    Future<T> Function() body,
  ) async {
    if (versions.isEmpty) return body();
    if (_restores.containsKey(plan)) throw StateError('duplicate restore');
    _restores[plan] = Map.unmodifiable(versions);
    try {
      return await body();
    } finally {
      _restores.remove(plan);
    }
  }


  final DateTime Function() _clock;

  /// 提交一批步骤（**整批成功或整批失败**）。
  ///
  /// [planId] 只用于账本 `operationId`（`plan:<planId>:<stepIndex>`）。
  ///
  /// ## 失败语义
  ///
  /// 任一步失败 → 整个事务回滚 → 返回 `ok=false` + 稳定码 + 失败步骤下标。
  /// **绝不**「跳过失败步继续写其余步」：半截任务树比没有任务树难清理得多
  /// （用户无法判断哪些结构是有效的）。
  Future<BatchCommitResult> commit({
    required String planId,
    required List<TaskCommitStep> steps,
    ({TaskCommitStep step, bool Function() canWrite})? schedule,
  }) async {
    final List<int> committed = <int>[];
    final List<int> attempted = <int>[];
    int? failedStep;

    // **引用表按批清空**：`_refIds` 的语义是「本批已创建的行」，跨批复用
    // 会让上一批的 `task-3` 指向这一批的新行——那是「把任务挂到别人的
    // 清单上」的另一条产生路径。清空放在事务外，失败回滚也不留残渣。
    _refIds.clear();

    try {
      if (schedule != null &&
          (steps.length != 1 ||
              !identical(steps.single, schedule.step) ||
              !schedule.step.isUpdate)) {
        throw _CommitAbort(
          TaskCommitFailure.unexpected,
          stepIndex: schedule.step.stepIndex,
        );
      }
      await database.transaction(() async {
        for (final TaskCommitStep step in steps) {
          // ---- 写前查账本（W3-1 §4.5：幂等防重）----
          //
          // 同一 `(planId, stepIndex)` 已经提交过就**跳过写入**，把真实业务
          // ID 从账本还原出来计入回执。判据是账本行的 `status == 'committed'`：
          // 只有成功过的步才可跳过。
          //
          // **只还原 ID**：账本六列里没有 payload，想「顺手把标题也读回来」
          // 是拿旁路当主路。业务字段必须由业务行自己说了算。
          //
          // 跳过时**不重算提醒**：提醒的排期是提交的副作用，重跑会把它再往前
          // 推一次（用户看到的是「刚设的提醒时间又跳了」）。
          final WriteLedgerTaskRow? seen =
              await (database.select(database.writeLedgerTask)..where(
                    ($WriteLedgerTaskTable t) => t.operationId.equals(
                      'plan:$planId:${step.stepIndex}',
                    ),
                  ))
                  .getSingleOrNull();
          if (seen != null && seen.status == 'committed') {
            // `int.tryParse` 而不是 `int.parse`：一条读不懂的账本行
            // 不该把整批提交打崩（解析失败就当这条 ID 没记过）。
            for (final String raw in parseRecordIdsJson(seen.recordIdsJson)) {
              final int? parsed = int.tryParse(raw);
              if (parsed != null) committed.add(parsed);
            }
            continue;
          }

          if (!step.isCreate &&
              !step.isUpdate &&
              !step.isDelete &&
              !step.isListOperation &&
              !step.isGroupOperation &&
              !step.isReminderOperation) {
            throw _CommitAbort(
              TaskCommitFailure.unexpected,
              stepIndex: step.stepIndex,
            );
          }

          if (step.isListOperation) {
            final int id = await _listStep(step, planId: planId);
            committed.add(id);
            attempted.add(id);
          } else if (step.isGroupOperation) {
            final int id = await _groupStep(step, planId: planId);
            committed.add(id);
            attempted.add(id);
          } else if (step.isReminderOperation) {
            final int id = await _reminderStep(step, planId: planId);
            committed.add(id);
            attempted.add(id);
          } else if (step.isCreate) {
            final int id = await _insertStep(step, planId: planId);
            committed.add(id);
            attempted.add(id);
          } else if (step.isUpdate) {
            final int id = await _updateStep(
              step,
              planId: planId,
              canWriteSchedule: schedule?.canWrite,
            );
            committed.add(id);
          } else {
            final int id = await _deleteStep(step, planId: planId);
            committed.add(id);
          }
        }
      });
    } on _CommitAbort catch (abort) {
      return BatchCommitResult(
        ok: false,
        committedRowIds: const <int>[],
        failure: abort.failure,
        failedStepIndex: abort.stepIndex,
        affectedRowIds: attempted,
      );
    } catch (error) {
      return BatchCommitResult(
        ok: false,
        committedRowIds: const <int>[],
        failure: TaskCommitFailure.unexpected,
        failedStepIndex: failedStep ?? steps.length,
        affectedRowIds: attempted,
        // 只记类型名（异常文本常带用户正文与路径）。
        errorKind: error.runtimeType.toString(),
      );
    }

    return BatchCommitResult(ok: true, committedRowIds: committed);
  }

  /// 插入一步。
  ///
  /// **层级核对在事务内重做**（这是 T8 的核心）：校验器在事务外看过一次，
  /// 但父任务可能在这中间被删。这里的核对不是「再校验一遍图」，
  /// 而是**确认父行此刻仍然存在且未删**。
  Future<int> _insertStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    // **批内引用先解析再核对**：导入走的就是这条路——包里的 id 是源设备的
    // 自增整数，本机不认；`parentRef` / `listRef` / `groupRef` 指向本批刚
    // 创建的行，由提交器在同一事务里换成真实 id。
    final int? parentTaskId =
        _resolveRefId(step, 'parentRef') ?? _intOf(step.payload['parentTaskId']);
    if (parentTaskId != null) {
      await _requireParentAlive(parentTaskId, stepIndex: step.stepIndex);
      await _requireDepthOk(parentTaskId, stepIndex: step.stepIndex);
    }
    final int? listId =
        _resolveRefId(step, 'listRef') ?? _intOf(step.payload['listId']);
    final int? listGroupId =
        _resolveRefId(step, 'groupRef') ?? _intOf(step.payload['listGroupId']);

    final DateTime now = _clock();
    final String status = _stringOf(step.payload['status']) ?? 'pending';
    final int id = await database.into(database.tasks).insert(
      TasksCompanion.insert(
        title: _stringOf(step.payload['title']) ?? '',
        content: Value<String>(_stringOf(step.payload['content']) ?? ''),
        status: Value<String>(status),
        // **终态必须带时间戳**：库 CHECK 是
        // `CHECK (status <> 'completed' OR completed_at IS NOT NULL)`。
        // 少了这一行，任何「新建时就已完成」的步骤都会在 INSERT 撞 CHECK，
        // 表现为一个笼统的 `unexpected` —— 而根因只是少写了一个赋值。
        completedAt: Value<DateTime?>(status == 'completed' ? now : null),
        priority: Value<String>(_stringOf(step.payload['priority']) ?? 'medium'),
        plannedStart: Value<DateTime?>(_dateOf(step.payload['plannedStart'])),
        plannedEnd: Value<DateTime?>(_dateOf(step.payload['plannedEnd'])),
        listId: Value<int?>(listId),
        listGroupId: Value<int?>(listGroupId),
        parentTaskId: Value<int?>(parentTaskId),
        siblingOrder: Value<double>(
          _doubleOf(step.payload['siblingOrder']) ?? 0,
        ),
        sortOrder: Value<int>(_intOf(step.payload['sortOrder']) ?? 0),
        recurrence: Value<String?>(_stringOf(step.payload['recurrence'])),
        checklist: Value<String?>(_stringOf(step.payload['checklist'])),
        // ---- 专注累计（§10.5.3：`focus.yaml` 只读审计，**累计值以
        // `tasks.md` 为准**。所以它随任务行还原，不从审计件补）----
        //
        // **只在键存在时写**：写链的既有调用方（用户新建任务）不带这三个键，
        // 那时保持列默认值 0；导入才带。用 `_present*` 而不是无条件写，
        // 是为了不改既有创建路径的语义（`focusSeconds: null` 不等于 0）。
        focusSeconds: _presentIntValue(step.payload, 'focusSeconds'),
        focusSessions: _presentIntValue(step.payload, 'focusSessions'),
        lastFocusSessionId: _presentString(step.payload, 'lastFocusSessionId'),
        source: Value<String>(_stringOf(step.payload['source']) ?? 'user'),
        createdAt: now,
        updatedAt: now,
      ),
    );
    _bindRef(step, id);
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 更新一步。
  Future<int> _updateStep(
    TaskCommitStep step, {
    required String planId,
    bool Function()? canWriteSchedule,
  }) async {
    final int? id = _intOf(step.payload['id']);
    if (id == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final permission = _restores[planId]?[id];
    final restoring = permission != null && permission == step.baseVersion;
    final TaskRow? existing =
        await (database.select(database.tasks)..where(
              (Tasks t) =>
                  t.id.equals(id) &
                  (restoring ? t.deletedAt.isNotNull() : t.deletedAt.isNull()),
            ))
            .getSingleOrNull();
    if (existing == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final int? baseVersion = step.baseVersion;
    if (baseVersion != null && existing.version != baseVersion) {
      throw _CommitAbort(
        TaskCommitFailure.versionConflict,
        stepIndex: step.stepIndex,
      );
    }

    final int? parentTaskId = _intOf(step.payload['parentTaskId']);
    if (parentTaskId != null) {
      await _requireParentAlive(parentTaskId, stepIndex: step.stepIndex);
      await _requireDepthOk(parentTaskId, stepIndex: step.stepIndex);
    }

    final DateTime now = _clock();
    // **状态与终态时间戳必须一起写**：库 CHECK 要求 `completed` 必带
    // `completed_at`。只改状态不补时间戳会撞 CHECK，而回执只会说
    // `unexpected`——根因是一个漏写的赋值。
    //
    // **二值闭集**（2026-11-05 修订）：只有 `pending` / `completed`。
    // 「放弃」不是状态，是删除（`deletedAt` 软删），所以这里没有 dropped 分支。
    final String? nextStatus = _stringOf(step.payload['status']);
    final Value<DateTime?> completedAt = switch (nextStatus) {
      'completed' => Value<DateTime?>(now),
      'pending' => const Value<DateTime?>(null),
      _ => const Value<DateTime?>.absent(),
    };
    if (canWriteSchedule != null && (restoring || !canWriteSchedule())) {
      throw _CommitAbort(
        TaskCommitFailure.versionConflict,
        stepIndex: step.stepIndex,
      );
    }

    Value<DateTime?> plannedDate(String key) {
      final raw = step.payload[key];
      // JSON null remains absent for all ordinary updates.
      return canWriteSchedule != null && raw == null
          ? const Value<DateTime?>(null)
          : _optDate(raw);
    }

    await (database.update(database.tasks)
          ..where((Tasks t) => t.id.equals(id)))
        .write(
      TasksCompanion(
        deletedAt: restoring
            ? const Value<DateTime?>(null)
            : const Value.absent(),
        title: _optString(step.payload['title']),
        content: _optString(step.payload['content']),
        status: nextStatus == null
            ? const Value<String>.absent()
            : Value<String>(nextStatus),
        completedAt: completedAt,
        priority: _optString(step.payload['priority']),
        plannedStart: plannedDate('plannedStart'),
        plannedEnd: plannedDate('plannedEnd'),
        // **`parentTaskId` 也走「键存在」语义**：`task_set_parent` 的
        // 「空串 = 解除父子」在工具层被规范化成 `parentTaskId: null`，
        // 而「不动父子」是「payload 里没有这个键」。两者必须区分——
        // 用 `_optInt` 会把「解除」写成「不动」，实测
        // `task_port_impl_test.dart` 的「空串表示解除父子」用例因此变红。
        parentTaskId: _presentInt(step.payload, 'parentTaskId'),
        // ---- 组织位四列（`moveTask` 改的正是它们）----
        //
        // **必须用「键存在」判定，不能用 `_optInt` 的三值**：
        // `_optInt(null)` 返回 `absent`，而 `moveTask` 的「清空清单」
        // 要写的是 `Value(null)`（真的置空）。两者语义相反，
        // 用同一个 helper 会让「移到收集箱」变成「什么都不做」——
        // 实测 `task_organization_test.dart` 的七条用例全部因此变红。
        //
        // 所以这里走 `_presentValue`：payload **含这个键** 才写，
        // 值为 null 时写 `Value(null)`，键不存在时 `absent`。
        listId: _presentInt(step.payload, 'listId'),
        listGroupId: _presentInt(step.payload, 'listGroupId'),
        sortOrder: _presentIntValue(step.payload, 'sortOrder'),
        siblingOrder: _presentDouble(step.payload, 'siblingOrder'),
        checklist: _presentString(step.payload, 'checklist'),
        // ---- 2026-11-10 补齐：此前这三列**从未被写入** ----
        //
        // 症状：用户在任务表单里改重复规则（recurrence），保存后刷新又变回
        // 旧值——因为 `_updateStep` 的 companion 里根本没有这一列，
        // `update` 语句自然不带它。专注时长同理（引擎回写被丢弃）。
        //
        // `recurrence` 是可空列 → `_presentString`（键存在才写，值可为 null）；
        // `focusSeconds` / `focusSessions` 是非空 int → `_presentIntValue`。
        // `source` 不在更新路径上（创建时写定，文档里 `source` 是数据来源标记，
        // 用户编辑不该改它），所以这里不补。
        recurrence: _presentString(step.payload, 'recurrence'),
        focusSeconds: _presentIntValue(step.payload, 'focusSeconds'),
        focusSessions: _presentIntValue(step.payload, 'focusSessions'),
        updatedAt: Value<DateTime>(now),
        version: Value<int>(existing.version + 1),
      ),
    );
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 删除一步（**软删**，`deletedAt` 置位）。
  Future<int> _deleteStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final int? id = _intOf(step.payload['id']);
    if (id == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final TaskRow? existing = await (database.select(database.tasks)
          ..where((Tasks t) => t.id.equals(id) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (existing == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final DateTime now = _clock();
    await (database.update(database.tasks)
          ..where((Tasks t) => t.id.equals(id)))
        .write(
      TasksCompanion(
        deletedAt: Value<DateTime>(now),
        updatedAt: Value<DateTime>(now),
        version: Value<int>(existing.version + 1),
      ),
    );
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// **父任务此刻必须存在且未删**（T8 的核心判据）。
  ///
  /// 三种失败分开报：不存在（`parentVanished`）、已删（`parentDeleted`）。
  /// **不合并成一种**：前者是并发删除的竞态，后者是用户主动删的；
  /// 给用户的解释完全不同（「刚才还在，现在没了」vs「你把它删了」）。
  Future<void> _requireParentAlive(
    int parentTaskId, {
    required int stepIndex,
  }) async {
    final TaskRow? parent = await (database.select(database.tasks)
          ..where((Tasks t) => t.id.equals(parentTaskId)))
        .getSingleOrNull();
    if (parent == null) {
      throw _CommitAbort(
        TaskCommitFailure.parentVanished,
        stepIndex: stepIndex,
      );
    }
    if (parent.deletedAt != null) {
      throw _CommitAbort(
        TaskCommitFailure.parentDeleted,
        stepIndex: stepIndex,
      );
    }
  }

  /// **深度此刻必须仍在上限内**。
  ///
  /// 校验器在事务外算过一次深度，但父链可能在这中间被加长。
  /// 这里从父任务往上数——撞到环就报 `hierarchyCycle`（不静默断开）。
  Future<void> _requireDepthOk(
    int parentTaskId, {
    required int stepIndex,
  }) async {
    int depth = 1;
    int? cursor = parentTaskId;
    final Set<int> seen = <int>{};
    while (cursor != null) {
      if (!seen.add(cursor)) {
        throw _CommitAbort(
          TaskCommitFailure.hierarchyCycle,
          stepIndex: stepIndex,
        );
      }
      if (depth > maxDepth) {
        throw _CommitAbort(
          TaskCommitFailure.hierarchyTooDeep,
          stepIndex: stepIndex,
        );
      }
      final TaskRow? row = await (database.select(database.tasks)
            ..where((Tasks t) => t.id.equals(cursor!)))
          .getSingleOrNull();
      cursor = row?.parentTaskId;
      if (cursor != null) depth++;
    }
  }

  /// 清单步骤（`create-list` / `rename-list`）。
  ///
  /// **为什么单独一个分支而不是塞进 `_insertStep`**：`task_lists` 与 `tasks`
  /// 是两张表、两套字段（清单是 name/sortOrder/color），混进同一个方法会让
  /// 「取哪个 payload 键」变成隐式约定。
  ///
  /// **`color` 是 2026-11-07 补的（W3-4）**：此前这里只写 `name`/`sortOrder`，
  /// 于是「导出再导入」会看到清单名字对、**颜色全丢**——表里 `color` 列一直
  /// 在（`TaskLists`），只是提交器从没写过它。
  ///
  /// **账本照写**：契约 `06:97` 把「重命名」明确列入「仍必须经过域账本」的动作。
  /// 账本的 `recordIdsJson` 记的是**清单 id**——它在 `task_lists` 表里，
  /// 与 `tasks` 表的 id 空间独立，但同一账本表足以定位「这次写的是哪一行」。
  Future<int> _listStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final DateTime now = _clock();
    final String name = _stringOf(step.payload['name']) ?? '';

    if (step.operation == 'create-list') {
      final int id = await database.into(database.taskLists).insert(
        TaskListsCompanion.insert(
          name: name,
          sortOrder: Value<int>(_intOf(step.payload['sortOrder']) ?? 0),
          // **payload 没这个键就不写**（保持表默认 null），而不是写 null：
          // 「源设备没设颜色」与「显式清空颜色」是两种语义，前者要留默认。
          color: step.payload.containsKey('color')
              ? Value<String?>(_stringOf(step.payload['color']))
              : const Value<String?>.absent(),
          createdAt: now,
          updatedAt: now,
        ),
      );
      _bindRef(step, id);
      await _writeLedger(
        planId: planId,
        stepIndex: step.stepIndex,
        status: 'committed',
        recordIds: <int>[id],
        now: now,
        readBackHash: step.readBackHash ?? await _readBackTaskListHash(id),
        placeholderMapJson: step.placeholderMapJson,
      );
      return id;
    }

    // rename-list
    final int? id = _intOf(step.payload['id']);
    if (id == null) {
      throw _CommitAbort(
        TaskCommitFailure.unexpected,
        stepIndex: step.stepIndex,
      );
    }
    final int changed =
        await (database.update(database.taskLists)
              ..where((TaskLists t) => t.id.equals(id)))
            .write(
              TaskListsCompanion(
                name: Value<String>(name),
                updatedAt: Value<DateTime>(now),
              ),
            );
    if (changed == 0) {
      // **受影响 0 行 = 目标已被删**：不当成功，不静默。
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskListHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 分组步骤（`create-group`）——P4 补：导入要还原 `task_list_groups`。
  ///
  /// **挂载的清单必须真实存在**：`listRef` 指向本批刚创建的清单（批内解析），
  /// `listId` 指向已存在的清单（直编语义）。取不到就失败——写一行挂在
  /// 不存在清单上的分组，用户永远看不见它（「配置孤儿」）。
  ///
  /// ## 2026-11-08：分派到四个 operation
  ///
  /// 下面第一段是**新增的分派**（`rename-group` / `delete-group` /
  /// `reorder-groups` 各自早返回），其后是**逐字节未改的** `create-group`
  /// 原实现。分派写在最前面而不是塞进中间，是为了让「create-group 的行为
  /// 没动」这件事在 diff 里是「新增行 + 原样保留」，而不是「原逻辑被改过」。
  Future<int> _groupStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    // ---- 新增：分组管理三步（各自早返回）----
    if (step.operation == 'rename-group') {
      return _renameGroupStep(step, planId: planId);
    }
    if (step.operation == 'delete-group') {
      return _deleteGroupStep(step, planId: planId);
    }
    if (step.operation == 'reorder-groups') {
      return _reorderGroupStep(step, planId: planId);
    }
    if (step.operation == 'move-group') {
      return _moveGroupStep(step, planId: planId);
    }

    final DateTime now = _clock();
    final int? listId =
        _resolveRefId(step, 'listRef') ?? _intOf(step.payload['listId']);
    if (listId == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final TaskListRow? list = await (database.select(database.taskLists)
          ..where((TaskLists t) => t.id.equals(listId) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (list == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final int id = await database.into(database.taskListGroups).insert(
      TaskListGroupsCompanion.insert(
        listId: listId,
        name: _stringOf(step.payload['name']) ?? '',
        sortOrder: Value<int>(_intOf(step.payload['sortOrder']) ?? 0),
        color: Value<String?>(_stringOf(step.payload['color'])),
        createdAt: now,
        updatedAt: now,
      ),
    );
    _bindRef(step, id);
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskGroupHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 重命名分组（`rename-group`，2026-11-08 补）。
  ///
  /// 三条判据与 `renameList` 同口径：
  /// 1. 名字只 trim 不去重（分组是清单内的「格子」，同名分组由
  ///    `createGroup` 在建的时候就合并掉了，这里不再判）。
  /// 2. 空名由**仓储**在进写链前拒绝（`_commitSteps` 的 `steps.isEmpty`
  ///    会直接返回 ok，写不进来）；这里再兜一次，因为账本一旦落
  ///    `committed` 就代表「这一步写成功了」，不能写一个空名进去。
  /// 3. 软删的分组不可改名：那是「已经不在列表里的东西」，改名只会让
  ///    用户以为找回来了。受影响 0 行即报 `rowVanished`，不当成功。
  ///
  /// **走域账本**：契约 `06:97` 把「重命名」明文列入必经域账本的动作。
  Future<int> _renameGroupStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final DateTime now = _clock();
    final int? id = _intOf(step.payload['id']);
    final String name = (_stringOf(step.payload['name']) ?? '').trim();
    if (id == null || name.isEmpty) {
      throw _CommitAbort(
        TaskCommitFailure.unexpected,
        stepIndex: step.stepIndex,
      );
    }
    final int changed =
        await (database.update(database.taskListGroups)..where(
              (TaskListGroups g) =>
                  g.id.equals(id) & g.deletedAt.isNull(),
            ))
            .write(
              TaskListGroupsCompanion(
                name: Value<String>(name),
                updatedAt: Value<DateTime>(now),
              ),
            );
    if (changed == 0) {
      // **受影响 0 行 = 目标不存在或已软删**：不当成功，不静默。
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskGroupHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 移动分组到另一个清单（`move-group`，W3-1 补）。
  ///
  /// ## 为什么它不是「只改一列」就不算业务写
  ///
  /// 用户看到的是「这个分组从 A 清单里没了、出现在 B 清单里」——那是移动，
  /// 契约 `06:97` 把「移动」明文列入必须经写链与域账本的动作。给它开一条
  /// 裸写后门，等于承认「改一列的写可以不走账本」，那条口子会被复用。
  ///
  /// ## 判据三条
  ///
  /// 1. 目标清单必须存在且未软删——往一个已删的清单里搬分组，等于把分组
  ///    搬进黑洞（列表页永远查不到它）。
  /// 2. 分组本身必须存在且未软删——受影响 0 行报 `rowVanished`，不当成功。
  /// 3. 只改 `list_id` 与 `updated_at`：分组名、颜色、排序都由原来那份
  ///    事实说了算，搬清单不该顺手把它们重置。
  Future<int> _moveGroupStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final DateTime now = _clock();
    final int? id = _intOf(step.payload['id']);
    final int? toListId =
        _resolveRefId(step, 'toListRef') ?? _intOf(step.payload['toListId']);
    if (id == null || toListId == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final TaskListRow? target = await (database.select(database.taskLists)
          ..where(
            (TaskLists t) => t.id.equals(toListId) & t.deletedAt.isNull(),
          ))
        .getSingleOrNull();
    if (target == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final int changed =
        await (database.update(database.taskListGroups)..where(
              (TaskListGroups g) => g.id.equals(id) & g.deletedAt.isNull(),
            ))
            .write(
              TaskListGroupsCompanion(
                listId: Value<int>(toListId),
                updatedAt: Value<DateTime>(now),
              ),
            );
    if (changed == 0) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskGroupHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 删除分组（`delete-group`，2026-11-08 补）。
  ///
  /// ## 语义：组内任务回到「未分组」，分组软删
  ///
  /// 与 [deleteList]（`deleteList` 的「任务回到未分清单」）**同构**：
  /// 分组是清单内的一格，删格不是删格里的东西。若不把 `listGroupId`
  /// 置空，那些任务会挂在一个用户看不见的分组上——界面显示「未分组」、
  /// 查询按 `listGroupId` 却还查得到，两处口径分叉（`deleteList` 的注释
  /// 里记着同一条理由）。
  ///
  /// **任务不会被删**：删分组是整理，不是清空。
  ///
  /// 两步在同一事务里（本方法的调用点就在 `commit` 的 `database.transaction`
  /// 内），任一步失败整批回滚。
  Future<int> _deleteGroupStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final DateTime now = _clock();
    final int? id = _intOf(step.payload['id']);
    if (id == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final TaskListGroupRow? existing = await (database.select(
      database.taskListGroups,
    )..where((TaskListGroups g) => g.id.equals(id) & g.deletedAt.isNull()))
        .getSingleOrNull();
    if (existing == null) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }

    await (database.update(database.tasks)..where(
          (Tasks t) => t.listGroupId.equals(id) & t.deletedAt.isNull(),
        ))
        .write(
          TasksCompanion.custom(
            listGroupId: const CustomExpression<int>('NULL'),
            updatedAt: Variable(now),
            version: database.tasks.version + const Constant(1),
          ),
        );

    // 2. 分组软删。
    await (database.update(database.taskListGroups)
          ..where((TaskListGroups g) => g.id.equals(id)))
        .write(
          TaskListGroupsCompanion(
            deletedAt: Value<DateTime?>(now),
            updatedAt: Value<DateTime>(now),
          ),
        );

    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskGroupHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 重排分组（`reorder-groups`，2026-11-08 补）。
  ///
  /// 与 `reorderLists` 同构：**一步 = 一个分组**，`sortOrder` 由调用方在
  /// payload 里给（仓储把「整批新序」拆成 N 步，`stepIndex` 即新下标）。
  ///
  /// 为什么拆成 N 步而不是一步吃整个列表：写链的每一步都要有一条账本行
  /// （`operationId = plan:<planId>:<stepIndex>`）。一步改 N 行的话，账本
  /// 只能记一个 id 列表，而「哪一行被写到什么值」就查不回来了。
  Future<int> _reorderGroupStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final DateTime now = _clock();
    final int? id = _intOf(step.payload['id']);
    final int? sortOrder = _intOf(step.payload['sortOrder']);
    if (id == null || sortOrder == null) {
      throw _CommitAbort(
        TaskCommitFailure.unexpected,
        stepIndex: step.stepIndex,
      );
    }
    final int changed =
        await (database.update(database.taskListGroups)..where(
              (TaskListGroups g) =>
                  g.id.equals(id) & g.deletedAt.isNull(),
            ))
            .write(
              TaskListGroupsCompanion(
                sortOrder: Value<int>(sortOrder),
                updatedAt: Value<DateTime>(now),
              ),
            );
    if (changed == 0) {
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[id],
      now: now,
      readBackHash: step.readBackHash ?? await _readBackTaskGroupHash(id),
      placeholderMapJson: step.placeholderMapJson,
    );
    return id;
  }

  /// 提醒覆盖步骤（`set-reminder`）——P4 补。
  ///
  /// **只写任务域的覆盖表**（`task_reminder_overrides`，本库），
  /// **不碰全局默认值**：默认值归伙伴域 `reminder_defaults.yaml`，
  /// 导入不得从伙伴域「切」一份默认值过来（P4 的「无 G 式切换」）。
  ///
  /// 形态先判：`lead` 必须带提前量、`fixed` 必须带时刻，其余两种不得带。
  /// 不合法就**拒**，不写一行会被库 CHECK 拒掉的数据——那样调用方只会拿到
  /// 一个笼统的 `unexpected`。
  Future<int> _reminderStep(
    TaskCommitStep step, {
    required String planId,
  }) async {
    final int? taskId =
        _resolveRefId(step, 'taskRef') ?? _intOf(step.payload['taskId']);
    final String mode = _stringOf(step.payload['mode']) ?? 'default';
    final int? leadMinutes = _intOf(step.payload['leadMinutes']);
    final String? fixedTime = _stringOf(step.payload['fixedTime']);
    final bool shapeOk = switch (mode) {
      'default' || 'off' => leadMinutes == null && fixedTime == null,
      'lead' => leadMinutes != null && leadMinutes >= 0 && fixedTime == null,
      'fixed' => fixedTime != null && leadMinutes == null,
      _ => false,
    };
    if (taskId == null || !shapeOk) {
      throw _CommitAbort(
        TaskCommitFailure.unexpected,
        stepIndex: step.stepIndex,
      );
    }
    final TaskRow? task = await (database.select(database.tasks)
          ..where((Tasks t) => t.id.equals(taskId) & t.deletedAt.isNull()))
        .getSingleOrNull();
    if (task == null) {
      // 给一条不存在的任务写覆盖项 = 永远不会生效的配置孤儿。
      throw _CommitAbort(
        TaskCommitFailure.rowVanished,
        stepIndex: step.stepIndex,
      );
    }
    final DateTime now = _clock();
    await database.into(database.taskReminderOverrides).insertOnConflictUpdate(
      TaskReminderOverridesCompanion.insert(
        taskId: Value<int>(taskId),
        mode: Value<String>(mode),
        leadMinutes: Value<int?>(leadMinutes),
        fixedTime: Value<String?>(fixedTime),
        updatedAt: _dateOf(step.payload['updatedAt']) ?? now,
      ),
    );
    await _writeLedger(
      planId: planId,
      stepIndex: step.stepIndex,
      status: 'committed',
      recordIds: <int>[taskId],
      now: now,
      readBackHash: step.readBackHash ??
          await _readBackReminderOverrideHash(taskId),
      placeholderMapJson: step.placeholderMapJson,
    );
    return taskId;
  }

  /// 批内引用表：`refKey` → 本批已创建行的真实 id。
  ///
  /// **为什么必须是「本批」**：任务/清单/分组的 id 是自增整数，跨设备必然
  /// 重号。导入侧若拿源设备的 `listId=3` 直接写本机，会把任务挂到本机另一张
  /// 清单上——那种错误不报异常，只让用户的清单树错位。所以引用一律走批内
  /// `refKey`，由**提交器**在同一个事务里解析成刚铸出来的 id。
  final Map<String, int> _refIds = <String, int>{};

  void _bindRef(TaskCommitStep step, int id) {
    final String? refKey = _stringOf(step.payload['refKey']);
    if (refKey != null && refKey.isNotEmpty) _refIds[refKey] = id;
  }

  /// 解析一个批内引用；键不存在返回 null（**不猜**）。
  int? _resolveRefId(TaskCommitStep step, String key) {
    final String? ref = _stringOf(step.payload[key]);
    if (ref == null || ref.isEmpty) return null;
    return _refIds[ref];
  }

  Future<void> _writeLedger({
    required String planId,
    required int stepIndex,
    required String status,
    required List<int> recordIds,
    required DateTime now,
    String? readBackHash,
    String? placeholderMapJson,
  }) =>
      database.into(database.writeLedgerTask).insertOnConflictUpdate(
        WriteLedgerTaskCompanion.insert(
          operationId: 'plan:$planId:$stepIndex',
          status: status,
          recordIdsJson: '[${recordIds.join(',')}]',
          at: now.toIso8601String(),
          // ---- 两列可选事实（W0 新增；为 null 时行为与 W0 之前逐字节相同）----
          //
          // **不改既有四字段的写入顺序**（`operationId` / `status` /
          // `recordIdsJson` / `at` 仍按原顺序作为 `insert` 的必填参数），
          // 也不动事务边界与幂等判据（`operationId` 仍是 upsert 键）。
          readBackHash: Value<String?>(readBackHash),
          placeholderMapJson: Value<String?>(placeholderMapJson),
        ),
      );

  // ---- payload 取值（**不猜默认值之外的东西**）----

  // ---------------------------------------------------------------------------
  // 读回快照（契约 `06:107`「每个步骤在本地事务中完成账本检查、业务写入、
  // **读回快照**和 `committed`」）
  // ---------------------------------------------------------------------------
  //
  // ## 为什么必须在事务内读回
  //
  // 这四行代码就在业务写入之后、`_writeLedger` 之前，**同一个事务**里。
  // 事务外读回会读到「之后别的写入」的结果，那时 hash 记的是别人的快照，
  // 而账本行仍然声称「这一步写的是这份内容」——那是比 NULL 更坏的错。
  //
  // ## hash 的算法只看**业务事实列**
  //
  // 用 `CanonicalJson`（键排序、无空白）对列名 → 值的 map 求 sha256。
  // 不含任何随机量，所以「同样的行必然得到同样的 hash」——
  // 这正是它能当往返校验锚的原因。**不掺时间戳、不掺 planId**：
  // 掺进去就变成「每次写都不同」，那就不是读回比对了。
  //
  // 日期列的编码口径与 `payloadHash` 一致（ISO8601 UTC 字符串，不做本地时区
  // 换算）：`DateTime` 直接进 `CanonicalJson` 会走 `toString()`，
  // 那会带上 `Z`/偏移与时区名，同一时刻在不同设备格式不同。

  /// 读回一条任务行并算内容 hash。
  ///
  /// 行在被软删时 `deleted_at` 参与 hash——「删除」这个事实也要能被往返校验。
  Future<String?> _readBackTaskHash(int id) async {
    final TaskRow? row = await (database.select(database.tasks)
          ..where((Tasks t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    return _hashTaskRow(row);
  }

  /// 读回一条清单行并算内容 hash（`create-list` / `rename-list` 两步用）。
  Future<String?> _readBackTaskListHash(int id) async {
    final TaskListRow? row = await (database.select(database.taskLists)
          ..where((TaskLists t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    return _hashTaskListRow(row);
  }

  /// 读回一条分组行并算内容 hash（`create-group` 用）。
  Future<String?> _readBackTaskGroupHash(int id) async {
    final TaskListGroupRow? row = await (database.select(database.taskListGroups)
          ..where((TaskListGroups t) => t.id.equals(id)))
        .getSingleOrNull();
    if (row == null) return null;
    return _hashTaskGroupRow(row);
  }

  /// 读回一条提醒覆盖行并算内容 hash（`set-reminder` 用）。
  ///
  /// 覆盖行的 `updatedAt` **不参与** hash：导入保留包内的值是为了让
  /// 「用户上次改提醒是什么时候」如实可查，而它随时间变化——把它算进
  /// 内容身份会让「同一份覆盖」每次往返得到不同 hash。
  Future<String?> _readBackReminderOverrideHash(int taskId) async {
    final TaskReminderOverrideRow? row =
        await (database.select(database.taskReminderOverrides)
              ..where((TaskReminderOverrides t) => t.taskId.equals(taskId)))
            .getSingleOrNull();
    if (row == null) return null;
    return _hashReminderOverrideRow(row);
  }

  /// 任务行的内容 hash。
  ///
  /// 字段就是 `TaskFieldSpec.exportFields` 的列集——不多不少：
  /// 多一列会把「只影响展示的列」算进内容身份，少一列会让某类改动
  /// 在账本里查不出痕迹。导出侧同一份列集，两侧才对得上。
  static String _hashTaskRow(TaskRow row) => sha256
      .convert(
        utf8.encode(
          CanonicalJson.encode(<String, Object?>{
            'id': row.id,
            'title': row.title,
            'content': row.content,
            'createdAt': row.createdAt.toUtc().toIso8601String(),
            'updatedAt': row.updatedAt.toUtc().toIso8601String(),
            'deletedAt': row.deletedAt?.toUtc().toIso8601String(),
            'source': row.source,
            'version': row.version,
            'status': row.status,
            'completedAt': row.completedAt?.toUtc().toIso8601String(),
            'priority': row.priority,
            'sortOrder': row.sortOrder,
            'plannedStart': row.plannedStart?.toUtc().toIso8601String(),
            'plannedEnd': row.plannedEnd?.toUtc().toIso8601String(),
            'listId': row.listId,
            'listGroupId': row.listGroupId,
            'parentTaskId': row.parentTaskId,
            'siblingOrder': row.siblingOrder,
            'checklist': row.checklist,
            'recurrence': row.recurrence,
            'focusSeconds': row.focusSeconds,
            'focusSessions': row.focusSessions,
            'lastFocusSessionId': row.lastFocusSessionId,
          }),
        ),
      )
      .toString();

  /// 清单行的内容 hash（清单只有名字与排序两个业务事实）。
  static String _hashTaskListRow(TaskListRow row) => sha256
      .convert(
        utf8.encode(
          CanonicalJson.encode(<String, Object?>{
            'id': row.id,
            'name': row.name,
            'sortOrder': row.sortOrder,
          }),
        ),
      )
      .toString();

  /// 分组行的内容 hash（名字、排序、挂载清单三个业务事实）。
  static String _hashTaskGroupRow(TaskListGroupRow row) => sha256
      .convert(
        utf8.encode(
          CanonicalJson.encode(<String, Object?>{
            'id': row.id,
            'listId': row.listId,
            'name': row.name,
            'sortOrder': row.sortOrder,
          }),
        ),
      )
      .toString();

  /// 提醒覆盖行的内容 hash（三个业务事实；`updatedAt` 不算，见上）。
  static String _hashReminderOverrideRow(TaskReminderOverrideRow row) => sha256
      .convert(
        utf8.encode(
          CanonicalJson.encode(<String, Object?>{
            'taskId': row.taskId,
            'mode': row.mode,
            'leadMinutes': row.leadMinutes,
            'fixedTime': row.fixedTime,
          }),
        ),
      )
      .toString();
}

/// 事务内中止（携带稳定码与步骤下标）。
class _CommitAbort implements Exception {
  const _CommitAbort(this.failure, {required this.stepIndex});

  final TaskCommitFailure failure;
  final int stepIndex;
}
