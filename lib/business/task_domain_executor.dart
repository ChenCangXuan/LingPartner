/// 任务域的写链提交器（裁定 D-1：`WriteChain` 是编排层，本类是执行层）。
///
/// ## 为什么这个文件存在
///
/// 契约 `06:56`：「业务写入全部走 `MutationProposal` + **写链执行器**
/// （`WriteChain`）+ 域账本。**不设第二条写入路径。**」
///
/// W0 之前 `TaskRepository` 的八个写方法各自 `new TaskBatchCommitter(...)`
/// 然后直接 `commit(...)`——账本那半是对的（`06:107` 的四件事都在
/// `TaskBatchCommitter.commit` 的同一个事务里），但**写链执行器这一层的
/// 入口身份完全缺席**：`WriteChain` 在生产里零调用。
///
/// 本类就是那层身份的实现体：它把 `WriteChain` 的 [BatchDomainExecutor]
/// 契约落到 `TaskBatchCommitter` 上。**`TaskBatchCommitter` 的公开签名与
/// 账本写入逻辑一行没动**——它已有设备硬证（§0.24.2：`tasks` 86→87 行时
/// `write_ledger_task` 0→1 行，`record_ids_json=[87]`），动了就等于把
/// 已验证的东西重做一遍。
///
/// ## 主体在哪
///
/// 真正的提交逻辑**全在** `lib/business/task_committer.dart`：
/// 一个 `database.transaction` 里做账本检查 → 业务写入 → 读回 → `committed`。
/// 本文件只做三件薄事：
/// 1. 把 `FrozenStep` 投影成 `TaskCommitStep`（窄类型，见下）；
/// 2. 调 `commit(...)`；
/// 3. 把 `BatchCommitResult` 翻译成 `DomainBatchResult`（回执形状统一）。
///
/// **不做**：不做前置校验（那是 `TaskGraphValidator`）、不碰别域的表、
/// 不在事务外重试（域内整批成功或整批失败，重试由调用方决定）。
library;

import 'package:dshpartner/business/task_committer.dart';
import 'package:dshpartner/data/db/databases.dart';
import 'package:dshpartner/writechain/payload_hash.dart';
import 'package:dshpartner/writechain/write_chain.dart';

/// Date-panel values tied to one exact local, versioned update step.
typedef LocalTaskScheduleWrite = ({
  int taskId,
  int expectedVersion,
  DateTime? plannedStart,
  DateTime? plannedEnd,
  bool Function() canWrite,
});

/// 任务域提交器（`task` 域的唯一执行层）。
class TaskDomainExecutor implements BatchDomainExecutor {
  /// 本域在写链里的域键（`FrozenStep.domain`）。
  ///
  /// **只在这里定义一次**：调用方（仓储、装配点）一律引用它，
  /// 而不是各自写字面量 `'task'`——字面量抄两遍就会漂成 `tasks`，
  /// 那时写链会报 `no_executor_for_domain`，而根因只是一个字母。
  static const String domainKey = 'task';

  TaskDomainExecutor({
    required this.database,
    this.maxDepth = 8,
    DateTime Function()? clock,
  }) : _committer = TaskBatchCommitter(
         database: database,
         maxDepth: maxDepth,
         clock: clock,
       ),
       _clock = clock ?? DateTime.now;

  /// 域库（`dshpartner_task`）。**本类只碰它**（契约 `06:120`）。
  final TaskDatabase database;

  /// 深度上限（与 `TaskGraphLimits.standard.maxDepth` 同源）。
  final int maxDepth;

  final TaskBatchCommitter _committer;

  int get maxTaskHierarchyDepth => _committer.maxDepth;
  Future<T> duringChecklistUndo<T>(
    String plan,
    Map<int, int> versions,
    Future<T> Function() body,
  ) => _committer.duringChecklistUndo(plan, versions, body);
  final DateTime Function() _clock;

  Future<T> duringLocalSchedule<T>(
    FrozenStep step,
    LocalTaskScheduleWrite schedule,
    Future<T> Function(BatchDomainExecutor) body,
  ) async {
    final scoped = _LocalScheduleExecutor(this, step, schedule);
    try {
      return await body(scoped);
    } finally {
      scoped._active = false;
    }
  }

  String? _lastFailure;

  @override
  String? get lastFailure => _lastFailure;

  /// 单步提交（`DomainExecutor` 的最小实现）：**转成单元素批**。
  ///
  /// 为什么不另写一条单步路径：批提交器本身就是「批里只有一步」，
  /// 另写一条会让「单步」与「批里的那一步」变成两处实现（契约反复禁止）。
  @override
  Future<String?> commitStep(
    FrozenStep step, {
    required String operationId,
    required String planId,
  }) async {
    final DomainBatchResult result = await commitBatch(<FrozenStep>[
      step,
    ], planId: planId);
    if (!result.ok) {
      _lastFailure = result.code;
      return null;
    }
    return result.ids.isEmpty ? null : result.ids.first;
  }

  /// 同一域的连续步骤在**该域自己的一个事务**里提交（契约 `06:120`）。
  ///
  /// 「完成 + 续环两步同一次提交」（`completeTaskWithSuccession` 的原子性）
  /// 正是靠这里：写链把连续的 `task` 步合并成一次 `commitBatch`，
  /// 而 `TaskBatchCommitter.commit` 内部是一个 `database.transaction`。
  @override
  Future<DomainBatchResult> commitBatch(
    List<FrozenStep> steps, {
    required String planId,
  }) => _commitBatch(steps, planId: planId);

  Future<DomainBatchResult> _commitBatch(
    List<FrozenStep> steps, {
    required String planId,
    LocalTaskScheduleWrite? schedule,
  }) async {
    if (steps.isEmpty) {
      return const DomainBatchResult.ok(ids: <String>[], committedSteps: 0);
    }

    final List<TaskCommitStep> projected = <TaskCommitStep>[];
    for (final FrozenStep step in steps) {
      final String? unsupported = _unsupportedOperation(step.operation);
      if (unsupported != null) {
        // **不猜**：闭集外的操作直接拒，不降级成 create/update。
        _lastFailure = unsupported;
        return DomainBatchResult.failed(
          code: unsupported,
          failedStepIndex: step.stepIndex,
          detail: '任务域不支持的操作 ${step.operation}',
        );
      }
      projected.add(
        TaskCommitStep(
          stepIndex: step.stepIndex,
          operation: step.operation,
          payload: step.payload,
          baseVersion: step.baseVersion,
        ),
      );
    }

    final BatchCommitResult result = await _committer.commit(
      planId: planId,
      steps: projected,
      schedule: schedule == null
          ? null
          : (step: projected.single, canWrite: schedule.canWrite),
    );

    if (!result.ok) {
      _lastFailure = result.code;
      return DomainBatchResult.failed(
        code: result.code,
        failedStepIndex: result.failedStepIndex,
        // **只带类型名与稳定码，不带异常正文**（`09` 证据纪律）。
        detail: result.errorKind == null
            ? result.code
            : '${result.code} (${result.errorKind})',
      );
    }

    _lastFailure = null;
    return DomainBatchResult.ok(
      ids: <String>[for (final int id in result.committedRowIds) '$id'],
      committedSteps: result.committedRowIds.length,
    );
  }

  /// 任务域的操作闭集（与 [TaskCommitStep.allOperations] **同源**）。
  ///
  /// **返回 null 表示支持**；非 null 是稳定拒绝码。
  ///
  /// 注意它是**同源判定**而不是另一份清单：`allOperations` 扩容（W3-1 追加
  /// `move-group`）时这里自动跟随，不需要改判定。若哪天有人把它改写成一份
  /// 独立的字面量表，就会立刻出现「写链放行、执行器拒绝」的分叉——那正是
  /// 闭集要防的事。
  static String? _unsupportedOperation(String operation) {
    if (TaskCommitStep.allOperations.contains(operation)) return null;
    return 'unsupported_operation';
  }

  /// 时钟（供调用方按同一时刻铸本地 planId，避免两处各取一次 now）。
  DateTime now() => _clock();
}


/// Only the original direct-write call receives this executor.
final class _LocalScheduleExecutor implements BatchDomainExecutor {
  _LocalScheduleExecutor(this._owner, this._step, this._schedule);

  final TaskDomainExecutor _owner;
  final FrozenStep _step;
  final LocalTaskScheduleWrite _schedule;
  bool _active = true;
  bool _used = false;
  String? _lastFailure;

  @override
  String? get lastFailure => _lastFailure;

  bool _matchesSchedule() {
    final payload = _step.payload;
    return _step.domain == TaskDomainExecutor.domainKey &&
        _step.module == 'task' &&
        _step.operation == 'update' &&
        _step.stepIndex == 0 &&
        _step.baseVersion == _schedule.expectedVersion &&
        (_schedule.plannedStart != null || _schedule.plannedEnd == null) &&
        payload.length == 3 &&
        payload['id'] == _schedule.taskId &&
        payload.containsKey('plannedStart') &&
        payload.containsKey('plannedEnd') &&
        payload['plannedStart'] == _schedule.plannedStart?.toIso8601String() &&
        payload['plannedEnd'] == _schedule.plannedEnd?.toIso8601String();
  }

  @override
  Future<String?> commitStep(
    FrozenStep step, {
    required String operationId,
    required String planId,
  }) async {
    _used = true;
    _lastFailure = 'unexpected';
    return null;
  }

  @override
  Future<DomainBatchResult> commitBatch(
    List<FrozenStep> steps, {
    required String planId,
  }) async {
    final available = _active && !_used;
    _used = true;
    if (!available ||
        steps.length != 1 ||
        !identical(steps.single, _step) ||
        !_matchesSchedule()) {
      _lastFailure = 'unexpected';
      return const DomainBatchResult.failed(code: 'unexpected');
    }
    final result = await _owner._commitBatch(
      steps,
      planId: planId,
      schedule: (
        taskId: _schedule.taskId,
        expectedVersion: _schedule.expectedVersion,
        plannedStart: _schedule.plannedStart,
        plannedEnd: _schedule.plannedEnd,
        canWrite: () => _active && _schedule.canWrite(),
      ),
    );
    _lastFailure = result.code;
    return result;
  }
}
