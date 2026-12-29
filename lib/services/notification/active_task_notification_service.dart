/// 活跃任务常驻通知服务（适配层）。
///
/// ## 本工程没有 per-task 常驻通知面
///
/// 旧工程此文件在 R5 之后**已经把 per-task 通知移除了**：`showActiveNotification`
/// 是空实现，其余方法只负责「取消可能残留的通知」。
///
/// 本工程更进一步——**根本没有引入 `flutter_local_notifications`**，
/// 提醒一律走 Android 物理闹钟（`lib/services/reminder/reminder_alarm_channel.dart`），
/// 因此「展示 / 取消常驻通知」在本工程**没有对应的作用面**。
///
/// 保留这些方法是为了让 UI 层调用点原样编译（UI 层一行不改），
/// 语义与旧工程一致：**没有通知，就没有要展示或要取消的东西**。
///
/// ## 只实现 UI 层真正调用的方法
///
/// UI 层实际调用的是 `showActiveNotification` / `cancelActiveNotification` /
/// `onTaskCompleted` 三个（见 `lib/features/task/**`）。旧工程文件里的
/// `onTaskAdded` / `refreshGroupSummary` / `cancelAllActiveNotifications` /
/// `restoreAllActiveNotifications` 在本工程 UI 层**零调用点**，故不实现——
/// 留着只会让「这份服务到底覆盖什么」变得不可判。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/logging/app_logger.dart';

/// 活跃任务通知服务（适配层：全部为空操作 + 日志）。
class ActiveTaskNotificationService {
  ActiveTaskNotificationService();

  /// 展示某个任务的常驻通知。
  ///
  /// 映射：本工程**无 per-task 常驻通知面**（提醒走 Android 物理闹钟，
  /// 见 `lib/services/reminder/reminder_alarm_channel.dart`），故为空操作；
  /// 与旧工程 R5 之后的同语义一致（旧工程此方法也已是空实现）。
  Future<void> showActiveNotification(Object? task) async {
    AppLogger.instance.i(
      '活跃任务通知：本工程无常驻通知面，跳过展示',
      tag: LogTag.ui,
    );
  }

  /// 取消某个任务的常驻通知。
  ///
  /// 映射：同 [showActiveNotification]——没有通知可撤，空操作。
  Future<void> cancelActiveNotification(int taskId) async {
    AppLogger.instance.i(
      '活跃任务通知：本工程无常驻通知面，跳过取消',
      tag: LogTag.ui,
    );
  }

  /// 任务完成后的通知撤销。
  ///
  /// 映射：旧工程此处是「撤掉该任务的常驻通知」；本工程无通知可撤，
  /// 故为空操作。[db] 仅为签名兼容保留（旧工程用它定位任务库）。
  Future<void> onTaskCompleted(int taskId, [Object? db]) async {
    AppLogger.instance.i(
      '活跃任务通知：本工程无常驻通知面，跳过完成态撤销',
      tag: LogTag.ui,
    );
  }
}

/// UI 层读取入口（`ref.read(activeTaskNotificationServiceProvider)`）。
final activeTaskNotificationServiceProvider =
    Provider<ActiveTaskNotificationService>(
  (ref) => ActiveTaskNotificationService(),
);
