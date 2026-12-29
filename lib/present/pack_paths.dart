/// 宠物资源包的路径形态（契约 `01` §1.7.5）。
///
/// ## 为什么需要单独一层「路径形态」
///
/// 外置前 pack 只有一种形态：Flutter asset 路径（`assets/pets/<packId>/…`）。
/// 外置后多了一种：App 私有目录里的绝对路径
/// （`/data/user/0/<pkg>/files/pets/<packId>/…`）。
///
/// 这两种形态在整条链路上是**同一根字符串**：Dart 拿它画图，原生拿它解码，
/// 通道里传的 `slotAssetKeys` / `avatarAsset` 也是它。
/// 所以判定只在这里做一次，其余地方一律当**不透明字符串**透传——
/// 谁都不许再自己拼 `assets/pets/` 前缀（那是外置前的硬编码，会指向不存在的 asset）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../core/partner/persona_keys.dart';
import 'pack_validator.dart' show SeatViewport;

/// 默认形象由商店交付。保留原导出名称供安装器调用。
const String kPreferredExternalPackId = PartnerPersonaKeys.defaultPackId;
const String kPartnerPackId = kPreferredExternalPackId;

/// 包内占位 pack 的根（首装、下载未完成时用它）。
const String kPlaceholderPackRoot = 'assets/pets/_placeholder/';

final RegExp _windowsAbsolutePath = RegExp(r'^[A-Za-z]:[\\/]');

/// 是否是外置文件的绝对路径（区别于包内 asset 路径）。
///
/// Android 私有目录以 `/` 开头；Windows 私有目录是盘符或 UNC 绝对路径。
/// 包内 asset key 永远不是绝对路径，两者不会相撞。
bool isExternalPackPath(String path) =>
    path.startsWith('/') ||
    path.startsWith(r'\\') ||
    _windowsAbsolutePath.hasMatch(path);

/// 把 pack 资源路径变成 [ImageProvider]。
///
/// 包内 asset → [AssetImage]；外置绝对路径 → [FileImage]。
/// **动图（animated WebP）两条路都走同一套 codec**，行为一致。
ImageProvider packImageProvider(String path, {String? revision}) {
  if (isExternalPackPath(path)) {
    final File file = File(path);
    if (revision != null && revision.isNotEmpty) {
      return _PackVersionedFileImage(file, revision);
    }
    return FileImage(file);
  }
  return AssetImage(path);
}

// A pack revision can replace the bytes at an identical private path. Keep
// regular ImageCache eviction and size limits; make the new bytes a new key.
class _PackVersionedFileImage extends FileImage {
  const _PackVersionedFileImage(super.file, this.revision);

  final String revision;

  @override
  bool operator ==(Object other) =>
      other is _PackVersionedFileImage &&
      file.path == other.file.path &&
      revision == other.revision;

  @override
  int get hashCode => Object.hash(file.path, revision);
}

/// 某 pack 在私有目录里的根路径（**带结尾 `/`**，可直接拼相对路径）。
String externalPackRoot(String supportPath, String packId) =>
    '$supportPath/pets/$packId/';

/// 私有目录下的 pack 是否已落地（以 `manifest.json` 存在为准）。
bool externalPackPresent(String root) =>
    File('${root}manifest.json').existsSync();

/// 算私有目录下的 pack 根；没落地返回 null。
///
/// 调用方拿 null 就该回落包内占位 pack——**不要**在这里回落，
/// 因为「占位根」是 asset 形态、由 [kPlaceholderPackRoot] 表达，混进来会让
/// 本函数既可能返回绝对路径又可能返回 asset key。
String? externalPackRootIfPresent(String supportPath, String packId) {
  final String root = externalPackRoot(supportPath, packId);
  return externalPackPresent(root) ? root : null;
}

/// 按偏好与安装现状解析当前最应启用的外部角色包根目录；均未安装返回 null。
///
/// 解析优先级：
/// 1. 用户明确选择的 [preferredPackId]（若已安装且含 `manifest.json`）；
/// 2. 已安装的优先默认角色（[kPreferredExternalPackId] `gemini`、随后 `dsh`、
///    跳过已退役的资源）；
/// 3. 私有 `pets/` 目录下任意已安装的其它合法角色包（按字典序）。
String? resolveActiveExternalRoot(
  String supportPath, {
  String? preferredPackId,
}) {
  final List<String> candidates = <String>[
    if (preferredPackId != null && preferredPackId.trim().isNotEmpty)
      preferredPackId.trim(),
    kPreferredExternalPackId,
    'dsh',
  ];
  for (final String id in candidates) {
    if (id == PartnerPersonaKeys.retiredPackId) continue;
    final String? root = externalPackRootIfPresent(supportPath, id);
    if (root != null) return root;
  }
  final Directory petsDir = Directory('$supportPath/pets');
  if (!petsDir.existsSync()) return null;
  final List<String> dirs = <String>[];
  for (final FileSystemEntity entity in petsDir.listSync()) {
    if (entity is! Directory) continue;
    final String name = entity.uri.pathSegments
        .where((String s) => s.isNotEmpty)
        .lastOrNull ?? '';
    if (name.isEmpty || name.startsWith('.') || name == PartnerPersonaKeys.retiredPackId) continue;
    dirs.add(name);
  }
  dirs.sort();
  for (final String id in dirs) {
    final String? root = externalPackRootIfPresent(supportPath, id);
    if (root != null) return root;
  }
  return null;
}

/// 本地已安装外部角色包的只读摘要。
@immutable
class InstalledPackInfo {
  const InstalledPackInfo({
    required this.packId,
    required this.displayName,
    required this.description,
    required this.packVersion,
    required this.contentHash,
    required this.actionCount,
    required this.rootDir,
    required this.avatarPath,
    required this.totalBytes,
    this.seatViewport = const SeatViewport(),
  });

  final String packId;
  final String displayName;
  final String description;
  final String packVersion;
  final String contentHash;
  final int actionCount;
  final String rootDir;
  final String? avatarPath;
  final int totalBytes;
  final SeatViewport seatViewport;
}

/// 扫描 `<supportPath>/pets/` 列出全部已安装角色包（跳过隐藏临时目录）。
///
/// [includeTotalBytes] 默认 true；仅展示头像的场景可传 false，避免遍历上百个动画文件统计体积。
Future<List<InstalledPackInfo>> listInstalledPacks(
  String supportPath, {
  bool includeTotalBytes = true,
}) async {
  final Directory petsDir = Directory('$supportPath/pets');
  if (!await petsDir.exists()) return const <InstalledPackInfo>[];
  final List<InstalledPackInfo> out = <InstalledPackInfo>[];
  await for (final FileSystemEntity entity in petsDir.list()) {
    if (entity is! Directory) continue;
    final String dirName = entity.path
        .replaceAll('\\', '/')
        .split('/')
        .where((String s) => s.isNotEmpty)
        .lastOrNull ?? '';
    if (dirName.isEmpty || dirName.startsWith('.')) continue;
    final String root = entity.path.endsWith('/')
        ? entity.path
        : '${entity.path}/';
    final File manifestFile = File('${root}manifest.json');
    if (!await manifestFile.exists()) continue;
    try {
      final Object? decoded = jsonDecode(await manifestFile.readAsString());
      if (decoded is! Map<String, dynamic>) continue;
      final String packId = (decoded['packId'] as String?) ?? dirName;
      if (packId == PartnerPersonaKeys.retiredPackId || dirName == PartnerPersonaKeys.retiredPackId) continue;
      final String packVersion = decoded['packVersion']?.toString() ?? '0.0.0';
      final String contentHash = (decoded['contentHash'] as String?) ?? '';
      final String displayName =
          (decoded['displayName'] as String?)?.trim().isNotEmpty == true
          ? (decoded['displayName'] as String).trim()
          : (packId == kPartnerPackId ? '极其猫' : packId);
      final String description = (decoded['description'] as String?) ?? '';
      final int? explicitCount = decoded['actionCount'] as int?;
      final int extraLen = decoded['extraAnimations'] is Map
          ? (decoded['extraAnimations'] as Map).length
          : 0;
      final int slotLen = decoded['stateSlots'] is List
          ? (decoded['stateSlots'] as List).length
          : 0;
      final int actionCount = explicitCount ?? (slotLen + extraLen);

      String? avatarRel;
      final Object? avatarNode = decoded['avatar'];
      if (avatarNode is String) {
        avatarRel = avatarNode;
      } else if (avatarNode is Map && avatarNode['path'] is String) {
        avatarRel = avatarNode['path'] as String;
      }
      final String? avatarPath =
          avatarRel != null && await File('$root$avatarRel').exists()
          ? '$root$avatarRel'
          : null;

      int totalBytes = 0;
      if (includeTotalBytes) {
        final List<FileSystemEntity> entries =
            await entity.list(recursive: true).toList();
        final List<int> sizes = await Future.wait<int>(
          entries.whereType<File>().map((File f) => f.length()),
        );
        for (final int s in sizes) {
          totalBytes += s;
        }
      }

      out.add(
        InstalledPackInfo(
          packId: packId,
          displayName: displayName,
          description: description,
          packVersion: packVersion,
          contentHash: contentHash,
          actionCount: actionCount,
          rootDir: root,
          avatarPath: avatarPath,
          totalBytes: totalBytes,
          seatViewport: SeatViewport.tryParse(decoded['seatViewport']),
        ),
      );
    } catch (_) {
      // 损坏目录跳过，不影响其它合法角色包列出。
    }
  }
  out.sort((InstalledPackInfo a, InstalledPackInfo b) => a.packId.compareTo(b.packId));
  return out;
}

/// 删除指定的已安装外部角色包目录（仅允许删除私有 `pets/<packId>/` 下的子目录）。
Future<bool> deleteInstalledPack(String supportPath, String packId) async {
  final String clean = packId.trim();
  if (clean.isEmpty || clean.contains('/') || clean.contains('\\') || clean.startsWith('.')) {
    return false;
  }
  final Directory dir = Directory('$supportPath/pets/$clean');
  if (!await dir.exists()) return false;
  // 图片解码器可能短暂持有目录内静态图句柄，遇到短暂占用时退避重试。
  for (int attempt = 0; attempt < 5; attempt++) {
    try {
      await dir.delete(recursive: true);
      return true;
    } on FileSystemException {
      if (!await dir.exists()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    } catch (_) {
      return false;
    }
  }
  return false;
}
