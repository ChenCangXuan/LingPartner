import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import 'image_processor.dart';

/// 原图磁盘缓存层。
///
/// 首次访问原图时，按目标宽度降采样解码后缓存到磁盘。
/// LRU 淘汰策略：总大小超过 [maxCacheBytes] 时按最后访问时间清理。
class OriginalImageCache {
  final String cacheDir;
  final int maxCacheBytes;

  OriginalImageCache({required this.cacheDir, this.maxCacheBytes = 100 << 20});

  static Future<OriginalImageCache> create() async {
    final appDir = await getApplicationDocumentsDirectory();
    final cacheDir = '${appDir.path}/file_library_cache';
    return OriginalImageCache(cacheDir: cacheDir);
  }

  String _cacheKey(String uri, int targetWidth, bool trim) {
    final hash = sha256.convert(utf8.encode('$uri@$targetWidth@$trim'));
    return '$cacheDir/$hash.bin';
  }

  /// 读缓存或加载原图降采样。
  ///
  /// [loader] 从热层读取原图字节的函数，仅缓存未命中时调用。
  /// [trim] 是否在处理时裁剪黑边（热层图片缩略图建议 true，根治长图黑边）。
  /// 返回 null 当且仅当 [loader] 返回 null。
  /// 当 [loader] 返回的字节无法解码为图片时，缓存并返回原字节。
  Future<Uint8List?> getOrLoad(
    String uri, {
    required Future<Uint8List?> Function(String uri) loader,
    int targetWidth = 400,
    bool trim = false,
  }) async {
    final cacheFile = File(_cacheKey(uri, targetWidth, trim));

    // 缓存命中
    if (await cacheFile.exists()) {
      await cacheFile.setLastAccessed(DateTime.now());
      return await cacheFile.readAsBytes();
    }

    // 缓存未命中，加载原图
    final original = await loader(uri);
    if (original == null) return null;

    // 用 ImageProcessor 在 isolate 内 decode → trim(可选) → resize → encode
    // 单次处理完成 trim + resize，避免双重 decode/encode。
    // ImageProcessor 内置 in-memory LRU，重复访问不再读盘
    final result = await ImageProcessor.instance.process(
      source: original,
      targetWidth: targetWidth,
      trim: trim,
      quality: 85,
    );

    final encoded = result.isSuccess ? result.bytes : original;

    // 写入缓存
    await Directory(cacheDir).create(recursive: true);
    await cacheFile.writeAsBytes(encoded);

    // 检查并清理超限缓存
    await _evictIfOverflow();

    return encoded;
  }

  /// 清空缓存。
  Future<void> clear() async {
    final dir = Directory(cacheDir);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
      await dir.create(recursive: true);
    }
  }

  /// 当前缓存大小（字节）。
  Future<int> cacheSizeBytes() async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return 0;
    int total = 0;
    await for (final entity in dir.list()) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  /// LRU 淘汰：超过 [maxCacheBytes] 时按最后访问时间清理。
  Future<void> _evictIfOverflow() async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return;

    final files = <File>[];
    await for (final entity in dir.list()) {
      if (entity is File) files.add(entity);
    }

    int total = 0;
    for (final f in files) {
      total += await f.length();
    }
    if (total <= maxCacheBytes) return;

    // 按最后访问时间排序，删除最旧的
    files.sort((a, b) =>
        a.statSync().accessed.compareTo(b.statSync().accessed));

    for (final f in files) {
      if (total <= maxCacheBytes) break;
      total -= await f.length();
      await f.delete();
    }
  }
}

