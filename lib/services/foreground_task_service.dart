/// 前台任务 / 持久通知服务的**适配层**。
///
/// ## 为什么本工程有这一层，而它几乎什么都不做
///
/// 旧工程（SymNex）的 `ForegroundTaskService` 建立在 `flutter_foreground_task`
/// 插件上：它负责起停一个 Android 前台服务，并把「逾期 + 今日」摘要写进常驻通知。
///
/// 本工程**没有 Dart 侧的前台任务服务**：
///
/// - 前台服务在**原生侧**（`PartnerHostService`，见
///   `android/app/src/main/AndroidManifest.xml`），**Dart 侧不需要这一层**；
/// - 本工程也**没有引入** `flutter_foreground_task` 与 `flutter_local_notifications`
///   两个依赖（`pubspec.yaml` 里没有）。
///
/// 所以这一层只做两件事：**保住 UI 层调用点的签名**，以及把
/// 「任务事实变了 → 刷新派生面」接到本工程真正的入口上。
///
/// ## 真正的入口是 [ReminderService]
///
/// 旧工程里「刷新持久通知」=「让常驻通知重新反映当前任务事实」。
/// 本工程没有常驻通知，取代它的派生面是**提醒**（契约 `12` §12.4.1 三路入口）：
/// 任务事实变了 → 重算 → 重排物理闹钟。
/// 语义同位的入口是 [ReminderService.onTaskChanged]
/// （`lib/services/reminder/reminder_service.dart`）。
///
/// [ReminderService.instance] 由 `lib/main.dart` 在启动期装配一次；
/// 未装配（单测、启动未完成）时**什么都不做**并如实记日志——不假装刷新成功。
library;

import '../../core/logging/app_logger.dart';
import 'reminder/reminder_service.dart';

/// 前台任务 / 持久通知服务（适配层，静态方法）。
class ForegroundTaskService {
  ForegroundTaskService._();

  /// 刷新「反映任务事实」的派生面。
  ///
  /// [db] 只为签名兼容保留：本工程**不从库里取通知内容**（没有常驻通知面），
  /// 旧工程用它查逾期与今日任务摘要。
  ///
  /// 映射：本工程的提醒重算入口 [ReminderService.onTaskChanged]
  /// （`lib/services/reminder/reminder_service.dart`）——旧工程此处更新常驻通知，
  /// 本工程取代它的派生面是提醒与物理闹钟。
  static Future<void> refreshNotification([Object? db]) async {
    final ReminderService? reminders = ReminderService.instance;
    if (reminders == null) {
      // 未装配 = 没有提醒域实例。此时**不做任何事**，也不假装修复成功。
      AppLogger.instance.i(
        '持久通知刷新跳过：提醒服务未装配（本工程 FGS 在原生侧，Dart 侧无常驻通知面）',
        tag: LogTag.ui,
      );
      return;
    }
    try {
      await reminders.onTaskChanged(now: DateTime.now());
    } catch (e) {
      AppLogger.instance.e(
        '任务事实变化后刷新提醒失败',
        tag: LogTag.ui,
        error: e,
      );
    }
  }
}
