/// 用户设置的免打扰时段（**落盘**实现）。契约 `08` §8.10.2 闸门 2 的第一个来源。
///
/// ## 为什么必须有这个文件
///
/// 契约 §8.10.2 的闸门 2 写的是「用户设置的免打扰时段、系统勿扰模式」，
/// 但 2026-11-09 补注前**没写这两个事实分别由谁提供**。生产上的实际状态是：
///
/// | 来源 | 修前事实 |
/// |---|---|
/// | 用户设置的时段 | **没有任何落盘载体**——触达侧零时段配置 |
/// | 系统勿扰模式 | Kotlin 侧 `getCurrentInterruptionFilter` **全仓零命中** |
///
/// 于是 `OutreachDispatcher.runOnce(isDoNotDisturb:)` 的实参恒 `false`，
/// 闸门恒假（永远放行）：用户配了 22:00–08:00，凌晨照样被弹。
///
/// 本文件补的是第一个来源的**载体**：壳侧偏好存储里的一份窗口表。
/// 系统勿扰那一半在 `PresentBridge.kt` + `bridge_protocol.dart`（同轮补）。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 免打扰时段是**壳侧用户配置**，不是伙伴域的业务事实。契约 §8.10.2 的载体
/// 条就写「壳侧偏好存储，键 `outreach.quietHours`」，与
/// `PersistedConcurrencySettings`（`concurrency_settings_store.dart`）、
/// `ObservationSettingsStore`（`observation_settings_store.dart`）同一形态、
/// 同一套注入方式。为它加一张表会把「几个整数区间」变成 schema 迁移负担
/// （`05` §5.9.1 的 schemaVersion 纪律），不划算。
///
/// ## 为什么不重造窗口类
///
/// `lib/observe/redaction.dart` 的 `ExcludedTimeWindow` 已经具备本任务要的
/// 全部语义：`[start, end)` 半开区间、**支持跨零点**、`isValid` 做形态校验。
/// 重造一个同义类会让「跨零点怎么算」出现两份实现，而两处必然漂移。
///
/// **复用不产生反向依赖**：`ObservationSettingsStore` 早已
/// `import '../observe/redaction.dart'`（`data -> observe` 是既有方向），
/// 而 `check_layering.py` 只禁 `observe -> present` 这一条方向。
///
/// ## 为什么逐条容错而不是整表判废
///
/// 偏好文件可能被用户改过、被旧版本写过、被外部工具截断。
/// **一条坏数据不该让整份时段表消失**——那会把「用户配了三个时段、其中一处
/// 写坏」变成「免打扰彻底失效」，方向恰好是「多打扰」。
/// 所以：JSON 整体不可解析才返回空表；整体可解析时逐条校验，坏条目单独丢弃。
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../observe/redaction.dart';

/// 免打扰时段的偏好键（**唯一取值处**：读写都用它）。
///
/// 键名由契约 §8.10.2 定死（`outreach.quietHours`），不是实现自选。
const String kOutreachQuietHoursKey = 'outreach.quietHours';

/// 用户免打扰时段的落盘实现。
///
/// 两种构造方式：
/// - `OutreachQuietHoursStore()`：生产用，惰性取 `SharedPreferences`
/// - `OutreachQuietHoursStore(prefs: p)`：测试注入
class OutreachQuietHoursStore {
  OutreachQuietHoursStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读时段表。
  ///
  /// 没有存过（首次安装）或整体不可解析 → **空表**（不是默认时段）。
  /// 空表意味着「用户没配免打扰」，那是事实，不是降级：给一段默认时段
  /// 会变成「我们替用户决定他什么时候可以被叫」。
  Future<List<ExcludedTimeWindow>> read() async {
    final SharedPreferences p = await _prefs;
    final String? raw = p.getString(kOutreachQuietHoursKey);
    if (raw == null) return const <ExcludedTimeWindow>[];
    return decode(raw);
  }

  /// 写时段表（整份覆盖，不做增量）。
  ///
  /// **形态非法的窗口在写入口就丢掉**，不落盘：留着会让读取侧的判定
  /// 行为不可预测（`start == end` 是空窗口，写进去等于静默失效）。
  Future<void> write(List<ExcludedTimeWindow> windows) async {
    final SharedPreferences p = await _prefs;
    await p.setString(kOutreachQuietHoursKey, encode(windows));
  }

  /// The settings editor must not treat corrupt/mismatched data as an empty
  /// list and overwrite it. Outbound dispatch keeps its existing tolerant read.
  Future<List<ExcludedTimeWindow>> readForSettings({
    bool refresh = false,
  }) async {
    final prefs = await _prefs;
    if (refresh) await prefs.reload();
    final raw = prefs.get(kOutreachQuietHoursKey);
    if (raw == null) return const <ExcludedTimeWindow>[];
    if (raw is! String) throw const FormatException('quiet-hours type');
    final root = jsonDecode(raw);
    if (root is! List<Object?> ||
        root.any(
          (item) =>
              item is! Map<String, Object?> ||
              item.length != 2 ||
              item['start'] is! int ||
              item['end'] is! int,
        )) {
      throw const FormatException('quiet-hours shape');
    }
    final windows = decode(raw);
    if (windows.length != root.length) {
      throw const FormatException('quiet-hours entries');
    }
    return windows;
  }

  /// SharedPreferences changes its Dart cache even if the native write fails.
  /// Settings announces success only on a native yes and matching reload.
  Future<bool> writeForSettings(List<ExcludedTimeWindow> windows) async {
    if (windows.any((window) => !window.isValid)) return false;
    final prefs = await _prefs;
    final expected = encode(windows);
    final accepted = await prefs.setString(kOutreachQuietHoursKey, expected);
    await prefs.reload();
    return accepted && prefs.get(kOutreachQuietHoursKey) == expected;
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kOutreachQuietHoursKey);
  }

  /// 判据：当前时刻是否落在任一区间内（§8.10.2 闸门 2 第一个来源）。
  ///
  /// **跨零点区间由 `ExcludedTimeWindow.contains` 处理**（22:00–08:00 这类），
  /// 本方法不重写一遍比较逻辑——两份判据必然漂移。
  Future<bool> containsNow(DateTime now) async {
    final List<ExcludedTimeWindow> windows = await read();
    for (final ExcludedTimeWindow w in windows) {
      if (w.contains(now)) return true;
    }
    return false;
  }

  /// 序列化成契约规定的值形态：`[{"start":分钟,"end":分钟}]`。
  ///
  /// 非法窗口在序列化前丢掉（与 [write] 同一条纪律）。
  static String encode(List<ExcludedTimeWindow> windows) => jsonEncode(
    <Map<String, int>>[
      for (final ExcludedTimeWindow w in windows)
        if (w.isValid)
          <String, int>{'start': w.startMinutesOfDay, 'end': w.endMinutesOfDay},
    ],
  );

  /// 反序列化。**永不抛**：坏 JSON 返回空表。
  ///
  /// 逐条容错：非 Map 元素、`start`/`end` 非数字、越界或 `start == end`
  /// 的条目**单独丢弃**，其余保留。
  static List<ExcludedTimeWindow> decode(String raw) {
    Object? root;
    try {
      root = jsonDecode(raw);
    } on FormatException {
      // 被截断 / 手改成非法 JSON：如实退回「没有配置」。
      return const <ExcludedTimeWindow>[];
    }
    if (root is! List) return const <ExcludedTimeWindow>[];

    final List<ExcludedTimeWindow> parsed = <ExcludedTimeWindow>[];
    for (final Object? item in root) {
      if (item is! Map) continue;
      final Object? s = item['start'];
      final Object? e = item['end'];
      if (s is! num || e is! num) continue;
      if (!s.isFinite || !e.isFinite) continue;
      final ExcludedTimeWindow window = ExcludedTimeWindow(
        startMinutesOfDay: s.round(),
        endMinutesOfDay: e.round(),
      );
      // `isValid` 同时挡住越界（>1439）与空窗口（start == end）。
      if (window.isValid) parsed.add(window);
    }
    return parsed;
  }
}
