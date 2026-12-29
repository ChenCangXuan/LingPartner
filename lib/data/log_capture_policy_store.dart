/// 仅保存明确选择的本机调试档位，未设置或无法读取时使用当前构建的默认值。
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/logging/capture_policy.dart';

/// 日志捕获档位的偏好键（**唯一取值处**：读写都用它）。
const String kLogCapturePolicyKey = 'log.capturePolicy';

/// 日志捕获档位的偏好读写器。
class LogCapturePolicyStore {
  LogCapturePolicyStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读档位。没存过 / 值非法 / 任何异常都使用版本默认值，**永不抛**。
  Future<AppLogCapturePolicy> read() async {
    try {
      final SharedPreferences p = await _prefs;
      final String? raw = p.getString(kLogCapturePolicyKey);
      if (raw == null) return AppLogCapturePolicyState.defaultPolicy;
      return decode(raw) ?? AppLogCapturePolicyState.defaultPolicy;
    } catch (_) {
      return AppLogCapturePolicyState.defaultPolicy;
    }
  }

  /// 写档位。整值覆盖，不做增量。
  Future<void> write(AppLogCapturePolicy policy) async {
    final SharedPreferences p = await _prefs;
    await p.setString(kLogCapturePolicyKey, encode(policy));
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kLogCapturePolicyKey);
  }

  /// 序列化：直接用枚举名（`full` / `content` / `sensitive`）。
  static String encode(AppLogCapturePolicy policy) => policy.name;

  /// 反序列化：只认三值闭集；大小写不敏感，其余一律返回 null（调用方使用版本默认值）。
  static AppLogCapturePolicy? decode(String raw) {
    final String value = raw.trim().toLowerCase();
    for (final AppLogCapturePolicy policy in AppLogCapturePolicy.values) {
      if (policy.name == value) return policy;
    }
    return null;
  }
}
