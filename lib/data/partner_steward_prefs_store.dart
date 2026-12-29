/// 管家接管两个开关的本地读写（设置 → 沟通与协同）。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 与 `partner_idle_quiet_store.dart`、`partner_silence_limit_store.dart` 同一条
/// 理由：这是**壳侧用户偏好**（一个布尔 + 一个分钟数），不是伙伴域的业务事实。
/// 为它加表会把「两个开关」变成 schema 迁移负担，不划算。
///
/// ## 为什么读不到返回 null
///
/// 默认值口径只能有一处。这里返回 `null` 只说一件事：**盘上没有可用的值**，
/// 用哪个默认由上层（`lib/app/runtime/steward/steward_settings.dart`）决定。
/// 存储层再编一个默认，两处就会漂移成「页面上开着、实际按关跑」。
///
/// ## 键名不进 `AppConfigKeys`
///
/// 那是模型可自调的键表。这两个开关是用户的观感偏好，模型不该替用户拨。
library;

import 'package:shared_preferences/shared_preferences.dart';

/// 「电脑手动任务成果由伙伴汇总汇报」开关键（默认开）。
const String kPartnerStewardSummarizeKey = 'partner.stewardSummarizeHostTasks';

/// 静止等待时长键（分钟，默认 5）。
const String kPartnerStewardSilenceMinutesKey = 'partner.stewardSilenceMinutes';

/// 静止等待时长允许档位（分钟）：1 / 3 / 5 / 10 / 15 / 30。
const List<int> kPartnerStewardSilenceChoices = <int>[1, 3, 5, 10, 15, 30];

/// 静止等待时长默认值（分钟）。
const int kPartnerStewardSilenceDefaultMinutes = 5;

/// 两个开关的读写口。
class PartnerStewardPrefsStore {
  PartnerStewardPrefsStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读汇总开关。盘上没有可用值（没设过 / 不是布尔）时返回 null。
  Future<bool?> readSummarizeHostTasks() async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(kPartnerStewardSummarizeKey)) return null;
    final Object? raw = p.get(kPartnerStewardSummarizeKey);
    if (raw is bool) return raw;
    if (raw is String) {
      final String text = raw.trim().toLowerCase();
      if (text == 'true') return true;
      if (text == 'false') return false;
    }
    return null;
  }

  /// 写汇总开关。返回 true 表示确实写进了盘。
  Future<bool> writeSummarizeHostTasks(bool value) async {
    final SharedPreferences p = await _prefs;
    return p.setBool(kPartnerStewardSummarizeKey, value);
  }

  /// 读静止等待时长（分钟）。不在允许档位内的旧值读时归一为默认值，不写盘。
  Future<int?> readSilenceMinutes() async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(kPartnerStewardSilenceMinutesKey)) return null;
    final Object? raw = p.get(kPartnerStewardSilenceMinutesKey);
    final int? parsed = raw is int
        ? raw
        : (raw is String ? int.tryParse(raw.trim()) : null);
    if (parsed == null) return null;
    return kPartnerStewardSilenceChoices.contains(parsed)
        ? parsed
        : kPartnerStewardSilenceDefaultMinutes;
  }

  /// 写静止等待时长。不在允许档位内返回 false 且**不写盘**。
  Future<bool> writeSilenceMinutes(int minutes) async {
    if (!kPartnerStewardSilenceChoices.contains(minutes)) return false;
    final SharedPreferences p = await _prefs;
    return p.setInt(kPartnerStewardSilenceMinutesKey, minutes);
  }

  /// 清空偏好（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kPartnerStewardSummarizeKey);
    await p.remove(kPartnerStewardSilenceMinutesKey);
  }
}
