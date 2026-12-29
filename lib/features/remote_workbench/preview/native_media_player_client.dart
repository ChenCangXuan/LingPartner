/// Android 原生音视频纹理播放与单飞首帧抽帧通道客户端（`dshpartner/media_playback`，总方案 §2.1 #4）。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/services.dart';

/// 已就绪的原生播放句柄（视频持有 Flutter 纹理 id，音频仅用负值内部 id）。
class NativeMediaHandle {
  const NativeMediaHandle({
    required this.textureId,
    required this.width,
    required this.height,
    required this.durationMs,
    required this.rotation,
    required this.isAudio,
  });

  final int textureId;
  final int width;
  final int height;
  final int durationMs;
  final int rotation;
  final bool isAudio;

  bool get hasVideoSurface => !isAudio && textureId >= 0 && width > 0 && height > 0;
}

/// 原生播放器实时播放状态快照。
class NativeMediaPlaybackState {
  const NativeMediaPlaybackState({
    required this.positionMs,
    required this.durationMs,
    required this.playing,
    required this.completed,
  });

  static const NativeMediaPlaybackState empty = NativeMediaPlaybackState(
    positionMs: 0,
    durationMs: 0,
    playing: false,
    completed: false,
  );

  final int positionMs;
  final int durationMs;
  final bool playing;
  final bool completed;
}

/// 原生音视频纹理播放与后台单飞首帧抽帧客户端。
class NativeMediaPlayerClient {
  NativeMediaPlayerClient({
    MethodChannel? channel,
    this.forcePlatformSupported,
  }) : _channel = channel ?? const MethodChannel(kChannelName);

  static const String kChannelName =
      'dshpartner/media_playback'; // endpoint-exempt: Android MethodChannel 通道名，非远控端点
  static const int _kMaxPosterCacheEntries = 32;

  static final NativeMediaPlayerClient shared = NativeMediaPlayerClient();

  final MethodChannel _channel;
  final bool? forcePlatformSupported;
  final Map<String, Future<Uint8List?>> _posterInFlight =
      <String, Future<Uint8List?>>{};
  final LinkedHashMap<String, Uint8List> _posterCache =
      LinkedHashMap<String, Uint8List>();

  bool get isSupported => forcePlatformSupported ?? Platform.isAndroid;

  /// 打开本地音视频文件并返回原生纹理播放句柄；非 Android 或解码不支持时返回 `null` 触发回退。
  Future<NativeMediaHandle?> open(String localPath, {required bool isAudio}) async {
    if (!isSupported) return null;
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMethod<Map<Object?, Object?>>('open', <String, Object?>{
            'path': localPath,
            'audio': isAudio,
          });
      if (raw == null) return null;
      final int? textureId = (raw['textureId'] as num?)?.toInt();
      if (textureId == null) return null;
      return NativeMediaHandle(
        textureId: textureId,
        width: (raw['width'] as num?)?.toInt() ?? 0,
        height: (raw['height'] as num?)?.toInt() ?? 0,
        durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
        rotation: (raw['rotation'] as num?)?.toInt() ?? 0,
        isAudio: isAudio,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<void> play(int textureId) async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('play', <String, Object?>{
      'textureId': textureId,
    });
  }

  Future<void> pause(int textureId) async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('pause', <String, Object?>{
      'textureId': textureId,
    });
  }

  Future<void> seek(int textureId, int positionMs) async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('seek', <String, Object?>{
      'textureId': textureId,
      'positionMs': positionMs,
    });
  }

  Future<void> setSpeed(int textureId, double speed) async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('speed', <String, Object?>{
      'textureId': textureId,
      'speed': speed,
    });
  }

  Future<NativeMediaPlaybackState?> state(int textureId) async {
    if (!isSupported) return null;
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMethod<Map<Object?, Object?>>('state', <String, Object?>{
            'textureId': textureId,
          });
      if (raw == null) return null;
      return NativeMediaPlaybackState(
        positionMs: (raw['positionMs'] as num?)?.toInt() ?? 0,
        durationMs: (raw['durationMs'] as num?)?.toInt() ?? 0,
        playing: raw['playing'] == true,
        completed: raw['completed'] == true,
      );
    } on Object {
      return null;
    }
  }

  Future<void> close(int textureId) async {
    if (!isSupported) return;
    try {
      await _channel.invokeMethod<void>('close', <String, Object?>{
        'textureId': textureId,
      });
    } on Object {
      // 关闭失败不阻断页面销毁。
    }
  }

  /// 按路径单飞抽取视频首帧 JPEG（并发同路径合并为一次原生调用并按 LRU 缓存）。
  Future<Uint8List?> extractFirstFrame(
    String localPath, {
    int maxEdge = 512,
  }) {
    if (!isSupported || localPath.trim().isEmpty) {
      return Future<Uint8List?>.value(null);
    }
    final String key = '$localPath|$maxEdge';
    final Uint8List? cached = _posterCache.remove(key);
    if (cached != null) {
      _posterCache[key] = cached;
      return Future<Uint8List?>.value(cached);
    }
    final Future<Uint8List?>? running = _posterInFlight[key];
    if (running != null) return running;

    final Future<Uint8List?> task = _invokeExtractFirstFrame(
      localPath,
      maxEdge: maxEdge,
    ).then((Uint8List? bytes) {
      if (bytes != null && bytes.isNotEmpty) {
        _posterCache[key] = bytes;
        while (_posterCache.length > _kMaxPosterCacheEntries) {
          _posterCache.remove(_posterCache.keys.first);
        }
      }
      return bytes;
    }).whenComplete(() {
      _posterInFlight.remove(key);
    });
    _posterInFlight[key] = task;
    return task;
  }

  Future<Uint8List?> _invokeExtractFirstFrame(
    String localPath, {
    required int maxEdge,
  }) async {
    try {
      final Uint8List? bytes = await _channel.invokeMethod<Uint8List>(
        'extractFirstFrame',
        <String, Object?>{'path': localPath, 'maxEdge': maxEdge},
      );
      return bytes != null && bytes.isNotEmpty ? bytes : null;
    } on Object {
      return null;
    }
  }

  void clearPosterCache() {
    _posterCache.clear();
  }
}
