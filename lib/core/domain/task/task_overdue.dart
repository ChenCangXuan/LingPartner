/// 任务逾期判定（2026-11-10 迁入）。
///
/// 旧工程把这个判定单独成一个文件（14 行）。本工程的等价逻辑在
/// `lib/business/task_repository.dart` 的 `overdueFlags` 里，但那是**批量**接口
/// （一次判一屏），而拷入的 `task_sheet` 需要**单条**判定（打开一条任务时判它是否逾期）。
///
/// 所以这里补一个纯函数，判据与 `overdueFlags` 保持一致：
/// 非完成态 + 有 `plannedStart` + `plannedStart` 早于今天 0 点。
///
/// ## 为什么口径必须与 `overdueFlags` 一致
///
/// 两处各判一次、判据不同，会出现「清单页显示红色超期、打开详情却说不逾期」
/// ——那是同一类数字两个答案，用户没法判断哪个是真的。改口径时**两处一起改**。
library;

import '../../../data/db/databases.dart';

/// 单条任务是否逾期。
///
/// [now] 只取年月日部分用，时间部分被丢弃（否则「今天 15:00 的任务」在
/// 15:01 会被判成逾期，而清单页的桶是按日分的）。
bool isTaskOverdue(TaskRow task, {DateTime? now}) {
  if (task.status == 'completed') return false;
  final DateTime? due = task.plannedStart;
  if (due == null) return false;
  final DateTime ref = now ?? DateTime.now();
  final DateTime dayStart = DateTime(ref.year, ref.month, ref.day);
  return due.isBefore(dayStart);
}

/// 旧名 `isTaskDateOverdue`（拷入 UI 用这个名字，10 处）。
///
/// 与本文件 [isTaskOverdue] **同一个判据**，只是名字不同。
/// 保留别名而不是改调用点：改调用点是"顺手改动"，会让 diff 里混进
/// 与本轮无关的行，也让下一轮无法用 `grep isTaskDateOverdue` 追溯来源。
bool isTaskDateOverdue(TaskRow task, {DateTime? now}) =>
    isTaskOverdue(task, now: now);
