import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/platform/permission_channel.dart';
import '../observe/automation/automation_flow_runtime.dart';
import '../ui/partner/automation/phone_schedule.dart';
import 'night_sleep_binding.dart';
import '../worker/phone/phone_worker_assembly.dart';
import '../ui/partner/automation/automation_flow_editor.dart';
import '../ui/partner/automation/phone_schedule_draft_dialog.dart';
import '../widgets/common/app_toast.dart';

bool get supportsPhoneSchedules =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

Future<void> draftPhoneReminder(
  BuildContext context, {
  String initial = '',
}) async {
  if (!supportsPhoneSchedules) return;
  final runtime = AutomationFlowRuntime.current;
  if (runtime == null) {
    AppToast.show(context, message: '手机安排还没就绪，请稍后再试。');
    return;
  }
  final draft = await askForSchedule(
    context,
    initial: initial,
    client: () async => await PhoneWorkerRuntime.current?.reminderDraftClient(),
  );
  if (draft == null || !context.mounted) return;
  final edited = await showAutomationFlowEditor(context, flow: draft);
  if (edited == null || !context.mounted) return;
  try {
    if (!identical(runtime, AutomationFlowRuntime.current)) {
      throw const FormatException();
    }
    await runtime.create(edited);
    if (context.mounted) {
      await openPhoneSchedules(context);
    }
  } on Object {
    if (context.mounted) AppToast.show(context, message: '没有保存提醒，请核对手机安排。');
  }
}

Future<void> openPhoneSchedules(BuildContext context) async {
  if (!supportsPhoneSchedules) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => PhoneSchedulePage(
        flowRuntime: AutomationFlowRuntime.current,
        port: const LocalSchedulePort(),
        onNightSleep: openNightSleep,
      ),
    ),
  );
}

class LocalSchedulePort implements PhoneSchedulePort {
  const LocalSchedulePort();
  static const _channel = MethodChannel('dshpartner/phone_schedule');

  Future<T?> _call<T>(String method, [Map<String, Object?>? fields]) async {
    if (!supportsPhoneSchedules) {
      throw const PhoneScheduleFailure('此设备无法使用手机固定安排。');
    }
    try {
      return await _channel.invokeMethod<T>(method, fields);
    } on PlatformException catch (error) {
      throw switch (error.code) {
        'notifications' => PhoneScheduleFailure(
          '请允许灵伙伴发送通知，再重新保存。',
          settings: const PermissionChannel().requestNotifications,
        ),
        'alarms' => PhoneScheduleFailure(
          '请允许灵伙伴设置精确闹钟，再重新保存。',
          settings: const PermissionChannel().requestExactAlarmSetting,
        ),
        'conflict' => const PhoneScheduleFailure('这项安排已被修改，请返回列表重新打开。'),
        'invalid' => const PhoneScheduleFailure('请检查名称、提醒正文和时间。'),
        _ => const PhoneScheduleFailure('手机暂时无法更新安排，请稍后重试。'),
      };
    }
  }

  PhoneSchedule _decode(Object? value) {
    if (value is! Map) throw const FormatException();
    final id = value['id'] as String;
    final revision = value['revision'] as int;
    final minute = value['minuteOfDay'] as int;
    final days = (value['weekdays'] as List).cast<int>().toList()..sort();
    final next = value['nextMillis'] as int?;
    final enabled = value['enabled'] as bool;
    if (id.isEmpty ||
        revision <= 0 ||
        minute < 0 ||
        minute >= 1440 ||
        days.isEmpty ||
        days.first < 1 ||
        days.last > 7 ||
        days.toSet().length != days.length ||
        (!enabled && next != null)) {
      throw const FormatException();
    }
    return PhoneSchedule(
      id: id,
      title: value['title'] as String,
      message: value['message'] as String,
      minuteOfDay: minute,
      weekdays: days,
      enabled: enabled,
      revision: revision,
      next: next == null ? null : DateTime.fromMillisecondsSinceEpoch(next),
      lastOutcome: value['lastOutcome'] as String?,
      blockedBy: value['blockedBy'] as String?,
    );
  }

  @override
  Future<List<PhoneSchedule>> list() async {
    final raw = await _call<List<Object?>>('list');
    if (raw == null) throw const FormatException();
    final rows = raw.map(_decode).toList(growable: false);
    if (rows.map((r) => r.id).toSet().length != rows.length) {
      throw const FormatException();
    }
    return rows;
  }

  @override
  Future<void> save(PhoneSchedule value) async {
    final saved = _decode(
      await _call<Object>('save', {
        'id': value.id,
        'revision': value.revision,
        'title': value.title,
        'message': value.message,
        'minuteOfDay': value.minuteOfDay,
        'weekdays': value.weekdays,
        'enabled': value.enabled,
      }),
    );
    if ((value.id.isNotEmpty && saved.id != value.id) ||
        saved.revision <= value.revision ||
        saved.enabled != value.enabled ||
        saved.title != value.title ||
        saved.message != value.message ||
        saved.minuteOfDay != value.minuteOfDay ||
        !listEquals(saved.weekdays, value.weekdays) ||
        (saved.enabled && saved.next == null)) {
      throw const PhoneScheduleFailure('未能确认保存结果，请返回列表核对。');
    }
  }

  @override
  Future<void> remove(PhoneSchedule value) async {
    if (await _call<bool>('remove', {
          'id': value.id,
          'revision': value.revision,
        }) !=
        true) {
      throw const PhoneScheduleFailure('未能确认删除结果，请重新查看列表。');
    }
  }
}
