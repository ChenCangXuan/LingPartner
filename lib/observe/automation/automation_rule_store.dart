/// 自动化触发器规则模型与原子落盘存储（方案 A，落盘 `filesDir/user/automation_rules.json`）。
///
/// ## 为什么落在 `filesDir/user/` 而不是 `obs.db`
///
/// 1. 规则是跨人格共享的用户级自动化配置，放进 `user/` 后自动随数据导出与可携包流转；
/// 2. 不污染 `obs.db` 观察事实库，读改与备份边界清晰；
/// 3. 写入一律走「同目录 `.tmp` 落盘 → `rename` 原子替换」，避免进程被杀留下半截 JSON。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 原生事件源类型闭集（与 Kotlin 侧 `AutomationEventBridge` 逐字对齐）。
abstract final class AutomationTriggerKinds {
  static const String bluetooth = 'bluetooth';
  static const String wifi = 'wifi';
  static const String charging = 'charging';
  static const String battery = 'battery';
  static const String screen = 'screen';
  static const String audio = 'audio';
  static const String appForeground = 'app_foreground';
  static const String notification = 'notification';
  static const String sms = 'sms';

  static const List<String> all = <String>[
    bluetooth,
    wifi,
    charging,
    battery,
    screen,
    audio,
    appForeground,
    notification,
    sms,
  ];

  static bool isKnown(String value) => all.contains(value);
}

/// 规则执行双轨类型闭集。
abstract final class AutomationTrackKinds {
  /// 确定性快轨：直跑 Shizuku Shell / 打开应用 / 发本地提醒，零大模型延迟与 Token。
  static const String fastShell = 'fast_shell';

  /// 智能慢轨：唤醒手机 Worker 执行自然语言指令。
  static const String smartWorker = 'smart_worker';

  static const List<String> all = <String>[fastShell, smartWorker];

  /// 归一化别名（`fast` -> `fast_shell`、`smart` -> `smart_worker`）；非法值返回 null。
  static String? normalize(String? raw) {
    final String value = (raw ?? '').trim().toLowerCase();
    return switch (value) {
      'fast' || 'fast_shell' => fastShell,
      'smart' || 'smart_worker' => smartWorker,
      _ => null,
    };
  }
}

/// 规则生效时间窗（支持跨午夜窗口如 `22:00`–`07:00` 与按星期过滤）。
class AutomationTimeWindow {
  const AutomationTimeWindow({
    required this.startTime,
    required this.endTime,
    this.daysOfWeek = const <int>[],
  });

  /// 起始时间，格式 `HH:mm`。
  final String startTime;

  /// 结束时间，格式 `HH:mm`。
  final String endTime;

  /// 允许触发的星期（1=周一..7=周日；空表示每天生效）。
  final List<int> daysOfWeek;

  static final RegExp _hhmmPattern = RegExp(r'^([01]\d|2[0-3]):([0-5]\d)$');

  static bool isValidHhmm(String value) => _hhmmPattern.hasMatch(value.trim());

  static int? parseMinutes(String value) {
    final RegExpMatch? m = _hhmmPattern.firstMatch(value.trim());
    if (m == null) return null;
    final int h = int.parse(m.group(1)!);
    final int min = int.parse(m.group(2)!);
    return h * 60 + min;
  }

  /// 判断指定本地时刻是否落在本时间窗内。
  bool contains(DateTime localTime) {
    final int? start = parseMinutes(startTime);
    final int? end = parseMinutes(endTime);
    if (start == null || end == null) return true;
    final int now = localTime.hour * 60 + localTime.minute;
    final bool overnight = start > end;
    final bool inRange = overnight
        ? (now >= start || now <= end)
        : (now >= start && now <= end);
    if (!inRange) return false;
    if (daysOfWeek.isEmpty) return true;
    if (overnight && now <= end) {
      // 跨午夜次日凌晨段按窗口起始日所属星期判定。
      final int prevWeekday = localTime.weekday == DateTime.monday
          ? DateTime.sunday
          : localTime.weekday - 1;
      return daysOfWeek.contains(prevWeekday) ||
          daysOfWeek.contains(localTime.weekday);
    }
    return daysOfWeek.contains(localTime.weekday);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'startTime': startTime,
    'endTime': endTime,
    if (daysOfWeek.isNotEmpty) 'daysOfWeek': daysOfWeek,
  };

  static AutomationTimeWindow? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String start = raw['startTime']?.toString().trim() ?? '';
    final String end = raw['endTime']?.toString().trim() ?? '';
    if (!isValidHhmm(start) || !isValidHhmm(end)) return null;
    final List<int> days = <int>[];
    final Object? rawDays = raw['daysOfWeek'];
    if (rawDays is List) {
      for (final Object? item in rawDays) {
        if (item is num) {
          final int d = item.toInt();
          if (d >= 1 && d <= 7 && !days.contains(d)) days.add(d);
        }
      }
    }
    return AutomationTimeWindow(
      startTime: start,
      endTime: end,
      daysOfWeek: List<int>.unmodifiable(days),
    );
  }
}

/// 一条已登记的事件自动化触发器规则。
class AutomationRule {
  const AutomationRule({
    required this.ruleId,
    required this.name,
    required this.enabled,
    required this.triggerKind,
    required this.triggerFilter,
    required this.cooldownSeconds,
    required this.trackKind,
    required this.actionPayload,
    required this.revision,
    required this.createdAt,
    required this.updatedAt,
    this.window,
    this.lastFiredAt,
    this.fireCount = 0,
  });

  final String ruleId;
  final String name;
  final bool enabled;
  final String triggerKind;
  final Map<String, Object?> triggerFilter;
  final AutomationTimeWindow? window;
  final int cooldownSeconds;
  final String trackKind;
  final Map<String, Object?> actionPayload;
  final int revision;
  final String createdAt;
  final String updatedAt;
  final String? lastFiredAt;
  final int fireCount;

  AutomationRule copyWith({
    String? name,
    bool? enabled,
    String? triggerKind,
    Map<String, Object?>? triggerFilter,
    AutomationTimeWindow? window,
    bool clearWindow = false,
    int? cooldownSeconds,
    String? trackKind,
    Map<String, Object?>? actionPayload,
    int? revision,
    String? updatedAt,
    String? lastFiredAt,
    int? fireCount,
  }) {
    return AutomationRule(
      ruleId: ruleId,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      triggerKind: triggerKind ?? this.triggerKind,
      triggerFilter: triggerFilter ?? this.triggerFilter,
      window: clearWindow ? null : (window ?? this.window),
      cooldownSeconds: cooldownSeconds ?? this.cooldownSeconds,
      trackKind: trackKind ?? this.trackKind,
      actionPayload: actionPayload ?? this.actionPayload,
      revision: revision ?? this.revision,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      lastFiredAt: lastFiredAt ?? this.lastFiredAt,
      fireCount: fireCount ?? this.fireCount,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'ruleId': ruleId,
    'name': name,
    'enabled': enabled,
    'triggerKind': triggerKind,
    'triggerFilter': triggerFilter,
    if (window != null) 'window': window!.toJson(),
    'cooldownSeconds': cooldownSeconds,
    'trackKind': trackKind,
    'actionPayload': actionPayload,
    'revision': revision,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    if (lastFiredAt != null) 'lastFiredAt': lastFiredAt,
    'fireCount': fireCount,
  };

  static AutomationRule? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String ruleId = raw['ruleId']?.toString().trim() ?? '';
    final String triggerKind = raw['triggerKind']?.toString().trim() ?? '';
    final String? trackKind = AutomationTrackKinds.normalize(
      raw['trackKind']?.toString(),
    );
    if (ruleId.isEmpty ||
        !AutomationTriggerKinds.isKnown(triggerKind) ||
        trackKind == null) {
      return null;
    }
    return AutomationRule(
      ruleId: ruleId,
      name: raw['name']?.toString().trim() ?? ruleId,
      enabled: raw['enabled'] != false,
      triggerKind: triggerKind,
      triggerFilter: _stringKeyedMap(raw['triggerFilter']),
      window: AutomationTimeWindow.fromJson(raw['window']),
      cooldownSeconds: ((raw['cooldownSeconds'] as num?)?.toInt() ?? 60).clamp(
        0,
        86400,
      ),
      trackKind: trackKind,
      actionPayload: _stringKeyedMap(raw['actionPayload']),
      revision: (raw['revision'] as num?)?.toInt() ?? 1,
      createdAt: raw['createdAt']?.toString() ?? '',
      updatedAt: raw['updatedAt']?.toString() ?? '',
      lastFiredAt: raw['lastFiredAt']?.toString(),
      fireCount: (raw['fireCount'] as num?)?.toInt() ?? 0,
    );
  }

  static Map<String, Object?> _stringKeyedMap(Object? raw) {
    if (raw is! Map) return const <String, Object?>{};
    return Map<String, Object?>.unmodifiable(<String, Object?>{
      for (final MapEntry<Object?, Object?> entry in raw.entries)
        '${entry.key}': entry.value,
    });
  }
}

/// 自动化规则存储端口。
abstract class AutomationRuleStore {
  List<AutomationRule> list();

  AutomationRule? findById(String ruleId);

  Future<AutomationRule> upsert(AutomationRule rule);

  Future<bool> delete(String ruleId);

  Future<void> recordFire(String ruleId, String firedAtIso);
}

/// 内存版存储（单测或未就绪回退用）。
class InMemoryAutomationRuleStore implements AutomationRuleStore {
  final Map<String, AutomationRule> _items = <String, AutomationRule>{};

  @override
  List<AutomationRule> list() => List<AutomationRule>.unmodifiable(
    _items.values.toList(growable: false),
  );

  @override
  AutomationRule? findById(String ruleId) => _items[ruleId];

  @override
  Future<AutomationRule> upsert(AutomationRule rule) async {
    _items[rule.ruleId] = rule;
    return rule;
  }

  @override
  Future<bool> delete(String ruleId) async => _items.remove(ruleId) != null;

  @override
  Future<void> recordFire(String ruleId, String firedAtIso) async {
    final AutomationRule? existing = _items[ruleId];
    if (existing == null) return;
    _items[ruleId] = existing.copyWith(
      lastFiredAt: firedAtIso,
      fireCount: existing.fireCount + 1,
    );
  }
}

/// 原子写盘存储：`filesDir/user/automation_rules.json`（自动随 `user/` 进备份与可携）。
class FileAutomationRuleStore implements AutomationRuleStore {
  FileAutomationRuleStore({required String filesDir})
    : filePath = p.join(filesDir, 'user', 'automation_rules.json');

  final String filePath;
  final Map<String, AutomationRule> _cache = <String, AutomationRule>{};
  bool _loaded = false;

  /// 从磁盘加载已有规则（损坏或不存在时保持空集合，不阻断启动）。
  Future<void> load() async {
    _loaded = true;
    _cache.clear();
    try {
      final File file = File(filePath);
      if (!await file.exists()) return;
      final String text = await file.readAsString();
      if (text.trim().isEmpty) return;
      final Object? decoded = jsonDecode(text);
      final Object? rawList = decoded is Map ? decoded['rules'] : decoded;
      if (rawList is! List) return;
      for (final Object? item in rawList) {
        final AutomationRule? rule = AutomationRule.fromJson(item);
        if (rule != null) {
          _cache[rule.ruleId] = rule;
        }
      }
    } catch (_) {
      // 文件损坏或读失败时保持空集合，由下次写入覆盖修复。
    }
  }

  void _ensureLoadedSync() {
    if (_loaded) return;
    _loaded = true;
    try {
      final File file = File(filePath);
      if (!file.existsSync()) return;
      final String text = file.readAsStringSync();
      if (text.trim().isEmpty) return;
      final Object? decoded = jsonDecode(text);
      final Object? rawList = decoded is Map ? decoded['rules'] : decoded;
      if (rawList is! List) return;
      for (final Object? item in rawList) {
        final AutomationRule? rule = AutomationRule.fromJson(item);
        if (rule != null) {
          _cache[rule.ruleId] = rule;
        }
      }
    } catch (_) {
      // 忽略首次同步读取异常。
    }
  }

  @override
  List<AutomationRule> list() {
    _ensureLoadedSync();
    return List<AutomationRule>.unmodifiable(
      _cache.values.toList(growable: false),
    );
  }

  @override
  AutomationRule? findById(String ruleId) {
    _ensureLoadedSync();
    return _cache[ruleId];
  }

  @override
  Future<AutomationRule> upsert(AutomationRule rule) async {
    _ensureLoadedSync();
    _cache[rule.ruleId] = rule;
    await _persistAtomic();
    return rule;
  }

  @override
  Future<bool> delete(String ruleId) async {
    _ensureLoadedSync();
    final bool removed = _cache.remove(ruleId) != null;
    if (removed) {
      await _persistAtomic();
    }
    return removed;
  }

  @override
  Future<void> recordFire(String ruleId, String firedAtIso) async {
    _ensureLoadedSync();
    final AutomationRule? existing = _cache[ruleId];
    if (existing == null) return;
    _cache[ruleId] = existing.copyWith(
      lastFiredAt: firedAtIso,
      fireCount: existing.fireCount + 1,
    );
    await _persistAtomic();
  }

  Future<void> _persistAtomic() async {
    final File target = File(filePath);
    final Directory parent = target.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final File tmp = File(
      '${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final String body = const JsonEncoder.withIndent('  ').convert(
      <String, Object?>{
        'schemaVersion': 1,
        'rules': <Object?>[
          for (final AutomationRule rule in _cache.values) rule.toJson(),
        ],
      },
    );
    await tmp.writeAsString(body, flush: true);
    if (await target.exists()) {
      try {
        await tmp.rename(target.path);
        return;
      } on FileSystemException {
        await target.delete();
        await tmp.rename(target.path);
        return;
      }
    }
    await tmp.rename(target.path);
  }
}
