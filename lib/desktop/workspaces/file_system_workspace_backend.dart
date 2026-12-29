/// Windows 桌面文件系统后端：不跟随链接，有限深度扫描，按授权决定是否读内容摘要。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'workspace_observation_models.dart';

class FileSystemWorkspaceBackend implements WorkspaceDirectoryBackend {
  FileSystemWorkspaceBackend({
    this.maxEntries = 100000,
    this.maxDepth = 64,
    this.maxContentDigestBytes = 64 * 1024 * 1024,
  });

  final int maxEntries;
  final int maxDepth;
  final int maxContentDigestBytes;
  final Map<String, _PinnedRoot> _pins = <String, _PinnedRoot>{};

  static final _WindowsFileApi? _windows = Platform.isWindows
      ? _WindowsFileApi()
      : null;

  /// 核对一个候选根的真实身份，但不建立订阅、不保存授权、不扫描正文。
  Future<WorkspaceRootInspection> inspectRoot(String rawPath) async {
    final String normalized = _normalizeRootPath(rawPath);
    final String canonical = _resolveRootPath(normalized);
    final String identity = _directoryIdentity(canonical);
    final String digest = sha256.convert(utf8.encode(identity)).toString();
    return WorkspaceRootInspection(
      canonicalPath: canonical,
      identityDigest: digest,
    );
  }

  @override
  Future<void> validateRoot(WorkspaceRootGrant grant) async {
    final String rootId = grant.rootId.trim();
    if (rootId.isEmpty) {
      throw const WorkspaceBoundaryException('missing_root_identity');
    }
    final String normalized = _normalizeRootPath(grant.path);
    final String canonical = _resolveRootPath(normalized);
    _pins[rootId] = _PinnedRoot(
      requestedPath: _pathKey(normalized),
      canonicalPath: _pathKey(canonical),
      identity: _directoryIdentity(canonical),
    );
  }

  @override
  Future<WorkspaceScanResult> scan(WorkspaceRootGrant grant) async {
    final String root = _verifiedRoot(grant);
    final List<WorkspaceScannedEntry> entries = <WorkspaceScannedEntry>[];
    final List<String> rejected = <String>[];
    final List<String> unreadable = <String>[];
    final List<({String path, int depth})> pending =
        <({String path, int depth})>[(path: root, depth: 0)];
    bool truncated = false;

    while (pending.isNotEmpty && !truncated) {
      _verifiedRoot(grant);
      final ({String path, int depth}) current = pending.removeLast();
      if (!p.equals(current.path, root)) {
        final String relative = _relativeTo(root, current.path);
        if (relative.isEmpty) {
          rejected.add(workspacePathBasename(current.path));
          continue;
        }
        try {
          if (_pathContainsRedirect(root, current.path)) {
            rejected.add(relative);
            continue;
          }
        } on FileSystemException {
          unreadable.add(relative);
          continue;
        }
      }
      List<FileSystemEntity> children;
      try {
        children = await Directory(
          current.path,
        ).list(followLinks: false).toList();
      } on FileSystemException {
        if (current.path == root) {
          throw const WorkspaceRootUnavailableException('root_list_failed');
        }
        final String relative = _relativeTo(root, current.path);
        unreadable.add(relative.isEmpty ? '.' : relative);
        continue;
      }
      children.sort(
        (FileSystemEntity a, FileSystemEntity b) =>
            a.path.toLowerCase().compareTo(b.path.toLowerCase()),
      );
      for (final FileSystemEntity entity in children) {
        final String relative = _relativeTo(root, entity.path);
        if (relative.isEmpty ||
            normalizeWorkspaceRelativePath(relative).isEmpty) {
          rejected.add(
            relative.isEmpty ? workspacePathBasename(entity.path) : relative,
          );
          continue;
        }
        FileSystemEntityType type;
        try {
          type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        } on FileSystemException {
          unreadable.add(relative);
          continue;
        }
        if (type == FileSystemEntityType.notFound) continue;
        try {
          if (_isRedirectEntity(entity.path, type)) {
            rejected.add(relative);
            continue;
          }
        } on FileSystemException {
          unreadable.add(relative);
          continue;
        }
        if (type == FileSystemEntityType.directory) {
          if (current.depth + 1 > maxDepth) {
            truncated = true;
            break;
          }
          pending.add((path: entity.path, depth: current.depth + 1));
          continue;
        }
        if (type != FileSystemEntityType.file) continue;
        if (entries.length >= maxEntries) {
          truncated = true;
          break;
        }
        try {
          final WorkspaceScannedEntry? entry = await _readEntry(
            root: root,
            relativePath: relative,
            filePath: entity.path,
            allowContentDigest: grant.allowContentDigest,
          );
          if (entry != null) entries.add(entry);
        } on FileSystemException {
          unreadable.add(relative);
        }
      }
    }
    _verifiedRoot(grant);

    entries.sort(
      (WorkspaceScannedEntry a, WorkspaceScannedEntry b) =>
          a.relativePath.compareTo(b.relativePath),
    );
    rejected.sort();
    unreadable.sort();
    return WorkspaceScanResult(
      entries: List<WorkspaceScannedEntry>.unmodifiable(entries),
      rejectedPaths: List<String>.unmodifiable(rejected),
      unreadablePaths: List<String>.unmodifiable(unreadable),
      truncated: truncated,
    );
  }

  @override
  Stream<WorkspaceWatchSignal> watch(WorkspaceRootGrant grant) {
    final String root;
    try {
      root = _verifiedRoot(grant);
    } on WorkspaceBoundaryException catch (error) {
      return Stream<WorkspaceWatchSignal>.value(
        WorkspaceWatchDisconnected(detail: 'boundary:${error.reason}'),
      );
    } on WorkspaceRootUnavailableException catch (error) {
      return Stream<WorkspaceWatchSignal>.value(
        WorkspaceWatchDisconnected(detail: error.reason),
      );
    }

    late StreamController<WorkspaceWatchSignal> controller;
    StreamSubscription<FileSystemEvent>? nativeSub;
    bool stopped = false;

    Future<void> cancelNative() async {
      final StreamSubscription<FileSystemEvent>? sub = nativeSub;
      nativeSub = null;
      if (sub == null) return;
      try {
        await sub.cancel();
      } on Object {
        return;
      }
    }

    void stopWith(WorkspaceWatchSignal signal) {
      if (stopped) return;
      stopped = true;
      if (!controller.isClosed) controller.add(signal);
      unawaited(
        cancelNative().whenComplete(() {
          if (!controller.isClosed) unawaited(controller.close());
        }),
      );
    }

    controller = StreamController<WorkspaceWatchSignal>(
      onListen: () {
        try {
          nativeSub = Directory(root)
              .watch(recursive: true, events: FileSystemEvent.all)
              .listen(
                (FileSystemEvent event) {
                  if (stopped) return;
                  try {
                    final String current = _verifiedRoot(grant);
                    final WorkspaceWatchSignal? signal = _mapWatchEvent(
                      current,
                      event,
                    );
                    if (signal != null && !controller.isClosed) {
                      controller.add(signal);
                    }
                  } on WorkspaceBoundaryException catch (error) {
                    stopWith(
                      WorkspaceWatchDisconnected(
                        detail: 'boundary:${error.reason}',
                      ),
                    );
                  } on WorkspaceRootUnavailableException catch (error) {
                    stopWith(WorkspaceWatchDisconnected(detail: error.reason));
                  } on FileSystemException {
                    stopWith(
                      const WorkspaceWatchDisconnected(detail: 'watch_error'),
                    );
                  }
                },
                onError: (Object error, StackTrace stack) => stopWith(
                  const WorkspaceWatchDisconnected(detail: 'watch_error'),
                ),
                onDone: () => stopWith(
                  const WorkspaceWatchDisconnected(
                    detail: 'watch_stream_closed',
                  ),
                ),
                cancelOnError: false,
              );
        } on FileSystemException {
          stopWith(const WorkspaceWatchDisconnected(detail: 'watch_error'));
        } on Object {
          stopWith(const WorkspaceWatchOverflow(detail: 'watch_start_failed'));
        }
      },
      onCancel: () async {
        stopped = true;
        await cancelNative();
      },
    );
    return controller.stream;
  }

  @override
  Future<WorkspaceFileProbe> probe(
    WorkspaceRootGrant grant,
    String relativePath,
  ) async {
    final String normalized = normalizeWorkspaceRelativePath(relativePath);
    if (normalized.isEmpty) {
      return const WorkspaceFileProbe.blocked('path_outside_root');
    }
    final String root;
    try {
      root = _verifiedRoot(grant);
    } on WorkspaceBoundaryException catch (error) {
      return WorkspaceFileProbe.unavailable('boundary:${error.reason}');
    } on WorkspaceRootUnavailableException catch (error) {
      return WorkspaceFileProbe.unavailable(error.reason);
    }

    String current = root;
    final List<String> segments = normalized.split('/');
    for (int index = 0; index < segments.length; index++) {
      current = p.join(current, segments[index]);
      FileSystemEntityType type;
      try {
        type = FileSystemEntity.typeSync(current, followLinks: false);
      } on FileSystemException {
        return const WorkspaceFileProbe.unavailable('probe_failed');
      }
      if (type == FileSystemEntityType.notFound) {
        return const WorkspaceFileProbe.missing();
      }
      try {
        if (_isRedirectEntity(current, type)) {
          return const WorkspaceFileProbe.blocked('link_or_junction');
        }
      } on FileSystemException {
        return const WorkspaceFileProbe.unavailable('probe_failed');
      }
      final bool last = index == segments.length - 1;
      if (!last && type != FileSystemEntityType.directory) {
        return const WorkspaceFileProbe.missing();
      }
      if (last && type != FileSystemEntityType.file) {
        return const WorkspaceFileProbe.blocked('not_a_regular_file');
      }
    }
    try {
      final WorkspaceScannedEntry? entry = await _readEntry(
        root: root,
        relativePath: normalized,
        filePath: current,
        allowContentDigest: grant.allowContentDigest,
      );
      _verifiedRoot(grant);
      return entry == null
          ? const WorkspaceFileProbe.missing()
          : WorkspaceFileProbe.present(entry);
    } on WorkspaceBoundaryException catch (error) {
      return WorkspaceFileProbe.unavailable('boundary:${error.reason}');
    } on WorkspaceRootUnavailableException catch (error) {
      return WorkspaceFileProbe.unavailable(error.reason);
    } on FileSystemException {
      return const WorkspaceFileProbe.unavailable('content_read_failed');
    }
  }

  String _normalizeRootPath(String rawPath) {
    final String raw = rawPath.trim();
    if (raw.isEmpty ||
        raw.contains('\u0000') ||
        !p.isAbsolute(raw) ||
        raw.replaceAll(r'\', '/').split('/').contains('..')) {
      throw const WorkspaceBoundaryException('root_not_absolute');
    }
    final String normalized = p.normalize(raw);
    if (Platform.isWindows &&
        !RegExp(
          r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)',
        ).hasMatch(normalized)) {
      throw const WorkspaceBoundaryException('root_not_absolute');
    }
    return normalized;
  }

  String _resolveRootPath(String normalized) {
    _assertNoRedirectsInAbsolutePath(normalized);
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      normalized,
      followLinks: false,
    );
    if (type != FileSystemEntityType.directory) {
      throw const WorkspaceBoundaryException('root_not_directory');
    }
    final String canonical;
    try {
      canonical = Directory(normalized).resolveSymbolicLinksSync();
    } on FileSystemException {
      throw const WorkspaceRootUnavailableException('root_unresolvable');
    }
    _assertNoRedirectsInAbsolutePath(canonical);
    return canonical;
  }

  void _assertNoRedirectsInAbsolutePath(String path) {
    String current = path;
    while (true) {
      FileSystemEntityType type;
      try {
        type = FileSystemEntity.typeSync(current, followLinks: false);
      } on FileSystemException {
        throw const WorkspaceRootUnavailableException('root_stat_failed');
      }
      if (type == FileSystemEntityType.link) {
        throw const WorkspaceBoundaryException(
          'root_path_contains_link_or_junction',
        );
      }
      if (type == FileSystemEntityType.notFound) {
        throw const WorkspaceRootUnavailableException('root_missing');
      }
      if (Platform.isWindows) {
        bool reparse;
        try {
          reparse = _windows!.isReparsePoint(current);
        } on FileSystemException {
          throw const WorkspaceRootUnavailableException('root_stat_failed');
        }
        if (reparse) {
          throw const WorkspaceBoundaryException(
            'root_path_contains_reparse_point',
          );
        }
      }
      final String parent = p.dirname(current);
      if (p.equals(parent, current)) break;
      current = parent;
    }
  }

  String _verifiedRoot(WorkspaceRootGrant grant) {
    final String rootId = grant.rootId.trim();
    final _PinnedRoot? pin = _pins[rootId];
    if (pin == null) {
      throw const WorkspaceBoundaryException('root_not_authorized');
    }
    final String normalized = _normalizeRootPath(grant.path);
    if (_pathKey(normalized) != pin.requestedPath) {
      throw const WorkspaceBoundaryException('root_grant_changed');
    }
    final String canonical = _resolveRootPath(normalized);
    if (_pathKey(canonical) != pin.canonicalPath) {
      throw const WorkspaceBoundaryException('root_path_changed');
    }
    if (_directoryIdentity(canonical) != pin.identity) {
      throw const WorkspaceBoundaryException('root_identity_changed');
    }
    return canonical;
  }

  String _directoryIdentity(String canonical) {
    if (Platform.isWindows) {
      try {
        final String? identity = _windows!.directoryIdentity(canonical);
        if (identity != null) return identity;
      } on FileSystemException {
        throw const WorkspaceRootUnavailableException(
          'root_identity_unavailable',
        );
      }
      throw const WorkspaceRootUnavailableException(
        'root_identity_unavailable',
      );
    }
    return 'path:${_pathKey(canonical)}';
  }

  String _pathKey(String path) {
    final String normalized = p.normalize(path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  bool _isRedirectEntity(String path, FileSystemEntityType type) {
    if (type == FileSystemEntityType.link) return true;
    if (type == FileSystemEntityType.notFound) return false;
    return Platform.isWindows && _windows!.isReparsePoint(path);
  }

  bool _pathContainsRedirect(String root, String candidate) {
    final String relative = p.relative(candidate, from: root);
    if (relative == '.' || relative.isEmpty) return false;
    if (p.isAbsolute(relative) ||
        relative == '..' ||
        relative.startsWith('..${p.separator}')) {
      return true;
    }
    String current = root;
    final List<String> segments = p.split(relative);
    for (int index = 0; index < segments.length; index++) {
      current = p.join(current, segments[index]);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        current,
        followLinks: false,
      );
      if (type == FileSystemEntityType.link) return true;
      if (type == FileSystemEntityType.notFound) return false;
      if (Platform.isWindows && _windows!.isReparsePoint(current)) {
        return true;
      }
      if (index < segments.length - 1 &&
          type != FileSystemEntityType.directory) {
        return true;
      }
    }
    return false;
  }

  Future<WorkspaceScannedEntry?> _readEntry({
    required String root,
    required String relativePath,
    required String filePath,
    required bool allowContentDigest,
  }) async {
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      filePath,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file ||
        _isRedirectEntity(filePath, type)) {
      return null;
    }
    final File file = File(filePath);
    final FileStat stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) return null;
    String? contentDigest;
    if (allowContentDigest && stat.size <= maxContentDigestBytes) {
      final Digest digest = await sha256.bind(file.openRead()).first;
      contentDigest = digest.toString();
    }
    return WorkspaceScannedEntry(
      relativePath: normalizeWorkspaceRelativePath(relativePath),
      size: stat.size,
      modifiedAt: stat.modified.toUtc(),
      contentDigest: contentDigest,
    );
  }

  WorkspaceWatchSignal? _mapWatchEvent(String root, FileSystemEvent event) {
    final String relative = _relativeTo(root, event.path);
    if (relative.isEmpty) {
      return const WorkspaceWatchOverflow(detail: 'watch_outside_root');
    }
    try {
      if (_pathContainsRedirect(root, event.path)) {
        return const WorkspaceWatchOverflow(
          detail: 'boundary:watch_path_redirect',
        );
      }
    } on FileSystemException {
      return const WorkspaceWatchOverflow(
        detail: 'boundary:watch_path_unreadable',
      );
    }
    if (event is FileSystemMoveEvent) {
      final String? destination = event.destination;
      if (destination == null) {
        return const WorkspaceWatchOverflow(detail: 'move_without_destination');
      }
      final String to = _relativeTo(root, destination);
      if (to.isEmpty) {
        return const WorkspaceWatchOverflow(
          detail: 'directory_or_boundary_move',
        );
      }
      try {
        if (_pathContainsRedirect(root, destination)) {
          return const WorkspaceWatchOverflow(
            detail: 'boundary:watch_path_redirect',
          );
        }
      } on FileSystemException {
        return const WorkspaceWatchOverflow(
          detail: 'boundary:watch_path_unreadable',
        );
      }
      if (event.isDirectory) {
        return const WorkspaceWatchOverflow(
          detail: 'directory_or_boundary_move',
        );
      }
      return WorkspaceWatchMoved(
        fromRelativePath: relative,
        toRelativePath: to,
      );
    }
    if (event.isDirectory) {
      return WorkspaceWatchChanged(
        relativePath: relative,
        change: WorkspaceChangeKind.modified,
        isDirectory: true,
      );
    }
    if (event is FileSystemCreateEvent) {
      return WorkspaceWatchChanged(
        relativePath: relative,
        change: WorkspaceChangeKind.created,
      );
    }
    if (event is FileSystemModifyEvent) {
      return WorkspaceWatchChanged(
        relativePath: relative,
        change: WorkspaceChangeKind.modified,
      );
    }
    if (event is FileSystemDeleteEvent) {
      return WorkspaceWatchChanged(
        relativePath: relative,
        change: WorkspaceChangeKind.deleted,
      );
    }
    return null;
  }

  String _relativeTo(String root, String other) {
    final String relative = p.relative(other, from: root);
    if (relative == '.' || p.isAbsolute(relative)) return '';
    final String normalized = relative.replaceAll(r'\', '/');
    if (normalized == '..' || normalized.startsWith('../')) return '';
    return normalizeWorkspaceRelativePath(normalized);
  }
}

final class _PinnedRoot {
  const _PinnedRoot({
    required this.requestedPath,
    required this.canonicalPath,
    required this.identity,
  });

  final String requestedPath;
  final String canonicalPath;
  final String identity;
}

typedef _WinBuf = Pointer<Void>;
typedef _WinPath = Pointer<Uint16>;

final class _WindowsFileApi {
  _WindowsFileApi() {
    final DynamicLibrary kernel = DynamicLibrary.open('kernel32.dll');
    _alloc = kernel
        .lookupFunction<
          _WinBuf Function(Uint32, IntPtr),
          _WinBuf Function(int, int)
        >('LocalAlloc');
    _free = kernel
        .lookupFunction<_WinBuf Function(_WinBuf), _WinBuf Function(_WinBuf)>(
          'LocalFree',
        );
    _close = kernel
        .lookupFunction<Int32 Function(_WinBuf), int Function(_WinBuf)>(
          'CloseHandle',
        );
    _getAttributes = kernel
        .lookupFunction<Uint32 Function(_WinPath), int Function(_WinPath)>(
          'GetFileAttributesW',
        );
    _createFile = kernel
        .lookupFunction<
          _WinBuf Function(
            _WinPath,
            Uint32,
            Uint32,
            _WinBuf,
            Uint32,
            Uint32,
            _WinBuf,
          ),
          _WinBuf Function(_WinPath, int, int, _WinBuf, int, int, _WinBuf)
        >('CreateFileW');
    _queryInfo = kernel
        .lookupFunction<
          Int32 Function(_WinBuf, Pointer<Uint32>),
          int Function(_WinBuf, Pointer<Uint32>)
        >('GetFileInformationByHandle');
  }

  late final _WinBuf Function(int, int) _alloc;
  late final _WinBuf Function(_WinBuf) _free;
  late final int Function(_WinBuf) _close;
  late final int Function(_WinPath) _getAttributes;
  late final _WinBuf Function(_WinPath, int, int, _WinBuf, int, int, _WinBuf)
  _createFile;
  late final int Function(_WinBuf, Pointer<Uint32>) _queryInfo;

  bool isReparsePoint(String path) {
    return _withPath(path, (_WinPath wide) {
      final int attributes = _getAttributes(wide);
      if (attributes == 0xffffffff) {
        throw FileSystemException('GetFileAttributesW failed', path);
      }
      return attributes & 0x00000400 != 0;
    });
  }

  String? directoryIdentity(String path) {
    return _withPath(path, (_WinPath wide) {
      final _WinBuf handle = _createFile(
        wide,
        0x00000080,
        0x00000007,
        nullptr,
        3,
        0x02200000,
        nullptr,
      );
      if (handle == nullptr || handle.address == -1) return null;
      try {
        final _WinBuf raw = _alloc(0x0040, 52);
        if (raw == nullptr) return null;
        try {
          final Pointer<Uint32> info = raw.cast<Uint32>();
          if (_queryInfo(handle, info) == 0) return null;
          final int attributes = info[0];
          if (attributes & 0x00000400 != 0 || attributes & 0x00000010 == 0) {
            return null;
          }
          return '${info[7]}:${info[11]}:${info[12]}:${info[2]}:${info[1]}';
        } finally {
          _free(raw);
        }
      } finally {
        _close(handle);
      }
    });
  }

  T _withPath<T>(String value, T Function(_WinPath) body) {
    final List<int> units = value.codeUnits;
    final _WinBuf raw = _alloc(0x0040, (units.length + 1) * 2);
    if (raw == nullptr) {
      throw FileSystemException('LocalAlloc failed', value);
    }
    try {
      final Pointer<Uint16> wide = raw.cast<Uint16>();
      final List<int> buffer = wide.asTypedList(units.length + 1);
      buffer.setAll(0, units);
      buffer[units.length] = 0;
      return body(wide);
    } finally {
      _free(raw);
    }
  }
}
