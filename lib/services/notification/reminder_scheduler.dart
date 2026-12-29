/// 提醒调度适配（2026-11-10 迁入）。
///
/// ## 为什么不是照搬旧 `reminder_scheduler.dart`
///
/// 旧工程的调度器直接操作 `AlarmManager`（`task_alarm_service.dart` 一类），
/// 按任务逐条排物理闹钟。本工程的提醒链是 `ReminderService`
/// （`lib/services/reminder/reminder_service.dart`）：
///
/// | | 旧 `ReminderScheduler` | 本工程 `ReminderService` |
/// |---|---|---|
/// | 入口 | `scheduleAllPendingReminders()` / `scheduleSingleTaskReminder(task)` / `cancelTaskReminder(id)` | `onColdStart(now:)` / `onTaskChanged(now:)` / `recompute(...)` |
/// | 语义 | 逐条排/取消 | **整批重算**（读全量 → 算 occurrences → 对账账本 → 下发） |
/// | 账本 | 每条任务自己的 alarmId | `OccurrenceLedger` 跨会话账本（防重复叫、防漏叫） |
///
/// 两者不是同一套模型。**逐条取消在本工程没有意义**：本工程是整批对账，
/// 取消一条 = 重算一次（对账后那条自然消失）。
///
/// 所以本文件做三件事：保留旧方法名、内部转成「整批重算」、
/// 并在文档里写明语义差异（避免下一个会话以为逐条取消真的只动一条）。
///
/// ## 为什么 provider 叫 `reminderSchedulerProvider`
///
/// 拷入的 task UI 有 10 处 `ref.read(reminderSchedulerProvider).xxx`。
/// 名字必须一致，否则要改 10 处调用点（而那是"顺手改动"，本轮不做）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../business/reminder_coordinator.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../reminder/reminder_service.dart';

/// 提醒调度（旧方法名的适配视图）。
class ReminderScheduler {
  const ReminderScheduler(this._service);

  /// 本工程真实的提醒服务。为 null 表示提醒链未装配（数据层自检失败时）。
  final ReminderService? _service;

  /// 旧名：重排全部待办提醒。
  ///
  /// 映射：`ReminderService.onTaskChanged(now:)`——本工程是整批重算，
  /// 不需要"全部"这个限定词。
  Future<void> scheduleAllPendingReminders() => _recompute('scheduleAll');

  /// 旧名：为单条任务排提醒。
  ///
  /// 映射：同样是整批重算。**语义差异**：本工程不会"只动这一条"，
  /// 而是重算全量并对账；结果等价（那条的提醒会被正确排上），
  /// 但日志里会看到一次全量重算。
  Future<void> scheduleSingleTaskReminder(TaskRow task) =>
      _recompute('scheduleSingle:${task.id}');

  /// 旧名：取消单条任务的提醒。
  ///
  /// 映射：整批重算。对账后该条不再有 occurrence，其闹钟随之撤销。
  Future<void> cancelTaskReminder(int taskId) =>
      _recompute('cancel:$taskId');

  Future<void> _recompute(String reason) async {
    final ReminderService? service = _service;
    if (service == null) {
      // **不静默**：提醒没排上时用户会漏掉一次叫醒，那是真实损失。
      // 但这里也不抛异常——调度是副作用，抛异常会把调用它的任务写操作一起失败。
      AppLogger.instance.w(
        '提醒重算被调用但提醒链未装配 reason=$reason',
        tag: LogTag.ui,
      );
      return;
    }
    final ReminderRecomputeReport report = await service.onTaskChanged(
      now: DateTime.now(),
    );
    // 报告字段按本工程 `ReminderRecomputeReport` 的实际成员打印；
    // 不打印任务正文（`09` 证据纪律：日志不得含用户内容）。
    AppLogger.instance.i(
      '提醒重算完成 reason=$reason type=${report.runtimeType}',
      tag: LogTag.ui,
    );
  }
}

/// 提醒调度 provider。
///
/// 由 `home_shell.dart` 用进程级 `reminderService`（`lib/main.dart` 的顶层句柄）
/// override。数据层未装配时注入 `ReminderScheduler(null)`——调用会记 WARN
/// 而不是崩，因为提醒是副作用、不该阻断任务写操作。
final reminderSchedulerProvider = Provider<ReminderScheduler>((Ref ref) {
  throw UnimplementedError(
    'reminderSchedulerProvider 必须由 ProviderScope.overrides 注入'
    '（见 lib/app/home_shell.dart，传 reminderService 的适配视图）',
  );
});
