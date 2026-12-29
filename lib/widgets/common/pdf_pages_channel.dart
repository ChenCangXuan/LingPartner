/// Android 原生 PDF 逐页渲染 Dart 通道封装（`dshpartner/pdf_pages`，§2.1 第 3 条）。
///
/// 对接 `android/app/src/main/kotlin/com/dshpartner/dshpartner/pdf/PdfPages.kt`：
/// - [PdfPagesChannel.pdfInfo] 返回文档代际令牌 `docToken` 与每页逻辑宽高列表；
/// - [PdfPagesChannel.pdfPage] 按需逐页渲染并返回 PNG 字节流；
/// - [PdfPagesChannel.pdfClose] 携带 `docToken` 关闭原生 `PdfRenderer`，防退栈竞态误关新文档；
/// - [evictPdfPageMemoryImage] 供视图层在滑出视野或释放缓存时主动驱逐 `ImageCache` 中的 `MemoryImage`。
library;

import 'dart:typed_data' show Uint8List;

import 'package:flutter/painting.dart' show MemoryImage;
import 'package:flutter/services.dart' show MethodChannel;

/// PDF 单页尺寸（来自 Android `PdfRenderer.Page` 逻辑点尺寸）。
class PdfPageSize {
  const PdfPageSize({required this.width, required this.height});

  final int width;
  final int height;

  double get aspectRatio => width <= 0 || height <= 0 ? 1.0 : width / height;
}

/// 打开一份 PDF 后返回的文档元信息与防竞态代际令牌。
class PdfDocumentInfo {
  const PdfDocumentInfo({required this.docToken, required this.pages});

  /// 本次打开会话的代际令牌，传给 [PdfPagesChannel.pdfClose] 防止延迟关闭误伤后续文档。
  final String docToken;

  /// 各页尺寸（下标即 0-based 页码）。
  final List<PdfPageSize> pages;

  int get pageCount => pages.length;
}

/// 原生 PDF 逐页渲染通道客户端。
class PdfPagesChannel {
  const PdfPagesChannel([MethodChannel? channel])
    : _channel = channel ?? _defaultChannel;

  static const String channelName = 'dshpartner/pdf_pages';

  static const MethodChannel _defaultChannel = MethodChannel(channelName);

  final MethodChannel _channel;

  /// 读取 PDF 页数与各页尺寸，并获取当前打开会话的 `docToken`。
  Future<PdfDocumentInfo> pdfInfo(String path) async {
    final Object? raw = await _channel.invokeMethod<Object?>(
      'pdfInfo',
      <String, Object?>{'path': path},
    );
    if (raw is! Map) {
      throw const FormatException('pdfInfo returned invalid payload');
    }
    final String docToken = (raw['docToken'] as String? ?? '').trim();
    final Object? rawPages = raw['pages'];
    final List<PdfPageSize> pages = <PdfPageSize>[];
    if (rawPages is List) {
      for (final Object? entry in rawPages) {
        if (entry is Map) {
          final int w = (entry['width'] as num?)?.toInt() ?? 0;
          final int h = (entry['height'] as num?)?.toInt() ?? 0;
          pages.add(PdfPageSize(width: w, height: h));
        }
      }
    }
    return PdfDocumentInfo(docToken: docToken, pages: pages);
  }

  /// 按指定目标宽度渲染单页 PDF 并返回 PNG 字节数组。
  Future<Uint8List> pdfPage(
    String path, {
    required int page,
    required int width,
    String? docToken,
  }) async {
    final Uint8List? bytes = await _channel.invokeMethod<Uint8List>(
      'pdfPage',
      <String, Object?>{
        'path': path,
        'page': page,
        'width': width,
        if (docToken != null && docToken.isNotEmpty) 'docToken': docToken,
      },
    );
    if (bytes == null || bytes.isEmpty) {
      throw StateError('pdfPage returned empty bytes for page $page');
    }
    return bytes;
  }

  /// 关闭当前或指定代际令牌对应的原生 `PdfRenderer` 句柄。
  Future<void> pdfClose({String? docToken}) async {
    await _channel.invokeMethod<void>(
      'pdfClose',
      <String, Object?>{
        if (docToken != null && docToken.isNotEmpty) 'docToken': docToken,
      },
    );
  }
}

/// 主动驱逐指定页 PNG 字节对应的 `MemoryImage` 缓存，防止多页 PDF 浏览引发 OOM。
Future<bool> evictPdfPageMemoryImage(Uint8List bytes) =>
    MemoryImage(bytes).evict();
