part of 'tts_read_aloud_controller.dart';

extension _TtsRunCompletion on TtsReadAloudController {
  Future<void> _stopInternal({required TtsPlaybackState nextState}) async {
    _runToken += 1;
    _clearPresentationReading();
    final Completer<bool>? done = _nativeDone;
    _nativeDone = null;
    if (done != null && !done.isCompleted) done.complete(true);
    try {
      await _selector?.cloud.cancel();
      await _offline?.cancel();
      await _system?.cancel();
    } catch (error) {
      AppLogger.instance.w(
        '${TtsEventCode.speakStop} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
    }
    await _audioClient.stop();
    _currentSourceId = null;
    _currentSessionId = null;
    _pause.noteStopped();
    if (!_disposed) _playback.value = nextState;
  }

  void _finishRun() {
    _currentSourceId = null;
    _currentSessionId = null;
    _pause.noteStopped();
    if (!_disposed) _playback.value = TtsPlaybackState.idle;
  }

  void _onNativeEvent(TtsEvent event) {
    switch (event.code) {
      case TtsEventCode.presentationStarted:
        _onPresentationEvent(event, started: true);
        return;
      case TtsEventCode.presentationEnded:
        _onPresentationEvent(event, started: false);
        return;
      case TtsEventCode.speakFinished:
        final Completer<bool>? done = _nativeDone;
        if (done != null && !done.isCompleted) done.complete(true);
      case TtsEventCode.speakError:
        AppLogger.instance.w(
          '${TtsEventCode.speakError} detail=${event.detail ?? 'none'}',
          tag: LogTag.model,
        );
        final Completer<bool>? done = _nativeDone;
        if (done != null && !done.isCompleted) done.complete(false);
      case TtsEventCode.engineOfflineUnavailable:
      case TtsEventCode.packLoadFailed:
        // 原生侧离线不可用：只记码，回退由下一次合成时的探测完成。
        AppLogger.instance.i(
          '${event.code} detail=${event.detail ?? 'none'}',
          tag: LogTag.model,
        );
      default:
        AppLogger.instance.d(event.code, tag: LogTag.model);
    }
  }
}
