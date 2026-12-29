/// 引擎选择与回退状态机（计划 §二）。
///
/// 三档固定：云端 → 已下载离线包 → 系统语音。用户偏好决定**从哪一档起步**
/// 与**允许回退到哪**，不改变档位本身。
///
/// ## 回退不写回偏好
///
/// 云端超时自动退到系统语音之后，用户偏好仍是「优先云端」：下次仍然先试
/// 云端。把回退结果写回偏好会让一次网络抖动永久降级音质，而用户从没做过
/// 这个选择。
///
/// ## 每次回退都记一个码
///
/// 用户听到的是「声音变了」，日志里必须能回答「为什么变了」。所以每次
/// 换档都留 `tts.fallback.offline` / `tts.fallback.system`，
/// 全不可用时留 `tts.all_unavailable`。
library;

import '../logging/app_logger.dart';
import 'android_system_tts_engine.dart';
import 'mimo_streaming_tts_engine.dart';
import 'offline_voice_pack_engine.dart';
import 'tts_engine.dart';
import 'tts_event_codes.dart';
import 'tts_models.dart';
import 'tts_settings_store.dart';

export 'tts_models.dart' show TtsEnginePreference;

/// 选择器。
class TtsEngineSelector {
  TtsEngineSelector({
    required MiMoStreamingTtsEngine cloud,
    required OfflineVoicePackTtsEngine offline,
    required AndroidSystemTtsEngine system,
    required TtsSettingsStore settings,
  }) : _cloudEngine = cloud,
       _offlineEngine = offline,
       _systemEngine = system,
       _settingsStore = settings;

  final MiMoStreamingTtsEngine _cloudEngine;
  final OfflineVoicePackTtsEngine _offlineEngine;
  final AndroidSystemTtsEngine _systemEngine;
  final TtsSettingsStore _settingsStore;

  MiMoStreamingTtsEngine get cloud => _cloudEngine;
  OfflineVoicePackTtsEngine get offline => _offlineEngine;
  AndroidSystemTtsEngine get system => _systemEngine;

  /// 按用户偏好返回**当前应该用**的引擎。
  ///
  /// 永不返回 null：三档全不可用时返回系统引擎，由门面判定「不可用就不出声」
  /// 并给轻提示。返回 null 会把「没有可用朗读方式」变成调用方的空判断，
  /// 那条分支没人写就会崩。
  Future<TtsEngine> select({TtsEnginePreference? preference}) async {
    final TtsEnginePreference pref =
        preference ?? (await _settingsStore.read()).enginePreference;

    switch (pref) {
      case TtsEnginePreference.forceSystem:
        return await _selectSystemOnly();
      case TtsEnginePreference.forceOffline:
        return await _selectOfflineFirst();
      case TtsEnginePreference.preferCloud:
        return await _selectCloudFirst();
    }
  }

  /// 从失败的那一档往下退。已经没有下一档时返回 `null`。
  ///
  /// 注意 `forceSystem` 档没有下一档：用户明确只要系统语音，
  /// 悄悄回云端等于违背他的选择。
  TtsEngine? fallbackFrom(TtsEngine failed) {
    switch (failed.kind) {
      case TtsEngineKind.cloud:
        // 云端之后按「离线包 → 系统语音」继续退。
        return _offlineEngine;
      case TtsEngineKind.offline:
        return _systemEngine;
      case TtsEngineKind.system:
        return null;
    }
  }

  /// 记一次回退事件码（门面在真正换档时调）。
  void logFallback(TtsEngineKind from, TtsEngineKind to) {
    final String code = switch (to) {
      TtsEngineKind.offline => TtsEventCode.fallbackOffline,
      TtsEngineKind.system => TtsEventCode.fallbackSystem,
      TtsEngineKind.cloud => TtsEventCode.prepareStart,
    };
    AppLogger.instance.i(
      '$code from=${from.wire} to=${to.wire}',
      tag: LogTag.model,
    );
  }

  /// 三档全不可用。
  void logAllUnavailable() {
    AppLogger.instance.w(TtsEventCode.allUnavailable, tag: LogTag.model);
  }

  // ---------------------------------------------------------------------------

  Future<TtsEngine> _selectCloudFirst() async {
    final TtsEngineStatus cloudStatus = await _cloudEngine.probe();
    if (cloudStatus.isReady) return _cloudEngine;
    // 云端不可用（没配密钥）也是一次「换档」，要留码。
    _logSkip(TtsEngineKind.cloud, cloudStatus.eventCode);

    final TtsEngineStatus offlineStatus = await _offlineEngine.probe();
    if (offlineStatus.isReady) {
      logFallback(TtsEngineKind.cloud, TtsEngineKind.offline);
      return _offlineEngine;
    }
    _logSkip(TtsEngineKind.offline, offlineStatus.eventCode);

    final TtsEngineStatus systemStatus = await _systemEngine.probe();
    if (systemStatus.isReady) {
      logFallback(TtsEngineKind.cloud, TtsEngineKind.system);
      return _systemEngine;
    }
    logAllUnavailable();
    return _systemEngine;
  }

  Future<TtsEngine> _selectOfflineFirst() async {
    final TtsEngineStatus offlineStatus = await _offlineEngine.probe();
    if (offlineStatus.isReady) return _offlineEngine;
    _logSkip(TtsEngineKind.offline, offlineStatus.eventCode);

    final TtsEngineStatus systemStatus = await _systemEngine.probe();
    if (systemStatus.isReady) {
      logFallback(TtsEngineKind.offline, TtsEngineKind.system);
      return _systemEngine;
    }
    logAllUnavailable();
    return _systemEngine;
  }

  Future<TtsEngine> _selectSystemOnly() async {
    final TtsEngineStatus systemStatus = await _systemEngine.probe();
    if (systemStatus.isReady) return _systemEngine;
    logAllUnavailable();
    return _systemEngine;
  }

  void _logSkip(TtsEngineKind kind, String? code) {
    AppLogger.instance.d(
      '${TtsEventCode.prepareStart} skip=${kind.wire} '
      'reason=${code ?? 'unavailable'}',
      tag: LogTag.model,
    );
  }
}
