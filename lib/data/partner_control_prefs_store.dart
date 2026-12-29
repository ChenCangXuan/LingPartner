/// 审批提问防抖偏好（`partner.hostAskDebounceSeconds`）的读写。
///
/// 决定「人自己开着的会话，审批提问在收件箱里晚多久出现」。
/// 每次读直接读 SharedPreferences，不做内存持久缓存；允许档位与默认值在此统一声明。
library;

import 'package:shared_preferences/shared_preferences.dart';

/// 审批提问的防抖档位键（秒）。
const String kPartnerHostAskDebounceSecondsKey = 'partner.hostAskDebounceSeconds';

/// 审批提醒档位允许档位（秒）：1 / 3 / 5 / 10 分钟。
const List<int> kPartnerHostAskDebounceChoices = <int>[60, 180, 300, 600];

/// 审批提醒档位默认值（秒）。消费方拿到的非 null 值直接作为现读值。
const int kPartnerHostAskDebounceDefaultSeconds = 60;

/// 审批防抖偏好的读写口。
///
/// 两种构造方式：
/// - `PartnerControlPrefsStore()`：生产用，惰性取 `SharedPreferences`
/// - `PartnerControlPrefsStore(prefs: p)`：测试注入
class PartnerControlPrefsStore {
  PartnerControlPrefsStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读审批提醒档位（秒）。旧档位与非法值读时归一为默认值，不写盘。
  Future<int?> readHostAskDebounceSeconds() async {
    final int? value = await _readInt(kPartnerHostAskDebounceSecondsKey);
    if (value == null) return null;
    return kPartnerHostAskDebounceChoices.contains(value)
        ? value
        : kPartnerHostAskDebounceDefaultSeconds;
  }

  /// 写防抖档位。不在允许档位内返回 false 且**不写盘**（盘上旧值保持不变）。
  Future<bool> writeHostAskDebounceSeconds(int seconds) async {
    if (!kPartnerHostAskDebounceChoices.contains(seconds)) return false;
    final SharedPreferences p = await _prefs;
    return p.setInt(kPartnerHostAskDebounceSecondsKey, seconds);
  }

  /// 清空偏好（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kPartnerHostAskDebounceSecondsKey);
  }

  /// 逐字段容错读整数：只认 int 与可解析的字符串形态（偏好文件可能被别的工具写过）。
  Future<int?> _readInt(String key) async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(key)) return null;
    final Object? raw = p.get(key);
    return raw is int ? raw : (raw is String ? int.tryParse(raw.trim()) : null);
  }
}
