/// 远控工作台文件直览请求模型与可注入打开回调契约。
///
/// [RemoteFilePreviewRequest] 与 [PreviewEntryRequest] 共享文件定位信息。
library;

import 'dart:io' show File;
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart' show ImageAttachment;
import 'package:flutter/widgets.dart' show BuildContext, immutable;

/// 内存图片预览项（用于工具结果附件图在全屏画廊内左右滑看）。
@immutable
class RemoteInlinePreviewImage {
  const RemoteInlinePreviewImage({
    required this.name,
    this.bytes,
    this.attachment,
    this.workspacePath,
  });

  final String name;
  final Uint8List? bytes;
  final ImageAttachment? attachment;
  final String? workspacePath;
}

/// 统一文件预览入口请求对象（覆盖聊天文件卡片、工作区文件树、压缩包单抽、Mermaid 图表与图片画廊）。
@immutable
class PreviewEntryRequest {
  const PreviewEntryRequest({
    required this.sessionId,
    required this.path,
    this.hostId = '',
    this.displayName,
    this.label,
    this.mimeType,
    this.turn = 0,
    this.revision = 0,
    this.galleryPaths = const <String>[],
    this.initialGalleryIndex = 0,
    this.archivePath,
    this.archiveEntryPath,
    this.initialLocalFile,
    this.mermaidSource,
    this.onOpenExternalPath,
  });

  final String sessionId;
  final String path;
  final String hostId;
  final String? displayName;
  final String? label;
  final String? mimeType;
  final int turn;
  final int revision;
  final List<String> galleryPaths;
  final int initialGalleryIndex;
  final String? archivePath;
  final String? archiveEntryPath;
  final File? initialLocalFile;
  final String? mermaidSource;
  final Future<void> Function(String localPath)? onOpenExternalPath;
}

/// 远控文件直览请求载体（字段与 `PreviewEntryRequest` 一一对齐）。
@immutable
class RemoteFilePreviewRequest {
  const RemoteFilePreviewRequest({
    required this.sessionId,
    required this.path,
    this.hostId = '',
    this.displayName,
    this.label,
    this.mimeType,
    this.turn = 0,
    this.revision = 0,
    this.galleryPaths = const <String>[],
    this.initialGalleryIndex = 0,
    this.archivePath,
    this.archiveEntryPath,
    this.mermaidSource,
    this.initialLocalFile,
    this.inlineImages = const <RemoteInlinePreviewImage>[],
  });

  final String sessionId;
  final String path;
  final String hostId;
  final String? displayName;
  final String? label;
  final String? mimeType;
  final int turn;
  final int revision;
  final List<String> galleryPaths;
  final int initialGalleryIndex;
  final String? archivePath;
  final String? archiveEntryPath;
  final String? mermaidSource;
  final File? initialLocalFile;
  final List<RemoteInlinePreviewImage> inlineImages;

  /// 兼容 `displayName` 与 `label`，两者均为空时回退文件名。
  String get effectiveLabel {
    final String? a = displayName?.trim();
    if (a != null && a.isNotEmpty) return a;
    final String? b = label?.trim();
    if (b != null && b.isNotEmpty) return b;
    final int cut = path.lastIndexOf(RegExp(r'[/\\]'));
    return cut < 0 ? path : path.substring(cut + 1);
  }
}

/// 统一文件直览回调：由工作台或上层壳注入真实 `RemoteFilePreviewLauncher`。
typedef RemoteOpenFilePreview = Future<void> Function(
  BuildContext context,
  RemoteFilePreviewRequest request,
);

/// 全局可插拔默认直览打开器（合流 `RemoteFilePreviewLauncher` 后由应用装配注册）。
abstract final class RemoteFilePreviewBridge {
  static RemoteOpenFilePreview? defaultOpener;
}
