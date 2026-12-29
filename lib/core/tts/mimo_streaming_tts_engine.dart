/// 云端流式朗读引擎（MiMo SSE，计划 §一.1、§八.3）。
///
/// 请求形态冻结：POST `https://api.xiaomimimo.com/v1/chat/completions`，
/// `Authorization: Bearer <key>`，body 里 `stream: true`、
/// `audio.format: pcm16`，返回逐行 SSE，`choices[0].delta.audio.data`
/// 是 base64 的 PCM16 分片。
///
/// ## 密钥纪律（契约 §1.6.2、§8.20.1）
///
/// 优先使用手填的朗读密钥，其次使用从电脑领取的个人配置。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:dshpartner/bootstrap/edition_ports.dart';
import '../config/router_secret_store.dart';
import '../logging/app_logger.dart';
import 'tts_engine.dart';
import 'tts_event_codes.dart';
import 'tts_models.dart';

/// Keystore 里的密钥键名（**唯一取值处**）。
const String kMiMoTtsApiKeyName = 'tts.mimo.apiKey';
typedef PersonalTtsKeyProvider = Future<String?> Function();

/// 仅个人版可读取设备已授权的语音服务。
Future<String?> defaultPersonalTtsKeyProvider() async =>
    await EditionPorts.owner?.fallbackVoiceKey();

/// 一次云端连通性测试/试听流的响应句柄。
class MiMoCloudTestHandle {
  const MiMoCloudTestHandle({
    required this.result,
    this.audioStream,
  });

  final TtsCloudTestResult result;
  final Stream<Uint8List>? audioStream;
}

/// 云端流式引擎。
class MiMoStreamingTtsEngine implements TtsEngine {
  MiMoStreamingTtsEngine({
    required RouterSecretStore secrets,
    http.Client? client,
    Duration? firstChunkTimeout,
    PersonalTtsKeyProvider? personalKeyProvider,
  }) : _secretStore = secrets,
       _http = client ?? http.Client(),
       _ownsClient = client == null,
       firstChunkTimeout = firstChunkTimeout ?? defaultFirstChunkTimeout,
       _personalKeyProvider = personalKeyProvider ?? defaultPersonalTtsKeyProvider;

  /// 端点（冻结）。
  static const String endpoint =
      'https://api.xiaomimimo.com/v1/chat/completions';

  /// 模型名（冻结）。
  static const String model = 'mimo-v2.5-tts';

  /// 默认音色（与 `TtsSettings.defaultVoiceId` 对齐）。
  static const String defaultVoice = 'mimo_default';

  /// 首包超时默认值（计划 §二.1：默认 3–4 秒，实测基线可调）。
  static const Duration defaultFirstChunkTimeout = Duration(seconds: 4);

  /// 试听与连通性测试的首包超时（略宽容，避免弱网误判）。
  static const Duration testFirstChunkTimeout = Duration(seconds: 10);

  final RouterSecretStore _secretStore;
  final http.Client _http;
  final bool _ownsClient;
  final PersonalTtsKeyProvider _personalKeyProvider;

  /// 首包超时（构造可注入）。
  final Duration firstChunkTimeout;

  StreamSubscription<String>? _activeSub;
  bool _cancelled = false;

  @override
  TtsEngineKind get kind => TtsEngineKind.cloud;

  @override
  bool get playsAudioNatively => false;

  /// 查询当前生效密钥的来源（不回传密钥明文）。
  Future<TtsCloudKeySource> resolveKeySource() async {
    final ({String? key, TtsCloudKeySource source}) resolved =
        await _resolveKey();
    return resolved.source;
  }

  /// 是否已领取朗读密钥，供设置页判断清除手填值后是否还能朗读。
  Future<bool> hasPersonalKey() async {
    final String? personal = await _readPersonalKey();
    return personal != null && personal.isNotEmpty;
  }

  @override
  Future<TtsEngineStatus> probe() async {
    final ({String? key, TtsCloudKeySource source}) resolved =
        await _resolveKey();
    if (resolved.key == null) {
      // 只记码，不记值。
      AppLogger.instance.i(TtsEventCode.cloudAuthFail, tag: LogTag.model);
      return const TtsEngineStatus.notConfigured(
        TtsEngineKind.cloud,
        eventCode: TtsEventCode.cloudAuthFail,
      );
    }
    // 密钥在即视为就绪：真正的可达性由首包判定，不在探测里发一次付费请求。
    return const TtsEngineStatus.ready(TtsEngineKind.cloud);
  }

  @override
  Future<Stream<Uint8List>> synthesize(
    String text, {
    String? voice,
    double rate = 1.0,
  }) async {
    if (text.trim().isEmpty) return const Stream<Uint8List>.empty();

    final ({String? key, TtsCloudKeySource source}) resolved =
        await _resolveKey();
    final String? key = resolved.key;
    if (key == null) {
      AppLogger.instance.w(TtsEventCode.cloudAuthFail, tag: LogTag.model);
      return const Stream<Uint8List>.empty();
    }

    _cancelled = false;
    final String wireVoice = normalizeCloudVoiceId(voice);
    final http.Request request = _buildRequest(
      key: key,
      text: text,
      voice: wireVoice,
    );

    final http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(firstChunkTimeout);
    } on TimeoutException {
      AppLogger.instance.w(TtsEventCode.cloudTimeout, tag: LogTag.model);
      return const Stream<Uint8List>.empty();
    } catch (error) {
      AppLogger.instance.w(
        '${TtsEventCode.cloudNetError} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
      return const Stream<Uint8List>.empty();
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      // 认证失败：不记响应体（可能回显部分请求头）。
      await response.stream.drain<void>().catchError((Object _) {});
      AppLogger.instance.w(TtsEventCode.cloudAuthFail, tag: LogTag.model);
      return const Stream<Uint8List>.empty();
    }
    if (response.statusCode != 200) {
      await response.stream.drain<void>().catchError((Object _) {});
      AppLogger.instance.w(
        '${TtsEventCode.cloudNetError} http=${response.statusCode}',
        tag: LogTag.model,
      );
      return const Stream<Uint8List>.empty();
    }

    return _decode(response.stream, timeout: firstChunkTimeout);
  }

  /// 发起一次真实云端流式合成，校验首个音频分片到达并返回首包耗时与音频流。
  ///
  /// [apiKeyOverride] 非空时直接测试该临时密钥（不落盘），为空则测试当前生效密钥。
  Future<MiMoCloudTestHandle> testConnection({
    String? apiKeyOverride,
    String? voice,
    String sampleText = '你好，云端朗读连接正常。',
    Duration? timeout,
  }) async {
    final String trimmedOverride = (apiKeyOverride ?? '').trim();
    final String? key;
    final TtsCloudKeySource source;
    if (trimmedOverride.isNotEmpty) {
      key = trimmedOverride;
      source = TtsCloudKeySource.user;
    } else {
      final ({String? key, TtsCloudKeySource source}) resolved =
          await _resolveKey();
      key = resolved.key;
      source = resolved.source;
    }

    if (key == null || key.isEmpty) {
      AppLogger.instance.w(TtsEventCode.cloudAuthFail, tag: LogTag.model);
      return const MiMoCloudTestHandle(
        result: TtsCloudTestResult(
          ok: false,
          keySource: TtsCloudKeySource.none,
          errorKind: TtsCloudTestErrorKind.notConfigured,
        ),
      );
    }

    final Duration effectiveTimeout = timeout ?? testFirstChunkTimeout;
    final Stopwatch sw = Stopwatch()..start();
    _cancelled = false;
    final String wireVoice = normalizeCloudVoiceId(voice);
    final http.Request request = _buildRequest(
      key: key,
      text: sampleText,
      voice: wireVoice,
    );

    final http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(effectiveTimeout);
    } on TimeoutException {
      AppLogger.instance.w(TtsEventCode.cloudTimeout, tag: LogTag.model);
      return MiMoCloudTestHandle(
        result: TtsCloudTestResult(
          ok: false,
          keySource: source,
          errorKind: TtsCloudTestErrorKind.timeout,
        ),
      );
    } catch (error) {
      AppLogger.instance.w(
        '${TtsEventCode.cloudNetError} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
      return MiMoCloudTestHandle(
        result: TtsCloudTestResult(
          ok: false,
          keySource: source,
          errorKind: TtsCloudTestErrorKind.networkError,
        ),
      );
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      await response.stream.drain<void>().catchError((Object _) {});
      AppLogger.instance.w(TtsEventCode.cloudAuthFail, tag: LogTag.model);
      return MiMoCloudTestHandle(
        result: TtsCloudTestResult(
          ok: false,
          keySource: source,
          errorKind: TtsCloudTestErrorKind.authFail,
          httpStatus: response.statusCode,
        ),
      );
    }
    if (response.statusCode != 200) {
      await response.stream.drain<void>().catchError((Object _) {});
      AppLogger.instance.w(
        '${TtsEventCode.cloudNetError} http=${response.statusCode}',
        tag: LogTag.model,
      );
      return MiMoCloudTestHandle(
        result: TtsCloudTestResult(
          ok: false,
          keySource: source,
          errorKind: TtsCloudTestErrorKind.serviceError,
          httpStatus: response.statusCode,
        ),
      );
    }

    // 读取直到拿到首个非空 PCM 分片，再把首片与剩余分片拼成一条连续流返回播放。
    final StreamController<Uint8List> out = StreamController<Uint8List>();
    final Completer<TtsCloudTestResult> firstResult =
        Completer<TtsCloudTestResult>();
    bool firstSeen = false;
    bool done = false;

    Future<void> finish({TtsCloudTestErrorKind? failure}) async {
      if (done) return;
      done = true;
      final StreamSubscription<String>? sub = _activeSub;
      _activeSub = null;
      if (!firstResult.isCompleted) {
        firstResult.complete(
          TtsCloudTestResult(
            ok: false,
            keySource: source,
            errorKind:
                failure ??
                (_cancelled
                    ? TtsCloudTestErrorKind.cancelled
                    : TtsCloudTestErrorKind.emptyAudio),
          ),
        );
      }
      if (!out.isClosed) {
        unawaited(out.close());
      }
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
    }

    _activeSub = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .timeout(effectiveTimeout)
        .listen(
          (String line) {
            if (done || _cancelled) {
              unawaited(finish(failure: TtsCloudTestErrorKind.cancelled));
              return;
            }
            final String trimmed = line.trim();
            if (trimmed.isEmpty || !trimmed.startsWith('data:')) return;
            final String data = trimmed.substring(5).trim();
            if (data == '[DONE]') {
              unawaited(finish());
              return;
            }
            final Uint8List? chunk = _parseChunk(data);
            if (chunk == null || chunk.isEmpty) return;
            if (!firstSeen) {
              firstSeen = true;
              sw.stop();
              AppLogger.instance.i(
                TtsEventCode.cloudFirstChunk,
                tag: LogTag.model,
              );
              if (!firstResult.isCompleted) {
                firstResult.complete(
                  TtsCloudTestResult(
                    ok: true,
                    keySource: source,
                    firstChunkMs: sw.elapsedMilliseconds,
                    pcmBytes: chunk.length,
                  ),
                );
              }
            }
            if (!out.isClosed) out.add(chunk);
          },
          onError: (Object error) {
            final bool isTimeout = error is TimeoutException;
            AppLogger.instance.w(
              '${isTimeout ? TtsEventCode.cloudTimeout : TtsEventCode.cloudNetError}'
              ' ${AppLogger.summarizeError(error)}',
              tag: LogTag.model,
            );
            unawaited(
              finish(
                failure: isTimeout
                    ? TtsCloudTestErrorKind.timeout
                    : TtsCloudTestErrorKind.networkError,
              ),
            );
          },
          onDone: () => unawaited(finish()),
          cancelOnError: true,
        );

    out.onCancel = () async {
      await finish(failure: TtsCloudTestErrorKind.cancelled);
    };

    final TtsCloudTestResult head = await firstResult.future;
    if (!head.ok) {
      if (!out.isClosed) unawaited(out.close());
      return MiMoCloudTestHandle(result: head);
    }
    return MiMoCloudTestHandle(result: head, audioStream: out.stream);
  }

  @override
  Future<void> cancel() async {
    _cancelled = true;
    final StreamSubscription<String>? sub = _activeSub;
    _activeSub = null;
    if (sub != null) await sub.cancel();
  }

  @override
  void dispose() {
    unawaited(cancel());
    if (_ownsClient) _http.close();
  }

  // ---------------------------------------------------------------------------

  http.Request _buildRequest({
    required String key,
    required String text,
    required String voice,
  }) {
    final String payload = jsonEncode(<String, Object?>{
      'model': model,
      'stream': true,
      'messages': <Object?>[
        <String, Object?>{'role': 'assistant', 'content': text},
      ],
      'audio': <String, Object?>{'voice': voice, 'format': 'pcm16'},
    });
    return http.Request('POST', Uri.parse(endpoint))
      ..headers['Authorization'] = 'Bearer $key'
      ..headers['Content-Type'] = 'application/json'
      ..body = payload;
  }

  Future<({String? key, TtsCloudKeySource source})> _resolveKey() async {
    try {
      final String? userKey = await _secretStore.read(kMiMoTtsApiKeyName);
      final String trimmedUser = (userKey ?? '').trim();
      if (trimmedUser.isNotEmpty) {
        return (key: trimmedUser, source: TtsCloudKeySource.user);
      }
    } catch (error) {
      AppLogger.instance.w(
        '${TtsEventCode.cloudAuthFail} ${AppLogger.summarizeError(error)}',
        tag: LogTag.model,
      );
    }
    final String? personal = await _readPersonalKey();
    if (personal != null && personal.isNotEmpty) {
      return (key: personal, source: TtsCloudKeySource.personal);
    }
    return (key: null, source: TtsCloudKeySource.none);
  }

  Future<String?> _readPersonalKey() async {
    try {
      final String? raw = await _personalKeyProvider();
      final String trimmed = (raw ?? '').trim();
      return trimmed.isEmpty ? null : trimmed;
    } catch (_) {
      return null;
    }
  }

  /// 把 SSE 字节流解成 PCM 分片流。
  Stream<Uint8List> _decode(
    Stream<List<int>> bytes, {
    required Duration timeout,
  }) {
    final StreamController<Uint8List> controller =
        StreamController<Uint8List>();
    bool firstChunkSeen = false;
    bool done = false;

    Future<void> finish() async {
      if (done) return;
      done = true;
      final StreamSubscription<String>? sub = _activeSub;
      _activeSub = null;
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
    }

    controller.onListen = () {
      _activeSub = bytes
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(timeout)
          .listen(
            (String line) {
              if (done || _cancelled) return;
              final String trimmed = line.trim();
              if (trimmed.isEmpty) return;
              if (!trimmed.startsWith('data:')) return;
              final String data = trimmed.substring(5).trim();
              if (data == '[DONE]') {
                unawaited(finish());
                return;
              }
              final Uint8List? chunk = _parseChunk(data);
              if (chunk == null || chunk.isEmpty) return;
              if (!firstChunkSeen) {
                firstChunkSeen = true;
                // 首包到达是「云端真的能用」的唯一证据。
                AppLogger.instance.i(
                  TtsEventCode.cloudFirstChunk,
                  tag: LogTag.model,
                );
              }
              if (!controller.isClosed) controller.add(chunk);
            },
            onError: (Object error) {
              if (done) return;
              final bool isTimeout = error is TimeoutException;
              AppLogger.instance.w(
                '${isTimeout ? TtsEventCode.cloudTimeout : TtsEventCode.cloudNetError}'
                ' ${AppLogger.summarizeError(error)}',
                tag: LogTag.model,
              );
              unawaited(finish());
            },
            onDone: () => unawaited(finish()),
            cancelOnError: true,
          );
    };
    controller.onCancel = () async {
      done = true;
      await _activeSub?.cancel();
      _activeSub = null;
    };
    return controller.stream;
  }

  /// 解析一行 SSE 数据里的音频分片。
  ///
  /// 结构：`choices[0].delta.audio.data`（base64 PCM16）。
  /// 只取音频，不碰正文增量——正文是给屏幕的，不是给耳朵的。
  Uint8List? _parseChunk(String data) {
    Object? root;
    try {
      root = jsonDecode(data);
    } on FormatException {
      return null;
    }
    if (root is! Map) return null;
    final Object? choices = root['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final Object? first = choices.first;
    if (first is! Map) return null;
    final Object? delta = first['delta'];
    if (delta is! Map) return null;
    final Object? audio = delta['audio'];
    if (audio is! Map) return null;
    final Object? b64 = audio['data'];
    if (b64 is! String || b64.isEmpty) return null;
    try {
      return base64Decode(b64);
    } on FormatException {
      return null;
    }
  }
}
