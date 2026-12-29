/// 事件驱动自动化规则引擎（监听 `com.dshpartner.dshpartner/automation_events`）。
///
/// 职责：
/// 1. 监听原生推送的 `onAutomationEvent` 标准化事件；
/// 2. 对 [AutomationRuleStore] 中全部启用规则执行：触发源 → 过滤条件 → 生效时间窗 → 冷却防抖；
/// 3. 命中后走双轨执行：
///    - 确定性快轨（`fast_shell`）：直跑 Shizuku Shell / 打开应用 / 发本地提醒（零大模型延迟与 Token）；
///    - 智能慢轨（`smart_worker`）：唤醒手机 Worker 执行自然语言指令；
/// 4. 提供无副作用 [dryRunEvaluate] 供 `automation_rule(action: 'test')` 试跑。
///
/// 分层约束：本文件位于 `lib/observe/`，严禁依赖 `lib/present/`；所有外部执行动作
/// 均由启动装配层通过回调注入。
library;

import 'dart:async';

import 'package:flutter/services.dart';

import 'automation_rule_store.dart';

/// 原生自动化事件通道名（与 Kotlin 侧 W3-B 逐字一致）。
const String kAutomationEventsChannelName =
    'com.dshpartner.dshpartner/automation_events';

/// 原生 -> Dart 事件方法名（与 Kotlin 侧 W3-B 逐字一致）。
const String kAutomationEventMethodName = 'onAutomationEvent';

/// 原生推送的一条标准化自动化事件。
class AutomationNativeEvent {
  const AutomationNativeEvent({
    required this.triggerKind,
    required this.event,
    this.deviceName,
    this.deviceAddress,
    this.ssid,
    this.charging,
    this.batteryPct,
    this.packageName,
    this.title,
    this.text,
    required this.timestampMs,
  });

  factory AutomationNativeEvent.fromMap(
    Map<Object?, Object?> raw, {
    DateTime Function()? clock,
  }) {
    final int fallbackMs = (clock ?? DateTime.now)().millisecondsSinceEpoch;
    final Object? rawTs = raw['timestampMs'];
    final int ts = rawTs is num
        ? rawTs.toInt()
        : (int.tryParse(rawTs?.toString() ?? '') ?? fallbackMs);
    final Object? rawBattery = raw['batteryPct'];
    final int? pct = rawBattery is num
        ? rawBattery.toInt()
        : int.tryParse(rawBattery?.toString() ?? '');
    final Object? rawCharging = raw['charging'];
    final bool? charging = rawCharging is bool ? rawCharging : null;
    return AutomationNativeEvent(
      triggerKind: raw['triggerKind']?.toString().trim().toLowerCase() ?? '',
      event: raw['event']?.toString().trim().toLowerCase() ?? '',
      deviceName: _optTrim(raw['deviceName']),
      deviceAddress: _optTrim(raw['deviceAddress']),
      ssid: _optTrim(raw['ssid']),
      charging: charging,
      batteryPct: pct,
      packageName: _optTrim(raw['packageName']),
      title: _optTrim(raw['title']),
      text: _optTrim(raw['text']),
      timestampMs: ts,
    );
  }

  final String triggerKind;
  final String event;
  final String? deviceName;
  final String? deviceAddress;
  final String? ssid;
  final bool? charging;
  final int? batteryPct;
  final String? packageName;
  final String? title;
  final String? text;
  final int timestampMs;

  DateTime get occurredAt =>
      DateTime.fromMillisecondsSinceEpoch(timestampMs, isUtc: false);

  Map<String, Object?> toJson() => <String, Object?>{
    'triggerKind': triggerKind,
    'event': event,
    if (deviceName != null) 'deviceName': deviceName,
    if (deviceAddress != null) 'deviceAddress': deviceAddress,
    if (ssid != null) 'ssid': ssid,
    if (charging != null) 'charging': charging,
    if (batteryPct != null) 'batteryPct': batteryPct,
    if (packageName != null) 'packageName': packageName,
    if (title != null) 'title': title,
    if (text != null) 'text': text,
    'timestampMs': timestampMs,
  };

  static String? _optTrim(Object? raw) {
    if (raw == null) return null;
    final String s = raw.toString().trim();
    return s.isEmpty ? null : s;
  }
}

/// 单条规则的评估结果。
class AutomationRuleEvaluation {
  const AutomationRuleEvaluation({
    required this.ruleId,
    required this.ruleName,
    required this.matched,
    required this.trackKind,
    required this.reason,
    this.executed = false,
    this.executionDetail,
  });

  final String ruleId;
  final String ruleName;
  final bool matched;
  final String trackKind;
  final String reason;
  final bool executed;
  final String? executionDetail;

  Map<String, Object?> toJson() => <String, Object?>{
    'ruleId': ruleId,
    'ruleName': ruleName,
    'matched': matched,
    'trackKind': trackKind,
    'reason': reason,
    'executed': executed,
    if (executionDetail != null) 'executionDetail': executionDetail,
  };
}

typedef AutomationShellRunner =
    Future<bool> Function(String command, int timeoutMs);

typedef AutomationAppOpener =
    Future<bool> Function(
      String packageName, {
      String? activity,
      bool background,
    });

typedef AutomationReminderSender =
    Future<bool> Function(String title, String body);

typedef AutomationSmartWorkerDispatcher =
    Future<bool> Function(
      AutomationRule rule,
      AutomationNativeEvent event,
      String instruction,
    );

/// 事件触发器评估与双轨派发引擎。
class AutomationRuleEngine {
  AutomationRuleEngine({
    required this.store,
    MethodChannel? methodChannel,
    this.onRunShell,
    this.onOpenApp,
    this.onSendReminder,
    this.onRunSmartWorker,
    DateTime Function()? clock,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel(kAutomationEventsChannelName),
       _clock = clock ?? DateTime.now;

  final AutomationRuleStore store;
  final MethodChannel _methodChannel;
  final AutomationShellRunner? onRunShell;
  final AutomationAppOpener? onOpenApp;
  final AutomationReminderSender? onSendReminder;
  final AutomationSmartWorkerDispatcher? onRunSmartWorker;
  final DateTime Function() _clock;

  bool _listening = false;

  bool get isListening => _listening;

  /// 开始监听原生 `com.dshpartner.dshpartner/automation_events` 通道。
  void startListening() {
    if (_listening) return;
    _listening = true;
    _methodChannel.setMethodCallHandler((MethodCall call) async {
      if (call.method != kAutomationEventMethodName) return null;
      final Map<Object?, Object?> raw = call.arguments is Map
          ? call.arguments as Map<Object?, Object?>
          : const <Object?, Object?>{};
      final AutomationNativeEvent event = AutomationNativeEvent.fromMap(
        raw,
        clock: _clock,
      );
      final List<AutomationRuleEvaluation> results = await handleEvent(event);
      return <String, Object?>{
        'ok': true,
        'evaluated': results.length,
        'fired': results.where((AutomationRuleEvaluation r) => r.executed).length,
      };
    });
  }

  /// 停止监听（测试与退出清理用）。
  void stopListening() {
    if (!_listening) return;
    _listening = false;
    _methodChannel.setMethodCallHandler(null);
  }

  /// 处理一条真实原生事件：评估全部规则并执行命中的双轨动作。
  Future<List<AutomationRuleEvaluation>> handleEvent(
    AutomationNativeEvent event,
  ) async {
    final List<AutomationRule> rules = store.list();
    final List<AutomationRuleEvaluation> out = <AutomationRuleEvaluation>[];
    for (final AutomationRule rule in rules) {
      final AutomationRuleEvaluation eval = _evaluateSingle(
        rule,
        event,
        checkCooldown: true,
      );
      if (!eval.matched) {
        out.add(eval);
        continue;
      }
      final ({bool ok, String detail}) exec = await _executeTrack(rule, event);
      final String firedAt = _formatLocalIsoWithOffset(event.occurredAt);
      if (exec.ok) {
        await store.recordFire(rule.ruleId, firedAt);
      }
      out.add(
        AutomationRuleEvaluation(
          ruleId: rule.ruleId,
          ruleName: rule.name,
          matched: true,
          trackKind: rule.trackKind,
          reason: eval.reason,
          executed: exec.ok,
          executionDetail: exec.detail,
        ),
      );
    }
    return out;
  }

  /// 无副作用试跑（供 `automation_rule(action: 'test')` 调用，不落盘、不执行动作）。
  List<AutomationRuleEvaluation> dryRunEvaluate(
    AutomationNativeEvent event, {
    String? ruleId,
    AutomationRule? inlineRule,
  }) {
    if (inlineRule != null) {
      return <AutomationRuleEvaluation>[
        _evaluateSingle(inlineRule, event, checkCooldown: true),
      ];
    }
    if (ruleId != null && ruleId.isNotEmpty) {
      final AutomationRule? found = store.findById(ruleId);
      if (found == null) return const <AutomationRuleEvaluation>[];
      return <AutomationRuleEvaluation>[
        _evaluateSingle(found, event, checkCooldown: true),
      ];
    }
    return <AutomationRuleEvaluation>[
      for (final AutomationRule rule in store.list())
        _evaluateSingle(rule, event, checkCooldown: true),
    ];
  }

  AutomationRuleEvaluation _evaluateSingle(
    AutomationRule rule,
    AutomationNativeEvent event, {
    required bool checkCooldown,
  }) {
    if (!rule.enabled) {
      return AutomationRuleEvaluation(
        ruleId: rule.ruleId,
        ruleName: rule.name,
        matched: false,
        trackKind: rule.trackKind,
        reason: 'disabled',
      );
    }
    if (!_triggerKindMatches(rule, event)) {
      return AutomationRuleEvaluation(
        ruleId: rule.ruleId,
        ruleName: rule.name,
        matched: false,
        trackKind: rule.trackKind,
        reason: 'trigger_kind_mismatch',
      );
    }
    final String? filterMiss = _checkFilter(rule.triggerFilter, event);
    if (filterMiss != null) {
      return AutomationRuleEvaluation(
        ruleId: rule.ruleId,
        ruleName: rule.name,
        matched: false,
        trackKind: rule.trackKind,
        reason: filterMiss,
      );
    }
    final DateTime occurredAt = event.occurredAt;
    if (rule.window != null && !rule.window!.contains(occurredAt)) {
      return AutomationRuleEvaluation(
        ruleId: rule.ruleId,
        ruleName: rule.name,
        matched: false,
        trackKind: rule.trackKind,
        reason: 'outside_time_window',
      );
    }
    if (checkCooldown && rule.cooldownSeconds > 0 && rule.lastFiredAt != null) {
      final DateTime? lastFired = DateTime.tryParse(rule.lastFiredAt!);
      if (lastFired != null) {
        final int elapsedSec = occurredAt.difference(lastFired).inSeconds;
        if (elapsedSec >= 0 && elapsedSec < rule.cooldownSeconds) {
          return AutomationRuleEvaluation(
            ruleId: rule.ruleId,
            ruleName: rule.name,
            matched: false,
            trackKind: rule.trackKind,
            reason: 'cooldown_active',
          );
        }
      }
    }
    return AutomationRuleEvaluation(
      ruleId: rule.ruleId,
      ruleName: rule.name,
      matched: true,
      trackKind: rule.trackKind,
      reason: 'matched',
    );
  }

  bool _triggerKindMatches(AutomationRule rule, AutomationNativeEvent event) {
    if (rule.triggerKind == event.triggerKind) return true;
    // 充断电与电量阈值同属电量类事件：若电池阈值规则收到带电量的 charging 事件也可匹配。
    if (rule.triggerKind == AutomationTriggerKinds.battery &&
        event.triggerKind == AutomationTriggerKinds.charging &&
        event.batteryPct != null) {
      return true;
    }
    return false;
  }

  String? _checkFilter(
    Map<String, Object?> filter,
    AutomationNativeEvent event,
  ) {
    final String? wantEvent = _str(filter['event'])?.toLowerCase();
    if (wantEvent != null && wantEvent != event.event) {
      return 'event_mismatch';
    }
    final String? deviceName = _str(filter['deviceName']);
    if (deviceName != null &&
        (event.deviceName ?? '').toLowerCase() != deviceName.toLowerCase()) {
      return 'device_name_mismatch';
    }
    final String? deviceNameContains = _str(filter['deviceNameContains']);
    if (deviceNameContains != null &&
        !(event.deviceName ?? '').toLowerCase().contains(
          deviceNameContains.toLowerCase(),
        )) {
      return 'device_name_mismatch';
    }
    final String? deviceAddress = _str(filter['deviceAddress']);
    if (deviceAddress != null &&
        (event.deviceAddress ?? '').toLowerCase() !=
            deviceAddress.toLowerCase()) {
      return 'device_address_mismatch';
    }
    final String? ssid = _str(filter['ssid']);
    if (ssid != null &&
        (event.ssid ?? '').toLowerCase() != ssid.toLowerCase()) {
      return 'ssid_mismatch';
    }
    final String? ssidContains = _str(filter['ssidContains']);
    if (ssidContains != null &&
        !(event.ssid ?? '').toLowerCase().contains(ssidContains.toLowerCase())) {
      return 'ssid_mismatch';
    }
    if (filter['charging'] is bool) {
      if (event.charging != filter['charging']) {
        return 'charging_state_mismatch';
      }
    }
    final int? pctBelow = _int(filter['batteryPctBelow']);
    if (pctBelow != null) {
      if (event.batteryPct == null || event.batteryPct! > pctBelow) {
        return 'battery_pct_not_below';
      }
    }
    final int? pctAbove = _int(filter['batteryPctAbove']);
    if (pctAbove != null) {
      if (event.batteryPct == null || event.batteryPct! < pctAbove) {
        return 'battery_pct_not_above';
      }
    }
    final String? pkg = _str(filter['packageName']);
    if (pkg != null &&
        (event.packageName ?? '').toLowerCase() != pkg.toLowerCase()) {
      return 'package_mismatch';
    }
    final String? titleContains = _str(filter['titleContains']);
    if (titleContains != null &&
        !(event.title ?? '').toLowerCase().contains(
          titleContains.toLowerCase(),
        )) {
      return 'title_mismatch';
    }
    final String? textContains = _str(filter['textContains']);
    if (textContains != null &&
        !(event.text ?? '').toLowerCase().contains(textContains.toLowerCase())) {
      return 'text_mismatch';
    }
    final String combinedText =
        '${event.title ?? ''} ${event.text ?? ''}'.toLowerCase();
    final String? keyword = _str(filter['keyword']);
    if (keyword != null && !combinedText.contains(keyword.toLowerCase())) {
      return 'keyword_mismatch';
    }
    final Object? rawKeywords = filter['keywords'];
    if (rawKeywords is List && rawKeywords.isNotEmpty) {
      bool anyMatched = false;
      for (final Object? kw in rawKeywords) {
        final String token = kw?.toString().trim().toLowerCase() ?? '';
        if (token.isNotEmpty && combinedText.contains(token)) {
          anyMatched = true;
          break;
        }
      }
      if (!anyMatched) return 'keywords_mismatch';
    }
    return null;
  }

  Future<({bool ok, String detail})> _executeTrack(
    AutomationRule rule,
    AutomationNativeEvent event,
  ) async {
    if (rule.trackKind == AutomationTrackKinds.fastShell) {
      return _executeFastTrack(rule, event);
    }
    return _executeSmartTrack(rule, event);
  }

  Future<({bool ok, String detail})> _executeFastTrack(
    AutomationRule rule,
    AutomationNativeEvent event,
  ) async {
    final Map<String, Object?> payload = rule.actionPayload;
    final String actionKind =
        _str(payload['actionKind'])?.toLowerCase() ??
        (_str(payload['command']) != null
            ? 'shell'
            : _str(payload['packageName']) != null
            ? 'open_app'
            : 'reminder');

    switch (actionKind) {
      case 'shell':
        final String? command = _str(payload['command']);
        if (command == null || onRunShell == null) {
          return (ok: false, detail: 'fast_shell_unavailable');
        }
        final int timeoutMs =
            (_int(payload['timeoutMs']) ?? 10000).clamp(1000, 30000);
        final bool ok = await onRunShell!(command, timeoutMs);
        return (ok: ok, detail: ok ? 'fast_shell_ok' : 'fast_shell_failed');
      case 'open_app':
        final String? packageName = _str(payload['packageName']);
        if (packageName == null || onOpenApp == null) {
          return (ok: false, detail: 'fast_open_app_unavailable');
        }
        final bool ok = await onOpenApp!(
          packageName,
          activity: _str(payload['activity']),
          background: payload['background'] == true,
        );
        return (
          ok: ok,
          detail: ok ? 'fast_open_app_ok' : 'fast_open_app_failed',
        );
      case 'reminder':
        final String title = _renderTemplate(
          _str(payload['reminderTitle']) ?? _str(payload['title']) ?? rule.name,
          event,
        );
        final String body = _renderTemplate(
          _str(payload['reminderBody']) ??
              _str(payload['body']) ??
              '自动化规则「${rule.name}」已触发',
          event,
        );
        if (onSendReminder == null) {
          return (ok: false, detail: 'fast_reminder_unavailable');
        }
        final bool ok = await onSendReminder!(title, body);
        return (
          ok: ok,
          detail: ok ? 'fast_reminder_ok' : 'fast_reminder_failed',
        );
      default:
        return (ok: false, detail: 'unknown_fast_action:$actionKind');
    }
  }

  Future<({bool ok, String detail})> _executeSmartTrack(
    AutomationRule rule,
    AutomationNativeEvent event,
  ) async {
    final String? rawInstruction = _str(rule.actionPayload['instruction']);
    if (rawInstruction == null || onRunSmartWorker == null) {
      return (ok: false, detail: 'smart_worker_unavailable');
    }
    final String rendered = _renderTemplate(rawInstruction, event);
    final bool ok = await onRunSmartWorker!(rule, event, rendered);
    return (
      ok: ok,
      detail: ok ? 'smart_worker_dispatched' : 'smart_worker_failed',
    );
  }

  String _renderTemplate(String template, AutomationNativeEvent event) {
    return template
        .replaceAll('{{triggerKind}}', event.triggerKind)
        .replaceAll('{{event}}', event.event)
        .replaceAll('{{deviceName}}', event.deviceName ?? '')
        .replaceAll('{{deviceAddress}}', event.deviceAddress ?? '')
        .replaceAll('{{ssid}}', event.ssid ?? '')
        .replaceAll('{{batteryPct}}', event.batteryPct?.toString() ?? '')
        .replaceAll('{{packageName}}', event.packageName ?? '')
        .replaceAll('{{title}}', event.title ?? '')
        .replaceAll('{{text}}', event.text ?? '');
  }

  static String? _str(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static int? _int(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  static String _formatLocalIsoWithOffset(DateTime dt) {
    final DateTime local = dt.toLocal();
    final Duration offset = local.timeZoneOffset;
    final String sign = offset.isNegative ? '-' : '+';
    final int absMinutes = offset.inMinutes.abs();
    final String offH = (absMinutes ~/ 60).toString().padLeft(2, '0');
    final String offM = (absMinutes % 60).toString().padLeft(2, '0');
    final String y = local.year.toString().padLeft(4, '0');
    final String m = local.month.toString().padLeft(2, '0');
    final String d = local.day.toString().padLeft(2, '0');
    final String hh = local.hour.toString().padLeft(2, '0');
    final String mm = local.minute.toString().padLeft(2, '0');
    final String ss = local.second.toString().padLeft(2, '0');
    return '$y-$m-${d}T$hh:$mm:$ss$sign$offH:$offM';
  }
}
