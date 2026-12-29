/// 语音朗读的纯数据模型与枚举（波次 C，契约 `08` §8.20）。
///
/// 本文件零 IO、零 Flutter 依赖之外的东西：只放跨层共用的值对象，让
/// 引擎层、选择器、门面与 UI 都对着同一份类型说话。凡是需要读盘、读
/// 通道、读密钥的行为一律不进这里——那会让单测被迫起完整装配。
///
/// 枚举一律带 `wire` 名：持久化与原生通道只用字符串，
/// 增删枚举项时不会因为顺序变化把旧偏好读成另一档。
library;

import 'package:flutter/foundation.dart';

/// 朗读引擎档位（回退链的固定三档，见 `docs/spec/08-界面与在场.md` §8.20.1）。
enum TtsEngineKind {
  cloud('cloud'),
  offline('offline'),
  system('system');

  const TtsEngineKind(this.wire);

  /// 落盘与原生通道使用的稳定字符串。
  final String wire;

  /// 未知或缺失取值返回 `null`（不猜成云端：猜错会把
  /// 「用户选了系统语音」变成一次联网请求）。
  static TtsEngineKind? fromWire(String? wire) {
    for (final TtsEngineKind kind in values) {
      if (kind.wire == wire) return kind;
    }
    return null;
  }
}

/// 用户的引擎档位偏好（三档，见计划 §二.1）。
///
/// 声明放在本文件而不是选择器里：设置存储要用它，选择器又要读设置，
/// 放在选择器会形成两个库互相 import。选择器文件对它做了 `export`，
/// 调用方从 `tts_engine_selector.dart` 一样取得到。
enum TtsEnginePreference {
  /// 优先云端，失败按离线包 → 系统语音回退（默认档）。
  preferCloud('preferCloud'),

  /// 只用离线包；不可用时退系统语音，**不偷偷回云端**。
  forceOffline('forceOffline'),

  /// 只用系统语音。
  forceSystem('forceSystem');

  const TtsEnginePreference(this.wire);

  final String wire;

  /// 未知取值返回 `null`（调用方退默认档，不猜）。
  static TtsEnginePreference? fromWire(String? wire) {
    for (final TtsEnginePreference p in values) {
      if (p.wire == wire) return p;
    }
    return null;
  }
}

/// 单档引擎的可用性。
enum TtsEngineAvailability {
  /// 可立即合成。
  ready,

  /// 物理或配置上不可用（ABI 不支持、未下载离线包、系统无语音）。
  unavailable,

  /// 缺少配置（云端未填密钥）。与 [unavailable] 分开是为了让设置页
  /// 能给出「去填密钥」而不是「这台设备不支持」。
  notConfigured,
}

/// 播放状态。UI 只按这四档渲染喇叭图标，不另建状态。
enum TtsPlaybackState {
  idle,
  preparing,
  playing,
  paused,

  /// 被显式停止（与 [idle] 的区别：停过之后喇叭要先回普通态再允许重播）。
  stopped;

  /// 是否处在「在播」区间（仅 preparing / playing / paused 算在播；idle 与 stopped 均回普通态）。
  ///
  /// UI 判断「喇叭要不要变成停止图标」用它，而不是逐态枚举：
  /// 以后加新态时不必回头改三端页面。
  bool get isActive =>
      this == TtsPlaybackState.preparing ||
      this == TtsPlaybackState.playing ||
      this == TtsPlaybackState.paused;
}

/// 这次朗读是怎么来的。
enum TtsPlayKind {
  /// 自动播（轮末、流式首句）。受「仅连耳机时朗读」开关约束。
  auto('auto'),

  /// 手动点播（长按菜单、顶栏喇叭）。用户已明确按下，不受耳机开关约束。
  manual('manual');

  const TtsPlayKind(this.wire);

  final String wire;
}

/// 这次朗读来自哪一端。三端各有自己的 sourceId 前缀与停播时机。
enum TtsPlayOrigin {
  /// 伙伴完整对话页。
  partner('partner'),

  /// 快聊浮窗（与伙伴页同源，但停播时机不同：浮窗收起即停）。
  quick('quick'),

  /// 远控工作台。
  remote('remote');

  const TtsPlayOrigin(this.wire);

  final String wire;
}

/// 一次朗读请求。
@immutable
class TtsPlayRequest {
  const TtsPlayRequest({
    required this.text,
    required this.sourceId,
    this.sessionId,
    this.kind = TtsPlayKind.manual,
    this.origin = TtsPlayOrigin.partner,
    this.headphoneOnly = false,
    this.engineOverride,
    this.voiceOverride,
    this.allowFallback = true,
    this.presentationPersonaKey,
  });

  /// 待朗读正文（调用前须过 `TtsTextSanitizer`）。
  final String text;

  /// 来源标识，唯一，用于「正在念该条时按钮变停止」的判定。
  ///
  /// 约定前缀：伙伴 `partner:<messageId>`、快聊 `quick:<messageId>`、
  /// 远控 `remote:<sessionId>:<seq>`。
  final String sourceId;

  /// Only trusted partner answer entry points attach this. Voice samples and
  /// remote conclusions do not speak on behalf of the on-screen companion.
  final String? presentationPersonaKey;

  /// 所属会话；切会话停播按它比对。
  final String? sessionId;

  /// 自动播还是手动点播。
  final TtsPlayKind kind;

  /// 来自哪一端。
  final TtsPlayOrigin origin;

  /// 是否属于自动播（自动播才受「仅连耳机时朗读」开关约束）。
  ///
  /// 默认由 [kind] 推导；显式传入时以显式值为准（保留给个别场景）。
  final bool headphoneOnly;

  /// 单次引擎偏好覆盖（默认 `null` 走用户持久化设置；用于离线语音包试听强制走离线档）。
  final TtsEnginePreference? engineOverride;

  /// 单次音色覆盖（默认 `null` 走用户持久化设置；用于音色试听不改写默认音色）。
  final String? voiceOverride;

  /// 首档引擎失败时是否允许自动回退到下一档（默认 `true`；云端音色试听传 `false`，
  /// 避免云端失败时悄悄用系统语音冒充云端音色）。
  final bool allowFallback;

  /// 是否自动播。显式 `headphoneOnly` 优先，否则看 [kind]。
  bool get isAuto => headphoneOnly || kind == TtsPlayKind.auto;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TtsPlayRequest &&
          other.text == text &&
          other.sourceId == sourceId &&
          other.sessionId == sessionId &&
          other.kind == kind &&
          other.origin == origin &&
          other.headphoneOnly == headphoneOnly &&
          other.engineOverride == engineOverride &&
          other.voiceOverride == voiceOverride &&
          other.allowFallback == allowFallback);

  @override
  int get hashCode => Object.hash(
    text,
    sourceId,
    sessionId,
    kind,
    origin,
    headphoneOnly,
    engineOverride,
    voiceOverride,
    allowFallback,
  );
}

/// 引擎自述状态。`eventCode` 只放事件码常量，不放人话与异常文本。
@immutable
class TtsEngineStatus {
  const TtsEngineStatus({
    required this.kind,
    required this.availability,
    this.eventCode,
  });

  const TtsEngineStatus.ready(this.kind)
    : availability = TtsEngineAvailability.ready,
      eventCode = null;

  const TtsEngineStatus.unavailable(this.kind, {this.eventCode})
    : availability = TtsEngineAvailability.unavailable;

  const TtsEngineStatus.notConfigured(this.kind, {this.eventCode})
    : availability = TtsEngineAvailability.notConfigured;

  final TtsEngineKind kind;
  final TtsEngineAvailability availability;
  final String? eventCode;

  bool get isReady => availability == TtsEngineAvailability.ready;
}

/// 原生 `engineProbe` 的返回值（方法表见计划 §九.1 与原生冻结表）。
@immutable
class TtsEngineProbe {
  const TtsEngineProbe({
    this.cloud = false,
    this.offline = false,
    this.system = false,
    this.headphones = false,
    this.offlineReason,
  });

  /// 云端可用（密钥已配置且网络可达）。原生只报「有密钥」，不代表首包会成功。
  final bool cloud;

  /// 离线包可用（ABI 支持 + 原生库已加载 + 权重已安装）。
  final bool offline;

  /// 系统 TTS 可用。
  final bool system;

  /// 当前是否接着耳机（有线或蓝牙 SCO）。
  final bool headphones;

  /// 离线不可用的原因码（如 `abiUnsupported`、`packMissing`）。
  final String? offlineReason;

  /// 解析原生回包。缺字段一律按不可用处理——**不假装可用**。
  static TtsEngineProbe fromMap(Object? raw) {
    if (raw is! Map) return const TtsEngineProbe();
    bool flag(String key) => raw[key] == true;
    final Object? reason = raw['offlineReason'];
    return TtsEngineProbe(
      cloud: flag('cloud'),
      offline: flag('offline'),
      system: flag('system'),
      headphones: flag('headphones'),
      offlineReason: reason is String && reason.isNotEmpty ? reason : null,
    );
  }

  TtsEngineProbe copyWith({
    bool? cloud,
    bool? offline,
    bool? system,
    bool? headphones,
    String? offlineReason,
  }) => TtsEngineProbe(
    cloud: cloud ?? this.cloud,
    offline: offline ?? this.offline,
    system: system ?? this.system,
    headphones: headphones ?? this.headphones,
    offlineReason: offlineReason ?? this.offlineReason,
  );
}

/// 离线语音包加载结果。
@immutable
class TtsPackLoadResult {
  const TtsPackLoadResult({
    required this.ok,
    this.sampleRate,
    this.speakers = 0,
    this.errorCode,
  });

  const TtsPackLoadResult.failed([this.errorCode])
    : ok = false,
      sampleRate = null,
      speakers = 0;

  final bool ok;
  final int? sampleRate;
  final int speakers;
  final String? errorCode;

  static TtsPackLoadResult fromMap(Object? raw) {
    if (raw is! Map) return const TtsPackLoadResult.failed('empty');
    final Object? rate = raw['sampleRate'];
    final Object? speakers = raw['speakers'];
    final Object? error = raw['errorCode'];
    return TtsPackLoadResult(
      ok: raw['ok'] == true,
      sampleRate: rate is int && rate > 0 ? rate : null,
      speakers: speakers is int && speakers > 0 ? speakers : 0,
      errorCode: error is String && error.isNotEmpty ? error : null,
    );
  }
}

/// 原生回传事件（同一通道的 `event` 方法，`{code, detail}`）。
@immutable
class TtsEvent {
  const TtsEvent({required this.code, this.detail});

  final String code;

  /// 短状态码（如 `http-401`）。**不得携带正文与路径**。
  final String? detail;

  static TtsEvent? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final Object? code = raw['code'];
    if (code is! String || code.isEmpty) return null;
    final Object? detail = raw['detail'];
    return TtsEvent(
      code: code,
      detail: detail is String && detail.isNotEmpty ? detail : null,
    );
  }

  @override
  String toString() => detail == null ? code : '$code($detail)';
}

/// 音色选项（设置页下拉用）。
@immutable
class TtsVoiceOption {
  const TtsVoiceOption({required this.id, required this.label});

  final String id;
  final String label;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TtsVoiceOption && other.id == id && other.label == label);

  @override
  int get hashCode => Object.hash(id, label);
}

/// 云端预置音色目录项（唯一真源，同时供设置页、快捷半页与云端引擎对齐）。
///
/// [id] 为小米 `mimo-v2.5-tts` 服务端实际接受的精确音色名：
/// `[mimo_default, 冰糖, 茉莉, 苏打, 白桦, Mia, Chloe, Milo, Dean]`。
@immutable
class TtsCloudVoiceOption {
  const TtsCloudVoiceOption({
    required this.id,
    required this.label,
    required this.description,
    required this.sampleText,
  });

  final String id;
  final String label;
  final String description;
  final String sampleText;
}

/// 小米 `mimo-v2.5-tts` 全部预置云端音色（唯一真源）。
const List<TtsCloudVoiceOption> kCloudTtsVoices = <TtsCloudVoiceOption>[
  TtsCloudVoiceOption(
    id: 'mimo_default',
    label: '默认',
    description: '稳、清楚，什么内容都合适',
    sampleText: '你好，这是默认云端音色，声音稳重清晰，日常对话和播报都合适。',
  ),
  TtsCloudVoiceOption(
    id: '冰糖',
    label: '冰糖',
    description: '偏甜，适合日常闲聊',
    sampleText: '你好呀，我是冰糖，声音偏甜润，很适合平时聊聊天。',
  ),
  TtsCloudVoiceOption(
    id: '茉莉',
    label: '茉莉',
    description: '轻一点，适合睡前',
    sampleText: '你好，我是茉莉，语气更轻柔一些，听起来放松不刺耳。',
  ),
  TtsCloudVoiceOption(
    id: '苏打',
    label: '苏打',
    description: '清爽，适合长段',
    sampleText: '你好，我是苏打，节奏干脆清爽，听长一点的内容也不累。',
  ),
  TtsCloudVoiceOption(
    id: '白桦',
    label: '白桦',
    description: '沉一点，适合念资料',
    sampleText: '你好，我是白桦，声线沉稳扎实，适合念总结和资料。',
  ),
  TtsCloudVoiceOption(
    id: 'Mia',
    label: 'Mia',
    description: '明快，适合短句',
    sampleText: '你好，我是 Mia，语气轻快自然，回应短句很利落。',
  ),
  TtsCloudVoiceOption(
    id: 'Chloe',
    label: 'Chloe',
    description: '柔，适合念故事',
    sampleText: '你好，我是 Chloe，声音柔和舒缓，适合慢慢听完一段话。',
  ),
  TtsCloudVoiceOption(
    id: 'Milo',
    label: 'Milo',
    description: '偏中性，适合播报',
    sampleText: '你好，我是 Milo，中性平稳，适合播报进度和结论。',
  ),
  TtsCloudVoiceOption(
    id: 'Dean',
    label: 'Dean',
    description: '低沉，适合长文',
    sampleText: '你好，我是 Dean，声线偏低沉稳重，适合读长一点的回复。',
  ),
];

/// 历史旧版本曾写入的拼音/小写音色 ID 到服务端真实音色名的兼容映射。
const Map<String, String> _kLegacyCloudVoiceMap = <String, String>{
  'bing_tang': '冰糖',
  'mo_li': '茉莉',
  'su_da': '苏打',
  'bai_hua': '白桦',
  'mia': 'Mia',
  'chloe': 'Chloe',
  'milo': 'Milo',
  'dean': 'Dean',
};

/// 将持久化或外部传入的云端音色标识规范化为服务端接受的真实音色名。
///
/// 空串回落 `mimo_default`；历史旧值自动迁移为真实名；未知自定义名原样保留。
String normalizeCloudVoiceId(String? raw) {
  final String trimmed = (raw ?? '').trim();
  if (trimmed.isEmpty) return 'mimo_default';
  final String? mapped = _kLegacyCloudVoiceMap[trimmed.toLowerCase()];
  if (mapped != null) return mapped;
  for (final TtsCloudVoiceOption option in kCloudTtsVoices) {
    if (option.id == trimmed) return option.id;
  }
  return trimmed;
}

/// 按音色标识查目录项（兼容历史旧值）；未命中返回 `null`。
TtsCloudVoiceOption? findCloudTtsVoice(String? raw) {
  final String normalized = normalizeCloudVoiceId(raw);
  for (final TtsCloudVoiceOption option in kCloudTtsVoices) {
    if (option.id == normalized) return option;
  }
  return null;
}

/// 云端音色的界面展示名（未知项不把内部 ID 甩给用户）。
String cloudTtsVoiceLabel(String? voiceId) =>
    findCloudTtsVoice(voiceId)?.label ?? '已选定的声音';

/// 云端朗读密钥的当前生效来源。
enum TtsCloudKeySource {
  /// 用户在设置页手动填写并存于系统安全存储的密钥（最高优先级）。
  user('user'),

  /// 从电脑领取后保存在本机的个人密钥。
  personal('personal'),

  /// 未配置任何云端密钥。
  none('none');

  const TtsCloudKeySource(this.wire);

  final String wire;

  bool get isConfigured => this != TtsCloudKeySource.none;
}

/// 云端朗读试听 / 连通性测试的失败归因。
enum TtsCloudTestErrorKind {
  /// 尚未配置任何密钥。
  notConfigured,

  /// 鉴权失败（HTTP 401/403，密钥无效或无权限）。
  authFail,

  /// 请求超时或首包超时。
  timeout,

  /// 参数错误或服务端拒绝（如 HTTP 400 / 5xx）。
  serviceError,

  /// 网络不可达或其他传输异常。
  networkError,

  /// 服务端返回 200 但未产出有效音频分片。
  emptyAudio,

  /// 用户中途主动停止试听。
  cancelled,
}

/// 一次云端朗读连通性测试或音色试听的结构化结果。
@immutable
class TtsCloudTestResult {
  const TtsCloudTestResult({
    required this.ok,
    required this.keySource,
    this.firstChunkMs,
    this.pcmBytes = 0,
    this.errorKind,
    this.httpStatus,
  });

  final bool ok;
  final TtsCloudKeySource keySource;
  final int? firstChunkMs;
  final int pcmBytes;
  final TtsCloudTestErrorKind? errorKind;
  final int? httpStatus;

  bool get isCancelled => errorKind == TtsCloudTestErrorKind.cancelled;
}
