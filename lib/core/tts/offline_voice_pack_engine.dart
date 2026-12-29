/// 离线语音包引擎（计划 §一.1、§九.3）。
///
/// 权重加载与推理都在原生侧（sherpa-onnx JNI），Dart 只负责三件事：
/// 告诉原生包在哪、让它加载、让它念。Dart 不引入任何 sherpa 包。
///
/// ## 不可用就报不可用
///
/// `x86_64` 模拟器上没有 `arm64-v8a` 的原生库，引擎探测会回
/// `offline=false`。此时 [probe] 必须如实返回不可用并记
/// `tts.probe.unsupported`——**不假装可用**，否则用户会看到喇叭
/// 亮着却一点声音都没有，那比直接回退系统语音更糟。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../logging/app_logger.dart';
import 'tts_audio_client.dart';
import 'tts_engine.dart';
import 'tts_event_codes.dart';
import 'tts_models.dart';
import 'voice_pack_installer.dart';

/// 离线包引擎。
class OfflineVoicePackTtsEngine implements TtsEngine {
  OfflineVoicePackTtsEngine({
    required TtsAudioClient client,
    required Future<String> Function() supportDir,
    required String activePackId,
    String? speakerId,
  }) : _audio = client,
       _supportDirectory = supportDir,
       _packId = activePackId,
       _speaker = speakerId;

  final TtsAudioClient _audio;
  final Future<String> Function() _supportDirectory;
  final String _packId;
  final String? _speaker;

  bool _loaded = false;
  bool _disposed = false;
  Completer<void>? _utteranceDone;

  /// 语音包根目录名（与 `lib/present/voice_pack_paths.dart` 的 voices 目录一致）。
  static const String voicesDirName = 'voices';

  @override
  TtsEngineKind get kind => TtsEngineKind.offline;

  /// 包 id 为空视为未安装：空串会让路径拼成只有根目录的坏路径。
  bool get hasPack => _packId.trim().isNotEmpty;

  @override
  Future<TtsEngineStatus> probe() async {
    if (!hasPack) {
      return const TtsEngineStatus.unavailable(TtsEngineKind.offline);
    }
    final TtsEngineProbe probe = await _audio.engineProbe();
    if (!probe.offline) {
      AppLogger.instance.i(
        '${TtsEventCode.probeUnsupported} reason=${probe.offlineReason ?? 'unknown'}',
        tag: LogTag.model,
      );
      return const TtsEngineStatus.unavailable(
        TtsEngineKind.offline,
        eventCode: TtsEventCode.probeUnsupported,
      );
    }
    return const TtsEngineStatus.ready(TtsEngineKind.offline);
  }

  /// 让原生加载权重。失败返回 `false`，由选择器回退系统语音。
  Future<bool> ensureLoaded() async {
    if (_loaded || _disposed) return _loaded;
    final TtsEngineProbe probe = await _audio.engineProbe();
    if (!probe.offline) {
      AppLogger.instance.i(
        '${TtsEventCode.probeUnsupported} reason=${probe.offlineReason ?? 'unknown'}',
        tag: LogTag.model,
      );
      return false;
    }
    final String support = (await _supportDirectory()).trim();
    if (support.isEmpty) return false;
    final String packRoot =
        '$support/$voicesDirName/${_packId.trim()}';
    final ({String modelFile, String tokens, String? lexicon}) files =
        _resolvePackFiles(packRoot);
    final TtsPackLoadResult result = await _audio.packLoad(
      packRoot: packRoot,
      modelFile: files.modelFile,
      tokens: files.tokens,
      lexicon: files.lexicon,
    );
    _loaded = result.ok;
    return _loaded;
  }

  ({String modelFile, String tokens, String? lexicon}) _resolvePackFiles(
    String packRoot,
  ) {
    String modelFile = '$packRoot/${VoicePackLayout.modelFileName}';
    final String tokens = '$packRoot/${VoicePackLayout.tokensFileName}';
    String? lexicon;
    final Directory dir = Directory(packRoot);
    if (dir.existsSync()) {
      if (!File(modelFile).existsSync()) {
        final List<File> onnxFiles = dir
            .listSync(followLinks: false)
            .whereType<File>()
            .where((File f) => f.path.toLowerCase().endsWith('.onnx'))
            .toList()
          ..sort((File a, File b) => a.path.compareTo(b.path));
        if (onnxFiles.isNotEmpty) {
          modelFile = onnxFiles.first.path;
        }
      }
      final File lexiconFile = File('$packRoot/lexicon.txt');
      if (lexiconFile.existsSync()) {
        lexicon = lexiconFile.path;
      }
    }
    return (modelFile: modelFile, tokens: tokens, lexicon: lexicon);
  }

  /// 离线引擎在原生侧出声：Dart 只把文本交过去并等播完事件。
  @override
  bool get playsAudioNatively => true;

  /// 交给原生播报。返回的流为空——声音不经过 Dart。
  ///
  /// 完成信号由 `tts.speak.finished` 事件给出，门面通过
  /// [utteranceFinished] 收到。
  @override
  Future<Stream<Uint8List>> synthesize(
    String text, {
    String? voice,
    double rate = 1.0,
  }) async {
    if (text.trim().isEmpty || _disposed) {
      return const Stream<Uint8List>.empty();
    }
    if (!await ensureLoaded()) {
      throw StateError(TtsEventCode.packLoadFailed);
    }
    _utteranceDone = Completer<void>();
    final int speakerId = _parseSpeakerId(_speaker ?? voice);
    final bool ok = await _audio.packSpeak(
      text: text,
      speakerId: speakerId,
      speed: rate,
    );
    if (!ok) {
      _completeUtterance();
      throw StateError(TtsEventCode.speakError);
    }
    return const Stream<Uint8List>.empty();
  }

  static int _parseSpeakerId(String? raw) {
    if (raw == null) return 0;
    final int? parsed = int.tryParse(raw.trim());
    if (parsed == null || parsed < 0) return 0;
    return parsed;
  }

  /// 当前这条播完了（由门面在收到 `tts.speak.finished` 时调用）。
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
    unawaited(_audio.packUnload());
  }

  void _completeUtterance() {
    final Completer<void>? done = _utteranceDone;
    _utteranceDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }
}
