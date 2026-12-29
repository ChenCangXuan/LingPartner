/// 巩固与对话抽取水位的持久化存储实现（`03` §3.9.2 / `04` §4.7.10）。
///
/// 使用 `SharedPreferences` 替代进程内存实现，确保进程被系统回收或重启后
/// 水位线不归零，不漏抽也不重复抽取。
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../router/watermark.dart';

/// 基于 `SharedPreferences` 的持久化 [WatermarkKv]。
class SharedPrefsWatermarkKv implements WatermarkKv {
  SharedPrefsWatermarkKv({
    Future<SharedPreferences> Function()? prefsLoader,
    Map<String, String>? initialCache,
  }) : _prefsLoader = prefsLoader ?? _defaultPrefsLoader,
       _cache = <String, String>{...?initialCache};

  final Future<SharedPreferences> Function() _prefsLoader;
  final Map<String, String> _cache;

  static Future<SharedPreferences> _defaultPrefsLoader() async {
    return SharedPreferencesCache.instance ??
        await SharedPreferences.getInstance();
  }

  @override
  Future<String?> read(String key) async {
    try {
      final SharedPreferences prefs = await _prefsLoader();
      final String? value = prefs.getString(key);
      if (value != null) _cache[key] = value;
      return value;
    } catch (_) {
      if (_cache.containsKey(key)) return _cache[key];
      rethrow;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    _cache[key] = value;
    final SharedPreferences prefs = await _prefsLoader();
    await prefs.setString(key, value);
  }
}
