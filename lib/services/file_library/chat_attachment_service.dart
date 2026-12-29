import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../data/db/databases.dart';
import '../../data/repositories/file_library_repository.dart';
import '../../router/model_request.dart' show ModelContentPart;
import 'file_storage_service.dart';

part 'attachment_integrity.dart';
part 'pending_workspace_attachments.dart';

/// 待发送的多模态对话附件类型。
enum ChatAttachmentKind { image, file }

/// 对话输入栏暂存的一条附件（图片或文件/资料库资产）。
///
/// 零拷贝原路径直通约束：
/// - 只要来源具备真实可读外部路径（例如 `/storage/emulated/0/...`），就只保留
///   [originalPath]、大小与选择时冻结的内容摘要，绝不将字节拷贝进应用私有目录；
/// - 仅当输入为纯内存字节流（无路径）时，才允许写入临时缓存目录并标记 [isTempCache]。
class ChatStagedAttachment {
  const ChatStagedAttachment({
    required this.id,
    required this.kind,
    required this.name,
    required this.mime,
    Uint8List? bytes,
    this.originalPath,
    this.sizeBytes,
    this.isTempCache = false,
    this.extractedText,
    this.libraryEntryId,
    this.contentSha256,
  }) : _inMemoryBytes = bytes;

  final String id;
  final ChatAttachmentKind kind;
  final String name;
  final String mime;
  final Uint8List? _inMemoryBytes;

  /// 原始可读绝对路径（外部存储原路径或纯内存流的临时缓存路径）。
  final String? originalPath;

  /// 文件字节数元信息（原路径直通时无需常驻内存字节即可获知大小）。
  final int? sizeBytes;

  /// 是否属于纯内存字节流落盘的临时缓存（为 false 时严禁清理用户原件）。
  final bool isTempCache;

  final String? extractedText;
  final String? libraryEntryId;

  /// 选择附件时冻结的 SHA-256；有原路径的附件回读时必须与它一致。
  final String? contentSha256;

  bool get isImage => kind == ChatAttachmentKind.image;

  bool get hasOriginalPath =>
      originalPath != null && originalPath!.trim().isNotEmpty;

  bool get hasInMemoryBytes =>
      _inMemoryBytes != null && _inMemoryBytes.isNotEmpty;

  /// 有效文件大小（优先元信息，其次内存字节，最后按原路径查询）。
  int get effectiveSizeBytes {
    if (sizeBytes != null) return sizeBytes!;
    final Uint8List? cached = _inMemoryBytes;
    if (cached != null) return cached.length;
    if (hasOriginalPath) {
      try {
        final File file = File(originalPath!);
        if (file.existsSync()) return file.lengthSync();
      } on FileSystemException {
        return 0;
      }
    }
    return 0;
  }

  /// 同步获取字节：纯内存附件直接返回内存块；原路径附件按摘要回读核验。
  Uint8List get bytes {
    final Uint8List? cached = _inMemoryBytes;
    if (cached != null && cached.isNotEmpty) return cached;
    if (hasOriginalPath) {
      return _readFrozenPathSync(
        originalPath!,
        expectedSize: sizeBytes,
        expectedSha256: contentSha256,
      );
    }
    return Uint8List(0);
  }

  /// 异步回读并核验原路径内容；同路径替换会明确失败，不回传替换件。
  Future<Uint8List> readBytes() async {
    final Uint8List? cached = _inMemoryBytes;
    if (cached != null && cached.isNotEmpty) return cached;
    if (hasOriginalPath) {
      return _readFrozenPath(
        originalPath!,
        expectedSize: sizeBytes,
        expectedSha256: contentSha256,
      );
    }
    return Uint8List(0);
  }
}

/// 等待经远程 Worker `uploadWorkspaceFile` 送入工作区的文件记录。
class PendingWorkspaceFile {
  const PendingWorkspaceFile({
    required this.name,
    Uint8List? bytes,
    this.originalPath,
    this.sizeBytes,
    this.isTempCache = false,
    this.mime = '',
    this.isImage = false,
    this.collectionAuthorized = false,
    this.contentSha256,
  }) : _inMemoryBytes = bytes;

  factory PendingWorkspaceFile.fromAttachment(
    ChatStagedAttachment attachment, {
    bool collectionAuthorized = false,
  }) {
    return PendingWorkspaceFile(
      name: attachment.name,
      bytes: attachment.hasInMemoryBytes ? attachment._inMemoryBytes : null,
      originalPath: attachment.originalPath,
      sizeBytes: attachment.sizeBytes,
      isTempCache: attachment.isTempCache,
      mime: attachment.mime,
      isImage: attachment.isImage,
      collectionAuthorized: collectionAuthorized,
      contentSha256: attachment.contentSha256,
    );
  }

  final String name;
  final Uint8List? _inMemoryBytes;
  final String? originalPath;
  final int? sizeBytes;
  final bool isTempCache;
  final String mime;
  final bool isImage;
  final String? contentSha256;

  /// 用户本轮原始输入是否明确要求把这一件附件存入资料库。
  ///
  /// 只由提交入口依据原始输入写入，不进入历史、工具参数或模型上下文。
  final bool collectionAuthorized;

  bool get effectiveIsImage =>
      isImage || ChatAttachmentService.looksLikeImage(mime: mime, name: name);

  String get effectiveMime => effectiveIsImage
      ? ChatAttachmentService.resolveImageMime(mime: mime, name: name)
      : (mime.trim().isNotEmpty ? mime.trim() : 'application/octet-stream');

  bool get hasOriginalPath =>
      originalPath != null && originalPath!.trim().isNotEmpty;

  Uint8List get bytes {
    final Uint8List? cached = _inMemoryBytes;
    if (cached != null && cached.isNotEmpty) return cached;
    if (hasOriginalPath) {
      return _readFrozenPathSync(
        originalPath!,
        expectedSize: sizeBytes,
        expectedSha256: contentSha256,
      );
    }
    return Uint8List(0);
  }

  Future<Uint8List> readBytes() async {
    final Uint8List? cached = _inMemoryBytes;
    if (cached != null && cached.isNotEmpty) return cached;
    if (hasOriginalPath) {
      return _readFrozenPath(
        originalPath!,
        expectedSize: sizeBytes,
        expectedSha256: contentSha256,
      );
    }
    return Uint8List(0);
  }
}

/// 聊天附件内容准备与原路径直通读取工具。
abstract final class ChatAttachmentService {
  static const int maxInlineTextBytes = 24 * 1024;
  static const int maxInlineTextChars = 6000;
  static const String _tempCacheSubdir = 'chat_attachments_tmp';

  static int _seq = 0;

  static String resolveImageMime({required String mime, required String name}) {
    final String lower = mime.trim().toLowerCase();
    if (lower.startsWith('image/')) return lower;
    final String ext = _ext(name);
    return switch (ext) {
      'png' => 'image/png',
      'webp' => 'image/webp',
      'gif' => 'image/gif',
      'bmp' => 'image/bmp',
      _ => 'image/jpeg',
    };
  }

  static bool looksLikeImage({required String mime, required String name}) {
    if (mime.trim().toLowerCase().startsWith('image/')) return true;
    return const <String>{
      'png',
      'jpg',
      'jpeg',
      'webp',
      'gif',
      'bmp',
      'heic',
    }.contains(_ext(name));
  }

  /// 判断给定输入是否可解析为本机真实可读文件路径（排除 `content://` 等非文件 URI）。
  static Future<String?> resolveReadablePath(String? rawPath) async {
    final String? normalized = _normalizeLocalPath(rawPath);
    if (normalized == null) return null;
    try {
      final File file = File(normalized);
      if (!await file.exists()) return null;
      final FileStat stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      return file.path;
    } on FileSystemException {
      return null;
    }
  }

  /// 零拷贝原路径暂存：保留原始外部路径与基础元信息，严禁把字节拷贝进应用私有目录。
  static Future<ChatStagedAttachment?> stageFromPath(
    String rawPath, {
    String? id,
    String? name,
    String? mime,
    String? libraryEntryId,
    String? expectedSha256,
    int? expectedSizeBytes,
    int? maxBytes,
  }) async {
    if ((maxBytes != null && maxBytes <= 0) ||
        (expectedSizeBytes != null && expectedSizeBytes < 0)) {
      return null;
    }
    final String? resolvedPath = await resolveReadablePath(rawPath);
    if (resolvedPath == null) return null;
    final File file = File(resolvedPath);
    final String effectiveName = (name != null && name.trim().isNotEmpty)
        ? name.trim()
        : p.basename(resolvedPath);
    final bool isImg = looksLikeImage(mime: mime ?? '', name: effectiveName);
    final String effectiveMime = isImg
        ? resolveImageMime(mime: mime ?? '', name: effectiveName)
        : ((mime != null && mime.trim().isNotEmpty)
              ? mime.trim()
              : _guessTextOrBinaryMime(effectiveName));
    final bool wantsPreview =
        !isImg && _isTextLike(name: effectiveName, mime: effectiveMime);

    final _FileSnapshot snapshot;
    try {
      snapshot = await _snapshotFile(
        file,
        previewBytes: wantsPreview ? maxInlineTextBytes : 0,
        maxBytes: maxBytes,
        expectedSize: expectedSizeBytes != null && expectedSizeBytes > 0
            ? expectedSizeBytes
            : null,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    if (snapshot.size <= 0) return null;

    final String? expectedDigest = _normalizeContentSha256(expectedSha256);
    if (expectedSha256 != null && expectedDigest == null) return null;
    if (expectedDigest != null && snapshot.sha256 != expectedDigest) {
      return null;
    }
    String? preview;
    if (wantsPreview) {
      preview = extractReadableText(
        bytes: snapshot.head,
        name: effectiveName,
        mime: effectiveMime,
      );
    }

    return ChatStagedAttachment(
      id: id ?? _nextId('path'),
      kind: isImg ? ChatAttachmentKind.image : ChatAttachmentKind.file,
      name: effectiveName,
      mime: effectiveMime,
      originalPath: resolvedPath,
      sizeBytes: snapshot.size,
      isTempCache: false,
      extractedText: preview,
      libraryEntryId: libraryEntryId,
      contentSha256: snapshot.sha256,
    );
  }

  /// 纯内存字节流暂存：仅在无真实原路径时写入临时缓存目录，并标记 `isTempCache: true`。
  static Future<ChatStagedAttachment?> stageFromMemoryBytes({
    required Uint8List bytes,
    required String name,
    String mime = '',
    String? id,
    Directory? tempCacheDir,
    int? maxBytes,
  }) async {
    if (bytes.isEmpty) return null;
    if (maxBytes != null && (maxBytes <= 0 || bytes.length > maxBytes)) {
      return null;
    }
    final String digest = crypto.sha256.convert(bytes).toString();
    final bool isImg = looksLikeImage(mime: mime, name: name);
    final String effectiveName = name.trim().isNotEmpty
        ? name.trim()
        : (isImg ? 'image_${++_seq}.jpg' : 'file_${++_seq}.bin');
    final String effectiveMime = isImg
        ? resolveImageMime(mime: mime, name: effectiveName)
        : (mime.trim().isNotEmpty
              ? mime.trim()
              : _guessTextOrBinaryMime(effectiveName));
    final String? extracted = isImg
        ? null
        : extractReadableText(
            bytes: bytes,
            name: effectiveName,
            mime: effectiveMime,
          );

    String? tempPath;
    bool cachedToDisk = false;
    final Directory? baseDir = await _resolveTempDir(tempCacheDir);
    if (baseDir != null) {
      try {
        final Directory bucket = Directory(
          p.join(baseDir.path, _tempCacheSubdir),
        );
        if (!await bucket.exists()) {
          await bucket.create(recursive: true);
        }
        final String safeName = _sanitizeTempFileName(effectiveName);
        final File target = File(
          p.join(
            bucket.path,
            '${DateTime.now().microsecondsSinceEpoch}_${++_seq}_$safeName',
          ),
        );
        await target.writeAsBytes(bytes, flush: true);
        tempPath = target.path;
        cachedToDisk = true;
      } on FileSystemException {
        tempPath = null;
        cachedToDisk = false;
      }
    }

    return ChatStagedAttachment(
      id: id ?? _nextId('mem'),
      kind: isImg ? ChatAttachmentKind.image : ChatAttachmentKind.file,
      name: effectiveName,
      mime: effectiveMime,
      bytes: bytes,
      originalPath: tempPath,
      sizeBytes: bytes.length,
      isTempCache: cachedToDisk,
      extractedText: extracted,
      contentSha256: digest,
    );
  }

  /// 统一附件暂存入口：有真实可读原路径时走零拷贝原路径直通；仅无路径纯内存流时落临时缓存。
  static Future<ChatStagedAttachment?> stageInput({
    String? path,
    Uint8List? bytes,
    String name = '',
    String mime = '',
    String? id,
    Directory? tempCacheDir,
    int? maxBytes,
  }) async {
    final String? readablePath = await resolveReadablePath(path);
    if (readablePath != null) {
      return stageFromPath(
        readablePath,
        id: id,
        name: name.trim().isEmpty ? null : name.trim(),
        mime: mime.trim().isEmpty ? null : mime.trim(),
        maxBytes: maxBytes,
      );
    }
    if (bytes != null && bytes.isNotEmpty) {
      return stageFromMemoryBytes(
        bytes: bytes,
        name: name,
        mime: mime,
        id: id,
        tempCacheDir: tempCacheDir,
        maxBytes: maxBytes,
      );
    }
    return null;
  }

  /// 按原路径直接读取附件字节（原路径直通附件不经私有目录中转）。
  static Future<Uint8List?> readAttachmentBytes(
    ChatStagedAttachment attachment,
  ) async {
    final Uint8List data = await attachment.readBytes();
    return data.isEmpty ? null : data;
  }

  /// 清理纯内存流生成的临时缓存；对原路径用户文件绝对不做删除操作。
  static Future<void> disposeTempCache(ChatStagedAttachment attachment) async {
    if (!attachment.isTempCache || !attachment.hasOriginalPath) return;
    try {
      final File file = File(attachment.originalPath!);
      if (await file.exists()) {
        await file.delete();
      }
    } on FileSystemException {
      // 临时缓存清理失败不阻断交互。
    }
  }

  /// 构造发往多模态模型的消息内容块：按原路径取字节，模型只接收文件名与内容。
  static Future<List<ModelContentPart>> buildModelContentParts({
    String text = '',
    required List<ChatStagedAttachment> attachments,
  }) async {
    final List<ModelContentPart> parts = <ModelContentPart>[];
    final String trimmedText = text.trim();
    if (trimmedText.isNotEmpty) {
      parts.add(ModelContentPart.text(trimmedText));
    }
    for (final ChatStagedAttachment att in attachments) {
      if (att.isImage) {
        final Uint8List? imgBytes = await readAttachmentBytes(att);
        if (imgBytes != null && imgBytes.isNotEmpty) {
          parts.add(ModelContentPart.imageBytes(imgBytes, mimeType: att.mime));
        }
        continue;
      }
      String? extracted = att.extractedText;
      if (extracted == null && _isTextLike(name: att.name, mime: att.mime)) {
        final Uint8List? raw = await readAttachmentBytes(att);
        if (raw != null && raw.isNotEmpty) {
          extracted = extractReadableText(
            bytes: raw,
            name: att.name,
            mime: att.mime,
          );
        }
      }
      if (extracted != null && extracted.trim().isNotEmpty) {
        parts.add(ModelContentPart.text('[附件文件: ${att.name}]\n$extracted'));
      } else {
        parts.add(
          ModelContentPart.text(
            '[附件文件: ${att.name} (${att.mime}, ${att.effectiveSizeBytes} bytes)，当前仅见文件名，如需读全文请派电脑端解析]',
          ),
        );
      }
    }
    return parts;
  }

  /// 为发给本机 Worker 的一件本轮附件构造模型输入。
  ///
  /// 图片直接发送已核实的字节，其它文件只给文件名和解析范围提示，不拼接本机路径。
  static Future<ModelContentPart> buildPendingWorkspaceFilePart(
    PendingWorkspaceFile file,
  ) async {
    if (file.effectiveIsImage) {
      final Uint8List bytes = await file.readBytes();
      if (bytes.isEmpty ||
          file.sizeBytes != null && file.sizeBytes != bytes.length) {
        throw const FormatException('attachment-unreadable');
      }
      return ModelContentPart.imageBytes(bytes, mimeType: file.effectiveMime);
    }
    return ModelContentPart.text(
      '[随本轮附带文件: ${file.name}，当前仅见文件名，如需读全文请派电脑端解析]',
    );
  }

  static String? extractReadableText({
    required Uint8List bytes,
    required String name,
    required String mime,
  }) {
    if (looksLikeImage(mime: mime, name: name)) return null;
    if (!_isTextLike(name: name, mime: mime) || bytes.isEmpty) return null;
    final List<int> slice = bytes.length > maxInlineTextBytes
        ? bytes.sublist(0, maxInlineTextBytes)
        : bytes;
    try {
      final String decoded = utf8.decode(slice, allowMalformed: false).trim();
      if (decoded.isEmpty) return null;
      if (decoded.length <= maxInlineTextChars) return decoded;
      return '${decoded.substring(0, maxInlineTextChars)}\n…(文本预览已截断)';
    } catch (_) {
      return null;
    }
  }

  /// 读取未软删的最新资料库条目（最多 [limit] 条），供 `+` 附件菜单选取。
  static Future<List<FileLibraryEntryV2Row>> listLibraryEntries(
    RecordsDatabase db, {
    int limit = 40,
  }) => FileLibraryRepository(db).latestVisible(limit: limit);

  /// 从资料库条目封装待发附件：具备可读本地原路径时直接引用原路径，不二次拷贝字节。
  static Future<ChatStagedAttachment?> loadFromLibraryEntry(
    FileLibraryEntryV2Row row, {
    FileStorageService? storage,
    int? originalLimit,
  }) async {
    if (!FileLibraryRepository.isVisible(row)) return null;
    final String? expectedDigest = _normalizeContentSha256(row.contentSha256);
    if (expectedDigest == null || row.originalFileSize < 0) return null;
    if (originalLimit != null && originalLimit <= 0) return null;
    final String hotUri = row.originalFileUri.trim();
    final int? expectedSize = row.originalFileSize > 0
        ? row.originalFileSize
        : null;
    if (originalLimit != null &&
        expectedSize != null &&
        expectedSize > originalLimit) {
      return null;
    }
    final String name = row.originalFileName.trim().isNotEmpty
        ? row.originalFileName.trim()
        : row.title;
    final bool isImg =
        row.fileType == 'image' ||
        looksLikeImage(mime: row.thumbnailMime, name: name);
    final String mime = row.thumbnailMime.trim().isNotEmpty
        ? row.thumbnailMime.trim()
        : (isImg
              ? resolveImageMime(mime: '', name: name)
              : _guessTextOrBinaryMime(name));

    final String? directPath = await resolveReadablePath(hotUri);
    // 跨设备发送必须取本次所选原件，不能把缩略图 MIME 或提取文字当成原件。
    if (directPath != null) {
      if (originalLimit != null) {
        try {
          if (await FileSystemEntity.type(directPath, followLinks: false) !=
              FileSystemEntityType.file) {
            return null;
          }
          final Uint8List data = await _readFrozenPath(
            directPath,
            expectedSize: expectedSize,
            expectedSha256: expectedDigest,
            maxBytes: originalLimit,
          );
          if (data.isEmpty) return null;
          return ChatStagedAttachment(
            id: _nextId('original'),
            kind: isImg ? ChatAttachmentKind.image : ChatAttachmentKind.file,
            name: name,
            mime: '',
            bytes: data,
            sizeBytes: data.length,
            contentSha256: expectedDigest,
          );
        } on FormatException {
          return null;
        }
      }
      return stageFromPath(
        directPath,
        id: 'lib-${row.id}-${DateTime.now().microsecondsSinceEpoch}',
        name: name,
        mime: mime,
        libraryEntryId: row.id,
        expectedSha256: expectedDigest,
        expectedSizeBytes: expectedSize,
      );
    }

    Uint8List? bytes;
    if (hotUri.isNotEmpty) {
      try {
        final FileStorageService svc =
            storage ?? await FileStorageService.create();
        if (await svc.hotFileExists(hotUri)) {
          bytes = await svc.readHotFile(hotUri);
        }
      } catch (_) {
        bytes = null;
      }
    }
    if (bytes == null ||
        (originalLimit != null && bytes.length > originalLimit) ||
        !_matchesFrozenContent(
          bytes,
          expectedSize: expectedSize,
          expectedSha256: expectedDigest,
        )) {
      return null;
    }
    final String? textPreview = extractReadableText(
      bytes: bytes,
      name: name,
      mime: mime,
    );
    return ChatStagedAttachment(
      id: 'lib-${row.id}-${DateTime.now().microsecondsSinceEpoch}',
      kind: isImg ? ChatAttachmentKind.image : ChatAttachmentKind.file,
      name: name,
      mime: mime,
      bytes: bytes,
      sizeBytes: bytes.length,
      extractedText: textPreview,
      libraryEntryId: row.id,
      contentSha256: expectedDigest,
    );
  }

  static String? _normalizeLocalPath(String? rawPath) {
    if (rawPath == null) return null;
    final String trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('content://') ||
        trimmed.startsWith('http://') ||
        trimmed.startsWith('https://')) {
      return null;
    }
    if (trimmed.startsWith('file://')) {
      try {
        return Uri.parse(trimmed).toFilePath();
      } on FormatException {
        return null;
      } on UnsupportedError {
        return null;
      }
    }
    return trimmed;
  }

  static Future<Directory?> _resolveTempDir(Directory? override) async {
    if (override != null) return override;
    try {
      return await getTemporaryDirectory();
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  static String _sanitizeTempFileName(String name) {
    final String base = p.basename(name);
    final String cleaned = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return cleaned.isEmpty ? 'attachment.bin' : cleaned;
  }

  static String _nextId(String prefix) =>
      '$prefix-${++_seq}-${DateTime.now().microsecondsSinceEpoch}';

  static bool _isTextLike({required String name, required String mime}) {
    final String lowerMime = mime.trim().toLowerCase();
    final String ext = _ext(name);
    return lowerMime.startsWith('text/') ||
        lowerMime.contains('json') ||
        lowerMime.contains('xml') ||
        lowerMime.contains('yaml') ||
        const <String>{
          'txt',
          'md',
          'markdown',
          'json',
          'yaml',
          'yml',
          'csv',
          'tsv',
          'xml',
          'html',
          'htm',
          'log',
          'dart',
          'py',
          'js',
          'ts',
          'kt',
          'java',
          'go',
          'rs',
          'sh',
          'sql',
          'ini',
          'toml',
        }.contains(ext);
  }

  static String _guessTextOrBinaryMime(String name) {
    return switch (_ext(name)) {
      'txt' || 'log' => 'text/plain',
      'md' || 'markdown' => 'text/markdown',
      'json' => 'application/json',
      'yaml' || 'yml' => 'application/x-yaml',
      'csv' => 'text/csv',
      'xml' => 'application/xml',
      'html' || 'htm' => 'text/html',
      'pdf' => 'application/pdf',
      _ => 'application/octet-stream',
    };
  }

  static String _ext(String name) {
    final int dot = name.lastIndexOf('.');
    if (dot < 0 || dot + 1 >= name.length) return '';
    return name.substring(dot + 1).toLowerCase();
  }
}
