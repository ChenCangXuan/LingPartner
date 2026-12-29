/// PDF 原生分页渲染通道客户端（与 `WT-014` `PdfPages.kt` 契约逐字对齐）与零拷贝保存/分享辅助。
library;

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

import '../../../services/file_library/file_open_channel.dart';

/// 单页 PDF 尺寸（PDF 点单位）。
class PdfPageMetric {
  const PdfPageMetric({required this.width, required this.height});

  final int width;
  final int height;

  double get aspectRatio {
    if (width > 0 && height > 0) return width / height;
    return 0.707;
  }
}

/// 打开一份 PDF 文档后的元信息（含防退栈竞态的文档代号 `docToken`）。
class PdfDocumentDescriptor {
  const PdfDocumentDescriptor({required this.docToken, required this.pages});

  final String docToken;
  final List<PdfPageMetric> pages;
}

/// 驱动 Android 原生 `PdfPages.kt` 的 Dart 侧窄客户端。
///
/// 通道契约与 `WT-014` 对齐：
/// - Channel: `dshpartner/pdf_pages`
/// - `pdfInfo`: `{"path": String}` -> `{"docToken": String, "pages": [{"width": int, "height": int}, ...]}`
/// - `pdfPage`: `{"path": String, "page": int, "width": int, "docToken": String?}` -> `Uint8List`
/// - `pdfClose`: `{"docToken": String?}` -> `null`
class PdfPagesClient {
  PdfPagesClient({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);

  static const String channelName = 'dshpartner/pdf_pages'; // endpoint-exempt: Android MethodChannel 通道名，非远控端点

  final MethodChannel _channel;

  Future<PdfDocumentDescriptor> pdfInfo(String path) async {
    final Object? raw = await _channel.invokeMethod<Object?>(
      'pdfInfo',
      <String, Object?>{'path': path},
    );
    if (raw is Map) {
      final String docToken = (raw['docToken'] as String?) ?? path;
      final Object? rawPages = raw['pages'];
      return PdfDocumentDescriptor(
        docToken: docToken,
        pages: _parsePages(rawPages),
      );
    }
    if (raw is List) {
      return PdfDocumentDescriptor(docToken: path, pages: _parsePages(raw));
    }
    throw PlatformException(
      code: 'PDF_INFO_INVALID',
      message: '未能读取 PDF 页面信息',
    );
  }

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
        'docToken': ?docToken,
      },
    );
    if (bytes == null || bytes.isEmpty) {
      throw PlatformException(
        code: 'PDF_PAGE_EMPTY',
        message: '该页渲染为空',
      );
    }
    return bytes;
  }

  Future<void> pdfClose({String? docToken}) async {
    try {
      await _channel.invokeMethod<void>('pdfClose', <String, Object?>{
        'docToken': ?docToken,
      });
    } on MissingPluginException {
      // 非 Android 或测试桩未注册通道时静默忽略。
    } on PlatformException {
      // 关闭失败不阻断页面退出。
    }
  }

  /// 页面滑出视口时立即驱逐对应 `MemoryImage` 解码缓存，防止长 PDF OOM。
  static void evictPageImage(MemoryImage? provider) {
    if (provider == null) return;
    try {
      provider.evict();
    } on Object {
      // 图片缓存可能已释放，安全忽略。
    }
  }

  static List<PdfPageMetric> _parsePages(Object? raw) {
    if (raw is! List) return const <PdfPageMetric>[];
    final List<PdfPageMetric> out = <PdfPageMetric>[];
    for (final Object? item in raw) {
      if (item is Map) {
        final int w = (item['width'] as num?)?.toInt() ?? 595;
        final int h = (item['height'] as num?)?.toInt() ?? 842;
        out.add(PdfPageMetric(width: w, height: h));
      }
    }
    return out;
  }
}

/// 预览页底部/顶栏的保存到下载、零拷贝分享与外部应用打开封装。
class PreviewFileActionsChannel {
  PreviewFileActionsChannel({
    FileOpenChannel? fileOpen,
    MethodChannel? rawChannel,
  }) : _fileOpen = fileOpen ?? FileOpenChannel(channel: rawChannel),
       _rawChannel =
           rawChannel ?? const MethodChannel(FileOpenChannel.channelName);

  final FileOpenChannel _fileOpen;
  final MethodChannel _rawChannel;

  Future<FileOpenResult> openExternal(String localPath, {String? title}) =>
      _fileOpen.openFile(localPath, title: title);

  Future<FileOpenResult> shareFile(
    String localPath, {
    String? title,
    String? mime,
  }) => _fileOpen.shareFile(localPath, title: title, mime: mime);

  /// 调用 `FileOpenPlugin.saveToDownloads` 写入系统公共 Downloads 目录。
  Future<FileOpenResult> saveToDownloads(
    String localPath, {
    required String fileName,
    String? mime,
  }) async {
    if (localPath.isEmpty) {
      return const FileOpenResult(ok: false, code: FileOpenCode.argMissing);
    }
    try {
      final Map<String, Object?>? raw = await _rawChannel
          .invokeMapMethod<String, Object?>(
            'saveToDownloads',
            <String, Object?>{
              'filePath': localPath,
              'fileName': fileName,
              'mime': ?mime,
            },
          );
      if (raw == null) {
        return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
      }
      return FileOpenResult(
        ok: raw['ok'] == true,
        code: (raw['code'] as String?) ?? FileOpenCode.unexpected,
        mime: raw['mime'] as String?,
      );
    } on MissingPluginException {
      return const FileOpenResult(ok: false, code: FileOpenCode.noContext);
    } on PlatformException catch (error) {
      return FileOpenResult(
        ok: false,
        code: error.code.isEmpty ? FileOpenCode.unexpected : error.code,
      );
    } on Object {
      return const FileOpenResult(ok: false, code: FileOpenCode.unexpected);
    }
  }
}
