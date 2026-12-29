/// Android 系统 `TextToSpeech` 兜底引擎（计划 §一.1、§二.1 第 4 步）。
///
/// 音质最差但几乎一定可用，是三档里最后的保底。它不经 PCM 回流：
/// 文本交给原生，由系统引擎自己念，Dart 侧只等播完。
library;

import 'dart:async';
import 'dart:typed_data';

import '../logging/app_logger.dart';
import 'tts_audio_client.dart';
import 'tts_engine.dart';
import 'tts_event_codes.dart';
import 'tts_models.dart';

/// 系统语音引擎。
class AndroidSystemTtsEngine implements TtsEngine {
  AndroidSystemTtsEngine({required TtsAudioClient client}) : _audio = client;

  final TtsAudioClient _audio;

  bool _disposed = false;
  Completer<void>? _utteranceDone;

  @override
  TtsEngineKind get kind => TtsEngineKind.system;

  /// 声音由系统引擎出，不经过 Dart 的 PCM 通路。
  @override
  bool get playsAudioNatively => true;

  @override
  Future<TtsEngineStatus> probe() async {
    final TtsEngineProbe probe = await _audio.engineProbe();
    if (!probe.system) {
      return const TtsEngineStatus.unavailable(
        TtsEngineKind.system,
        eventCode: TtsEventCode.allUnavailable,
      );
    }
    return const TtsEngineStatus.ready(TtsEngineKind.system);
  }

  /// 交给系统念。返回空流：声音不经过 Dart。
  @override
  Future<Stream<Uint8List>> synthesize(
    String text, {
    String? voice,
    double rate = 1.0,
  }) async {
    if (text.trim().isEmpty || _disposed) {
      return const Stream<Uint8List>.empty();
    }
    _utteranceDone = Completer<void>();
    final bool ok = await _audio.speakText(
      text,
      voice: (voice == null || voice.isEmpty) ? '' : voice,
      rate: rate,
    );
    if (!ok) {
      AppLogger.instance.w(TtsEventCode.speakError, tag: LogTag.model);
      _completeUtterance();
      throw StateError(TtsEventCode.speakError);
    }
    return const Stream<Uint8List>.empty();
  }

  /// 系统播报结束（由门面在收到 `tts.speak.finished` 时调用）。
  void utteranceFinished() => _completeUtterance();

  /// 等当前这条念完；没有在念时立即返回。
  Future<void> waitForUtterance() =>
      _utteranceDone?.future ?? Future<void>.value();

  @override
  Future<void> cancel() async {
    _completeUtterance();
    await _audio.stop();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _completeUtterance();
  }

  void _completeUtterance() {
    final Completer<void>? done = _utteranceDone;
    _utteranceDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }
}
