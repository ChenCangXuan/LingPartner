import 'dart:async';

import 'package:flutter/services.dart';

import '../core/platform/permission_channel.dart';
import '../observe/automation/automation_flow_executor.dart';
import '../observe/automation/automation_flow_migration.dart';
import '../observe/automation/automation_flow_ports.dart';
import '../observe/automation/automation_flow_runtime.dart';
import '../observe/automation/automation_flow_store.dart';
import '../observe/automation/automation_rule_engine.dart';
import '../observe/automation/automation_rule_store.dart';
import '../worker/phone/phone_worker_assembly.dart';
import 'phone_schedule_binding.dart';

/// Existing reminders keep their native alarm. Imported definitions remain
/// inactive until the original scheduler has released the corresponding job.
Future<void> bindPhoneFlows({
  required String filesDir,
  required AutomationRuleEngine engine,
  required FileAutomationRuleStore rules,
}) async {
  final store = FileAutomationFlowStore(filesDir: filesDir);
  await store.load();
  final migration = const LegacyFlowMigration();
  final now = DateTime.now().toIso8601String();
  await migration.importAll(store: store, rules: rules.list(), nowIso: now);
  try {
    final scheduled = await const LocalSchedulePort().list();
    await migration.importAll(
      store: store,
      reminders: [
        for (final item in scheduled)
          LegacyTimedReminder(
            id: item.id,
            title: item.title,
            message: item.message,
            minuteOfDay: item.minuteOfDay,
            weekdays: item.weekdays,
            enabled: item.enabled,
          ),
      ],
      nowIso: now,
    );
  } on Object {
    // If the native scheduler is unavailable it retains ownership. Retry at next boot.
  }
  final started = DateTime.now();
  final previous = AutomationFlowRuntime.current;
  const alarm = MethodChannel('dshpartner/phone_flow_alarm');
  final runtime = AutomationFlowRuntime(
    store: store,
    setAlarm: (at) async =>
        await alarm.invokeMethod<bool>('setNext', {
          'atMillis': at?.millisecondsSinceEpoch,
        }) ==
        true,
    onReady: () => alarm.invokeMethod<void>('ready'),
    executor: AutomationFlowExecutor(
      store: store,
      onNotify: (notification) async {
        final notify = engine.onSendReminder;
        if (notify == null) return false;
        return notify(notification.title, notification.body);
      },
      onCollect: (params) async {
        final current = PhoneWorkerRuntime.current;
        final since = collectSinceOf(params, DateTime.now());
        if (current == null || since == null) return null;
        final permission = await const PermissionChannel()
            .notificationListenerEnabled();
        final records = current.hub.list(
          limit: 200,
          since: since.toUtc().toIso8601String(),
        );
        final max = params['maxItems'];
        return collectParcelsFromNotifications(
          notifications: normalizeNotificationRows(records['notifications']),
          since: since,
          maxItems: max is num ? max.toInt().clamp(1, 20) : 8,
          interrupted:
              permission != PermissionGrant.granted ||
              started.isAfter(since) ||
              records['nextCursor'] != null,
        );
      },
    ),
  );
  await runtime.ensureSamples();
  previous?.dispose();
  AutomationFlowRuntime.install(runtime);
  alarm.setMethodCallHandler((call) async {
    if (call.method != 'wake') throw MissingPluginException();
    if (!identical(AutomationFlowRuntime.current, runtime)) {
      throw StateError('手机安排尚未就绪');
    }
    await runtime.tick();
    return true;
  });
  // Waiting between reminders must never block application startup.
  unawaited(
    runtime.start().catchError((Object _) {
      runtime.dispose();
    }),
  );
}
