/// 本地通知服务（2026-11-11 从 SymNex `notification_service.dart` 搬入更新部分）。
///
/// ## 搬入范围：更新链路的三个方法
///
/// SymNex 的 `NotificationService` 有 405 行，覆盖提醒排程、导入进度、
/// 任务常驻通知等。**本工程只需要更新进度与「已就绪」两类通知**，其余
/// 功能本工程有自己的实现（提醒走 Android 物理闹钟，见
/// `lib/services/reminder/reminder_alarm_channel.dart`）。
///
/// 所以这里**逐字保留** SymNex 的：
/// - `showUpdateProgress`（含 500ms 节流、`ongoing` + 进度条）
/// - `showUpdateReady`（`high` 重要性 + `update:install:<build>` payload）
/// - `cancelNotification`
/// - `init` 里的通道创建与初始化（只建更新通道）
///
/// 其余方法不搬——搬了就是给死代码加功能。
///
/// ## 为什么通道 id 改成 `dshpartner_update`
///
/// SymNex 是 `symnex_update`。通道 id 是**设备级持久标识**：两个应用用
/// 同一个 id 会在系统通知设置里互相覆盖。所以按包名改写是必需的，不是
/// 「随意发挥」。
library;

import 'dart:io';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/data/latest_all.dart' as tz;
import 'package:timezone/timezone.dart' as tz;

import '../../core/logging/app_logger.dart';
import '../../widgets/common/brand_copy.dart';

/// 点击通知的回调（payload 原样给出）。
typedef NotificationTapCallback = void Function(NotificationResponse response);

// ---- 通道 id（SymNex `notification_channels.dart` 的更新通道，改名）----
const String updateChannelId = 'dshpartner_update';

/// 更新通知用到的通道定义。
const AndroidNotificationChannel updateChannel = AndroidNotificationChannel(
  updateChannelId,
  '应用更新',
  description: '应用下载与安装完成通知',
  importance: Importance.low,
);

/// 待答提问与审批的通知通道。
///
/// 与更新通道分开：更新通知可以一直挂着，待答通知必须点掉就销，
/// 共用一条通道会让用户在系统设置里关掉其中一类时误伤另一类。
const String kHostAskChannelId = 'dshpartner_host_ask';
const String kHostAskChannelName = '待处理提问与审批';

const AndroidNotificationChannel kHostAskChannel = AndroidNotificationChannel(
  kHostAskChannelId,
  kHostAskChannelName,
  description: '电脑那边有事等你确认',
  importance: Importance.high,
);

class NotificationService {
  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  NotificationTapCallback? onNotificationTap;

  bool _initialized = false;

  /// eventId → 通知 id：撤销时按事件找通知，不必让消费方记系统 id。
  final Map<String, int> _hostAskIds = <String, int>{};

  Future<void> init() async {
    if (_initialized) return;

    tz.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Asia/Shanghai'));

    const androidSettings = AndroidInitializationSettings('ic_stat_dsh');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    const settings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    await _plugin.initialize(
      settings,
      onDidReceiveNotificationResponse: _onNotificationResponse,
    );

    if (Platform.isAndroid) {
      final androidImpl = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      if (androidImpl != null) {
        await androidImpl.createNotificationChannel(updateChannel);
        await androidImpl.createNotificationChannel(kHostAskChannel);
      }
    }

    _initialized = true;
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await init();
    }
  }

  void _onNotificationResponse(NotificationResponse response) {
    AppLogger.instance.d(
      'Notification response: ${response.id}, payload: ${response.payload}',
      tag: LogTag.update,
    );
    onNotificationTap?.call(response);
  }

  /// 请求通知权限（Android 13+ 需要运行时授权）。
  Future<bool> requestPermission() async {
    if (!Platform.isAndroid) return true;
    await _ensureInitialized();
    final androidImpl = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    final bool? granted = await androidImpl?.requestNotificationsPermission();
    return granted ?? false;
  }

  // ---------------------------------------------------------------------
  // 以下三个方法与 SymNex `notification_service.dart` 逐字一致
  // （仅 `updateChannelId` 常量来源与 `LogTag.notify` → `LogTag.update` 不同）。
  // ---------------------------------------------------------------------

  DateTime _lastUpdateProgressAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> showUpdateProgress({
    required int id,
    required String version,
    required double progress,
  }) async {
    final now = DateTime.now();
    if (now.difference(_lastUpdateProgressAt).inMilliseconds < 500) return;
    _lastUpdateProgressAt = now;
    await _ensureInitialized();
    final androidDetailsUpdate = AndroidNotificationDetails(
      updateChannelId,
      '应用更新',
      channelDescription: '应用下载与安装完成通知',
      importance: Importance.low,
      priority: Priority.low,
      ongoing: true,
      autoCancel: false,
      onlyAlertOnce: true,
      showProgress: true,
      maxProgress: 100,
      progress: (progress * 100).round().clamp(0, 100),
    );
    await _plugin.show(
      id,
      '正在下载 ${BrandCopy.productName} v$version',
      '${(progress * 100).round()}%',
      NotificationDetails(
        android: androidDetailsUpdate,
        iOS: const DarwinNotificationDetails(),
      ),
    );
  }

  Future<void> showUpdateReady({
    required int id,
    required String version,
    required int buildNumber,
  }) async {
    await _ensureInitialized();
    final androidDetailsReady = const AndroidNotificationDetails(
      updateChannelId,
      '应用更新',
      channelDescription: '应用下载与安装完成通知',
      importance: Importance.high,
      priority: Priority.high,
      autoCancel: true,
    );
    await _plugin.show(
      id,
      '${BrandCopy.productName} v$version 已就绪',
      '点击安装新版本',
      NotificationDetails(
        android: androidDetailsReady,
        iOS: const DarwinNotificationDetails(),
      ),
      payload: 'update:install:$buildNumber',
    );
  }

  Future<void> cancelNotification(int id) async {
    await _ensureInitialized();
    await _plugin.cancel(id);
  }

  Future<void> cancelAllNotifications() async {
    await _ensureInitialized();
    await _plugin.cancelAll();
  }

  /// 待答提问的通知 id：避开更新通知占用的固定 id，撞上就顺延。
  ///
  /// 同一事件重复显示复用同一个 id，不同事件之间也不互相抢占。
  int _hostAskNotificationId(String eventId) {
    int id = eventId.hashCode & 0x7fffffff;
    while (id == 900001 ||
        id == 900003 ||
        _hostAskIds.entries.any(
          (MapEntry<String, int> entry) =>
              entry.value == id && entry.key != eventId,
        )) {
      id += 1000;
    }
    return id;
  }

  /// 显示一条待答提问 / 审批通知。
  ///
  /// payload 带上 eventId 与 sessionId：点击通知时消费方据此定位那一条，
  /// 不必再猜「用户点的是哪个会话的哪件事」。
  Future<void> showHostAsk({
    required String eventId,
    required String sessionId,
    required String title,
    required String body,
  }) async {
    await _ensureInitialized();
    final int id = _hostAskNotificationId(eventId);
    _hostAskIds[eventId] = id;
    const AndroidNotificationDetails androidDetails = AndroidNotificationDetails(
      kHostAskChannelId,
      kHostAskChannelName,
      channelDescription: '电脑那边有事等你确认',
      importance: Importance.high,
      priority: Priority.high,
      autoCancel: true,
    );
    await _plugin.show(
      id,
      title,
      body,
      const NotificationDetails(
        android: androidDetails,
        iOS: DarwinNotificationDetails(),
      ),
      payload: 'host-ask:$eventId:$sessionId',
    );
  }

  /// 撤销一条待答通知（宿主撤回或伙伴已作答）。
  Future<void> cancelHostAsk(String eventId) async {
    final int? id = _hostAskIds[eventId];
    if (id == null) return;
    await cancelNotification(id);
    _hostAskIds.remove(eventId);
  }

  /// 全部撤销（宿主连接断开时调用）。
  Future<void> cancelAllHostAsks() async {
    for (final int id in _hostAskIds.values) {
      await cancelNotification(id);
    }
    _hostAskIds.clear();
  }

  /// 已显示且尚未撤销的事件 id（只读快照）。
  Set<String> get trackedHostAskEventIds =>
      Set<String>.unmodifiable(_hostAskIds.keys);
}

final notificationServiceProvider = Provider<NotificationService>((ref) {
  return NotificationService();
});
