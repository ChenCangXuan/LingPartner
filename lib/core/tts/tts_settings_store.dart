/// 朗读设置的落盘实现（计划 §八，契约 `08` §8.20）。
///
/// 形态照 `lib/data/observation_settings_store.dart`：注入 `SharedPreferences`、
/// 每次读都打盘不缓存、整体解析失败退回默认、坏字段单独退默认。
///
/// ## 为什么不用全局 ValueNotifier
///
/// 朗读设置的唯一读者是 `TtsReadAloudController`，它自己持有
/// `ValueNotifier<TtsSettings>` 并显式订阅。再叠一层全局 notifier 会让
/// 「谁改了设置」出现两个真源，且带进「启动即装载」的副作用。
///
/// ## 为什么是单一 JSON 键
///
/// 字段少且总是一起改（开关、档位、音色、语速）。整份写不会有「一半新
/// 一半旧」的中间态；分成七个键则要处理「三个键写成功、四个失败」。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'tts_models.dart';

/// 远控播报档位。
enum TtsRemoteBroadcastMode {
  /// 只播轮末结论与卡点（默认，契约 §8.20.2）。
  conclusionOnly('conclusionOnly'),

  /// 额外播报阶段进展摘要。
  progressAndConclusion('progressAndConclusion');

  const TtsRemoteBroadcastMode(this.wire);

  final String wire;

  static TtsRemoteBroadcastMode fromWire(String? wire) {
    for (final TtsRemoteBroadcastMode mode in values) {
      if (mode.wire == wire) return mode;
    }
    return TtsRemoteBroadcastMode.conclusionOnly;
  }
}

/// 朗读设置值对象（不可变）。
@immutable
class TtsSettings {
  const TtsSettings({
    this.enabled = false,
    this.enginePreference = TtsEnginePreference.preferCloud,
    this.defaultVoice = defaultVoiceId,
    this.rate = 1.0,
    this.remoteMode = TtsRemoteBroadcastMode.conclusionOnly,
    this.headphoneOnlyAuto = false,
    this.pauseWhileTyping = true,
    this.activeVoicePackId,
  });

  /// 云端预置音色 id 的默认值（与 MiMo 的 `mimo_default` 对齐）。
  static const String defaultVoiceId = 'mimo_default';

  /// 语速下限与上限：再低听不清，再高听不动。
  static const double minRate = 0.8;
  static const double maxRate = 1.5;

  /// 朗读总开关（默认关：第一次装完不该自己出声）。
  final bool enabled;

  /// 引擎档位偏好。
  final TtsEnginePreference enginePreference;

  /// 默认音色 id。
  final String defaultVoice;

  /// 语速倍率（[minRate]–[maxRate]）。
  final double rate;

  /// 远控播报档位。
  final TtsRemoteBroadcastMode remoteMode;

  /// 仅连耳机时自动朗读。
  final bool headphoneOnlyAuto;

  /// 输入时暂停自动朗读（契约 `08` §8.20.2，默认开）。
  ///
  /// 只管**自动**播：手动点播、音色试听、云端朗读测试一律不受它约束，
  /// 否则「点了没响」会被当成功能坏了。
  final bool pauseWhileTyping;

  /// 当前启用的离线语音包 id；`null` 表示未下载或未启用。
  final String? activeVoicePackId;

  TtsSettings copyWith({
    bool? enabled,
    TtsEnginePreference? enginePreference,
    String? defaultVoice,
    double? rate,
    TtsRemoteBroadcastMode? remoteMode,
    bool? headphoneOnlyAuto,
    bool? pauseWhileTyping,
    String? activeVoicePackId,
    bool clearActiveVoicePackId = false,
  }) => TtsSettings(
    enabled: enabled ?? this.enabled,
    enginePreference: enginePreference ?? this.enginePreference,
    defaultVoice: defaultVoice ?? this.defaultVoice,
    rate: rate ?? this.rate,
    remoteMode: remoteMode ?? this.remoteMode,
    headphoneOnlyAuto: headphoneOnlyAuto ?? this.headphoneOnlyAuto,
    pauseWhileTyping: pauseWhileTyping ?? this.pauseWhileTyping,
    activeVoicePackId: clearActiveVoicePackId
        ? null
        : (activeVoicePackId ?? this.activeVoicePackId),
  );

  /// 逐字段序列化。字段名与 [TtsSettingsStore.decode] 逐字对齐（由单测钉住）。
  Map<String, Object?> toJson() => <String, Object?>{
    'enabled': enabled,
    'enginePreference': enginePreference.wire,
    'defaultVoice': defaultVoice,
    'rate': rate,
    'remoteMode': remoteMode.wire,
    'headphoneOnlyAuto': headphoneOnlyAuto,
    'pauseWhileTyping': pauseWhileTyping,
    'activeVoicePackId': activeVoicePackId,
  };

  /// 从已解析的 Map 逐字段容错还原；坏字段退默认，好字段保留。
  static TtsSettings? decode(Map<Object?, Object?> raw) {
    const TtsSettings d = TtsSettings();

    final Object? e = raw['enabled'];
    final bool enabled = e is bool ? e : d.enabled;

    // 未知档位退默认而不猜：猜错的方向是「用户选了系统语音，结果联网了」。
    final Object? p = raw['enginePreference'];
    final TtsEnginePreference preference =
        TtsEnginePreference.fromWire(p is String ? p : null) ??
        d.enginePreference;

    final Object? v = raw['defaultVoice'];
    final String voice = v is String && v.trim().isNotEmpty
        ? v.trim()
        : d.defaultVoice;

    final Object? r = raw['rate'];
    final double rate = r is num && r.isFinite ? r.toDouble() : d.rate;

    final Object? m = raw['remoteMode'];
    final TtsRemoteBroadcastMode mode = TtsRemoteBroadcastMode.fromWire(m is String ? m : null);

    final Object? h = raw['headphoneOnlyAuto'];
    final bool headphoneOnly = h is bool ? h : d.headphoneOnlyAuto;

    // 老版本没有这个键：缺省按「开」处理（功能默认开），只有显式 false 才关。
    final Object? t = raw['pauseWhileTyping'];
    final bool pauseWhileTyping = t is bool ? t : d.pauseWhileTyping;

    final Object? id = raw['activeVoicePackId'];
    final String? packId = id is String && id.trim().isNotEmpty
        ? id.trim()
        : null;

    return TtsSettings(
      enabled: enabled,
      enginePreference: preference,
      defaultVoice: voice,
      rate: rate,
      remoteMode: mode,
      headphoneOnlyAuto: headphoneOnly,
      pauseWhileTyping: pauseWhileTyping,
      activeVoicePackId: packId,
    ).normalized();
  }

  /// 夹紧越界字段。语速越界不丢整份设置，只夹到边界。
  TtsSettings normalized() {
    final double clamped = rate.isFinite
        ? rate.clamp(minRate, maxRate).toDouble()
        : 1.0;
    return copyWith(
      rate: clamped,
      defaultVoice: defaultVoice.trim().isEmpty
          ? defaultVoiceId
          : defaultVoice.trim(),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TtsSettings &&
          other.enabled == enabled &&
          other.enginePreference == enginePreference &&
          other.defaultVoice == defaultVoice &&
          other.rate == rate &&
          other.remoteMode == remoteMode &&
          other.headphoneOnlyAuto == headphoneOnlyAuto &&
          other.pauseWhileTyping == pauseWhileTyping &&
          other.activeVoicePackId == activeVoicePackId);

  @override
  int get hashCode => Object.hash(
    enabled,
    enginePreference,
    defaultVoice,
    rate,
    remoteMode,
    headphoneOnlyAuto,
    pauseWhileTyping,
    activeVoicePackId,
  );
}

/// 朗读设置的偏好键（**唯一取值处**）。
///
/// 前缀 `tts.` 是约定：原生侧按同名键直读时不会撞上伙伴域的其他键。
const String kTtsSettingsKey = 'tts.settings';

/// 落盘实现。
///
/// - `TtsSettingsStore()`：生产用，惰性取 `SharedPreferences`
/// - `TtsSettingsStore(prefs: p)`：测试注入
class TtsSettingsStore {
  TtsSettingsStore({SharedPreferences? prefs}) : _injected = prefs;

  final SharedPreferences? _injected;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 读。没存过时返回编译期默认值；解析失败同样退回默认，不抛。
  Future<TtsSettings> read() async {
    final SharedPreferences p = await _prefs;
    final String? raw = p.getString(kTtsSettingsKey);
    if (raw == null) return const TtsSettings();
    return decode(raw) ?? const TtsSettings();
  }

  /// 写。整份序列化，不做增量。
  Future<void> write(TtsSettings settings) async {
    final SharedPreferences p = await _prefs;
    await p.setString(kTtsSettingsKey, encode(settings.normalized()));
  }

  /// 清（测试与「恢复默认」用）。
  Future<void> clear() async {
    final SharedPreferences p = await _prefs;
    await p.remove(kTtsSettingsKey);
  }

  /// 序列化成 JSON 文本。
  static String encode(TtsSettings s) => jsonEncode(s.toJson());

  /// 反序列化。**整体不可解析返回 `null`**（调用方退回默认）；
  /// 整体可解析时逐字段校验，坏字段单独退默认。
  static TtsSettings? decode(String raw) {
    Object? root;
    try {
      root = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (root is! Map) return null;
    return TtsSettings.decode(root);
  }
}
