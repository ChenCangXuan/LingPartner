/// 「沉默上限」的用户配置落盘（D66；契约 `02` §2.12.4「沉默上限的用户入口」）。
///
/// ## 为什么必须有这个文件
///
/// 修前沉默上限只有一个来源：`lib/main.dart` 里 `SpeakDeadlineWatch.ensureStarted`
/// 传的那个 15 分钟常量（外加 `--dart-define=PARTNER_SILENCE_SECONDS` 的构建期覆盖）。
/// 用户觉得「她半天不理我」或「她太吵」时**没有任何入口**——要么改代码重新打包，
/// 要么忍着。契约 `02` §2.12.4 明确要求这一项是**用户可改的壳侧配置**。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 与 `observation_settings_store.dart`、`concurrency_settings_store.dart` 同一条理由：
/// 「多久没说话算该开口」是**壳侧用户配置**，不是伙伴域的业务事实。为它加一张表
/// 会把「一个整数」变成 schema 迁移负担（`05` §5.9.1 的 schemaVersion 纪律），
/// 不划算。
///
/// ## 为什么读不到返回 null，而不是返回 15
///
/// 默认值口径**只能有一处**：`SpeakDeadlineWatch.kDefaultSilenceLimit`。存储层
/// 再编一个 15，两处就会漂移（改了一处忘了另一处，现象是「设置页显示 15、实际按
/// 20 叫」这种最难查的错位）。所以这里的 `null` 只说一件事：**盘上没有可用的值**，
/// 用哪个默认由上层决定。越界值同理：不夹到 5 或 60，直接当没读过——把一个
/// 用户明显写错的数悄悄改成边界值，比拒绝它更让人困惑。
///
/// ## 为什么每次读都打盘、不做缓存
///
/// `02` §2.10.1「改配置后无需重启即生效」。SharedPreferences 首次加载后在插件层
/// 已是内存命中，再包一层只会让失效时机变得不可预测；而看门狗是每 30 秒一拍，
/// 每拍读一次的代价可以忽略。
///
/// ## 区间常量的同源纪律
///
/// `lib/data/**` 不得 import `lib/present/**`（`check_layering.py`），所以这里按分钟
/// 写死 [kPartnerSilenceLimitMinMinutes] / [kPartnerSilenceLimitMaxMinutes]，**与
/// `SpeakDeadlineWatch` 的 `kMinSilenceLimit` / `kMaxSilenceLimit` 同源**：
/// 改一处必须同步另一处，由 `test/data/partner_silence_limit_store_test.dart`
/// 断言两处相等（漂移会红）。
library;

import 'package:shared_preferences/shared_preferences.dart';

/// 沉默上限的偏好键（**唯一取值处**：读写都用它）。
const String kPartnerSilenceLimitKey = 'partner.silenceLimitMinutes';

/// 允许区间下界（分钟）。与 `kMinSilenceLimit` 同源，见文件头「区间常量的同源纪律」。
const int kPartnerSilenceLimitMinMinutes = 5;

/// 允许区间上界（分钟）。与 `kMaxSilenceLimit` 同源，见文件头「区间常量的同源纪律」。
const int kPartnerSilenceLimitMaxMinutes = 60;

/// 用户设置的沉默上限（分钟）。读写都只碰 [kPartnerSilenceLimitKey]。
///
/// 两种构造方式：
/// - `PartnerSilenceLimitStore()`：生产用，惰性取 `SharedPreferences`
/// - `PartnerSilenceLimitStore(prefs: p)`：测试注入
class PartnerSilenceLimitStore {
  PartnerSilenceLimitStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读用户设的分钟数。
  ///
  /// 返回 `null` 表示**盘上没有一个能用的值**（没设过 / 不是整数 / 越界）。
  /// 默认值请由调用方给（见文件头「为什么读不到返回 null」）。
  Future<int?> readMinutes() async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(kPartnerSilenceLimitKey)) return null;
    final Object? raw = p.get(kPartnerSilenceLimitKey);
    // 只认整数（也认字符串形态的整数：偏好文件可能被别的工具写过）。
    final int? value = raw is int
        ? raw
        : (raw is String ? int.tryParse(raw.trim()) : null);
    if (value == null) return null;
    if (value < kPartnerSilenceLimitMinMinutes ||
        value > kPartnerSilenceLimitMaxMinutes) {
      return null;
    }
    return value;
  }

  /// 写用户设的分钟数。
  ///
  /// 越界返回 `false` 且**不写盘**：设置页据此显示拒绝文案，盘上的旧值保持不变
  /// （拒写不该顺手把用户上一版好配置抹掉）。
  Future<bool> writeMinutes(int minutes) async {
    if (minutes < kPartnerSilenceLimitMinMinutes ||
        minutes > kPartnerSilenceLimitMaxMinutes) {
      return false;
    }
    final SharedPreferences p = await _prefs;
    return p.setInt(kPartnerSilenceLimitKey, minutes);
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kPartnerSilenceLimitKey);
  }
}
