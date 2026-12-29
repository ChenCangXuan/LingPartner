/// 启动期注入用的延迟步骤写入器（D53）。
///
/// 数据层未就绪时如实返回 false，不另建数据层；`dbOf` 是惰性读取，
/// 数据层就绪后自然生效。
library;

import '../data/db/databases.dart';
import '../data/db/worker_assignment_store.dart';
import 'worker_step.dart' show WorkerStepSink;

class DeferredWorkerStepSink implements WorkerStepSink {
  DeferredWorkerStepSink(this.dbOf);

  final PartnerDatabase? Function() dbOf;

  @override
  Future<bool> appendStep({
    required String assignmentId,
    required int seq,
    required String group,
    required String title,
    required DateTime at,
    String? detail,
    bool ok = true,
  }) async {
    final PartnerDatabase? db = dbOf();
    if (db == null) return false;
    return WorkerAssignmentStore(db: db).appendStep(
      assignmentId: assignmentId,
      seq: seq,
      group: group,
      title: title,
      at: at,
      detail: detail,
      ok: ok,
    );
  }
}
