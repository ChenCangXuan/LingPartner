part of 'storage_root.dart';

extension _StorageMigration on DesktopStorage {
  Directory _destination(Directory parent) {
    _outsideManagedRoots(parent);
    final current = _active.directory.path;
    if (p.equals(current, parent.path) ||
        p.isWithin(current, parent.path) ||
        p.isWithin(parent.path, current)) {
      throw const StorageFailure('nested');
    }
    final target = Directory(p.join(parent.path, _leaf));
    if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      final partial = _interrupted;
      if (partial == null || !p.equals(partial.directory.path, target.path)) {
        throw const StorageFailure('destination-exists');
      }
      _verify(partial, partial: true);
    }
    return target;
  }

  Future<List<_Entry>> _scan(DesktopPaths root, {required bool hash}) async {
    final entries = <_Entry>[];
    final pending = [root.directory];
    while (pending.isNotEmpty) {
      final folder = pending.removeLast();
      _safeDirectory(folder);
      for (final item in folder.listSync(followLinks: false)) {
        final relative = p.relative(item.path, from: root.directory.path);
        if (relative == DesktopStorage._marker ||
            relative == DesktopStorage._manifest) {
          _regular(File(item.path));
          continue;
        }
        if (p.basename(item.path).toLowerCase() == DesktopStorage._marker) {
          throw const StorageFailure('nested');
        }
        if (_host.redirected(item.path)) {
          throw const StorageFailure('redirected');
        }
        if (item is Directory) {
          _privateDirectory(item);
          entries.add((relative: relative, size: null, hash: null));
          pending.add(item);
        } else if (item is File) {
          _regular(item);
          final size = item.lengthSync();
          final digest = hash
              ? (await sha256.bind(item.openRead()).first).toString()
              : null;
          entries.add((relative: relative, size: size, hash: digest));
        } else {
          throw const StorageFailure('unsafe-file');
        }
      }
    }
    entries.sort((a, b) => a.relative.compareTo(b.relative));
    return entries;
  }

  StorageEstimate _estimate(Directory parent, List<_Entry> entries) {
    final destination = _destination(parent);
    final usage = <String, int>{};
    // Allow space for allocation units, the manifest and the final read/write check.
    var peak = DesktopStorage._reserve;
    for (final entry in entries) {
      final label = p.split(entry.relative).first;
      usage[label] = (usage[label] ?? 0) + (entry.size ?? 0);
      peak += (entry.size ?? 0) + 8192;
    }
    return StorageEstimate._(
      destination,
      _host.volume(parent.path),
      _host.directoryId(parent),
      _host.available(parent.path),
      peak,
      usage,
    );
  }

  Future<StorageEstimate> _previewMigration(Directory parent) async {
    final source = root;
    _assertCurrent(source);
    final selected = _selectedParent(parent);
    final preview = _snapshot(selected);
    _proveDerivedPaths(selected);
    final result = _estimate(selected, await _scan(source, hash: false));
    _confirmParent(selected, preview);
    return _previews[selected.path] = result;
  }

  static String _manifestBody(List<_Entry> entries) => jsonEncode([
    for (final e in entries) [e.relative, e.size, e.hash],
  ]);

  Future<String> _compare(
    DesktopPaths root,
    Object? digest, {
    bool reconnectedOriginal = false,
  }) async {
    final entries = await _scan(root, hash: true);
    final body = _manifestBody(entries);
    final manifest = File(
      p.join(root.directory.path, DesktopStorage._manifest),
    );
    _regular(manifest);
    final saved = manifest.readAsStringSync();
    final savedDigest = _hash(saved);
    if (savedDigest != digest) {
      throw const StorageFailure('copy-changed');
    }
    if (body == saved) return savedDigest;
    if (!reconnectedOriginal) throw const StorageFailure('copy-changed');

    // 重接旧盘时，新盘可能已新增文件并写入业务库。仅允许已登记、
    // 随后仍需通过业务校验的库更新。清单里的其他文件必须逐一吻合。
    final databases = {
      for (final db in _required) p.normalize(db.relativePath),
    };
    final actual = {for (final entry in entries) entry.relative: entry};
    for (final row in jsonDecode(saved) as List) {
      final entry = actual[row[0]];
      if (entry == null ||
          (!databases.contains(entry.relative) &&
              (entry.size != row[1] || entry.hash != row[2]))) {
        throw const StorageFailure('copy-changed');
      }
    }
    return _hash(body);
  }

  Future<void> _compareSource(DesktopPaths source, Object? digest) async {
    _verify(source);
    if (_hash(_manifestBody(await _scan(source, hash: true))) != digest) {
      _blocked = true;
      throw const StorageFailure('source-changed');
    }
  }

  Future<void> _checkPair(
    DesktopPaths source,
    DesktopPaths next,
    Object? digest,
    StorageCheck check,
  ) async {
    _verify(next);
    await _compare(next, digest);
    await _bounded(() => _check(next));
    await _bounded(() => check(next));
    // The last asynchronous business check can itself have changed either
    // side. A successful callback is never a substitute for a fresh comparison.
    _verify(next);
    await _compare(next, digest);
    await _compareSource(source, digest);
    _verify(next);
    _verify(source);
    _assertLocator();
  }

  Future<void> _activate(
    DesktopPaths source,
    DesktopPaths next,
    Object? digest,
    StorageCheck check, {
    required bool recovering,
    bool reconnectedOriginal = false,
  }) async {
    try {
      if (recovering) {
        // 复验未完成前不能放行写入。业务读回前后都核对副本和原始清单。
        Future<String> snapshot() =>
            _compare(next, digest, reconnectedOriginal: reconnectedOriginal);
        _verify(next);
        final before = await snapshot();
        await _bounded(() => _check(next));
        await _bounded(() => check(next));
        _verify(next);
        if (await snapshot() != before) {
          throw const StorageFailure('copy-changed');
        }
        _verify(next);
        _assertLocator();
      } else {
        await _checkPair(source, next, digest, check);
      }
    } catch (e) {
      // 恢复未通过时保留两份数据与待复验状态，不自动退回旧盘。
      if (recovering || (e is StorageFailure && e.code == 'check-timeout')) {
        rethrow;
      }
      // The old copy is eligible for rollback only before write admission
      // and only if the original snapshot can still be proven intact.
      _assertLocator();
      _verify(source);
      await _bounded(() => _check(source));
      await _compareSource(source, digest);
      _verify(source);
      _publish('ready', source, candidate: next);
      _interrupted = next;
      rethrow;
    }
    _publish('ready', next, previous: source);
    _previous = recovering ? source : null;
    _interrupted = null;
  }

  Future<void> _copyEntries(
    DesktopPaths source,
    DesktopPaths next,
    Directory parent,
    StorageEstimate target,
    List<_Entry> entries,
  ) async {
    void verifyCopyRoots() {
      _assertLocator();
      _confirmParent(parent, target);
      _verifyIdentity(source);
      _verifyIdentity(next);
    }

    for (final entry in entries) {
      verifyCopyRoots();
      final before = File(p.join(source.directory.path, entry.relative));
      final after = File(p.join(next.directory.path, entry.relative));
      if (entry.size == null) {
        final target = Directory(after.path);
        _safeDirectory(target.parent);
        if (!target.existsSync()) target.createSync();
        _privateDirectory(target);
        continue;
      }
      _safeDirectory(before.parent);
      _safeDirectory(after.parent);
      _regular(before);
      // An interrupted copy can be resumed in place only for unchanged files.
      // Never overwrite bytes added by another writer or a partial file.
      if (FileSystemEntity.typeSync(after.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        _regular(after);
        if (after.lengthSync() != entry.size ||
            (await sha256.bind(after.openRead()).first).toString() !=
                entry.hash) {
          throw const StorageFailure('copy-changed');
        }
        continue;
      }
      after.createSync(exclusive: true);
      _regular(after);
      final output = after.openSync(mode: FileMode.writeOnly);
      try {
        await for (final bytes in before.openRead()) {
          output.writeFromSync(bytes);
        }
        output.flushSync();
      } finally {
        output.closeSync();
      }
    }
    verifyCopyRoots();
  }

  /// The caller drains all writers (including downloads and sync acknowledgments)
  /// and closes databases first. Only re-open [root] after this operation settles.
  Future<void> _migrate(
    Directory parent, {
    required Future<bool> Function() quiesce,
    required MigrationValidation validation,
    StorageEstimate? preview,
  }) async {
    final source = root;
    if (validation.id.trim().isEmpty) throw const StorageFailure('validation');
    parent = _selectedParent(parent);
    _moving = true;

    try {
      _assertCurrent(source);
      _destination(parent);
      final target = preview ?? _previews[parent.path] ?? _snapshot(parent);
      _proveDerivedPaths(parent);
      _confirmParent(parent, target);
      if (_inFlight != 0) throw const StorageFailure('writers-active');
      final paused = await _bounded(quiesce);
      _assertCurrent(source);
      _confirmParent(parent, target);
      if (!paused || _closing || _inFlight != 0) {
        throw const StorageFailure('writers-active');
      }
      _blocked = true;
      await _bounded(() => _check(source));
      _assertCurrent(source);
      _blocked = false;
      if (_observe(source)) _saveInventory(source);
      final entries = await _scan(source, hash: true);
      _confirmParent(parent, target);
      final estimate = _estimate(parent, entries);
      if (!estimate.fits) throw const StorageFailure('space');
      if (_host.read(_scope) != _published) {
        throw const StorageFailure('locator');
      }
      final partial = _interrupted;
      final next =
          partial != null &&
              p.equals(partial.directory.path, estimate.destination.path)
          ? partial
          : _create(parent, target, vaultId: source._vaultId);
      if (next._vaultId != source._vaultId) {
        throw const StorageFailure('wrong-root');
      }
      _verify(next, partial: true);
      _publish('copying', source, candidate: next);
      _interrupted = next;
      await _copyEntries(source, next, parent, target, entries);
      final body = _manifestBody(entries);
      final manifest = File(
        p.join(next.directory.path, DesktopStorage._manifest),
      );
      if (!manifest.existsSync()) _newFile(manifest, body);
      final digest = _hash(body);
      await _checkPair(source, next, digest, validation.check);
      _publish(
        'checking',
        next,
        previous: source,
        digest: digest,
        validation: validation.id,
      );
      await _activate(
        source,
        next,
        digest,
        validation.check,
        recovering: false,
      );
    } catch (_) {
      if (!_blocked) _assertCurrent(source);
      rethrow;
    } finally {
      _moving = false;
      if (_closing) close();
    }
  }
}
