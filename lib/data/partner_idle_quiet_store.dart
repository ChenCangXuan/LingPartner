/// 「安静模式」的用户开关落盘（批 IDLE-IMPL 第 6 步；设计见
/// `docs/reports/2026-11-23-待机动画节奏机制设计.md`「设置页开关」一节）。
///
/// ## 为什么必须有这个文件
///
/// 待机动画的停顿时长原本只有一份写死的默认节奏，用户觉得「她动得太勤、看着
/// 心慌」时**没有任何入口**，只能改代码重新打包。「安静模式」是用户可改的壳侧
/// 偏好，开关状态必须跨冷启保留，所以需要一处真正打盘的存储。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 与 `partner_silence_limit_store.dart`、`observation_settings_store.dart`、
/// `concurrency_settings_store.dart` 同一条理由：这是**壳侧用户配置**，一个布尔，
/// 不是伙伴域的业务事实。为它加一张表会把「一个开关」变成 schema 迁移负担
/// （`05` §5.9.1 的 schemaVersion 纪律），不划算。
///
/// ## 为什么读不到返回 null，而不是返回 false
///
/// 默认值口径**只能有一处**：开关的默认（关）由 UI 与消费侧共同遵循的那一处
/// 语义决定，存储层再编一个 `false`，两处就会漂移——现象是「页面上开着、实际
/// 按关跑」或反过来，最难看的那种错位。所以这里的 `null` 只说一件事：**盘上
/// 没有可用的值**，用哪个默认由上层决定。盘上是别的类型（手改坏的偏好文件）
/// 同理：不猜，直接当没读过。
///
/// ## 为什么每次读都打盘、不做缓存
///
/// `02` §2.10.1「改配置后无需重启即生效」。SharedPreferences 首次加载后在插件层
/// 已是内存命中，再包一层只会让失效时机变得不可预测；设置页只在进入时读一次，
/// 消费侧按需读，代价可以忽略。
///
/// ## 倍率与上限常量不在本文件
///
/// 「开启后停顿时长 ×2.0、上限 20 秒」这两个数是**节奏算法**的参数，由 present
/// 层持有：`lib/present/idle_rhythm.dart::IdleRhythmConfig.quietMultiplier` 与
/// `::IdleRhythmConfig.absoluteMaxMs`（`lib/data/**` 不得 import
/// `lib/present/**`，`scripts/check_layering.py`）。本文件**只负责读写这一个
/// 布尔**，不重复定义倍率与上限，避免同一口径两处各写一份后分叉。
///
/// ## 键名不进 `AppConfigKeys`
///
/// `lib/worker/phone/app_config_tools.dart` 的 `AppConfigKeys` 是**模型可自调的
/// 工具键表**。安静模式是用户的观感偏好，模型不该替用户拨它，所以键只落在本文件。
library;

import 'package:shared_preferences/shared_preferences.dart';

/// 安静模式的偏好键（**唯一取值处**：读写都用它）。
const String kPartnerIdleQuietKey = 'partner.idleQuietMode';

/// 用户是否开启安静模式。读写都只碰 [kPartnerIdleQuietKey]。
///
/// 两种构造方式：
/// - `PartnerIdleQuietStore()`：生产用，惰性取 `SharedPreferences`
/// - `PartnerIdleQuietStore(prefs: p)`：测试注入
class PartnerIdleQuietStore {
  PartnerIdleQuietStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读开关。
  ///
  /// 返回 `null` 表示**盘上没有一个能用的值**（没设过 / 不是布尔）。默认值请由
  /// 调用方给（见文件头「为什么读不到返回 null」）。
  Future<bool?> read() async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(kPartnerIdleQuietKey)) return null;
    final Object? raw = p.get(kPartnerIdleQuietKey);
    // 只认布尔（也认字符串形态的 true/false：偏好文件可能被别的工具写过）。
    if (raw is bool) return raw;
    if (raw is String) {
      final String text = raw.trim().toLowerCase();
      if (text == 'true') return true;
      if (text == 'false') return false;
    }
    return null;
  }

  /// 写开关。返回 `true` 表示确实写进了盘。
  Future<bool> write(bool value) async {
    final SharedPreferences p = await _prefs;
    return p.setBool(kPartnerIdleQuietKey, value);
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kPartnerIdleQuietKey);
  }
}
