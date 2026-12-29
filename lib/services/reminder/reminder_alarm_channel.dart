/// 任务提醒闹钟的 Dart 侧通道（契约 `12` §12.4.2；验收 T4）。
///
/// 对应 Kotlin `TaskAlarmChannel`（`dshpartner/task_alarm`）。
///
/// ## 为什么它只做「搬运」
///
/// 「该不该排这个槽」由 `ReminderCoordinator` 决定（纯逻辑，可穷举测试）；
/// 本文件只负责把「排/取消」这两个动作真的发到系统。混在一起会让
/// 「算错了」与「系统拒绝了」在日志里长得一样——而它们的处置完全不同。
///
/// ## 失败一律返回稳定码
///
/// 排一个槽失败不该抛：调用方是提醒重算，抛出去会让整轮重算失败，
/// 而「一个闹钟排不上」不该让别的任务也不响。
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../../business/reminder_coordinator.dart';
import '../../business/reminder_plan_identity.dart';
import '../../business/reminder_schedule.dart';
import '../../core/logging/app_logger.dart';

/// 精确闹钟到点由 Kotlin 上行的触发事件。
class TaskAlarmFiredEvent {
  const TaskAlarmFiredEvent({
    required this.taskId,
    required this.alarmId,
    required this.occurrenceId,
    required this.title,
    required this.content,
    required this.alarmKind,
    required this.isLockScreen,
  });

  final int taskId;
  final int alarmId;
  final String occurrenceId;
  final String title;
  final String content;
  final String alarmKind;
  final bool isLockScreen;

  static TaskAlarmFiredEvent? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? rawTaskId = raw['taskId'];
    final Object? rawAlarmId = raw['alarmId'];
    final int taskId = rawTaskId is int
        ? rawTaskId
        : int.tryParse(rawTaskId?.toString() ?? '') ?? -1;
    final int alarmId = rawAlarmId is int
        ? rawAlarmId
        : int.tryParse(rawAlarmId?.toString() ?? '') ?? -1;
    return TaskAlarmFiredEvent(
      taskId: taskId,
      alarmId: alarmId,
      occurrenceId: (raw['occurrenceId'] ?? '').toString(),
      title: (raw['title'] ?? '').toString(),
      content: (raw['content'] ?? '').toString(),
      alarmKind: (raw['alarmKind'] ?? 'task_reminder').toString(),
      isLockScreen: raw['isLockScreen'] == true,
    );
  }
}

/// 平台通道实现（生产路径）。
class MethodChannelReminderAlarmSink
    implements
        ReminderAlarmSink,
        ReminderVersionedAlarmSink,
        ReminderIdentityCancelSink {
  MethodChannelReminderAlarmSink({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'dshpartner/task_alarm';

  final MethodChannel _channel;

  /// 只核对原生已提交的通知或锁屏卡，不把桥接调用本身算作展示。
  Future<bool> isPresented(String key) => isPresentedVersioned(
    occurrenceId: ReminderSlot.ledgerKeyOf(key),
    scheduleVersion: ReminderSlot.scheduleVersionOf(key) ?? '',
  );

  @override
  Future<bool> isPresentedVersioned({
    required String occurrenceId,
    required String scheduleVersion,
  }) async {
    final String key = ReminderSlot.withScheduleVersion(
      occurrenceId,
      scheduleVersion,
    );
    if (key.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('isPresented', <String, Object?>{
            'occurrenceId': key,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<bool?> isScheduledVersioned({
    required String occurrenceId,
    required String scheduleVersion,
    required DateTime triggerAt,
    required int alarmKey,
  }) async {
    final String wire = ReminderSlot.withScheduleVersion(
      occurrenceId,
      scheduleVersion,
    );
    if (wire.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool?>(
        'isScheduled',
        <String, Object?>{
          'occurrenceId': wire,
          'triggerAtMillis': triggerAt.millisecondsSinceEpoch,
          'alarmKey': alarmKey,
        },
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  final StreamController<TaskAlarmFiredEvent> _alarmFiredController =
      StreamController<TaskAlarmFiredEvent>.broadcast();
  bool _handlerAttached = false;

  /// 系统闹钟到点回调流（Kotlin `AlarmReceiver` -> `TaskAlarmChannel`）。
  ///
  /// 惰性挂载 `setMethodCallHandler`：仅在真正订阅到点流时注册上行处理器，
  /// 避免只作排程发信构造的实例在无 FlutterBinding 的单测中失败或在运行期覆盖全局通道句柄。
  Stream<TaskAlarmFiredEvent> get alarmFiredEvents {
    if (!_handlerAttached) {
      _handlerAttached = true;
      _channel.setMethodCallHandler(_onMethodCall);
    }
    return _alarmFiredController.stream;
  }

  Future<Object?> _onMethodCall(MethodCall call) async {
    if (call.method == 'onTaskAlarmFired') {
      final TaskAlarmFiredEvent? parsed = TaskAlarmFiredEvent.tryParse(
        call.arguments,
      );
      if (parsed != null && !_alarmFiredController.isClosed) {
        _alarmFiredController.add(parsed);
      }
    }
    return null;
  }

  Future<void> dispose() async {
    if (_handlerAttached) {
      _handlerAttached = false;
      _channel.setMethodCallHandler(null);
    }
    await _alarmFiredController.close();
  }

  @override
  Future<String> schedule({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String title,
    required String body,
    required String alarmKind,
    String? previewTier,
  }) => scheduleVersioned(
    alarmKey: alarmKey,
    triggerAt: triggerAt,
    occurrenceId: occurrenceId,
    scheduleVersion: '',
    title: title,
    body: body,
    alarmKind: alarmKind,
    previewTier: previewTier,
  );

  @override
  Future<String> scheduleVersioned({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String scheduleVersion,
    required String title,
    required String body,
    required String alarmKind,
    String? previewTier,
  }) async {
    try {
      final String wire = scheduleVersion.isEmpty
          ? occurrenceId
          : ReminderSlot.withScheduleVersion(occurrenceId, scheduleVersion);
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>('schedule', <String, Object?>{
            'alarmKey': alarmKey,
            'triggerAtMillis': triggerAt.millisecondsSinceEpoch,
            'occurrenceId': wire,
            'title': title,
            // **这一维决定到点起不起 Activity**（Kotlin `AlarmReceiver` 按它分支）。
            // 键名必须与 `TaskAlarmChannel.schedule` 读的一致；漏发时 Kotlin 侧
            // 按 badArgument 拒，不会静默退化成「一律起 Activity」。
            'alarmKind': alarmKind,
            // **键名必须与 Kotlin `TaskAlarmChannel.schedule` 读的一致**：
            // 那边读的是 `content`。写成 `body` 时通道不报错、闹钟照排，
            // 只是锁屏卡正文永远为空——这种「静默丢字段」只有真机看通知才抓得到。
            'content': body,
            'privacyTier': ?previewTier,
          });
      if (raw == null) return 'no-reply';
      final bool ok = raw['ok'] == true;
      if (ok) return 'ok';
      final Object? code = raw['code'];
      return code is String ? code : 'unknown';
    } on PlatformException catch (error) {
      // 只记错误码，不记 message（可能带路径）。
      AppLogger.instance.w('提醒排程失败 code=${error.code}', tag: LogTag.ui);
      return 'platform:${error.code}';
    } on MissingPluginException {
      // 通道没注册 = 接线错误。**如实报**，不要假装排上了。
      AppLogger.instance.w('提醒排程通道未注册', tag: LogTag.ui);
      return 'missing-plugin';
    }
  }

  /// 带登记身份撤销：原生侧对不上身份就不动，如实返回稳定码。
  @override
  Future<String> cancelVersioned({
    required int alarmKey,
    required String occurrenceId,
    required String scheduleVersion,
  }) async {
    final String wire = scheduleVersion.isEmpty
        ? occurrenceId
        : ReminderSlot.withScheduleVersion(occurrenceId, scheduleVersion);
    try {
      final Map<String, Object?>? raw = await _channel
          .invokeMapMethod<String, Object?>('cancel', <String, Object?>{
            'alarmKey': alarmKey,
            'occurrenceId': wire,
          });
      if (raw == null) return 'no-reply';
      if (raw['ok'] != true) return raw['code'] as String? ?? 'unknown';
      return raw['cancelled'] == false ? 'already-absent' : 'ok';
    } on PlatformException catch (error) {
      AppLogger.instance.w('提醒撤销失败 code=${error.code}', tag: LogTag.ui);
      return 'platform:${error.code}';
    } on MissingPluginException {
      return 'missing-plugin';
    }
  }

  @override
  Future<void> cancel({required int alarmKey}) async {
    try {
      await _channel.invokeMethod<void>('cancel', <String, Object?>{
        'alarmKey': alarmKey,
      });
    } on PlatformException {
      // 取消失败不阻断：下一轮重算会再试一次。
    } on MissingPluginException {
      // 同上。
    }
  }

  /// 当前设备是否具备**精确闹钟**能力（API 31+ 需要用户授权）。
  ///
  /// ## 为什么必须能读
  ///
  /// 链 5 报告第 4.3 项：修前 Kotlin 侧 `canScheduleExactAlarms` 有实现
  /// 但没挂进 channel（`when` 只有 schedule/cancel/cancelAll），且带着
  /// `@Suppress("unused")`。于是 Dart 侧读不到，而
  /// `arbitration_context_builder.dart` 的 `exactAlarmAvailable` 默认 **true**
  /// ——仲裁以为能精确唤醒，锁屏卡排不上也判通过。
  ///
  /// **这不是显示问题，是假通过**：用户看到「已就绪」，实际提醒不准点。
  ///
  /// 读不到时返回 `false`（保守）：宁可让界面显示「需授权」，也不要
  /// 让仲裁误判能精确唤醒。
  Future<bool> canScheduleExactAlarms() async {
    try {
      final bool? ok = await _channel.invokeMethod<bool>(
        'canScheduleExactAlarms',
      );
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 跳转到系统的「闹钟和提醒」授权页。
  ///
  /// 返回 `true` = **已发起跳转**，不代表已授予（与安装未知应用同语义：
  /// 跳转即全部动作，用户是否授予要看回来后的 [canScheduleExactAlarms]）。
  Future<bool> requestExactAlarmPermission() async {
    try {
      final bool? started = await _channel.invokeMethod<bool>(
        'requestExactAlarmPermission',
      );
      return started ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}

/// 记录用的空实现（单测与无原生环境）。
///
/// **它不假装排上了**：把动作记在内存里，供断言「该排的槽排了、该取消的取消了」。
class RecordingReminderAlarmSink implements ReminderAlarmSink {
  final StreamController<TaskAlarmFiredEvent> _simulatedEvents =
      StreamController<TaskAlarmFiredEvent>.broadcast();

  Stream<TaskAlarmFiredEvent> get alarmFiredEvents => _simulatedEvents.stream;

  void simulateAlarmFired(TaskAlarmFiredEvent event) {
    if (!_simulatedEvents.isClosed) {
      _simulatedEvents.add(event);
    }
  }

  /// 记下来的排程动作。`alarmKind` 一起记：单测要能钉住「这一路给的是哪种闹钟」，
  /// 只记 key 的话，「例行任务被当任务提醒排」这种错在测试里看不出来。
  final List<
    ({int alarmKey, DateTime triggerAt, String occurrenceId, String alarmKind})
  >
  scheduled =
      <
        ({
          int alarmKey,
          DateTime triggerAt,
          String occurrenceId,
          String alarmKind,
        })
      >[];
  final List<int> cancelled = <int>[];

  /// 可注入的失败码（键 = alarmKey）。用于验证「排不上不阻断其余」。
  final Map<int, String> failures = <int, String>{};

  @override
  Future<String> schedule({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String title,
    required String body,
    required String alarmKind,
  }) async {
    final String? failure = failures[alarmKey];
    if (failure != null) return failure;
    scheduled.add((
      alarmKey: alarmKey,
      triggerAt: triggerAt,
      occurrenceId: occurrenceId,
      alarmKind: alarmKind,
    ));
    return 'ok';
  }

  @override
  Future<void> cancel({required int alarmKey}) async => cancelled.add(alarmKey);
}
