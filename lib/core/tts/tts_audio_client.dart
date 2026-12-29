/// `dshpartner/tts_audio` MethodChannel 的 Dart 侧封装（方法表见计划 §九.1）。
///
/// 通道对原生已冻结：方法名与入参键名一个都不能改，原生按表实现。
///
/// ## 纪律
///
/// 1. **通道异常不抛给业务**。朗读失败的正确表现是「没声音 + 记一个事件码」，
///    不是让一次按钮点击把页面打崩。所以所有方法都在内部吞掉异常，只回
///    安全默认值（`false` / `null` / 空探测结果）。
/// 2. **日志只记方法名与事件码**。参数里可能带正文（`speakText` 的 text），
///    绝不进日志。
/// 3. **事件流单例化**。原生回传走同一通道的 `event` 方法，处理器只能挂
///    一个；多个消费者共享同一条广播流。
library;

import 'dart:async';

import 'package:flutter/services.dart';

import '../logging/app_logger.dart';
import 'tts_event_codes.dart';
import 'tts_models.dart';

/// 通道名（与 Kotlin `TtsAudioPlugin.CHANNEL` 一致，冻结）。
const String kTtsAudioChannelName = 'dshpartner/tts_audio';

/// 通道封装。
class TtsAudioClient {
  TtsAudioClient({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(kTtsAudioChannelName);

  /// 默认采样率：云端 SSE 与离线推理统一输出 24kHz 单声道 PCM16。
  static const int defaultSampleRate = 24000;

  final MethodChannel _channel;
  final StreamController<TtsEvent> _events =
      StreamController<TtsEvent>.broadcast();
  bool _handlerInstalled = false;
  bool _disposed = false;

  /// 原生回传事件流（`{code, detail}`，只含事件码与短状态）。
  Stream<TtsEvent> get eventStream => _events.stream;

  /// 预热引擎。`engine` 取 `cloud` / `offline` / `system`。
  Future<bool> prepare({
    required String engine,
    int sampleRate = defaultSampleRate,
    double rate = 1.0,
  }) => _invokeBool('prepare', <String, Object?>{
    'engine': engine,
    'sampleRate': sampleRate,
    'rate': rate,
  });

  /// 写一段 PCM16。`last=true` 表示这一条结束。
  Future<bool> speakPcm(Uint8List pcm, {required bool last, int? presentationRun}) =>
      _invokeBool('speakPcm', <String, Object?>{
        'pcm': pcm, 'last': last,
        'presentationRun': ?presentationRun,
      });

  /// 系统 TTS 兜底路径：直接念文本。
  Future<bool> speakText(
    String text, {
    required String voice,
    double rate = 1.0,
  }) => _invokeBool('speakText', <String, Object?>{
    'text': text,
    'voice': voice,
    'rate': rate,
  });

  Future<bool> stop() => _invokeBool('stop', const <String, Object?>{});

  Future<bool> pause() => _invokeBool('pause', const <String, Object?>{});

  Future<bool> resume() => _invokeBool('resume', const <String, Object?>{});

  Future<bool> setRate(double rate) =>
      _invokeBool('setRate', <String, Object?>{'rate': rate});

  /// 探测三档可用性与耳机状态。**探测失败如实返回全不可用**，不假装可用。
  Future<TtsEngineProbe> engineProbe() async {
    _installHandler();
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'engineProbe',
        const <String, Object?>{},
      );
      return TtsEngineProbe.fromMap(raw);
    } on PlatformException catch (error) {
      _warn('engineProbe', error.code);
      return const TtsEngineProbe();
    } on MissingPluginException {
      _warn('engineProbe', 'channel-missing');
      return const TtsEngineProbe();
    }
  }

  /// 让原生加载离线语音包权重。
  Future<TtsPackLoadResult> packLoad({
    required String packRoot,
    String? modelFile,
    String? tokens,
    String? lexicon,
    String? dataDir,
    String? dictDir,
    int numThreads = 2,
  }) async {
    _installHandler();
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'packLoad',
        <String, Object?>{
          'packRoot': packRoot,
          'modelFile': modelFile,
          'tokens': tokens,
          'lexicon': lexicon,
          'dataDir': dataDir,
          'dictDir': dictDir,
          'numThreads': numThreads,
        },
      );
      final TtsPackLoadResult result = TtsPackLoadResult.fromMap(raw);
      AppLogger.instance.i(
        result.ok
            ? TtsEventCode.packLoaded
            : '${TtsEventCode.packLoadFailed} code=${result.errorCode ?? 'none'}',
        tag: LogTag.model,
      );
      return result;
    } on PlatformException catch (error) {
      _warn('packLoad', error.code);
      return const TtsPackLoadResult.failed('platform');
    } on MissingPluginException {
      _warn('packLoad', 'channel-missing');
      return const TtsPackLoadResult.failed('channel-missing');
    }
  }

  /// 让原生用已加载的离线包播报（离线引擎的唯一出声路径）。
  Future<bool> packSpeak({
    required String text,
    int speakerId = 0,
    double speed = 1.0,
  }) => _invokeBool('packSpeak', <String, Object?>{
    'text': text,
    'speakerId': speakerId,
    'speed': speed,
  });

  Future<bool> packUnload() =>
      _invokeBool('packUnload', const <String, Object?>{});

  /// 释放事件流。调用后本实例不可再用。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_handlerInstalled) {
      _channel.setMethodCallHandler(null);
      _handlerInstalled = false;
    }
    unawaited(_events.close());
  }

  // ---------------------------------------------------------------------------

  Future<bool> _invokeBool(String method, Map<String, Object?> args) async {
    if (_disposed) return false;
    _installHandler();
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(method, args);
      if (raw is bool) return raw;
      if (raw is Map) return raw['ok'] == true;
      // 原生回 `null` 说明方法没有返回值（老实现）：按成功处理，
      // 免得一次协议演进把播放路径整体判死。
      return raw == null;
    } on PlatformException catch (error) {
      _warn(method, error.code);
      return false;
    } on MissingPluginException {
      _warn(method, 'channel-missing');
      return false;
    }
  }

  /// 挂事件处理器（只挂一次）。
  ///
  /// 惰性挂：没人监听事件时不该占住通道；一旦调过任何方法就挂上，
  /// 因为原生事件随时可能回传（首包、播完、加载失败）。
  void _installHandler() {
    if (_handlerInstalled || _disposed) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_onCall);
  }

  Future<Object?> _onCall(MethodCall call) async {
    if (call.method != 'event') return null;
    final TtsEvent? event = TtsEvent.fromMap(call.arguments);
    if (event == null) return null;
    if (!_events.isClosed) _events.add(event);
    return null;
  }

  void _warn(String method, String code) {
    // 只记方法名与错误码：参数与回包里可能带正文与路径。
    AppLogger.instance.w('tts.audio.$method code=$code', tag: LogTag.model);
  }
}
