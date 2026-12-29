part of 'storage_root.dart';

extension _StorageValidation on DesktopStorage {
  Directory _selectedParent(Directory value) {
    if (!p.isAbsolute(value.path) || p.split(value.path).contains('..')) {
      throw const StorageFailure('invalid-path');
    }
    return Directory(p.normalize(value.path));
  }

  void _safeDirectory(Directory directory) {
    final path = directory.path;
    if (!p.isAbsolute(path) ||
        p.normalize(path) != path ||
        (Platform.isWindows && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path))) {
      throw const StorageFailure('invalid-path');
    }
    if (Platform.isWindows &&
        p
            .split(path)
            .skip(1)
            .any(
              (part) =>
                  part.endsWith(' ') ||
                  part.endsWith('.') ||
                  part.contains(':'),
            )) {
      throw const StorageFailure('invalid-path');
    }
    var current = directory;
    while (true) {
      if (FileSystemEntity.typeSync(current.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const StorageFailure('unavailable');
      }
      if (_host.redirected(current.path)) {
        throw const StorageFailure('redirected');
      }
      if (p.equals(current.parent.path, current.path)) break;
      current = current.parent;
    }
    if (!p.equals(directory.resolveSymbolicLinksSync(), path)) {
      throw const StorageFailure('redirected');
    }
  }

  void _ensureFree(Directory directory, int bytes) {
    if (_host.available(directory.path) < bytes) {
      throw const StorageFailure('space');
    }
  }

  void _outsideManagedRoots(Directory parent) {
    _safeDirectory(parent);
    final install = _installation.resolveSymbolicLinksSync();
    final destination = p.join(parent.path, _leaf);
    if (p.equals(install, destination) ||
        p.isWithin(install, destination) ||
        p.isWithin(destination, install)) {
      throw const StorageFailure('installation');
    }
    var current = parent;
    while (true) {
      if (FileSystemEntity.typeSync(
            p.join(current.path, DesktopStorage._marker),
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw const StorageFailure('nested');
      }
      if (p.equals(current.path, current.parent.path)) break;
      current = current.parent;
    }
  }

  DesktopPaths? _emptyShell(Directory directory) {
    if (FileSystemEntity.typeSync(directory.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return null;
    }
    _safeDirectory(directory);
    _host.checkPrivate(directory);
    final marker = File(p.join(directory.path, DesktopStorage._marker));
    _regular(marker);
    final info = _decode(marker.readAsStringSync());
    final root = _paths({...info, 'path': directory.path});
    _verifyIdentity(root);
    for (final item in directory.listSync(followLinks: false)) {
      if (p.basename(item.path) == DesktopStorage._marker) continue;
      if (item is! Directory ||
          !DesktopPaths._folders.contains(p.basename(item.path))) {
        throw const StorageFailure('destination-exists');
      }
      _privateDirectory(item);
      if (item.listSync(followLinks: false).isNotEmpty) {
        throw const StorageFailure('destination-exists');
      }
    }
    return root;
  }

  StorageEstimate _snapshot(Directory parent) {
    _outsideManagedRoots(parent);
    return StorageEstimate._(
      Directory(p.join(parent.path, _leaf)),
      _host.volume(parent.path),
      _host.directoryId(parent),
      _host.available(parent.path),
      DesktopStorage._reserve,
      const {},
    );
  }

  void _confirmParent(Directory parent, StorageEstimate preview) {
    _outsideManagedRoots(parent);
    if (!p.equals(preview.destination.path, p.join(parent.path, _leaf)) ||
        preview.volume != _host.volume(parent.path) ||
        preview.parentId != _host.directoryId(parent)) {
      throw const StorageFailure('selection-changed');
    }
  }

  DesktopPaths _create(
    Directory parent,
    StorageEstimate preview, {
    bool firstUse = false,
    String? vaultId,
  }) {
    _confirmParent(parent, preview);
    _outsideManagedRoots(parent);
    _ensureFree(parent, DesktopStorage._reserve);
    final directory = Directory(p.join(parent.path, _leaf));
    final shell = firstUse ? _emptyShell(directory) : null;
    final DesktopPaths result;
    if (shell == null) {
      if (FileSystemEntity.typeSync(directory.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const StorageFailure('destination-exists');
      }
      _confirmParent(parent, preview);
      _host.createPrivate(directory);
      _confirmParent(parent, preview);
      _safeDirectory(directory);
      _host.checkPrivate(directory);
      result = DesktopPaths._(
        directory,
        const Uuid().v4(),
        _host.volume(directory.path),
        channel,
        _host.directoryId(directory),
        vaultId: vaultId,
      );
      _newFile(
        File(p.join(directory.path, DesktopStorage._marker)),
        jsonEncode({
          'format': DesktopStorage._format,
          'scope': _scope,
          'id': result.id,
          'vaultId': ?vaultId,
          'volume': result.volume,
          'directoryId': result.directoryId,
          'channel': channel.name,
        }),
      );
    } else {
      result = shell;
    }
    for (final name in DesktopPaths._folders) {
      final folder = result.folder(name);
      if (!folder.existsSync()) folder.createSync();
      _privateDirectory(folder);
    }
    return result;
  }

  void _privateDirectory(Directory directory) {
    _safeDirectory(directory);
    _host.checkChild(directory);
  }

  void _verifyIdentity(DesktopPaths root) {
    final directory = root.directory;
    if (p.basename(directory.path) != _leaf) {
      throw const StorageFailure('wrong-root');
    }
    _outsideManagedRoots(directory.parent);
    _safeDirectory(directory);
    _host.checkPrivate(directory);
    if (_host.volume(directory.path) != root.volume) {
      throw const StorageFailure('wrong-volume');
    }
    if (_host.directoryId(directory) != root.directoryId) {
      throw const StorageFailure('wrong-root');
    }
    final marker = File(p.join(directory.path, DesktopStorage._marker));
    _regular(marker);
    final info = _decode(marker.readAsStringSync());
    if (info['id'] != root.id ||
        (info['vaultId'] ?? info['id']) != root._vaultId ||
        info['directoryId'] != root.directoryId ||
        info['volume'] != root.volume ||
        info['channel'] != channel.name) {
      throw const StorageFailure('wrong-root');
    }
  }

  void _verify(DesktopPaths root, {bool partial = false}) {
    _verifyIdentity(root);
    final directory = root.directory;
    for (final name in DesktopPaths._folders) {
      _privateDirectory(root.folder(name));
    }
    for (final db in PartnerDb.values) {
      final file = root.databaseFile(db);
      if (!partial && _required.contains(db) && !file.existsSync()) {
        throw const StorageFailure('missing-database');
      }
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final path = file.path + suffix;
        if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          _regular(File(path));
        }
      }
    }
    _ensureFree(directory, DesktopStorage._reserve);
    final probe = File(p.join(directory.path, '.probe-${const Uuid().v4()}'));
    probe.createSync(exclusive: true);
    try {
      _regular(probe);
      probe.writeAsStringSync('ok', flush: true);
      if (probe.readAsStringSync() != 'ok') {
        throw const StorageFailure('read-only');
      }
    } finally {
      _regular(probe);
      probe.deleteSync();
    }
  }

  void _regular(File file) {
    _safeDirectory(file.parent);
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        _host.redirected(file.path)) {
      throw const StorageFailure('unsafe-file');
    }
    _host.checkChild(file);
  }

  void _newFile(File file, String text) {
    file.createSync(exclusive: true);
    _regular(file);
    file.writeAsStringSync(text, flush: true);
  }
}
