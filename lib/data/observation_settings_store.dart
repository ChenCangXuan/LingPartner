/// 观察设置（`ObservationSettings`）的**落盘**实现（契约 `08` §8.1.1）。
///
/// ## 为什么必须有这个文件
///
/// 修前 `ObservationSettings` 是**纯内存值对象**：`main.dart` 每次冷启都构造
/// `const ObservationSettings()`（`enabled: false`），用户在设置页打开的开关
/// 只对**当次运行**有效。杀进程重开 → 回到关闭 → `obs_frames` / `obs_events` /
/// `activity_segments` 全部停止增长，整条观察链归零，直到用户再手动开一次。
///
/// 这条缺陷的表现不是「从来没数据」，而是「昨天有、今天没有」——比功能缺失
/// 更难归因，因为设备日志里一切正常（采样器确实在跑，只是没被启动）。
///
/// `settings_gap_pages.dart` 早已如实登记「冷启动回到默认值」，但登记不是修复。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 观察开关是**壳侧用户配置**，不是伙伴域的业务事实。契约 `08` §8.1.1 的
/// 「跨冷启保持」条的载体就是壳侧偏好存储，与 `PersistedConcurrencySettings`
/// （`data/concurrency_settings_store.dart`）、`CalendarPrefsStore` 同一形态。
/// 为它加一张表会把「几个标量」变成 schema 迁移负担（`05` §5.9.1 的
/// schemaVersion 纪律），不划算。
///
/// ## 为什么每次读都打盘、不做缓存
///
/// 与并发上限同一条理由：`02` §2.10.1「改配置后无需重启即生效」。
/// SharedPreferences 的读是内存命中（首次加载后由插件缓存），再包一层
/// 只会让失效时机变得不可预测。
///
/// ## 为什么 `decode` 逐字段容错而不是整体判废
///
/// 偏好文件可能被用户改过、被旧版本写过、被外部工具截断。**一个字段坏不该
/// 让整份设置回到默认**——那会让「用户排除了 20 个包，其中一处写坏」变成
/// 「排除列表全丢」。所以：JSON 整体解析失败才退回默认；整体能解析时，
/// 坏字段单独退默认，好字段保留。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../observe/observation_segment_inbox.dart';
import '../observe/observation_runtime.dart';
import '../observe/redaction.dart';
import 'db/db_names.dart';
import 'db/databases.dart' show dbFileFor;
import 'db/obs_store.dart';

/// 观察设置的偏好键（**唯一取值处**：读写都用它）。
const String kObservationSettingsKey = 'observation.settings';

/// 落盘实现。
///
/// 两种构造方式：
/// - `ObservationSettingsStore()`：生产用，惰性取 `SharedPreferences`
/// - `ObservationSettingsStore(prefs: p)`：测试注入
class ObservationSettingsStore {
  ObservationSettingsStore({
    SharedPreferences? prefs,
    this.filesDir,
    this.cacheCleaner,
  }) : _injected = prefs;

  final SharedPreferences? _injected;
  final String? filesDir;
  final Future<void> Function(String filesDir)? cacheCleaner;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读。没有存过（首次安装）时返回 `ObservationSettings` 的编译期默认值。
  Future<ObservationSettings> read() async {
    final SharedPreferences p = await _prefs;
    final String? raw = p.getString(kObservationSettingsKey);
    if (raw == null) return const ObservationSettings();
    // **解析失败退回默认而不是抛**：设置读失败不该让 App 起不来
    // （与 §8.4.4「任一层装填失败只降级该层，不阻塞会话」同一条纪律）。
    return decode(raw) ?? const ObservationSettings();
  }

  /// 写。整份序列化，不做增量——字段少，整写不会有「一半新一半旧」的中间态。
  Future<void> write(ObservationSettings settings) async {
    final SharedPreferences p = await _prefs;
    final String? raw = p.getString(kObservationSettingsKey);
    final ObservationSettings previous = raw == null
        ? const ObservationSettings()
        : (decode(raw) ?? const ObservationSettings());
    await p.setString(kObservationSettingsKey, encode(settings));
    if (previous.enabled && !settings.enabled) {
      await purgeCaches();
    }
  }

  /// 关闭观察授权并清掉本机观察缓存与派生缩略图。
  Future<void> disableAndPurge({ObservationSettings? base}) async {
    final ObservationSettings current = base ?? await read();
    final ObservationSettings disabled = ObservationSettings(
      enabled: false,
      period: current.period,
      excludedPackages: current.excludedPackages,
      excludedWindows: current.excludedWindows,
      hashingThreshold: current.hashingThreshold,
      deviationThresholdMinutes: current.deviationThresholdMinutes,
    ).normalized();
    final SharedPreferences p = await _prefs;
    await p.setString(kObservationSettingsKey, encode(disabled));
    await purgeCaches();
  }

  /// 清空内存暂存段、观察库各表、图像 blob 与缩略派生缓存。
  Future<void> purgeCaches({String? filesDir}) async {
    try {
      ObservationSegmentInbox.instance.clear();
    } catch (_) {
      // 内存队列清理失败不影响落盘清理。
    }
    final String dir = (filesDir ?? this.filesDir ?? await _defaultFilesDir())
        .trim();
    if (dir.isEmpty) return;
    final Future<void> Function(String filesDir)? cleaner = cacheCleaner;
    if (cleaner != null) {
      try {
        await cleaner(dir);
      } catch (_) {
        // 注入的清理器失败不阻断默认清理。
      }
    }
    await _purgeObsStorage(dir);
  }

  Future<String> _defaultFilesDir() async {
    try {
      return (await getApplicationSupportDirectory().timeout(
        const Duration(milliseconds: 100),
      )).path;
    } catch (_) {
      return '';
    }
  }

  Future<void> _purgeObsStorage(String filesDir) async {
    final File dbFile = dbFileFor(filesDir, PartnerDb.obs);
    if (!await dbFile.exists()) return;
    ObsStore? store;
    try {
      store = openObsStore(filesDir: filesDir);
      await store.clearAll();
    } catch (_) {
      // 打不开观察库时静默降级，不阻断关闭开关。
    } finally {
      try {
        await store?.database.close();
      } catch (_) {}
    }
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kObservationSettingsKey);
  }

  /// 序列化成 JSON 文本。字段名与 `ObservationSettings.toJson()` 逐字对齐
  /// （由单测钉住，两处漂移会红）。
  static String encode(ObservationSettings s) => jsonEncode(s.toJson());

  /// 反序列化。**整体不可解析返回 `null`**（调用方退回默认）；
  /// 整体可解析时逐字段校验，坏字段单独退默认。
  static ObservationSettings? decode(String raw) {
    Object? root;
    try {
      root = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (root is! Map) return null;

    const ObservationSettings d = ObservationSettings();

    // enabled：非 bool 退默认（不把 "true" 字符串猜成 true——
    // 猜错的方向是「用户以为关了其实开着」，比退回默认更坏）。
    final Object? e = root['enabled'];
    final bool enabled = e is bool ? e : d.enabled;

    // periodSeconds：非数字退默认；数字交给 normalized() 夹到 1–60 秒。
    Duration period = d.period;
    final Object? ps = root['periodSeconds'];
    if (ps is num && ps.isFinite) {
      period = Duration(seconds: ps.round());
    }

    // excludedPackages：只收非空字符串，其余元素丢弃（不因一个坏元素丢整表）。
    Set<String> pkgs = d.excludedPackages;
    final Object? p = root['excludedPackages'];
    if (p is List) {
      pkgs = <String>{
        for (final Object? x in p)
          if (x is String && x.isNotEmpty) x,
      };
    }

    // excludedWindows：逐个校验形态，非法的单条丢弃。
    List<ExcludedTimeWindow> wins = d.excludedWindows;
    final Object? w = root['excludedWindows'];
    if (w is List) {
      final List<ExcludedTimeWindow> parsed = <ExcludedTimeWindow>[];
      for (final Object? x in w) {
        if (x is! Map) continue;
        final Object? s = x['start'];
        final Object? t = x['end'];
        if (s is! num || t is! num) continue;
        final ExcludedTimeWindow win = ExcludedTimeWindow(
          startMinutesOfDay: s.round(),
          endMinutesOfDay: t.round(),
        );
        // 形态非法的窗口直接丢：留着会让排除判定行为不可预测。
        if (win.isValid) parsed.add(win);
      }
      wins = parsed;
    }

    // hashingThreshold：非正数退默认（0 会让「每帧都判同」）。
    int threshold = d.hashingThreshold;
    final Object? h = root['hashingThreshold'];
    if (h is num && h.isFinite && h.round() > 0) threshold = h.round();

    // deviationThresholdMinutes：非数字/越界交给 normalized() 夹到 3–30 分钟。
    int deviationMinutes = d.deviationThresholdMinutes;
    final Object? dm = root['deviationThresholdMinutes'];
    if (dm is num && dm.isFinite) deviationMinutes = dm.round();

    return ObservationSettings(
      enabled: enabled,
      period: period,
      excludedPackages: pkgs,
      excludedWindows: wins,
      hashingThreshold: threshold,
      deviationThresholdMinutes: deviationMinutes,
    ).normalized();
  }
}
