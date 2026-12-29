import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/providers/repository_providers.dart';
import '../../../data/database/task_database.dart';
import '../../../services/foreground_task_service.dart';
import '../../../services/notification/active_task_notification_service.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../services/notification/reminder_scheduler.dart';

/// 完成守卫与完成副作用公共件（N5/N10，00 篇 0.8）。
///
/// UI 层所有完成入口共用；后台五路径（闹钟 task_alarm_service、通知 isolate
/// notification_action_handler、home 小组件 main.dart、AI 写入 record_saver）
/// 无人确认直接完成，豁免本守卫（直写 DAO）。
///
/// 顺带修复三处存量缺陷：task_sheet/日历完成重复任务不生成下一实例、
/// 新实例提醒不排程、结构树完成无提醒联动——统一经 [completeWithSideEffects] 承载。
///
/// 依赖边（前置确认 sheet）已随事件体系拆除：守卫只保留重复确认，
/// 前驱链不再拦截完成。

/// 重复任务完成确认（从 task_detail_page 抽出的公共轻确认）。返回用户是否确认。
Future<bool> confirmRecurringCompletion(BuildContext context) async {
  return await AppConfirmDialog.show(
        context,
        title: '完成重复任务',
        content: '此操作会标记当前任务为已完成，并自动创建下一次重复任务。',
        confirmLabel: '确认完成',
        cancelLabel: '取消',
        destructive: true,
        irreversible: true,
      ) ==
      true;
}

/// 完成副作用（N10）：
/// recurrence → completeAndRecur + 取消旧提醒 + 为新任务 id 排提醒；
/// 非 recurrence → toggleComplete + 取消提醒；均含 onTaskCompleted，
/// 末尾统一 refreshNotification。
Future<void> completeWithSideEffects(WidgetRef ref, Task task) async {
  final repo = ref.read(tasksRepositoryProvider);
  final scheduler = ref.read(reminderSchedulerProvider);
  await scheduler.cancelTaskReminder(task.id);
  if (task.recurrence != null &&
      task.recurrence!.isNotEmpty &&
      task.status != 'completed') {
    final newTaskId = await repo.completeAndRecur(task.id);
    if (newTaskId != null) {
      final newTask = await repo.getById(newTaskId);
      if (newTask != null) {
        await scheduler.scheduleSingleTaskReminder(newTask);
      }
    }
  } else {
    await repo.toggleComplete(task.id);
  }
  final db = ref.read(taskDatabaseProvider);
  await ref
      .read(activeTaskNotificationServiceProvider)
      .onTaskCompleted(task.id, db);
  await ForegroundTaskService.refreshNotification(db);
}

/// 守卫主入口：先重复确认（recurrence 未完成）→ 放行。
/// 返回 true = 调用方可继续执行完成；false = 用户取消（零写库）。
Future<bool> confirmCompleteWithGuard(
  BuildContext context,
  WidgetRef ref,
  Task task,
) async {
  if (task.recurrence != null &&
      task.recurrence!.isNotEmpty &&
      task.status != 'completed') {
    return confirmRecurringCompletion(context);
  }
  return true;
}
