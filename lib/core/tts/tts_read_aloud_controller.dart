/// 朗读全局单活门面（计划 §一.1、§二.3）。
///
/// 三端（伙伴完整页、快聊浮窗、远控工作台）共用 [shared] 这一个对象：同一
/// 时刻只允许一条在播，切页与切会话都经它停播。UI 只读它的两个
/// `ValueListenable`。
///
/// ## 所有权与边界
///
/// [shared] 与进程同寿：页面**不得**销毁它，也不得自己 new 第二个实例，
/// 否则会造出两条互不知情的播放轨。页面离开时只调 [stopForSession] 或
/// [stopForLifecycle]；构造实例与 [dispose] 只给单测用。
///
/// 门面不 import 任何 Widget（伙伴对话控制器不允许认识 Widget 层），所以
/// 这里只有数据与通道，没有 BuildContext、没有主题、没有 Scaffold。
/// `headphoneOnlyAuto` 只约束自动播，手动点播不受它拦。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../config/keystore_secret_store.dart';
import '../config/router_secret_store.dart';
import '../logging/app_logger.dart';
import 'android_system_tts_engine.dart';
import 'mimo_streaming_tts_engine.dart';
import 'offline_voice_pack_engine.dart';
import 'tts_audio_client.dart';
import 'tts_engine.dart';
import 'tts_engine_selector.dart';
import 'tts_event_codes.dart';
import 'tts_input_deferral.dart';
import 'tts_input_gate.dart';
import 'tts_models.dart';
import 'tts_settings_store.dart';
import 'tts_text_sanitizer.dart';

part 'tts_read_aloud_run_completion.dart';

/// 朗读门面。
class TtsReadAloudController {
  TtsReadAloudController({
    TtsSettingsStore? settings,
    RouterSecretStore? secrets,
    TtsAudioClient? audio,
    http.Client? httpClient,
    Future<String> Function()? supportDir,
    TtsEngineSelector? selector,
    TtsTextSanitizer? sanitizer,
    TtsInputGate? inputGate,
    TtsInputDeferral? deferral,
  }) : _settingsStore = settings ?? TtsSettingsStore(),
       _secretStore = secrets ?? KeystoreSecretStore(),
       _audioClient = audio ?? TtsAudioClient(),
       _ownsAudio = audio == null,
       _http = httpClient,
       _supportDirectory = supportDir,
       _injectedSelector = selector,
       _sanitizer = sanitizer ?? const TtsTextSanitizer(),
       _gate = inputGate ?? TtsInputGate.shared,
       _deferral = deferral ?? TtsInputDeferral();

  /// 全局单例。三端都从这里取，**不要**在页面里 new 第二个。
  static final TtsReadAloudController shared = TtsReadAloudController();

  final TtsSettingsStore _settingsStore;
  final RouterSecretStore _secretStore;
  final TtsAudioClient _audioClient;
  final bool _ownsAudio;
  final http.Client? _http;
  final Future<String> Function()? _supportDirectory;
  final TtsEngineSelector? _injectedSelector;
  final TtsTextSanitizer _sanitizer;

  /// 输入活动闸门（三端共用一个）。
  final TtsInputGate _gate;

  /// 被抑制的自动条目挂起槽。
  final TtsInputDeferral _deferral;

  /// 闸门抑制态的订阅；解除时由它触发一次补播。
  VoidCallback? _gateListener;

  /// 让路协调器：抑制态 → 停播 / 挂起 / 补播。
  late final TtsInputPause _pause = TtsInputPause(
    gate: _gate,
    deferral: _deferral,
    isDisposed: () => _disposed,
    settings: _settings,
    playback: _playback,
    currentSourceId: () => _currentSourceId,
    stopForInput: (String sourceId) async {
      if (_currentSourceId != sourceId) return;
      await _stopInternal(nextState: TtsPlaybackState.stopped);
    },
    play: (TtsPlayRequest request) => speak(request),
    probeHeadphones: () async => (await _audioClient.engineProbe()).headphones,
  );

  /// 输入闸门的抑制态（只读，UI 与单测用）。
  ValueListenable<bool> get inputSuppressed => _gate.suppressed;

  /// 当前是否有被挂起的自动朗读（只读，单测用）。
  bool get hasDeferredPlay => _deferral.pending != null;

  final ValueNotifier<TtsPlaybackState> _playback =
      ValueNotifier<TtsPlaybackState>(TtsPlaybackState.idle);
  final ValueNotifier<TtsSettings> _settings =
      ValueNotifier<TtsSettings>(const TtsSettings());

  TtsEngineSelector? _selector;
  MiMoStreamingTtsEngine? _cloud;
  OfflineVoicePackTtsEngine? _offline;
  AndroidSystemTtsEngine? _system;
  StreamSubscription<TtsEvent>? _eventSub;
  Future<void>? _initializing;
  bool _initialized = false;
  bool _disposed = false;

  /// 当前正在念的来源标识；没有在念时为 `null`。
  String? _currentSourceId;
  ({String personaKey, String sourceId, int run})? _presentationRequest;
  final ValueNotifier<({String personaKey, String sourceId})?> _presentationReading =
      ValueNotifier<({String personaKey, String sourceId})?>(null);

  ValueListenable<({String personaKey, String sourceId})?> get presentationReading =>
      _presentationReading;

  int? _pcmPresentationRun(int token) =>
      _presentationRequest?.run == token ? token : null;

  void _onPresentationEvent(TtsEvent event, {required bool started}) {
    final request = _presentationRequest;
    if (_disposed || request == null || request.run != _runToken ||
        event.detail != request.run.toString()) {
      return;
    }
    _presentationReading.value = started
        ? (personaKey: request.personaKey, sourceId: request.sourceId)
        : null;
  }

  void _invalidatePresentationRun(int token) {
    if (_presentationRequest?.run == token) {
      _clearPresentationReading();
    }
  }

  void _clearPresentationReading() {
    _presentationRequest = null;
    if (!_disposed) _presentationReading.value = null;
  }
  String? _currentSessionId;

  /// 每次开播自增，用来识别「这条已经被打断」。
  int _runToken = 0;

  /// 原生侧出声（离线包 / 系统语音）的播完信号（true=播完，false=出错需降级）。
  Completer<bool>? _nativeDone;

  /// 播放状态（UI 按它渲染喇叭的普通 / 朗读中 / 停止三态）。
  ValueListenable<TtsPlaybackState> get playback => _playback;

  /// 当前设置（UI 按它渲染开关与档位）。
  ValueListenable<TtsSettings> get settings => _settings;

  /// 当前正在念的来源标识（没有在念时为 `null`）。
  String? get currentSourceId => _currentSourceId;

  /// 当前正在念的会话标识（切会话停播按它比对）。
  String? get currentSessionId => _currentSessionId;

  /// 是否正在念这一条（UI 用它决定按钮显示「朗读」还是「停止」）。
  bool isSpeakingSource(String sourceId) =>
      _currentSourceId == sourceId && _playback.value.isActive;

  /// 当前在播的是不是自动条目。
  ///
  /// 「输入让路」只打断自动播（契约 `08` §8.20.2）。判据是请求自带的
  /// [TtsPlayRequest.isAuto]，不是来源前缀——手工点播没有固定前缀。
  bool get isSpeakingAuto => _pause.isSpeakingAuto;

  /// 初始化：读设置、挂原生事件。幂等，并发调用共享同一次。
  Future<void> initialize() {
    if (_initialized) return Future<void>.value();
    return _initializing ??= _doInitialize().whenComplete(() {
      // 失败也允许下次重试：初始化失败不该让朗读永久不可用。
      _initializing = null;
    });
  }

  Future<void> _doInitialize() async {
    if (_disposed) return;
    _settings.value = await _settingsStore.read();
    _eventSub ??= _audioClient.eventStream.listen(_onNativeEvent);
    _gateListener ??= _onGateChanged;
    _gate.suppressed.addListener(_gateListener!);
    _gate.onEpisodeEnd ??= _onInputEpisodeEnd;
    _initialized = true;
  }

  /// 开关：正在念同一条就停，否则开念。
  Future<void> toggle(TtsPlayRequest request) async {
    if (isSpeakingSource(request.sourceId)) {
      await stop();
      return;
    }
    // 用户显式点了播报：先把挂起条作废，避免念完这条又冒出一条旧闻。
    if (!request.isAuto) _deferral.drop(reason: 'manualPlayed');
    await speak(request);
  }

  /// 念一条。新请求会先打断上一条（单活）。
  Future<void> speak(TtsPlayRequest request) async {
    if (_disposed) return;
    await initialize();

    final String text = _sanitizer.clean(request.text);
    if (text.isEmpty) return;

    // 仅连耳机时自动朗读：只约束自动播，手动点播照念。
    if (request.isAuto && _settings.value.headphoneOnlyAuto) {
      final TtsEngineProbe probe = await _audioClient.engineProbe();
      if (!probe.headphones) {
        AppLogger.instance.i(
          '${TtsEventCode.headphoneBlocked} source=${request.sourceId}',
          tag: LogTag.model,
        );
        return;
      }
    }

    // 闸门第一判：用户在打字，自动条目先进挂起槽，不出声也不占播放轨。
    // 手动请求（点播、试听、云端测试）一律不拦，否则「点了没响」会被当成坏了。
    if (request.isAuto && _shouldDefer) {
      _holdDeferred(request);
      return;
    }

    // 先按「停」收尾而不是「准备中」：判中闸门就地挂起时播放轨必须回空闲，
    // 否则残留的 preparing 会让下一次补播被判成「手动在播」而丢掉。
    await _stopInternal(nextState: TtsPlaybackState.stopped);
    // 闸门第二判：_stopInternal 是异步的，await 期间用户可能已经开始打字。
    // 这里在递增 run token 之前再判一次，判中就地挂起，绝不留下半启动的播放轨。
    if (request.isAuto && _shouldDefer) {
      _holdDeferred(request);
      return;
    }
    final int token = ++_runToken;
    _currentSourceId = request.sourceId;
    _currentSessionId = request.sessionId;
    final String? presenting = switch (request.origin) {
      TtsPlayOrigin.partner when request.sourceId.startsWith('partner:') =>
        request.presentationPersonaKey,
      TtsPlayOrigin.quick when request.sourceId.startsWith('quick:') =>
        request.presentationPersonaKey,
      _ => null,
    };
    _presentationRequest = presenting == null ? null :
        (personaKey: presenting, sourceId: request.sourceId, run: token);
    _playback.value = TtsPlaybackState.preparing;
    _pause.noteStarted(request);

    AppLogger.instance.i(
      '${TtsEventCode.speakStart} source=${request.sourceId} '
      'origin=${request.origin.wire}',
      tag: LogTag.model,
    );

    final String voice = request.voiceOverride ?? _settings.value.defaultVoice;
    final double rate = _settings.value.rate;

    TtsEngine? engine = await _resolveSelector().select(
      preference: request.engineOverride,
    );
    while (engine != null && !_disposed && token == _runToken) {
      final bool ok = await _runEngine(engine, text, voice, rate, token);
      if (ok || _disposed || token != _runToken) return;
      _invalidatePresentationRun(token);
      if (!request.allowFallback) break;
      final TtsEngine? next = _resolveSelector().fallbackFrom(engine);
      if (next == null) break;
      _resolveSelector().logFallback(engine.kind, next.kind);
      engine = next;
    }

    if (token != _runToken || _disposed) return;
    // 三档全试过仍无声音：给码、回空闲，不出声也不弹框。
    _resolveSelector().logAllUnavailable();
    _finishRun();
  }

  /// 停当前播报（手动）。
  Future<void> stop() async {
    if (_disposed) return;
    AppLogger.instance.i(TtsEventCode.speakStop, tag: LogTag.model);
    // 用户显式按停：挂起条也一起作废，否则「我明明停了」之后它又自己响。
    _deferral.drop(reason: 'manualPlayed');
    // 显式按停是强结束信号：输入时段就地结束，毒化标记与试播记账一起归零。
    // 不结束时段的话，用户停掉之后本时段再也补播不出声。
    _gate.noteManualStop();
    await _stopInternal(nextState: TtsPlaybackState.stopped);
  }

  /// 切会话时停播：只停属于这个会话的那一条。
  ///
  /// **清挂起必须在早退判断之前**：播放轨常常已是 idle，提前 return 会把
  /// 上一会话的挂起条留到用户开口时念出来。
  Future<void> stopForSession(String? sessionId) async {
    final TtsDeferredPlay? held = _deferral.entry;
    if (held != null &&
        (held.request.sessionId == null || held.request.sessionId == sessionId)) {
      _deferral.drop(reason: 'session');
    }
    if (_currentSessionId != sessionId) return;
    await stop();
  }

  /// 退后台 / 页面销毁时停播：无条件停，且无条件清挂起（同样先清再判早退）。
  Future<void> stopForLifecycle() async {
    _deferral.drop(reason: 'lifecycle');
    if (_playback.value == TtsPlaybackState.idle) return;
    await stop();
  }

  /// 改语速：写盘并即时生效（正在念的那条也变速）。
  Future<void> setRate(double rate) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(rate: rate).normalized();
    _settings.value = next;
    await _settingsStore.write(next);
    await _audioClient.setRate(next.rate);
  }

  /// 改朗读总开关。
  Future<void> setEnabled(bool enabled) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(enabled: enabled);
    _settings.value = next;
    await _settingsStore.write(next);
    if (!enabled) {
      _deferral.drop(reason: 'disabled');
      await stop();
    }
  }

  /// 改「输入时暂停自动朗读」。
  ///
  /// 关掉时把三样一起收干净：挂起条、闸门抑制态、正在进行的试播。
  Future<void> setPauseWhileTyping(bool value) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(pauseWhileTyping: value);
    _settings.value = next;
    await _settingsStore.write(next);
    if (value) return;
    _deferral.drop(reason: 'disabled');
    _gate.resetAll(reason: 'pauseWhileTypingOff');
  }

  /// 改引擎档位偏好。
  Future<void> setEnginePreference(TtsEnginePreference preference) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(
      enginePreference: preference,
    );
    _settings.value = next;
    await _settingsStore.write(next);
  }

  /// [setEnginePreference] 的别名（冻结签名用这个名字，行为完全一致）。
  Future<void> setPreference(TtsEnginePreference preference) =>
      setEnginePreference(preference);

  /// 改远控播报档位。
  Future<void> setRemoteMode(TtsRemoteBroadcastMode mode) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(remoteMode: mode);
    _settings.value = next;
    await _settingsStore.write(next);
  }

  /// 改「仅连耳机时自动朗读」。
  Future<void> setHeadphoneOnlyAuto(bool value) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(headphoneOnlyAuto: value);
    _settings.value = next;
    await _settingsStore.write(next);
  }

  /// 改默认音色。
  Future<void> setVoice(String voiceId) async {
    final String clean = voiceId.trim();
    if (clean.isEmpty || _disposed) return;
    await initialize();
    if (_disposed) return;
    final TtsSettings next = _settings.value.copyWith(defaultVoice: clean);
    _settings.value = next;
    await _settingsStore.write(next);
  }

  /// 设置当前启用的离线语音包（离线包页下载完即刻生效，零重启）。
  Future<void> setActiveVoicePackId(String? packId) async {
    if (_disposed) return;
    await initialize();
    if (_disposed) return;
    final String? clean = (packId == null || packId.trim().isEmpty)
        ? null
        : packId.trim();
    final TtsSettings next = _settings.value.copyWith(
      activeVoicePackId: clean,
      clearActiveVoicePackId: clean == null,
    );
    _settings.value = next;
    await _settingsStore.write(next);
    // 包换了，离线引擎要按新包重新加载权重。
    _offline?.dispose();
    _offline = null;
    _selector = null;
  }

  /// 查询当前云端朗读密钥的生效来源（自定义 / 个人配置 / 未配置）。
  Future<TtsCloudKeySource> getCloudKeySource() async {
    if (_disposed) return TtsCloudKeySource.none;
    await initialize();
    if (_disposed) return TtsCloudKeySource.none;
    return _resolveSelector().cloud.resolveKeySource();
  }

  /// 是否存在从电脑领取的云端密钥。
  Future<bool> hasPersonalCloudKey() async {
    if (_disposed) return false;
    await initialize();
    if (_disposed) return false;
    return _resolveSelector().cloud.hasPersonalKey();
  }

  /// 保存用户自定义的云端朗读密钥进 Android Keystore（绝不写明文偏好）。
  Future<bool> setCloudApiKey(String plaintext) async {
    final String clean = plaintext.trim();
    if (clean.isEmpty || _disposed) return false;
    await _secretStore.write(kMiMoTtsApiKeyName, clean);
    return true;
  }

  /// 清除用户自定义的云端朗读密钥（已领取个人配置时自动切回）。
  Future<void> clearCloudApiKey() async {
    if (_disposed) return;
    await _secretStore.delete(kMiMoTtsApiKeyName);
  }

  /// 云端音色试听用的稳定来源标识。
  static String cloudVoicePreviewSourceId(String voiceId) =>
      'preview:cloud:${normalizeCloudVoiceId(voiceId)}';

  /// 试听指定云端音色：正在试听同一音色时再点即停；绝不静默回退到系统机械音。
  Future<TtsCloudTestResult> previewCloudVoice(String voiceId) async {
    final String normalized = normalizeCloudVoiceId(voiceId);
    final String sourceId = cloudVoicePreviewSourceId(normalized);
    if (isSpeakingSource(sourceId)) {
      await stop();
      final TtsCloudKeySource source = await getCloudKeySource();
      return TtsCloudTestResult(
        ok: false,
        keySource: source,
        errorKind: TtsCloudTestErrorKind.cancelled,
      );
    }
    final TtsCloudVoiceOption? option = findCloudTtsVoice(normalized);
    final String sample =
        option?.sampleText ?? '你好，这是云端朗读音色的试听效果。';
    return testCloudTts(
      voiceId: normalized,
      sampleText: sample,
      playAudio: true,
      sourceId: sourceId,
    );
  }

  /// 实测云端朗读连通性并可选直接播放试听音频。
  ///
  /// [apiKeyOverride] 非空时测试该临时密钥（不改 Keystore）；
  /// [voiceId] 为空时使用当前设置的默认音色。
  Future<TtsCloudTestResult> testCloudTts({
    String? apiKeyOverride,
    String? voiceId,
    String? sampleText,
    bool playAudio = true,
    String? sourceId,
  }) async {
    if (_disposed) {
      return const TtsCloudTestResult(
        ok: false,
        keySource: TtsCloudKeySource.none,
        errorKind: TtsCloudTestErrorKind.cancelled,
      );
    }
    await initialize();
    if (_disposed) {
      return const TtsCloudTestResult(
        ok: false,
        keySource: TtsCloudKeySource.none,
        errorKind: TtsCloudTestErrorKind.cancelled,
      );
    }

    final String effectiveVoice = normalizeCloudVoiceId(
      voiceId ?? _settings.value.defaultVoice,
    );
    final String effectiveSourceId =
        sourceId ?? 'preview:cloud:test:$effectiveVoice';
    // 云端测试属于显式手动播报：先作废挂起条，只响这一次。
    _deferral.drop(reason: 'manualPlayed');

    final String effectiveSample =
        (sampleText != null && sampleText.trim().isNotEmpty)
        ? sampleText.trim()
        : (findCloudTtsVoice(effectiveVoice)?.sampleText ??
              '你好，云端朗读连接正常，这是当前音色的试听效果。');

    await _stopInternal(nextState: TtsPlaybackState.preparing);
    final int token = ++_runToken;
    _currentSourceId = effectiveSourceId;
    _currentSessionId = null;
    _playback.value = TtsPlaybackState.preparing;

    final MiMoStreamingTtsEngine cloud = _resolveSelector().cloud;
    final MiMoCloudTestHandle handle = await cloud.testConnection(
      apiKeyOverride: apiKeyOverride,
      voice: effectiveVoice,
      sampleText: effectiveSample,
    );

    if (_disposed || token != _runToken) {
      await handle.audioStream?.drain<void>().catchError((Object _) {});
      return TtsCloudTestResult(
        ok: false,
        keySource: handle.result.keySource,
        errorKind: TtsCloudTestErrorKind.cancelled,
      );
    }

    if (!handle.result.ok || handle.audioStream == null) {
      _finishRun();
      return handle.result;
    }

    if (!playAudio) {
      await handle.audioStream!.drain<void>().catchError((Object _) {});
      if (token == _runToken && !_disposed) _finishRun();
      return handle.result;
    }

    int totalBytes = 0;
    final double rate = _settings.value.rate;
    try {
      bool prepared = false;
      await for (final Uint8List chunk in handle.audioStream!) {
        if (token != _runToken || _disposed) break;
        if (chunk.isEmpty) continue;
        totalBytes += chunk.length;
        if (!prepared) {
          prepared = true;
          await _audioClient.prepare(
            engine: TtsEngineKind.cloud.wire,
            sampleRate: TtsAudioClient.defaultSampleRate,
            rate: rate,
          );
          if (token != _runToken || _disposed) break;
          if (_playback.value != TtsPlaybackState.playing) {
            _playback.value = TtsPlaybackState.playing;
          }
        }
        await _audioClient.speakPcm(chunk, last: false, presentationRun: _pcmPresentationRun(token));
      }
      if (token == _runToken && !_disposed && totalBytes > 0) {
        await _audioClient.speakPcm(Uint8List(0), last: true);
        _finishRun();
      }
    } catch (error) {
      AppLogger.instance.w(
        '${TtsEventCode.speakError} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
      if (token == _runToken && !_disposed) _finishRun();
      return TtsCloudTestResult(
        ok: false,
        keySource: handle.result.keySource,
        firstChunkMs: handle.result.firstChunkMs,
        pcmBytes: totalBytes,
        errorKind: TtsCloudTestErrorKind.networkError,
      );
    }

    return TtsCloudTestResult(
      ok: true,
      keySource: handle.result.keySource,
      firstChunkMs: handle.result.firstChunkMs,
      pcmBytes: totalBytes > 0 ? totalBytes : handle.result.pcmBytes,
    );
  }

  /// 终态释放。
  ///
  /// **所有权**：只允许单测注入的独立实例调用；[shared] **永不 dispose**
  /// （它与进程同寿）。页面与控制器离开时只调 [stopForLifecycle] /
  /// [stopForSession]，销毁单例会让后续所有页面拿到一条已关掉的播放轨。
  @visibleForTesting
  void dispose() {
    if (_disposed) return;
    _clearPresentationReading();
    _presentationReading.dispose();
    _disposed = true;
    _runToken += 1;
    _eventSub?.cancel();
    _eventSub = null;
    if (_gateListener != null) {
      _gate.suppressed.removeListener(_gateListener!);
      _gateListener = null;
    }
    _deferral.drop(reason: 'lifecycle');
    _pause.dispose();
    _gate.resetAll(reason: 'dispose');
    unawaited(_audioClient.stop());
    _cloud?.dispose();
    _offline?.dispose();
    _system?.dispose();
    if (_ownsAudio) _audioClient.dispose();
    _nativeDone = null;
    _playback.dispose();
    _settings.dispose();
  }

  // ---------------------------------------------------------------------------
  // 输入让路（契约 `08` §8.20.2）：实现在 `tts_input_deferral.dart`

  /// 当前是否该把自动条目挂起。
  bool get _shouldDefer => _pause.shouldDefer;

  /// 把一条自动请求放进挂起槽（单槽覆盖）。
  void _holdDeferred(TtsPlayRequest request) => _pause.hold(request);

  /// 输入时段结束：毒化标记与试播记账一起归零，挂起条按结束原因处置。
  void _onInputEpisodeEnd(String reason) => _pause.onEpisodeEnd(reason);

  /// 闸门抑制态变化：转真打断自动播，转假补播一次。
  void _onGateChanged() => _pause.onGateChanged();

  TtsEngineSelector _resolveSelector() {
    final TtsEngineSelector? injected = _injectedSelector;
    if (injected != null) return injected;
    return _selector ??= TtsEngineSelector(
      cloud: _cloud ??= MiMoStreamingTtsEngine(
        secrets: _secretStore,
        client: _http,
      ),
      offline: _offline ??= OfflineVoicePackTtsEngine(
        client: _audioClient,
        supportDir: _supportDirectory ?? _defaultSupportDir,
        activePackId: _settings.value.activeVoicePackId ?? '',
      ),
      system: _system ??= AndroidSystemTtsEngine(client: _audioClient),
      settings: _settingsStore,
    );
  }

  /// 默认包根目录：走 `path_provider` 的应用支持目录，异常时退回空串。
  Future<String> _defaultSupportDir() async {
    try {
      return (await getApplicationSupportDirectory()).path;
    } catch (_) {
      return '';
    }
  }

  /// 跑一档引擎。返回 `true` 表示这一档真的出声了。
  Future<bool> _runEngine(
    TtsEngine engine,
    String text,
    String voice,
    double rate,
    int token,
  ) async {
    final TtsEngineStatus status = await engine.probe();
    if (!status.isReady) return false;

    if (engine.playsAudioNatively) {
      final Completer<bool> done = Completer<bool>();
      _nativeDone = done;
      try {
        final Stream<Uint8List> stream = await engine.synthesize(
          text,
          voice: voice,
          rate: rate,
        );
        // 原生出声的引擎不回 PCM，把流读完即释放；流或合成报错立即返回失败走降级。
        await stream.drain<void>();
      } catch (error) {
        if (identical(_nativeDone, done)) _nativeDone = null;
        AppLogger.instance.w(
          '${TtsEventCode.speakError} ${AppLogger.summarizeError(error)}',
          tag: LogTag.model,
        );
        return false;
      }
      if (token != _runToken || _disposed) {
        if (identical(_nativeDone, done)) _nativeDone = null;
        return true;
      }
      final bool played = await _awaitNativeDone(text, done);
      if (token != _runToken || _disposed) return true;
      if (played) _finishRun();
      return played;
    }

    bool produced = false;
    try {
      final Stream<Uint8List> stream = await engine.synthesize(
        text,
        voice: voice,
        rate: rate,
      );
      await for (final Uint8List chunk in stream) {
        if (token != _runToken || _disposed) break;
        if (chunk.isEmpty) continue;
        if (!produced) {
          produced = true;
          await _audioClient.prepare(
            engine: TtsEngineKind.cloud.wire,
            sampleRate: TtsAudioClient.defaultSampleRate,
            rate: rate,
          );
          if (token != _runToken || _disposed) break;
          if (_playback.value != TtsPlaybackState.playing) {
            _playback.value = TtsPlaybackState.playing;
          }
        }
        await _audioClient.speakPcm(chunk, last: false, presentationRun: _pcmPresentationRun(token));
      }
    } catch (error) {
      // 合成中途炸掉按「这一档没出声」处理，交给回退链。
      AppLogger.instance.w(
        '${TtsEventCode.speakError} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
      return false;
    }

    if (!produced) return false;
    if (token != _runToken || _disposed) return true;
    final bool tailAccepted = await _audioClient.speakPcm(Uint8List(0), last: true);
    if (!tailAccepted) _invalidatePresentationRun(token);
    if (token != _runToken || _disposed) return true;
    _finishRun();
    return true;
  }

  /// 等原生播完。带一个按字数估的上限，避免原生不回事件时永久挂住。
  Future<bool> _awaitNativeDone(String text, Completer<bool> done) async {
    _playback.value = TtsPlaybackState.playing;
    final Duration limit = Duration(
      milliseconds: (text.length * 220).clamp(4000, 120000),
    );
    try {
      return await done.future.timeout(limit);
    } on TimeoutException {
      AppLogger.instance.w(
        '${TtsEventCode.speakError} native-timeout',
        tag: LogTag.model,
      );
      // 原生已启动播放但未回结束事件：按成功收尾，不重复重念。
      return true;
    } finally {
      if (identical(_nativeDone, done)) _nativeDone = null;
    }
  }


}
