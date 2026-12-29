/// 记录域的写链提交器（裁定 D-1：`WriteChain` 是编排层，本类是执行层）。
///
/// ## 为什么这个文件存在
///
/// 与 `task_domain_executor.dart` 同构、同理由：契约 `06:56` 要求业务写入
/// 全部经写链执行器，而 W0 之前 `RecordRepository.createRecord` 直接
/// `new RecordBatchCommitter(...)` 后 `commit(...)`——账本对，但写链入口缺席。
///
/// **两个域必须各自一个 executor**（不是共用一个）：契约 `06:120` 的
/// 边界是「域账本与业务行同事务**只在同一文件内成立**」——
/// `RecordBatchCommitter` 持 `RecordsDatabase`（`dshpartner_records.db`），
/// 拿不到 `dshpartner_task.db` 的账本表。
///
/// ## 主体在哪
///
/// 真正的提交逻辑**全在** `lib/business/record_committer.dart`：
/// 一个 `database.transaction` 里做业务写入 + 账本行（同事务）。
/// 本文件只做三件薄事：投影 `FrozenStep` → `RecordCommitStep`、
/// 调 `commit(...)`、把 `RecordBatchResult` 翻译成 `DomainBatchResult`。
library;

import 'package:dshpartner/business/record_committer.dart';
import 'package:dshpartner/data/db/databases.dart';
import 'package:dshpartner/writechain/payload_hash.dart';
import 'package:dshpartner/writechain/write_chain.dart';

/// 记录域提交器（`records` 域的唯一执行层）。
class RecordDomainExecutor implements BatchDomainExecutor {
  /// 本域在写链里的域键（`FrozenStep.domain`）。
  ///
  /// 与 `TaskDomainExecutor.domainKey` 同一纪律：只定义一次，
  /// 调用方一律引用它，不写字面量。
  static const String domainKey = 'records';

  RecordDomainExecutor({
    required this.database,
    DateTime Function()? clock,
  }) : _committer = RecordBatchCommitter(database: database, clock: clock),
       _clock = clock ?? DateTime.now;

  /// 域库（`dshpartner_records`）。**本类只碰它**（契约 `06:120`）。
  final RecordsDatabase database;

  final RecordBatchCommitter _committer;
  final DateTime Function() _clock;

  String? _lastFailure;

  @override
  String? get lastFailure => _lastFailure;

  /// 单步提交：**转成单元素批**（与任务域同一理由：不造第二条实现）。
  @override
  Future<String?> commitStep(
    FrozenStep step, {
    required String operationId,
    required String planId,
  }) async {
    final DomainBatchResult result = await commitBatch(
      <FrozenStep>[step],
      planId: planId,
    );
    if (!result.ok) {
      _lastFailure = result.code;
      return null;
    }
    return result.ids.isEmpty ? null : result.ids.first;
  }

  /// 同一域的连续步骤在**该域自己的一个事务**里提交（契约 `06:120`）。
  @override
  Future<DomainBatchResult> commitBatch(
    List<FrozenStep> steps, {
    required String planId,
  }) async {
    if (steps.isEmpty) {
      return const DomainBatchResult.ok(ids: <String>[], committedSteps: 0);
    }

    final List<RecordCommitStep> projected = <RecordCommitStep>[];
    for (final FrozenStep step in steps) {
      if (!RecordCommitStep.allOperations.contains(step.operation)) {
        // **不猜**：闭集外（例如 `create-list`）不投给记录域。
        _lastFailure = 'unsupported_operation';
        return DomainBatchResult.failed(
          code: 'unsupported_operation',
          failedStepIndex: step.stepIndex,
          detail: '记录域不支持的操作 ${step.operation}',
        );
      }
      projected.add(
        RecordCommitStep(
          stepIndex: step.stepIndex,
          operation: step.operation,
          payload: step.payload,
          // **baseVersion 必须透传**（W3-1 §4.3）：上层带了基准版本、
          // 这里丢掉，写链上的乐观锁就成了摆设——上面传了也白传，
          // 提交器永远按「行还在就改」放行。
          baseVersion: step.baseVersion,
        ),
      );
    }

    final RecordBatchResult result = await _committer.commit(
      planId: planId,
      steps: projected,
    );

    if (!result.ok) {
      _lastFailure = result.code;
      return DomainBatchResult.failed(
        code: result.code ?? 'unexpected',
        failedStepIndex: result.failedStepIndex,
        detail: result.errorKind == null
            ? result.code
            : '${result.code} (${result.errorKind})',
      );
    }

    _lastFailure = null;
    return DomainBatchResult.ok(
      ids: result.committedIds,
      committedSteps: result.committedIds.length,
    );
  }

  /// 时钟（供调用方按同一时刻铸本地 planId）。
  DateTime now() => _clock();
}
