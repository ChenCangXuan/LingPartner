/// v1.2 两个进度节奏偏好的写入磁盘（契约 `02` §2.5.2 的进度唤醒；任务书 V1.2-W6 §4.5）。
///
/// ## 为什么必须有这个文件
///
/// `progressSyncIntervalMinutes` 是「完成项推进」这条唤醒的节流窗：太小会刷屏，
/// 太大会让用户以为 Worker 停了。它必须是用户可热改的壳侧配置，不能写死在
/// `ReportWakePolicy` 里。`progressNudgeMinutes` 是宿主侧「轻推一下」的档位，
/// 本波只建读写口（生产者是宿主，消费界面在 V1.2-W4）。
///
/// ## 为什么用 SharedPreferences 而不是新表
///
/// 与 `partner_control_prefs_store.dart`、`partner_silence_limit_store.dart` 同一条
/// 理由：这是壳侧用户配置，不是伙伴域的业务事实。为两个整数加一张表会把它们变成
/// schema 迁移负担（`05` §5.9.1 的 schemaVersion 纪律），不划算。
///
/// ## 为什么旧档位在读的时候归一
///
/// 进度提醒撤掉了二十分钟档，并把默认值改成七分钟。老盘上的二十分钟按十五分钟
/// 读，其它非法值按七分钟读；都不回写盘。节流窗那一键仍保持原来的口径：没设过
/// 或非法值返回 null，由消费方给默认值。
///
/// ## 待补发脏标记
///
/// 轻推档位的真值在电脑端（宿主插件的设置段），手机这份盘只是壳侧副本。改档位时
/// 没有可用连接就只能先记一个「待补发」标记，等重连窗口把它补发出去；标记的值是
/// 待下发的分钟数，不是「有没有改过」的布尔——补发要按那次真改的档位发。
///
/// ## 为什么不实现 ChangeNotifier
///
/// 这些键的消费方一拍各读一次（回收器每轮读一次、设置页每次进页读一次），没有
/// 广播需求；而 `lib/data/**` 的其余存储类也都不带通知能力。
///
/// ## 允许档位常量的同源纪律
///
/// `lib/data/**` 不得 import `lib/present/**`（`scripts/check_layering.py`），所以允许档位与
/// 默认值写在这里，消费方一律从这里取，不许在自己文件里再抄一遍数字。
library;

import 'package:shared_preferences/shared_preferences.dart';

/// 宿主侧「进度轻推」的档位键（分钟）。
const String kPartnerProgressNudgeMinutesKey = 'partner.progressNudgeMinutes';

/// 待补发的轻推档位键（分钟）。值为还没送到电脑端的那个档位。
const String kPartnerProgressNudgePendingKey = 'partner.progressNudgePending';

/// 完成项推进的唤醒节流窗键（分钟）。
const String kPartnerProgressSyncIntervalMinutesKey =
    'partner.progressSyncIntervalMinutes';

/// 进度提醒档位允许档位（分钟）：关闭 / 3 / 5 / 7 / 10 / 15 / 30。
const List<int> kPartnerProgressNudgeChoices = <int>[0, 3, 5, 7, 10, 15, 30];

/// 进度提醒档位默认值（分钟）。消费方拿到的非 null 值直接作为现读值。
const int kPartnerProgressNudgeDefaultMinutes = 7;

/// 节流窗档位允许档位（分钟）。
const List<int> kPartnerProgressSyncIntervalChoices = <int>[5, 10, 15, 30];

/// 节流窗默认值（分钟）。同上，只供消费方引用。
const int kPartnerProgressSyncIntervalDefaultMinutes = 10;

/// v1.2 进度节奏偏好与待补发脏标记的读写口。
///
/// 两种构造方式：
/// - `PartnerProgressCadenceStore()`：生产用，惰性取 `SharedPreferences`
/// - `PartnerProgressCadenceStore(prefs: p)`：测试注入
class PartnerProgressCadenceStore {
  PartnerProgressCadenceStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;
  static final Expando<bool> _needsReload = Expando<bool>();

  Future<SharedPreferences> get _prefs async {
    final SharedPreferences prefs =
        _injected ?? await SharedPreferences.getInstance();
    if (_needsReload[prefs] == true) {
      await prefs.reload();
      _needsReload[prefs] = false;
    }
    return prefs;
  }

  Future<bool> _persist(Future<bool> Function(SharedPreferences) write) async {
    final SharedPreferences prefs = await _prefs;
    try {
      if (await write(prefs)) return true;
    } on Object {
      // 仍要先恢复旧实际值；SharedPreferences 在平台写失败前已改缓存。
    }
    _needsReload[prefs] = true;
    try {
      await prefs.reload();
      _needsReload[prefs] = false;
    } on Object {
      // 不提供无法验证的旧缓存；下次读写尝试重新加载。
    }
    return false;
  }

  /// 读进度提醒档位（分钟）。旧值 20 归一为 15，其它非法值归一为默认值，不写盘。
  Future<int?> readProgressNudgeMinutes() async {
    final int? value = await _readInt(kPartnerProgressNudgeMinutesKey);
    if (value == null) return null;
    if (kPartnerProgressNudgeChoices.contains(value)) return value;
    return value == 20 ? 15 : kPartnerProgressNudgeDefaultMinutes;
  }

  /// 写轻推档位。不在允许档位内返回 false 且**不写盘**（盘上旧值保持不变）。
  Future<bool> writeProgressNudgeMinutes(int minutes) async {
    if (!kPartnerProgressNudgeChoices.contains(minutes)) return false;
    return _persist((p) => p.setInt(kPartnerProgressNudgeMinutesKey, minutes));
  }

  /// 读节流窗档位（分钟）。返回 null 的语义同上。
  Future<int?> readProgressSyncIntervalMinutes() async {
    final int? value = await _readInt(kPartnerProgressSyncIntervalMinutesKey);
    if (value == null) return null;
    return kPartnerProgressSyncIntervalChoices.contains(value) ? value : null;
  }

  /// 写节流窗档位。不在允许档位内返回 false 且不写盘。
  Future<bool> writeProgressSyncIntervalMinutes(int minutes) async {
    if (!kPartnerProgressSyncIntervalChoices.contains(minutes)) return false;
    return _persist(
      (p) => p.setInt(kPartnerProgressSyncIntervalMinutesKey, minutes),
    );
  }

  /// 读待补发的轻推档位（分钟）。没有待补发返回 null。
  ///
  /// 非法值也返回 null，**不套用 [readProgressNudgeMinutes] 的归一**：盘上的脏值
  /// 不该被当成一个档位下发到电脑端，宁可当作没有待补发，由下次真改档位重新标脏。
  Future<int?> readPendingProgressNudgeMinutes() async {
    final int? value = await _readInt(kPartnerProgressNudgePendingKey);
    if (value == null) return null;
    return kPartnerProgressNudgeChoices.contains(value) ? value : null;
  }

  /// 记一个待补发的轻推档位（电脑端没连上或下发失败时标脏）。返回是否写盘成功。
  Future<bool> markProgressNudgePending(int minutes) async {
    return _persist((p) => p.setInt(kPartnerProgressNudgePendingKey, minutes));
  }

  /// 抹掉待补发标记（补发送成功之后调）。
  Future<bool> clearProgressNudgePending() =>
      _persist((p) => p.remove(kPartnerProgressNudgePendingKey));

  /// 清空三项（测试与「恢复默认」用）。
  ///
  /// 待补发标记必须一起抹：留着它，用户点过「恢复默认」之后下一次重连还会把
  /// 一个旧档位悄悄发到电脑端去。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kPartnerProgressNudgeMinutesKey);
    await p.remove(kPartnerProgressSyncIntervalMinutesKey);
    await p.remove(kPartnerProgressNudgePendingKey);
  }

  /// 逐字段容错读整数：只认 int 与可解析的字符串形态（偏好文件可能被别的工具写过）。
  Future<int?> _readInt(String key) async {
    final SharedPreferences p = await _prefs;
    if (!p.containsKey(key)) return null;
    final Object? raw = p.get(key);
    return raw is int ? raw : (raw is String ? int.tryParse(raw.trim()) : null);
  }
}
