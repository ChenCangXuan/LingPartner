import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/logging/app_logger.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart';
import '../../../../services/foreground_task_service.dart';
import '../../../../services/notification/reminder_scheduler.dart';
import '../../../../services/notification/active_task_notification_service.dart';
import '../../../../services/notification/task_active_query.dart';

/// 任务字段保存共享语义（UI 设计文档 v2 I4 裁决；R5 按契约 §2.5 收缩）：
/// 版本校验全列写库 + 保存后提醒重排 + 活跃通知刷新。
///
/// R5 删列后语义：
/// - 提醒不再是任务列（reminderTime/reminderFollowsStart/notificationMode 均已删），
///   故「startTime→reminderTime 跟随联动」「手动改 reminderTime 断开跟随」两段
///   联动逻辑整体移除——那是同一条时间事实被存两处才需要的同步。
/// - 提醒求值改为以 `plannedStart` 为准（契约 §2.3）：有日期即提醒，
///   具体提前量/关闭由提醒系统的 `task_reminders` 覆盖表表达。
/// - 「保存后触发提醒重排」的调用点保留：凡改动时间事实或状态的 patch，
///   先取消既有排程、写库成功后再按更新后的行重排。
///
/// [patch] 可含任意列（含 listId/listGroupId/parentTaskId）。
///
/// 返回 false = 版本冲突（调用方应重读后提示）。
Future<bool> saveTaskFields(
  WidgetRef ref,
  Task task,
  TasksCompanion patch, {
  void Function()? onNotificationSyncFailed,
}) => _saveAndSync(
  ref,
  task,
  // 影响提醒求值的列：时间事实、循环规则、状态。
  // 提醒相关列已不是任务列，不再参与判据。
  touchesReminder:
      patch.plannedStart.present ||
      patch.plannedEnd.present ||
      patch.recurrence.present ||
      patch.status.present,
  completing: patch.status.present && patch.status.value == 'completed',
  write: (repo) => repo.updateWithVersion(task, patch, task.version),
  onNotificationSyncFailed: onNotificationSyncFailed,
);

Future<bool> saveTaskSchedule(
  WidgetRef ref,
  Task task,
  DateTime? plannedStart,
  DateTime? plannedEnd,
  bool Function() canWrite, {
  void Function()? onNotificationSyncFailed,
}) => _saveAndSync(
  ref,
  task,
  touchesReminder: true,
  completing: false,
  onNotificationSyncFailed: onNotificationSyncFailed,
  write: (repo) => repo.updateScheduleWithVersion((
    taskId: task.id,
    expectedVersion: task.version,
    plannedStart: plannedStart,
    plannedEnd: plannedEnd,
    canWrite: canWrite,
  )),
);

Future<bool> _saveAndSync(
  WidgetRef ref,
  Task task, {
  required bool touchesReminder,
  required bool completing,
  required Future<bool> Function(TasksRepository) write,
  void Function()? onNotificationSyncFailed,
}) async {
  final scheduler = ref.read(reminderSchedulerProvider);
  final activeService = ref.read(activeTaskNotificationServiceProvider);
  // 消费点全在任务域（活跃通知、持久通知都只查任务表）：
  // 数据库一律取 TaskDatabase，DataDatabase 不再参与任务副作用。
  final taskDb = ref.read(taskDatabaseProvider);
  final repository = ref.read(tasksRepositoryProvider);

  // Never remove the existing notification for a write that may lose CAS.
  final bool writeOk = await write(repository);
  if (!writeOk) return false;

  if (!touchesReminder) return true;
  try {
    await scheduler.cancelTaskReminder(task.id);
    if (completing) {
      await activeService.onTaskCompleted(task.id, taskDb);
    }
    final updated = await repository.getById(task.id);
    if (updated != null &&
        updated.deletedAt == null &&
        updated.status != 'completed' &&
        updated.plannedStart != null) {
      await scheduler.scheduleSingleTaskReminder(updated);
    }
    await activeService.cancelActiveNotification(task.id);
    if (updated != null &&
        updated.deletedAt == null &&
        TaskActiveQuery.shouldShowActiveNotification(updated) &&
        TaskActiveQuery.isNotificationActiveNow(updated, DateTime.now())) {
      await activeService.showActiveNotification(updated);
    }
    await activeService.onTaskCompleted(-1, taskDb);
    await ForegroundTaskService.refreshNotification(taskDb);
  } on Object catch (error) {
    // A scheduling error is not a failed task write. Do not invite retrying
    // the committed action (which could create another repeating task).
    AppLogger.instance.w(
      'task saved; notification reconciliation pending: ${error.runtimeType}',
      tag: LogTag.ui,
    );
    onNotificationSyncFailed?.call();
  }
  return true;
}
