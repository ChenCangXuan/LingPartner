
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:pool/pool.dart';

import '../../core/logging/app_logger.dart';
import 'image_edge_trimmer.dart';

/// 图片处理结果（isolate 返回，可序列化）。
class ProcessedImage {
  final Uint8List bytes;
  final int width;
  final int height;
  final bool trimmed;
  final String? error;

  const ProcessedImage({
    required this.bytes,
    required this.width,
    required this.height,
    required this.trimmed,
    this.error,
  });

  bool get isSuccess => error == null;

  static ProcessedImage failure(String message) => ProcessedImage(
        bytes: Uint8List(0),
        width: 0,
        height: 0,
        trimmed: false,
        error: message,
      );
}

/// isolate 内处理的参数（可序列化）。
class _ProcessParams {
  final Uint8List source;
  final int targetWidth;
  final bool trim;
  final int quality;
  const _ProcessParams(this.source, this.targetWidth, this.trim, this.quality);
}

/// 统一图片处理服务。
///
/// 在 isolate 内执行 decode → resize → trim(可选) → encodeJpg，
/// 内置 in-memory LRU（maxEntries=20）和并发上限（2）。
class ImageProcessor {
  ImageProcessor._();
  static final ImageProcessor instance = ImageProcessor._();

  static const int _maxCacheEntries = 20;
  static const int _maxConcurrency = 2;

  // in-memory LRU：key = sha256(source)+targetWidth+trim+quality
  // Dart Map 字面量默认保留插入顺序（LinkedHashMap），remove+重加即移到末尾。
  final Map<String, ProcessedImage> _cache = {};
  // PDF 首页缓存：key = cacheKey（通常为原始 uri），跨 widget 生命周期复用。
  final Map<String, ProcessedImage> _pdfCache = {};
  final Pool _pool = Pool(_maxConcurrency);

  String _cacheKey(Uint8List source, int targetWidth, bool trim, int quality) {
    final hash = sha256.convert(source).toString();
    return '${hash.substring(0, 16)}@${targetWidth}_${trim}_$quality';
  }

  /// 统一入口：decode → resize → trim(可选) → encodeJpg。
  Future<ProcessedImage> process({
    required Uint8List source,
    int targetWidth = 0,
    bool trim = false,
    int quality = 85,
  }) async {
    final key = _cacheKey(source, targetWidth, trim, quality);
    final cached = _cache[key];
    if (cached != null) {
      // LRU：移到末尾
      _cache.remove(key);
      _cache[key] = cached;
      return cached;
    }

    final result = await _pool.withResource(() => compute(
          _processInIsolate,
          _ProcessParams(source, targetWidth, trim, quality),
        ));

    if (result.isSuccess && _cache.length >= _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    if (result.isSuccess) {
      _cache[key] = result;
    }
    return result;
  }

  /// PDF 首页提取（主 isolate 调用平台插件，提取后在 isolate 内解码宽高）。
  /// [pdfPath] PDF 文件路径（通常是临时文件）。
  /// [cacheKey] 缓存键（通常为原始 uri），跨 widget 生命周期复用提取结果。
  ///   传 null 则不缓存。同一 cacheKey 再次访问直接命中内存缓存，跳过平台调用与 I/O。
  /// 直接返回提取的原始字节（不做 resize/re-encode），由调用方决定是否缩放。
  Future<ProcessedImage> extractPdfFirstPage({
    required String pdfPath,
    String? cacheKey,
  }) async {
    // 命中缓存直接返回（LRU 移到末尾）
    if (cacheKey != null) {
      final cached = _pdfCache[cacheKey];
      if (cached != null) {
        _pdfCache.remove(cacheKey);
        _pdfCache[cacheKey] = cached;
        return cached;
      }
    }

    // **PDF 首页提取尚未迁移**（`PdfPageRenderer` 依赖 `dart_mupdf_donut` 平台插件）。
    //
    // 旧实现走 `PdfPageRenderer.extractPageImage(pdfPath, 0)`，那是原生插件调用。
    // 本工程暂未引入该插件，所以这里**显式返回失败**而不是：
    // - 删掉方法（调用方编译不过，等于把缺口藏进编译期）；
    // - 返回空字节（调用方会以为「PDF 没有首页图」，那是假事实）。
    //
    // 要支持 PDF 首页缩略图，先迁 `PdfPageRenderer` 与 `dart_mupdf_donut`。
    AppLogger.instance.w(
      'PDF 首页提取未迁移（需先迁 PdfPageRenderer）',
      tag: LogTag.file,
    );
    return ProcessedImage.failure('pdf-renderer-not-migrated');
  }
}

/// isolate 入口函数（顶层，供 compute 调用）。
ProcessedImage _processInIsolate(_ProcessParams params) {
  try {
    img.Image? decoded;
    try {
      decoded = img.decodeImage(params.source);
    } catch (_) {
      decoded = null;
    }
    if (decoded == null || decoded.width == 0 || decoded.height == 0) {
      return ProcessedImage.failure('无法解码图片');
    }

    img.Image working = decoded;
    bool trimmed = false;
    if (params.trim) {
      final t = ImageEdgeTrimmer.trimImagePackage(working);
      if (!identical(t, working)) trimmed = true;
      working = t;
    }

    if (params.targetWidth > 0 && working.width > params.targetWidth) {
      working = img.copyResize(working, width: params.targetWidth);
    }

    final encoded =
        Uint8List.fromList(img.encodeJpg(working, quality: params.quality));
    return ProcessedImage(
      bytes: encoded,
      width: working.width,
      height: working.height,
      trimmed: trimmed,
    );
  } catch (e) {
    return ProcessedImage.failure('处理失败: $e');
  }
}

/// isolate 入口函数：仅解码得到宽高，不 resize 不 encode。
///
/// **当前无调用点**：它只服务 PDF 首页提取（`processPdfPage`），而那条链
/// 因 `PdfPageRenderer` 未迁移而暂时返回失败。保留函数体是为了迁
/// `PdfPageRenderer` 时不必重写它——**不是死代码，是待接线件**。
// ignore: unused_element
({int width, int height})? _decodeDimensionsInIsolate(Uint8List bytes) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    return (width: decoded.width, height: decoded.height);
  } catch (_) {
    return null;
  }
}
