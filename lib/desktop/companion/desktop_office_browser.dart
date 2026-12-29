import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import 'package:path/path.dart' as p;

import '../storage_root.dart';
import '../windows_folder_picker.dart' show DesktopFolders, DesktopLocation;
import '../workspaces/desktop_workspace_service.dart';
import '../workspaces/workspace_root_registry.dart';

/// 手机端与窗口端共用的电脑目录浏览和登记结果。所有字段都可直接编码为 JSON。
final class DesktopOfficeVolume {
  const DesktopOfficeVolume({
    required this.path,
    required this.label,
    required this.ready,
  });

  final String path;
  final String label;
  final bool ready;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'label': label,
    'ready': ready,
  };
}

final class DesktopOfficeEntry {
  const DesktopOfficeEntry({
    required this.path,
    required this.name,
    required this.folder,
    required this.link,
    required this.drive,
  });

  final String path;
  final String name;
  final bool folder;
  final bool link;
  final bool drive;

  bool get selectable => folder && !link;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'name': name,
    'folder': folder,
    'link': link,
    'drive': drive,
    'selectable': selectable,
  };
}

final class DesktopOfficePage {
  const DesktopOfficePage({
    required this.path,
    required this.items,
    required this.nextCursor,
    required this.truncated,
  });

  final String? path;
  final List<DesktopOfficeEntry> items;
  final int? nextCursor;
  final bool truncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'items': <Map<String, Object?>>[for (final item in items) item.toJson()],
    'nextCursor': nextCursor,
    'truncated': truncated,
  };
}

/// 已核对真实目录身份的候选工作区。路径只用于显示和重新核对，
/// 真正绑定以 [rootId] 与 [identityDigest] 为准。
final class DesktopOfficeFolderPreview {
  const DesktopOfficeFolderPreview({
    required this.path,
    required this.name,
    required this.rootId,
    required this.identityDigest,
    required this.writable,
    required this.writeReason,
    required this.alreadyAuthorized,
    required this.fileCount,
    required this.rejectedCount,
    required this.unreadableCount,
    required this.scanTruncated,
    required this.createdAt,
    this.scanPending = false,
  });

  final String path;
  final String name;
  final String rootId;
  final String identityDigest;
  final bool writable;
  final String? writeReason;
  final bool alreadyAuthorized;
  final int fileCount;
  final int rejectedCount;
  final int unreadableCount;
  final bool scanTruncated;
  final int? createdAt;

  /// 只核对身份与写入、尚未递归统计时为 true。此时计数不作数。
  final bool scanPending;

  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'name': name,
    'rootId': rootId,
    'identityDigest': identityDigest,
    'writable': writable,
    'writeReason': writeReason,
    'alreadyAuthorized': alreadyAuthorized,
    'fileCount': fileCount,
    'rejectedCount': rejectedCount,
    'unreadableCount': unreadableCount,
    'scanTruncated': scanTruncated,
    'scanPending': scanPending,
    'createdAt': createdAt,
  };

  static DesktopOfficeFolderPreview? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String? path = raw['path'] is String ? raw['path'] as String : null;
    final String? name = raw['name'] is String ? raw['name'] as String : null;
    final String? rootId = raw['rootId'] is String
        ? raw['rootId'] as String
        : null;
    final String? digest = raw['identityDigest'] is String
        ? raw['identityDigest'] as String
        : null;
    final Object? writable = raw['writable'];
    final Object? already = raw['alreadyAuthorized'];
    if (path == null ||
        name == null ||
        rootId == null ||
        digest == null ||
        writable is! bool ||
        already is! bool) {
      return null;
    }
    int count(Object? value) => value is int && value >= 0 ? value : 0;
    return DesktopOfficeFolderPreview(
      path: path,
      name: name,
      rootId: rootId,
      identityDigest: digest,
      writable: writable,
      writeReason: raw['writeReason'] is String
          ? raw['writeReason'] as String
          : null,
      alreadyAuthorized: already,
      fileCount: count(raw['fileCount']),
      rejectedCount: count(raw['rejectedCount']),
      unreadableCount: count(raw['unreadableCount']),
      scanTruncated: raw['scanTruncated'] == true,
      scanPending: raw['scanPending'] == true,
      createdAt: raw['createdAt'] is int && (raw['createdAt'] as int) >= 0
          ? raw['createdAt'] as int
          : null,
    );
  }
}

/// 只把可核对的登记动作交给目录服务，方便两端共用同一套身份校验。
abstract interface class DesktopOfficeRoots {
  Future<DesktopWorkspaceFolderPreview> prepare(
    String path, {
    bool deepScan = true,
  });

  Future<void> confirm(
    DesktopWorkspaceFolderPreview preview, {
    bool awaitBaseline = true,
  });

  List<DesktopWorkspaceGrantRecord> records();
}

final class DesktopWorkspaceOfficeRoots implements DesktopOfficeRoots {
  const DesktopWorkspaceOfficeRoots({
    required this.workspaces,
    required this.registry,
  });

  final DesktopWorkspaces workspaces;
  final DesktopWorkspaceRegistry registry;

  @override
  Future<DesktopWorkspaceFolderPreview> prepare(
    String path, {
    bool deepScan = true,
  }) => workspaces.prepareFolder(path, deepScan: deepScan);

  @override
  Future<void> confirm(
    DesktopWorkspaceFolderPreview preview, {
    bool awaitBaseline = true,
  }) => workspaces.confirmFolder(preview, awaitBaseline: awaitBaseline);

  @override
  List<DesktopWorkspaceGrantRecord> records() =>
      registry.load().values.toList(growable: false);
}

final class DesktopOfficeFailure implements Exception {
  const DesktopOfficeFailure(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'DesktopOfficeFailure($code)';
}

/// 已认证连接上的目录浏览与工作区建立。
///
/// 只返回当前机器真实存在的卷、目录和登记结果；不把路径当作权限。
/// 工作区仍由 DesktopWorkspaces 核对真实目录身份并写入授权登记。
final class DesktopOfficeBrowser {
  DesktopOfficeBrowser({
    required this._roots,
    this._folders = const DesktopFolders(),
    File? receiptFile,
    this._canWrite,
  }) : _receipts = _ReceiptStore(receiptFile);

  factory DesktopOfficeBrowser.open({
    required DesktopStorage storage,
    required DesktopWorkspaces workspaces,
    DesktopFolders folders = const DesktopFolders(),
    Future<bool> Function(String path)? canWrite,
  }) => DesktopOfficeBrowser(
    roots: DesktopWorkspaceOfficeRoots(
      workspaces: workspaces,
      registry: DesktopWorkspaceRegistry.open(storage),
    ),
    folders: folders,
    receiptFile: storage.managedFile('workspaces', const <String>[
      'office_operations.json',
    ]),
    canWrite: canWrite,
  );

  static const int _maxEntries = 5000;
  static const int _maxPage = 200;
  static final RegExp _operation = RegExp(r'^[A-Za-z0-9_-]{1,96}$');
  static final RegExp _drivePath = RegExp(
    r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)',
  );

  final DesktopOfficeRoots _roots;
  final DesktopFolders _folders;
  final _ReceiptStore _receipts;
  final Future<bool> Function(String path)? _canWrite;

  /// 只列当前电脑真实存在的盘符。写入能力在选中目录后再核对。
  Future<List<DesktopOfficeVolume>> volumes() async {
    final List<DesktopLocation> places;
    try {
      places = await _folders.places();
    } on Object {
      throw const DesktopOfficeFailure(
        'office.volumes-unavailable',
        '暂时无法读取这台电脑的磁盘。',
      );
    }
    final Set<String> seen = <String>{};
    final List<DesktopOfficeVolume> result = <DesktopOfficeVolume>[];
    for (final DesktopLocation place in places) {
      if (!place.drive) continue;
      final String path = p.normalize(place.path);
      if (!seen.add(path.toLowerCase())) continue;
      result.add(
        DesktopOfficeVolume(
          path: path,
          label: place.label,
          ready: Directory(path).existsSync(),
        ),
      );
    }
    result.sort(
      (DesktopOfficeVolume a, DesktopOfficeVolume b) =>
          a.path.toLowerCase().compareTo(b.path.toLowerCase()),
    );
    return result;
  }

  /// 按名称稳定排序后分页。链接目录会显示为不可选，不跟随进入。
  Future<DesktopOfficePage> list({
    String? path,
    int cursor = 0,
    int limit = 50,
    bool foldersOnly = true,
  }) async {
    if (cursor < 0 || limit < 1 || limit > _maxPage) {
      throw const DesktopOfficeFailure('office.invalid-page', '分页参数无效。');
    }
    if (path == null || path.trim().isEmpty) {
      final volumes = await this.volumes();
      final entries = <DesktopOfficeEntry>[
        for (final volume in volumes)
          DesktopOfficeEntry(
            path: volume.path,
            name: volume.label,
            folder: true,
            link: false,
            drive: true,
          ),
      ];
      return _page(null, entries, cursor, limit, truncated: false);
    }
    final String root = _absolute(path);
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      root,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      throw const DesktopOfficeFailure('office.path-missing', '这个文件夹已不存在。');
    }
    if (type == FileSystemEntityType.link) {
      throw const DesktopOfficeFailure(
        'office.path-link',
        '这个位置是链接，不能直接作为工作区，请选择真实文件夹。',
      );
    }
    if (type != FileSystemEntityType.directory) {
      throw const DesktopOfficeFailure('office.not-directory', '这个位置不是文件夹。');
    }
    final List<DesktopOfficeEntry> entries = <DesktopOfficeEntry>[];
    var truncated = false;
    try {
      await for (final FileSystemEntity entity in Directory(
        root,
      ).list(followLinks: false)) {
        if (entries.length >= _maxEntries) {
          truncated = true;
          break;
        }
        final FileSystemEntityType child = FileSystemEntity.typeSync(
          entity.path,
          followLinks: false,
        );
        if (child == FileSystemEntityType.notFound) continue;
        final bool link = child == FileSystemEntityType.link;
        final bool folder = child == FileSystemEntityType.directory;
        if (foldersOnly && !folder) continue;
        entries.add(
          DesktopOfficeEntry(
            path: entity.path,
            name: p.basename(entity.path),
            folder: folder,
            link: link,
            drive: false,
          ),
        );
      }
    } on FileSystemException {
      throw const DesktopOfficeFailure(
        'office.path-unreadable',
        '打不开这个文件夹，请检查路径或访问权限。',
      );
    }
    entries.sort((DesktopOfficeEntry a, DesktopOfficeEntry b) {
      if (a.folder != b.folder) return a.folder ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return _page(root, entries, cursor, limit, truncated: truncated);
  }

  DesktopOfficePage _page(
    String? path,
    List<DesktopOfficeEntry> entries,
    int cursor,
    int limit, {
    required bool truncated,
  }) {
    final int start = cursor.clamp(0, entries.length);
    final int end = (start + limit).clamp(start, entries.length);
    final List<DesktopOfficeEntry> items = entries.sublist(start, end);
    return DesktopOfficePage(
      path: path,
      items: items,
      nextCursor: end < entries.length ? end : null,
      truncated: truncated,
    );
  }

  /// 核对真实目录身份并探测写入能力，不递归预扫描全树。
  /// 探测只创建并删除一个空临时文件。
  Future<DesktopOfficeFolderPreview> inspect(String path) async =>
      (await _inspect(path)).view;

  Future<
    ({DesktopOfficeFolderPreview view, DesktopWorkspaceFolderPreview source})
  >
  _inspect(String path, {bool deepScan = false}) async {
    final String clean = _absolute(path);
    late final DesktopWorkspaceFolderPreview source;
    try {
      source = await _roots.prepare(clean, deepScan: deepScan);
    } on StorageFailure catch (error) {
      throw _storageFailure(error);
    }
    final bool writable;
    if (_canWrite != null) {
      writable = await _canWrite(source.path);
    } else {
      writable = (await _probeWrite(source.path)).writable;
    }
    final String? reason = writable ? null : '这个文件夹不允许写入，可以只读使用或另选位置。';
    final List<DesktopWorkspaceGrantRecord> records = _roots.records();
    final DesktopWorkspaceGrantRecord? existing = records
        .where(
          (DesktopWorkspaceGrantRecord record) =>
              record.rootId == source.rootId,
        )
        .firstOrNull;
    return (
      view: DesktopOfficeFolderPreview(
        path: source.path,
        name: source.name,
        rootId: source.rootId,
        identityDigest: source.identityDigest,
        writable: writable,
        writeReason: reason,
        alreadyAuthorized: source.alreadyAuthorized || existing != null,
        fileCount: source.fileCount,
        rejectedCount: source.rejectedCount,
        unreadableCount: source.unreadableCount,
        scanTruncated: source.truncated,
        scanPending: source.scanPending,
        createdAt: existing?.createdAt,
      ),
      source: source,
    );
  }

  /// 同一操作号重放返回同一登记结果；同一操作号换路径直接冲突。
  /// 手机传入的 [expectedIdentityDigest] 必须与当前真实目录身份一致，
  /// 防止查看后目录被替换或移动到另一对象。
  Future<DesktopOfficeFolderPreview> createWorkspace({
    required String operationId,
    required String path,
    String? expectedIdentityDigest,
  }) async {
    if (!_operation.hasMatch(operationId)) {
      throw const DesktopOfficeFailure('office.invalid-operation', '操作号无效。');
    }
    final String clean = _absolute(path);
    final String? expected = _expectedDigest(expectedIdentityDigest);
    final DesktopOfficeFolderPreview? prior = _receipts.find(operationId);
    if (prior != null) {
      if (!_samePath(prior.path, clean)) {
        throw const DesktopOfficeFailure(
          'office.operation-conflict',
          '这个操作号已经用于另一个文件夹，请重新发起。',
        );
      }
      if (expected != null && prior.identityDigest != expected) {
        throw const DesktopOfficeFailure(
          'office.directory-changed',
          '这个文件夹的内容或身份已经变化，请重新选择。',
        );
      }
      return prior;
    }
    final inspection = await _inspect(clean);
    if (expected != null && inspection.view.identityDigest != expected) {
      throw const DesktopOfficeFailure(
        'office.directory-changed',
        '这个文件夹的内容或身份已经变化，请重新选择。',
      );
    }
    try {
      await _roots.confirm(inspection.source, awaitBaseline: false);
    } on StorageFailure catch (error) {
      throw _storageFailure(error);
    }
    final DesktopWorkspaceGrantRecord? record = _roots
        .records()
        .where(
          (DesktopWorkspaceGrantRecord item) =>
              item.rootId == inspection.view.rootId,
        )
        .firstOrNull;
    if (record == null) {
      throw const DesktopOfficeFailure(
        'office.workspace-missing',
        '工作区没有出现在登记里，请刷新后重试。',
      );
    }
    if (expected != null && record.identityDigest != expected) {
      throw const DesktopOfficeFailure(
        'office.directory-changed',
        '这个文件夹的内容或身份已经变化，请重新选择。',
      );
    }
    final DesktopOfficeFolderPreview result = DesktopOfficeFolderPreview(
      path: record.path,
      name: record.name,
      rootId: record.rootId,
      identityDigest: record.identityDigest,
      writable: inspection.view.writable,
      writeReason: inspection.view.writeReason,
      alreadyAuthorized: true,
      fileCount: inspection.view.fileCount,
      rejectedCount: inspection.view.rejectedCount,
      unreadableCount: inspection.view.unreadableCount,
      scanTruncated: inspection.view.scanTruncated,
      scanPending: inspection.view.scanPending,
      createdAt: record.createdAt,
    );
    _receipts.put(result, operationId: operationId);
    return result;
  }

  Future<({bool writable, String? reason})> _probeWrite(String path) async {
    final probe = File(
      p.join(path, '.lingpartner-write-${const Uuid().v4()}.tmp'),
    );
    try {
      await probe.create(exclusive: true);
    } on FileSystemException {
      return (writable: false, reason: '这个文件夹不允许写入。');
    }
    try {
      await probe.delete();
      return (writable: true, reason: null);
    } on FileSystemException {
      return (writable: false, reason: '未能清理权限检查文件。');
    }
  }

  String _absolute(String raw) {
    final String value = raw.trim();
    if (value.isEmpty || value.length > 4096 || value.contains('\u0000')) {
      throw const DesktopOfficeFailure('office.invalid-path', '文件夹路径无效。');
    }
    final String normalized = p.normalize(value);
    if (!p.isAbsolute(normalized) ||
        (Platform.isWindows && !_drivePath.hasMatch(normalized))) {
      throw const DesktopOfficeFailure('office.invalid-path', '请选择完整的文件夹路径。');
    }
    return normalized;
  }

  String? _expectedDigest(String? raw) {
    if (raw == null) return null;
    final String value = raw.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
      throw const DesktopOfficeFailure(
        'office.invalid-identity',
        '工作区的目录身份无效，请重新选择文件夹。',
      );
    }
    return value;
  }

  bool _samePath(String a, String b) => Platform.isWindows
      ? p.normalize(a).toLowerCase() == p.normalize(b).toLowerCase()
      : p.normalize(a) == p.normalize(b);

  DesktopOfficeFailure _storageFailure(StorageFailure error) {
    final String code = error.code;
    if (code == 'workspace-root-changed' ||
        code == 'workspace-root-replaced' ||
        code == 'workspace-root-identity-changed') {
      return const DesktopOfficeFailure(
        'office.directory-changed',
        '这个位置的内容或身份已经变化，请重新选择。',
      );
    }
    if (code == 'workspace-root-already-authorized') {
      return const DesktopOfficeFailure(
        'office.directory-elsewhere',
        '同一目录已经在另一个路径登记，请回到原工作区。',
      );
    }
    if (code == 'workspace-limit') {
      return const DesktopOfficeFailure('office.limit', '已登记的工作区太多，请先移除不用的。');
    }
    if (code == 'workspace-root-unavailable' ||
        code == 'workspace-root-not-authorized' ||
        code == 'workspace-root-not-absolute' ||
        code == 'workspace-root-too-long' ||
        code == 'workspace-root-not-directory' ||
        code == 'workspace-root-unresolvable' ||
        code == 'workspace-root-missing') {
      return const DesktopOfficeFailure(
        'office.directory-unavailable',
        '这个文件夹当前无法作为工作区，请另选位置。',
      );
    }
    if (code == 'workspace-confirm-cancelled') {
      return const DesktopOfficeFailure('office.cancelled', '这次建立工作区已取消。');
    }
    return const DesktopOfficeFailure(
      'office.workspace-failed',
      '未能建立工作区，请重试。',
    );
  }
}

final class _ReceiptStore {
  _ReceiptStore(this._file);

  final File? _file;
  Map<String, DesktopOfficeFolderPreview>? _cache;

  static const int _max = 128;
  static const int _maxBytes = 256 * 1024;

  Map<String, DesktopOfficeFolderPreview> get _items {
    final cached = _cache;
    if (cached != null) return cached;
    final result = <String, DesktopOfficeFolderPreview>{};
    final file = _file;
    try {
      if (file != null && file.existsSync() && file.lengthSync() <= _maxBytes) {
        final Object? raw = jsonDecode(file.readAsStringSync());
        if (raw is Map && raw['format'] == 1 && raw['items'] is Map) {
          for (final entry in (raw['items'] as Map).entries) {
            final key = entry.key;
            final value = DesktopOfficeFolderPreview.fromJson(entry.value);
            if (key is String && value != null) result[key] = value;
          }
        }
      }
    } on Object {
      // 坏回执不阻止重新浏览和登记。
    }
    return _cache = result;
  }

  DesktopOfficeFolderPreview? find(String operationId) => _items[operationId];

  void put(DesktopOfficeFolderPreview preview, {required String operationId}) {
    final next = Map<String, DesktopOfficeFolderPreview>.of(_items)
      ..[operationId] = preview;
    while (next.length > _max) {
      next.remove(next.keys.first);
    }
    _cache = next;
    final file = _file;
    if (file == null) return;
    try {
      final payload = jsonEncode(<String, Object?>{
        'format': 1,
        'items': <String, Object?>{
          for (final entry in next.entries) entry.key: entry.value.toJson(),
        },
      });
      final temp = File('${file.path}.tmp');
      temp.writeAsStringSync(payload, flush: true);
      try {
        temp.renameSync(file.path);
      } on FileSystemException {
        if (!file.existsSync()) rethrow;
        file.deleteSync();
        temp.renameSync(file.path);
      }
    } on Object {
      // 回执写失败不回滚已经建立的授权登记；下次同路径仍按目录身份幂等。
    }
  }
}
