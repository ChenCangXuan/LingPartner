/// 资料库条目的**视图模型**（迁移适配层）。
///
/// ## 为什么需要这一层
///
/// 迁入的 `FileLibraryGridItem`（528 行，源码级）消费旧工程的
/// `FileLibraryData`：`int id`、`thumbnailBlob`、`aiTags`/`userTags`。
/// 而本工程的表（契约 `12` §12.6.1b 偏差处置 #1）：
///
/// | 旧 | 新 | 为什么 |
/// |---|---|---|
/// | `int id` | `String id` | 记录 id 是稳定字符串（跨库引用与导出往返） |
/// | `thumbnailBlob`（DB 里的字节） | **无** | 缩略图走 `OriginalImageCache` 磁盘缓存，不塞进 DB（表只存 MIME） |
/// | `aiTags` / `userTags` | **无** | 「tags 不回归记录域」（§12.6.1b #1） |
///
/// 直接把迁入文件改成读新表会**动 528 行里的几十处**，而那是「重写」。
/// 所以加一层视图模型：**迁入的 widget 一行不改**，适配在这里做。
///
/// ## 归属
///
/// 这是**视图层**的适配，不是业务事实。它不进库、不进 bundle、不参与导出。
library;

import 'dart:typed_data';

import '../data/db/databases.dart';

/// 资料库条目的视图模型（**与旧 `FileLibraryData` 同形**）。
class FileLibraryItem {
  const FileLibraryItem({
    required this.id,
    required this.title,
    required this.fileType,
    required this.contentSha256,
    required this.originalFileName,
    required this.originalFileUri,
    required this.originalFileSize,
    required this.thumbnailMime,
    required this.extractedText,
    required this.summary,
    required this.archiveStatus,
    this.archiveUri,
    required this.source,
    required this.version,
    required this.createdAt,
    required this.updatedAt,
    this.deletedAt,
  });

  /// **字符串 id**（旧工程是 `int`；迁入的 widget 只在 key 与回调里用它）。
  final String id;
  final String title;
  final String fileType;
  final String contentSha256;
  final String originalFileName;
  final String originalFileUri;
  final int originalFileSize;
  final String thumbnailMime;
  final String extractedText;
  final String summary;
  final String archiveStatus;
  final String? archiveUri;
  final String source;
  final int version;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;

  /// 旧工程有 `thumbnailBlob`（DB 里的字节），本工程**没有**这一列。
  ///
  /// 保留这个 getter 是为了让迁入的 widget 编译通过；**恒返回 null**，
  /// 于是它会走「磁盘缓存 + 原图降采样」那条路——那正是本工程的做法。
  ///
  /// **不返回假字节**：返回一个占位图会让「缩略图坏了」看起来像
  /// 「缩略图是这个占位图」，而前者才是需要修的状态。
  Uint8List? get thumbnailBlob => null;

  /// 旧工程的 `aiTags` / `userTags`（本工程不建这两列）。
  ///
  /// 恒为空串：迁入的 widget 用它做标签展示，空串即「没有标签」。
  String get aiTags => '';
  String get userTags => '';

  /// 从库行构造。
  static FileLibraryItem fromRow(FileLibraryEntryV2Row row) =>
      FileLibraryItem(
        id: row.id,
        title: row.title,
        fileType: row.fileType,
        contentSha256: row.contentSha256,
        originalFileName: row.originalFileName,
        originalFileUri: row.originalFileUri,
        originalFileSize: row.originalFileSize,
        thumbnailMime: row.thumbnailMime,
        extractedText: row.extractedText,
        summary: row.summary,
        archiveStatus: row.archiveStatus,
        archiveUri: row.archiveUri,
        source: row.source,
        version: row.version,
        createdAt: row.createdAt,
        updatedAt: row.updatedAt,
      );

  /// 是否是图片类资产（决定缩略图走位图还是文件图标）。
  bool get isImage => fileType == 'image';

  /// 是否在冷层（冷层的原件不在热目录里，缩略图可能缺失）。
  bool get isCold => archiveStatus == 'cold';
}
