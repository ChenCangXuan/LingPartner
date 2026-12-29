/// 本机工作线的启动期收尾（裁定「本机行纳入启动期收尾，但判据独立」）。
///
/// ## 为什么另起一个判定，不复用崩溃对账
///
/// `CrashReconciler` 的三分支靠 `sessionExists`：本机行在宿主上根本没有会话，
/// 问不到时它按「存在」返回，只会落一条 `needs-repair` 等人——而本机行真正
/// 需要的结论是「进程内已经没有执行器了，它不会再有报告」。所以判据换成
/// **进程内登记 + 副作用标记**，落账沿用 `stopped_unreported` 事实轨：
/// `activity='error'`、`stop_state='stopped'`、失败码 `local-process-gone`、
/// `latest_report_state` 保持 NULL（**不补造报告**）。
///
/// ## 为什么带宽限窗
///
/// 冷启时执行器登记表是空的，而「刚被重开、正在起执行器」的行此刻也查不到
/// 登记。没有宽限窗就会把刚叫起来的活当场判死。宽限窗只挡 `updated_at` 很新
/// 的行，**不是新的判死阈值**：判死判据仍是「进程内没有执行器」，时间只用来
/// 避开启动竞态。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';

/// 本机行的启动期收尾码。
///
/// **刻意不进 `kAssignmentDispatchFailureCodes`**：那张表是派发阶段的闭集
/// （`host-unreachable` / `delivery-failed`），本码由启动期收尾写入，两者
/// 的产生阶段不同，混进同一张表会让「派发失败」这个词失去边界。
const String kLocalProcessGoneCode = 'local-process-gone';

/// 刚重开的行给多久宽限（只避开启动竞态，不参与判死）。
const Duration kLocalReconcileGrace = Duration(minutes: 2);

/// 扫一遍本机行，把「进程内已无执行器」的在途行收场。
///
/// 返回被收场的行（调用方据此投注意力条目）。**不做任何投递、不重投**。
Future<List<WorkerAssignmentRow>> reconcileLocalRows({
  required PartnerDatabase db,
  required bool Function(String assignmentId) hasExecutor,
  required DateTime now,
  Duration grace = kLocalReconcileGrace,
}) async {
  final String staleBefore = now.subtract(grace).toIso8601String();
  final List<WorkerAssignmentRow> rows =
      await (db.select(db.workerAssignments)..where(
            (t) =>
                t.kind.equals('local') &
                t.stopState.equals('running') &
                t.activity.equals('working') &
                t.updatedAt.isSmallerThanValue(staleBefore),
          ))
          .get();

  final List<WorkerAssignmentRow> closed = <WorkerAssignmentRow>[];
  final String nowIso = now.toIso8601String();
  for (final WorkerAssignmentRow row in rows) {
    // 判据一：进程内还有登记 → 它其实还在跑，一个字段都不动。
    if (hasExecutor(row.id)) continue;
    // 判据二：副作用标记非空。为空说明「可证明没发生」，那条路由崩溃对账
    // 的 retryable 分支负责，这里不抢。
    final WorkerDeliveryRow? delivery =
        await (db.select(db.workerDeliveries)
              ..where(
                (t) =>
                    t.assignmentId.equals(row.id) &
                    t.sideEffectStartedAt.isNotNull(),
              )
              ..limit(1))
            .getSingleOrNull();
    if (delivery == null) continue;
    await (db.update(db.workerAssignments)
          ..where((t) => t.id.equals(row.id) & t.stopState.equals('running')))
        .write(
          WorkerAssignmentsCompanion(
            activity: const Value('error'),
            stopState: const Value('stopped'),
            dispatchFailureCode: const Value<String?>(kLocalProcessGoneCode),
            continuityKey: const Value<String?>(null),
            updatedAt: Value(nowIso),
          ),
        );
    closed.add(row);
  }
  return closed;
}
