import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../data/db/databases.dart';
import 'logical_day.dart';
import 'task_time.dart';

abstract interface class ReminderVersionedAlarmSink {
  Future<String> scheduleVersioned({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String scheduleVersion,
    required String title,
    required String body,
    required String alarmKind,
    String? previewTier,
  });

  Future<bool> isPresentedVersioned({
    required String occurrenceId,
    required String scheduleVersion,
  });

  Future<bool?> isScheduledVersioned({
    required String occurrenceId,
    required String scheduleVersion,
    required DateTime triggerAt,
    required int alarmKey,
  });
}

/// 撤销时带上登记身份的能力（**可选**：旧 sink 不实现也能照常工作）。
///
/// ## 为什么撤销必须带身份
///
/// 物理槽按任务号取模，多个任务可能落在同一个槽上；同一个槽还会因为改期
/// 先后排过多个版本。只带槽号去撤，迟到的旧撤销会把**当前计划**一起撤掉
/// （9 点改 10 点又改回 9 点时最容易发生）。带上线路键（含排程版本）之后，
/// 原生侧对不上身份就拒绝，撤不动的如实报失败码。
abstract interface class ReminderIdentityCancelSink {
  /// 撤销一条登记。返回稳定码。
  ///
  /// `ok` 表示原生确认撤掉了这条登记，`already-absent` 表示原登记本来就不在。
  /// 身份不符、槽冲突、通道失败与无回复都必须返回各自稳定码，不能都折成 `ok`。
  Future<String> cancelVersioned({
    required int alarmKey,
    required String occurrenceId,
    required String scheduleVersion,
  });
}

abstract final class ReminderScheduleVersion {
  static const String marker = '#v=';
  static final RegExp _versionPattern = RegExp(
    r'^g[1-9]\d{0,18}_[0-9a-f]{64}$',
  );
  static final RegExp _minutePattern = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$',
  );

  static String withScheduleVersion(String key, String? version) {
    final String base = ledgerKeyOf(key);
    final String normalized = version?.trim() ?? '';
    if (normalized.isEmpty) return base;
    if (!_versionPattern.hasMatch(normalized)) return base;
    return '$base$marker$normalized';
  }

  static String ledgerKeyOf(String value) {
    final String raw = value.trim();
    final int at = raw.indexOf(marker);
    if (at < 0) return raw;
    if (at == 0 || raw.indexOf(marker, at + 1) >= 0) return '';
    final String base = raw.substring(0, at);
    final String version = raw.substring(at + marker.length);
    if (!_versionPattern.hasMatch(version)) return '';
    return isValidBaseLedgerKey(base) ? base : '';
  }

  static String? scheduleVersionOf(String value) {
    final String raw = value.trim();
    final int at = raw.indexOf(marker);
    if (at <= 0) return null;
    final String base = raw.substring(0, at);
    final String version = raw.substring(at + marker.length);
    if (!_versionPattern.hasMatch(version) || !isValidBaseLedgerKey(base)) {
      return null;
    }
    return version;
  }

  static bool isValidBaseLedgerKey(String value) {
    final String key = value.trim();
    if (key.startsWith('batch@')) {
      return _minutePattern.hasMatch(key.substring('batch@'.length));
    }
    if (!key.startsWith('task-')) return false;
    final int at = key.indexOf('@');
    if (at < 0) return false;
    final int? id = int.tryParse(key.substring('task-'.length, at));
    if (id == null || id <= 0) return false;
    return _minutePattern.hasMatch(key.substring(at + 1));
  }

  static bool isLedgerKey(String value) {
    final String key = ledgerKeyOf(value);
    return key.isNotEmpty && isValidBaseLedgerKey(key);
  }

  static int? taskIdOfKey(String key) {
    final String base = ledgerKeyOf(key);
    if (base.isEmpty || base.startsWith('batch@')) return null;
    if (!base.startsWith('task-')) return null;
    final int at = base.indexOf('@');
    if (at < 0) return null;
    return int.tryParse(base.substring('task-'.length, at));
  }

  static String draft(String fingerprint) => fingerprint;

  static String assign(int generation, String fingerprint) =>
      'g${generation}_$fingerprint';

  static int? generationOf(String? version) {
    if (version == null) return null;
    final Match? match = _versionPattern.firstMatch(version);
    if (match == null) return null;
    return int.tryParse(version.substring(1, version.indexOf('_')));
  }

  static String? fingerprintOf(String? version) {
    if (version == null) return null;
    final int at = version.indexOf('_');
    if (at <= 1) return null;
    final String fingerprint = version.substring(at + 1);
    if (!_versionPattern.hasMatch(version)) return null;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint)) return null;
    return fingerprint;
  }

  static String? next(String? version) {
    final int? generation = generationOf(version);
    final String? fingerprint = fingerprintOf(version);
    if (generation == null || fingerprint == null) return null;
    return assign(generation + 1, fingerprint);
  }
}

abstract final class ReminderPlanFingerprint {
  static String _digest(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  static Map<String, Object?> _taskFacts(
    TaskRow task,
    ReminderOverride? override,
  ) => <String, Object?>{
    'id': task.id,
    'version': task.version,
    'updatedAt': task.updatedAt.toUtc().millisecondsSinceEpoch,
    'status': task.status,
    'deletedAt': task.deletedAt?.toUtc().millisecondsSinceEpoch,
    'plannedStart': task.plannedStart?.toUtc().millisecondsSinceEpoch,
    'plannedEnd': task.plannedEnd?.toUtc().millisecondsSinceEpoch,
    'recurrence': task.recurrence,
    'override': override == null
        ? null
        : <String, Object?>{
            'mode': override.mode.wire,
            'leadMinutes': override.leadMinutes,
            'fixedTime': override.fixedTime,
            'updatedAt': override.updatedAt?.toUtc().millisecondsSinceEpoch,
          },
  };

  static String timed({
    required TaskRow task,
    required ReminderOverride? override,
    required ReminderDefaults defaults,
    required LogicalDaySettings logical,
    required DateTime at,
  }) => _digest(<String, Object?>{
    'channel': 'single-task',
    'at': at.toUtc().millisecondsSinceEpoch,
    'task': _taskFacts(task, override),
    'timedLeadMinutes': defaults.timedLeadMinutes,
    'dayStartHour': logical.effectiveStartHour,
  });

  static String batch({
    required List<TaskRow> tasks,
    required ReminderDefaults defaults,
    required LogicalDaySettings logical,
    required DateTime at,
  }) {
    final List<TaskRow> ordered = <TaskRow>[...tasks]
      ..sort((TaskRow a, TaskRow b) => a.id.compareTo(b.id));
    return _digest(<String, Object?>{
      'channel': 'all-day-batch',
      'at': at.toUtc().millisecondsSinceEpoch,
      'tasks': <Object?>[
        for (final TaskRow task in ordered) _taskFacts(task, null),
      ],
      'alldayTime': defaults.alldayTime,
      'dayStartHour': logical.effectiveStartHour,
    });
  }
}
