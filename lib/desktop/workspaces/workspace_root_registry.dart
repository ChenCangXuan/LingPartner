/// 本机工作区授权登记。只由 Windows 后台持有，窗口不直接读写此文件。
library;

import 'dart:convert';
import 'dart:io';

import '../storage_root.dart';
import 'workspace_observation_models.dart';

const int _formatVersion = 1;
const int _maxRegistryBytes = 256 * 1024;
const String _registryFile = 'authorized_folders.json';
const String _registryTemp = 'authorized_folders.json.tmp';

/// 由真实目录身份生成的稳定编号。同一个位置换成另一个目录时编号也不同。
String workspaceRootIdForIdentity(String identityDigest) {
  final String digest = identityDigest.trim().toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
    throw const StorageFailure('workspace-identity-invalid');
  }
  return 'w_${digest.substring(0, 24)}';
}

/// Only the local picker needs the distinguishing parent names. Never
/// return the complete registration, absolute path or directory digest.
String workspaceRootLabel(
  DesktopWorkspaceGrantRecord root,
  Iterable<DesktopWorkspaceGrantRecord> all,
) {
  final peers = all.where(
    (item) =>
        item.rootId != root.rootId &&
        item.name.toLowerCase() == root.name.toLowerCase(),
  );
  if (peers.isEmpty) return root.name;
  List<String> parents(String path) => path
      .split(RegExp(r'[\\/]+'))
      .where((part) => part.isNotEmpty)
      .toList()
      .reversed
      .skip(1)
      .toList();
  final local = parents(root.path);
  final others = peers.map((item) => parents(item.path)).toList();
  final qualifiers = <String>[];
  for (var i = 0; others.isNotEmpty && i < local.length; i++) {
    final name = local[i];
    final remaining = others.length;
    others.removeWhere(
      (path) => i >= path.length || path[i].toLowerCase() != name.toLowerCase(),
    );
    if (others.length != remaining) {
      qualifiers.add(
        RegExp(r'^[a-zA-Z]:$').hasMatch(name) ? '${name[0]} 盘' : name,
      );
    }
  }
  if (qualifiers.isEmpty) return root.name;
  final label = '${root.name} · ${qualifiers.reversed.join(' / ')}';
  return label.length <= 512
      ? label
      : '${root.name} · …${String.fromCharCodes(label.runes.toList().reversed.take(160).toList().reversed)}';
}

final class DesktopWorkspaceGrantRecord {
  const DesktopWorkspaceGrantRecord({
    required this.rootId,
    required this.name,
    required this.path,
    required this.identityDigest,
    required this.createdAt,
  });

  final String rootId;
  final String name;
  final String path;
  final String identityDigest;
  final int createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'rootId': rootId,
    'name': name,
    'path': path,
    'identityDigest': identityDigest,
    'createdAt': createdAt,
  };

  static DesktopWorkspaceGrantRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? rootId = raw['rootId'];
    final Object? name = raw['name'];
    final Object? path = raw['path'];
    final Object? identityDigest = raw['identityDigest'];
    final Object? createdAt = raw['createdAt'];
    if (rootId is! String ||
        name is! String ||
        path is! String ||
        identityDigest is! String ||
        createdAt is! int ||
        createdAt < 0) {
      return null;
    }
    final String digest = identityDigest.trim().toLowerCase();
    final String cleanPath = path.trim();
    final String cleanName = name.trim();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        cleanPath.isEmpty ||
        cleanPath.length > 4096 ||
        cleanName.isEmpty ||
        cleanName.runes.length > 80) {
      return null;
    }
    String expectedId;
    try {
      expectedId = workspaceRootIdForIdentity(digest);
    } on StorageFailure {
      return null;
    }
    if (rootId != expectedId) return null;
    return DesktopWorkspaceGrantRecord(
      rootId: rootId,
      name: cleanName,
      path: cleanPath,
      identityDigest: digest,
      createdAt: createdAt,
    );
  }
}

/// 授权登记只保存根身份、路径和显示名，不保存扫描内容或文件正文。
final class DesktopWorkspaceRegistry {
  DesktopWorkspaceRegistry._(this._file, this._temp);

  final File _file;
  final File _temp;

  static DesktopWorkspaceRegistry open(DesktopStorage storage) {
    return DesktopWorkspaceRegistry._(
      storage.managedFile('workspaces', const <String>[_registryFile]),
      storage.managedFile('workspaces', const <String>[_registryTemp]),
    );
  }

  Map<String, DesktopWorkspaceGrantRecord> load() {
    final Map<String, DesktopWorkspaceGrantRecord> records =
        <String, DesktopWorkspaceGrantRecord>{};
    try {
      if (!_file.existsSync() || _file.lengthSync() > _maxRegistryBytes) {
        return records;
      }
      final Object? decoded = jsonDecode(_file.readAsStringSync());
      if (decoded is! Map || decoded['format'] != _formatVersion) {
        return records;
      }
      final Object? entries = decoded['roots'];
      if (entries is! List || entries.length > 32) return records;
      final Set<String> paths = <String>{};
      for (final Object? entry in entries) {
        final DesktopWorkspaceGrantRecord? record =
            DesktopWorkspaceGrantRecord.fromJson(entry);
        if (record == null) continue;
        final String pathKey = normalizeWorkspaceRootPathForBinding(
          record.path,
        );
        if (paths.add(pathKey)) records[record.rootId] = record;
      }
    } on Object {
      return <String, DesktopWorkspaceGrantRecord>{};
    }
    return records;
  }

  void save(Iterable<DesktopWorkspaceGrantRecord> records) {
    final List<DesktopWorkspaceGrantRecord> ordered =
        records.toList(growable: false)..sort(
          (DesktopWorkspaceGrantRecord a, DesktopWorkspaceGrantRecord b) =>
              a.createdAt.compareTo(b.createdAt),
        );
    if (ordered.length > 32) {
      throw const StorageFailure('workspace-limit');
    }
    final String payload = jsonEncode(<String, Object?>{
      'format': _formatVersion,
      'roots': <Map<String, Object?>>[
        for (final DesktopWorkspaceGrantRecord record in ordered)
          record.toJson(),
      ],
    });
    _temp.writeAsStringSync(payload, flush: true);
    try {
      _temp.renameSync(_file.path);
    } on FileSystemException {
      if (!_file.existsSync()) {
        rethrow;
      }
      final File backup = File('${_file.path}.bak');
      if (backup.existsSync()) backup.deleteSync();
      _file.renameSync(backup.path);
      try {
        _temp.renameSync(_file.path);
        backup.deleteSync();
      } on Object {
        if (!_file.existsSync() && backup.existsSync()) {
          backup.renameSync(_file.path);
        }
        rethrow;
      }
    }
    if (!_file.existsSync() || _file.readAsStringSync() != payload) {
      throw const StorageFailure('workspace-failed');
    }
  }
}
