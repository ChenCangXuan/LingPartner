import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../data/db/sqlite_binding.dart';
import '../data/db/db_names.dart';

part 'storage_validation.dart';
part 'storage_migration.dart';
part 'storage_upgrade.dart';
part 'storage_probe.dart';

enum DesktopChannel {
  personal,
  community;

  static const current = false
      ? DesktopChannel.personal
      : DesktopChannel.community;
}

/// Never expose an OS error containing private paths to a client.
final class StorageFailure implements Exception {
  const StorageFailure(this.code);
  final String code;
  @override
  String toString() => 'StorageFailure($code)';
}

abstract interface class StorageHost {
  String get userId;
  bool redirected(String path);
  String volume(String path);
  String directoryId(Directory directory);
  void checkChild(FileSystemEntity item);
  int available(String path);
  void createPrivate(Directory directory);
  void checkPrivate(Directory directory);
  void Function() acquire(String scope);
  String? read(String scope);
  void publish(String scope, String record);
}

String _hash(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

final class DesktopPaths {
  const DesktopPaths._(
    this.directory,
    this.id,
    this.volume,
    this.channel,
    this.directoryId, {
    String? vaultId,
  }) : _vaultId = vaultId ?? id;
  final Directory directory;
  final String id, volume, directoryId, _vaultId;
  final DesktopChannel channel;

  static const _folders = [
    'db',
    'personas',
    'user',
    'inbox',
    'exports',
    'attachments',
    'chunks',
    'sync',
    'index',
    'thumbnails',
    'workspaces',
    'models',
    'browser',
    'logs',
    'backups',
    'updates',
    'temp',
    'crashes',
    'owners',
    'runs',
  ];

  Directory folder(String name) {
    if (!_folders.contains(name)) throw const StorageFailure('invalid-folder');
    return Directory(p.join(directory.path, name));
  }

  File databaseFile(PartnerDb db) =>
      File(p.join(directory.path, db.relativePath));
  Directory office(String identity) =>
      Directory(p.join(folder('owners').path, _hash(identity)));
  Directory run(String work, String attempt) =>
      Directory(p.join(folder('runs').path, _hash(work), _hash(attempt)));

  Map<String, String> get childEnvironment => {
    for (final key in ['TMP', 'TEMP', 'TMPDIR']) key: folder('temp').path,
    'WEBVIEW2_USER_DATA_FOLDER': folder('browser').path,
  };

  Map<String, Object> get _record => {
    'path': directory.path,
    'id': id,
    if (_vaultId != id) 'vaultId': _vaultId,
    'volume': volume,
    'directoryId': directoryId,
  };
}

typedef StorageCheck = Future<void> Function(DesktopPaths root);

/// The same versioned, read-only business check must be supplied after restart.
typedef MigrationValidation = ({String id, StorageCheck check});

final class StorageEstimate {
  StorageEstimate._(
    this.destination,
    this.volume,
    this.parentId,
    this.availableBytes,
    this.peakBytes,
    Map<String, int> usage,
  ) : bytesByFolder = Map.unmodifiable(usage);
  final Directory destination;
  final String volume, parentId;
  final int availableBytes, peakBytes;
  final Map<String, int> bytesByFolder;
  bool get fits => availableBytes >= peakBytes;
}

typedef _Json = Map<String, dynamic>;
typedef _Entry = ({String relative, int? size, String? hash});

/// The background writer holds the lease throughout startup, work and migration.
final class DesktopStorage {
  DesktopStorage._(
    this._host,
    this._scope,
    this.channel,
    this._release,
    this._check,
    this._installation,
  );
  static const _marker = '.ling-root.json';
  static const _manifest = '.ling-transfer.json';
  static const _format = 2;
  static const _reserve = 16 * 1024 * 1024;

  final StorageHost _host;
  final String _scope;
  final DesktopChannel channel;
  String get userId => _host.userId;
  final void Function() _release;
  final StorageCheck _check;
  late DesktopPaths _active;
  final Directory _installation;
  final _required = <PartnerDb>{};
  String? _published;
  final _creating = <PartnerDb>{};
  final _released = Completer<void>();
  final _previews = <String, StorageEstimate>{};
  int _inFlight = 0;
  Duration _timeout = const Duration(seconds: 30);
  bool _closing = false;
  bool _opened = false;
  bool _closed = false;
  bool _moving = false;
  bool _blocked = false;
  DesktopPaths? _previous;
  DesktopPaths? _interrupted;

  DesktopPaths get root {
    if (_closed || _closing || _moving || _blocked) {
      throw const StorageFailure('not-writable');
    }
    return _active;
  }

  /// A move changes the physical root id. Note covers and other preferences
  /// still belong to the same private vault.
  String get vaultId => root._vaultId;

  /// Shown only after a clean restart on the new root. Never auto-delete it.
  DesktopPaths? get previousAfterRestart => _previous;
  Directory? get interruptedCopy => _interrupted?.directory;
  String get _leaf => '${channel.name}-$_scope';

  static DesktopStorage _session(
    StorageHost host,
    DesktopChannel channel,
    String accountId,
    String deviceId,
    StorageCheck check,
    Directory? installation,
  ) {
    final identity = [host.userId, channel.name, accountId, deviceId];
    if (identity.any((value) => value.trim().isEmpty)) {
      throw const StorageFailure('identity');
    }
    final program = installation ?? File(Platform.resolvedExecutable).parent;
    final writer = _hash([host.userId, channel.name]);
    return DesktopStorage._(
      host,
      _hash(identity),
      channel,
      host.acquire(writer),
      check,
      program,
    );
  }

  static StorageEstimate previewFirstUse({
    required StorageHost host,
    required DesktopChannel channel,
    required String accountId,
    required String deviceId,
    required Directory parent,
    Directory? installationDirectory,
  }) {
    final s = _session(
      host,
      channel,
      accountId,
      deviceId,
      (_) async {},
      installationDirectory,
    );
    try {
      if (host.read(s._scope) != null) {
        throw const StorageFailure('already-configured');
      }
      parent = s._selectedParent(parent);
      s._outsideManagedRoots(parent);
      final destination = Directory(p.join(parent.path, s._leaf));
      s._emptyShell(destination);
      s._proveDerivedPaths(parent);
      return StorageEstimate._(
        destination,
        host.volume(parent.path),
        host.directoryId(parent),
        host.available(parent.path),
        _reserve,
        const {},
      );
    } finally {
      s.close();
    }
  }

  static Future<DesktopStorage> open({
    required StorageHost host,
    required DesktopChannel channel,
    required String accountId,
    required String deviceId,
    Directory? firstUseParent,
    StorageEstimate? firstUsePreview,
    Duration callbackTimeout = const Duration(seconds: 30),
    Directory? reconnectParent,
    Directory? installationDirectory,
    MigrationValidation? resumeValidation,
    required StorageCheck check,
  }) async {
    final session = _session(
      host,
      channel,
      accountId,
      deviceId,
      check,
      installationDirectory,
    );
    try {
      session._timeout = callbackTimeout;
      await session._open(
        firstUseParent ?? firstUsePreview?.destination.parent,
        reconnectParent,
        resumeValidation,
        firstUsePreview,
      );
      session._opened = true;
      return session;
    } catch (_) {
      session.close();
      rethrow;
    }
  }

  /// Record an intention to create separately from the durable requirement
  /// to find an existing database. Confirm the first successful open before
  /// accepting any business writes.
  File prepareDatabase(PartnerDb name) {
    final active = root;
    _assertCurrent(active);
    if (!_required.contains(name) && _creating.add(name)) {
      _saveInventory(active);
    }
    return active.databaseFile(name);
  }

  void confirmDatabase(PartnerDb name) {
    final active = root;
    _assertCurrent(active);
    final file = active.databaseFile(name);
    _regular(file);
    if (file.lengthSync() == 0) throw const StorageFailure('invalid-database');
    _creating.remove(name);
    if (_required.add(name)) _saveInventory(active);
  }

  bool _observe(DesktopPaths active) {
    final before = _required.length;
    for (final db in PartnerDb.values) {
      if (active.databaseFile(db).existsSync()) {
        _required.add(db);
        _creating.remove(db);
      }
    }
    return before != _required.length;
  }

  /// Resolve only app-owned relative paths. Each intermediate directory must
  /// already exist and be private. Never accept a path received over RPC.
  File managedFile(String category, List<String> segments) {
    final active = root;
    _assertCurrent(active);
    if (segments.isEmpty ||
        segments.any(
          (part) =>
              part.isEmpty ||
              part.endsWith('.') ||
              part.endsWith(' ') ||
              part.contains(RegExp(r'[\\/:*?"<>|\x00]')) ||
              RegExp(
                r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
                caseSensitive: false,
              ).hasMatch(part),
        )) {
      throw const StorageFailure('invalid-path');
    }
    var folder = active.folder(category);
    for (final segment in segments.take(segments.length - 1)) {
      folder = Directory(p.join(folder.path, segment));
      _privateDirectory(folder);
    }
    final file = File(p.join(folder.path, segments.last));
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      _regular(file);
    }
    return file;
  }

  void _saveInventory(DesktopPaths active) {
    final published = _published;
    final previous = published == null ? null : _decode(published)['previous'];
    _publish(
      'ready',
      active,
      previous: previous == null ? null : _paths(previous),
      candidate: _interrupted,
    );
  }

  /// Keep the writer lease tied to the real operation, not to its RPC reply.
  Future<T> write<T>(Future<T> Function() action) {
    _assertCurrent(root);
    return _track(action);
  }

  Future<T> _track<T>(Future<T> Function() action) {
    _inFlight++;
    return Future<T>.sync(action).whenComplete(() {
      _inFlight--;
      if (_closing) close();
    });
  }

  Future<T> _bounded<T>(Future<T> Function() action) => _track(action).timeout(
    _timeout,
    onTimeout: () {
      _blocked = true;
      throw const StorageFailure('check-timeout');
    },
  );

  /// The timeout bounds the caller's wait, never the lifetime of the lock.
  /// Late confirmation automatically releases a closing session.
  Future<void> finish({Duration timeout = const Duration(seconds: 5)}) async {
    close();
    await _released.future.timeout(
      timeout,
      onTimeout: () {
        throw const StorageFailure('writers-active');
      },
    );
  }

  void close() {
    _closing = true;
    if (_closed || _moving || _inFlight != 0) return;
    _closed = true;
    try {
      if (_opened && !_blocked && _observe(_active)) {
        _assertCurrent(_active);
        _saveInventory(_active);
      }
    } finally {
      _release();
      _released.complete();
    }
  }

  _Json _decode(String value) {
    try {
      final data = jsonDecode(value);
      if (data is _Json &&
          data['format'] == _format &&
          data['scope'] == _scope) {
        return data;
      }
    } on FormatException {
      throw const StorageFailure('invalid-record');
    }
    throw const StorageFailure('wrong-root');
  }

  DesktopPaths _paths(dynamic value) {
    if (value is! _Json ||
        value['id'] is! String ||
        value['volume'] is! String ||
        value['path'] is! String ||
        value['directoryId'] is! String) {
      throw const StorageFailure('invalid-record');
    }
    final vaultId = value['vaultId'];
    if (vaultId != null && (vaultId is! String || vaultId.trim().isEmpty)) {
      throw const StorageFailure('invalid-record');
    }
    return DesktopPaths._(
      Directory(value['path'] as String),
      value['id'] as String,
      value['volume'] as String,
      channel,
      value['directoryId'] as String,
      vaultId: vaultId as String?,
    );
  }

  DesktopPaths _reconnect(DesktopPaths original, Directory parent) {
    final folder = Directory(p.join(_selectedParent(parent).path, _leaf));
    if (p.equals(folder.path, original.directory.path)) return original;
    if (FileSystemEntity.typeSync(
          original.directory.path,
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound) {
      _safeDirectory(original.directory);
      if (_host.volume(original.directory.path) == original.volume &&
          _host.directoryId(original.directory) == original.directoryId) {
        throw const StorageFailure('root-available');
      }
    }
    final relocated = DesktopPaths._(
      folder,
      original.id,
      original.volume,
      channel,
      original.directoryId,
      vaultId: original._vaultId,
    );
    _verify(relocated);
    return relocated;
  }

  Future<void> _open(
    Directory? first,
    Directory? reconnect,
    MigrationValidation? resume,
    StorageEstimate? preview,
  ) async {
    final raw = _host.read(_scope);
    if (raw == null) {
      if (first == null || reconnect != null) {
        throw const StorageFailure('choose-root');
      }
      final parent = _selectedParent(first);
      final selection = preview ?? _snapshot(parent);
      _proveDerivedPaths(parent);
      final fresh = _create(parent, selection, firstUse: true);
      _verify(fresh);
      await _bounded(() => _check(fresh));
      _verify(fresh);
      _observe(fresh);
      _publish('ready', fresh);
      return;
    }
    _published = raw;
    final record = _decode(raw);
    final phase = record['phase'];
    if (!const ['ready', 'copying', 'checking'].contains(phase) ||
        record['databases'] is! List) {
      throw const StorageFailure('invalid-record');
    }
    for (final entry in record['databases'] as List) {
      final db = PartnerDb.values.where((d) => d.name == entry);
      if (db.length != 1 || !_required.add(db.single)) {
        throw const StorageFailure('invalid-record');
      }
    }
    final creating = record['creating'] ?? const [];
    if (creating is! List) throw const StorageFailure('invalid-record');
    for (final entry in creating) {
      final db = PartnerDb.values.where((d) => d.name == entry);
      if (db.length != 1 ||
          _required.contains(db.single) ||
          !_creating.add(db.single)) {
        throw const StorageFailure('invalid-record');
      }
    }
    var selected = _paths(record['active']);
    if (phase == 'checking') {
      if (resume == null ||
          resume.id != record['validation'] ||
          resume.id.trim().isEmpty) {
        throw const StorageFailure('migration-pending');
      }
      var original = _paths(record['previous']);
      var reconnectedOriginal = false;
      if (reconnect != null) {
        final folder = Directory(
          p.join(_selectedParent(reconnect).path, _leaf),
        );
        _safeDirectory(folder);
        if (_host.directoryId(folder) == original.directoryId &&
            _host.volume(folder.path) == original.volume) {
          original = _reconnect(original, reconnect);
          reconnectedOriginal = true;
        } else {
          selected = _reconnect(selected, reconnect);
        }
      }
      await _activate(
        original,
        selected,
        record['digest'],
        resume.check,
        recovering: true,
        reconnectedOriginal: reconnectedOriginal,
      );
      return;
    }
    if (reconnect != null) selected = _reconnect(selected, reconnect);
    _verify(selected);
    await _scan(selected, hash: false);
    await _bounded(() => _check(selected));
    _assertCurrent(selected);
    _active = selected;
    if (record['candidate'] != null) _interrupted = _paths(record['candidate']);
    if (record['previous'] != null) _previous = _paths(record['previous']);
    if (_observe(selected) || reconnect != null || phase == 'copying') {
      _saveInventory(selected);
    }
  }

  void _assertLocator() {
    if (_host.read(_scope) != _published) throw const StorageFailure('locator');
  }

  void _assertCurrent(DesktopPaths root) {
    try {
      _assertLocator();
      _verify(root);
    } catch (_) {
      _blocked = true;
      rethrow;
    }
  }

  void _publish(
    String phase,
    DesktopPaths active, {
    DesktopPaths? previous,
    DesktopPaths? candidate,
    String? digest,
    String? validation,
  }) {
    _blocked = true;
    _assertLocator();
    final record = jsonEncode({
      'format': _format,
      'scope': _scope,
      'phase': phase,
      'databases': [for (final db in _required) db.name],
      'creating': [for (final db in _creating) db.name],
      'validation': ?validation,
      'active': active._record,
      if (previous != null) 'previous': previous._record,
      if (candidate != null) 'candidate': candidate._record,
      'digest': ?digest,
    });
    // A failed flush can follow a successful registry write. Require re-opening
    // under the writer lock instead of continuing on a guessed root.
    _host.publish(_scope, record);
    if (_host.read(_scope) != record) throw const StorageFailure('locator');
    _active = active;
    _published = record;
    _blocked = phase == 'checking';
  }

  Future<StorageEstimate> estimate(Directory parent) =>
      _previewMigration(parent);

  Future<void> migrate(
    Directory parent, {
    required Future<bool> Function() quiesce,
    required MigrationValidation validation,
    StorageEstimate? preview,
  }) => _migrate(
    parent,
    quiesce: quiesce,
    validation: validation,
    preview: preview,
  );
}
