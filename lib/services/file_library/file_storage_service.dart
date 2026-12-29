import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/events/partner_domain_event_bus.dart';

/// 热层文件存储结果。
class HotFileStorageResult {
  const HotFileStorageResult({
    required this.sha256,
    required this.uri,
    required this.size,
  });

  final String sha256;
  final String uri;
  final int size;
}

/// 文件系统抽象（便于测试注入内存实现）。
abstract class FileStorageBackend {
  Future<void> write(String path, Uint8List bytes);
  Future<Uint8List> read(String path);
  Future<void> delete(String path);
  Future<bool> exists(String path);
  Future<String> ensureDir(String path);
}

/// 真实文件系统后端。
class RealFileStorageBackend implements FileStorageBackend {
  @override
  Future<void> write(String path, Uint8List bytes) =>
      File(path).writeAsBytes(bytes);

  @override
  Future<Uint8List> read(String path) => File(path).readAsBytes();

  @override
  Future<void> delete(String path) async {
    final File f = File(path);
    if (await f.exists()) await f.delete();
  }

  @override
  Future<bool> exists(String path) => File(path).exists();

  @override
  Future<String> ensureDir(String path) async {
    final Directory d = Directory(path);
    if (!await d.exists()) await d.create(recursive: true);
    return path;
  }
}

/// 资料库文件存储服务：**CAS（SHA-256 去重）+ 三层归档**（契约 `12` §12.6.3）。
///
/// | 层 | 位置 | 内容 |
/// |---|---|---|
/// | 热层 | App 私有目录 `file_library/` | 原件字节，文件名 = sha256 + 原扩展名 |
/// | 温层 | `dshpartner_records.db` 的 `file_library_entries_v2` | 缩略图 MIME、extractedText、summary、元数据 |
/// | 冷层 | 外部 SAF 目录 | 归档后的原件（`archiveUri`） |
///
/// ## 迁移边界（必须显式）
///
/// 旧实现还有两个方法依赖**本工程尚未迁移**的能力：
/// - `archiveToCold` / `restoreFromCold` 走 `FileLibSafPlugin`（原生 SAF 通道）；
/// - `generateColdPreviewForArchive` 走 `ThumbnailGenerator`（PDF 渲染链）。
///
/// 本文件**不提供这两个方法**，而不是给个假实现——假实现会让调用方以为
/// 「归档能用了」，实际它什么都不做，那是比没有更糟的状态。
/// 需要冷层归档时，先迁 `FileLibSafPlugin` 与 `ThumbnailGenerator`。
///
/// **热层这部分是完整可用的**：资料库列表页的缩略图正是读热层原图。
class FileStorageService {
  FileStorageService({FileStorageBackend? backend, String? rootPath})
    : _backend = backend ?? RealFileStorageBackend(),
      _rootPath = rootPath ?? 'file_library';

  final FileStorageBackend _backend;
  final String _rootPath;

  /// 生产入口：落在 App 私有目录的 `file_library/`。
  ///
  /// ## 2026-11-08 修：根目录从 Documents 改成 Support（审计 A6-01/A6-02，P0）
  ///
  /// 修前用的是 `getApplicationDocumentsDirectory()`，在 Android 上落在
  /// **`app_flutter/`**（`path_provider_android_real.dart` 的 `getDir("flutter")`）。
  /// 而全工程其它数据都在 `getApplicationSupportDirectory()`，也就是
  /// **`filesDir`**（`main.dart` 的 `_resolveAppFilesDir` 明确取它）。
  ///
  /// 后果是链条式的：
  /// 1. 资料库原件落在 `app_flutter/file_library/`；
  /// 2. 导出器 `bundle_exporter.dart` 的 `_resolveStoredFile` 只接受
  ///    `filesDir` 之下（那是「只允许 App 私有目录」的执行点）；
  /// 3. 于是每个资料库条目的 `present` 都写成 `false`，**包里只有元数据没有原件**；
  /// 4. 导入侧又写 `filesDir/file_library`，往返不同源。
  ///
  /// 修法：把根对齐到 `filesDir`。**这是数据位置变更**——已装机的旧数据仍在
  /// `app_flutter/` 下，不会自动搬过来。当前是开发期，用户按 AGENTS 的
  /// 「单用户数据裁定」接受删库重建；迁移逻辑不做（`05` §5.9.1 的 schema
  /// 纪律：换位置 = 删库重建，不写迁移器）。
  static Future<FileStorageService> create() async {
    final Directory dir = await getApplicationSupportDirectory();
    return FileStorageService(rootPath: p.join(dir.path, 'file_library'));
  }

  static String computeSha256(Uint8List bytes) =>
      sha256.convert(bytes).toString();

  /// 存原件到热层（**同 sha 不重写**：CAS 去重的意义）。
  ///
  /// [notify] 为假时不发资料库变更事件：调用方要在**索引行提交之后**才通知列表，
  /// 否则列表会在行还没插进去时重查一遍，看到的是旧列表（
  /// `lib/services/file_library/material_intake.dart` 的入库顺序说明了这一点）。
  Future<HotFileStorageResult> storeHotFile(
    Uint8List bytes,
    String originalName, {
    bool notify = true,
  }) async {
    final String sha = computeSha256(bytes);
    final String ext = p.extension(originalName);
    final String dirPath = await _backend.ensureDir(_rootPath);
    final String filePath = p.posix.join(dirPath, '$sha$ext');
    if (!await _backend.exists(filePath)) {
      await _backend.write(filePath, bytes);
    }
    if (notify) {
      PartnerDomainEventBus.shared.emit(
        FileLibraryChangedEvent(documentId: sha, occurredAt: DateTime.now()),
      );
    }
    return HotFileStorageResult(
      sha256: sha,
      uri: filePath,
      size: bytes.length,
    );
  }

  Future<Uint8List> readHotFile(String uri) => _backend.read(uri);

  Future<void> deleteHotFile(String uri) async {
    await _backend.delete(uri);
    PartnerDomainEventBus.shared.emit(
      FileLibraryChangedEvent(
        documentId: p.basenameWithoutExtension(uri),
        occurredAt: DateTime.now(),
      ),
    );
  }

  Future<bool> hotFileExists(String uri) => _backend.exists(uri);
}
