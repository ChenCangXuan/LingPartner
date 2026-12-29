part of 'storage_root.dart';

/// Backend-only, immutable preview. No writable session is handed out when a
/// legacy database fails normal startup. Confirmation reacquires the same
/// writer lock and compares the complete source before creating anything.
final class RecordsUpgradeCopy {
  RecordsUpgradeCopy._(this._open, this._record, this._digest, this.estimate);

  final DesktopStorage Function() _open;
  final String _record;
  final String _digest;
  final StorageEstimate estimate;

  static void _onlyRecords(DesktopPaths paths) {
    final files = paths.folder('db').listSync(followLinks: false);
    final db = paths.databaseFile(PartnerDb.records);
    if (files.length != 1 ||
        files.single is! File ||
        !p.equals(files.single.path, db.path)) {
      throw const StorageFailure('upgrade-requires-closed-records-only');
    }
  }

  static Future<List<_Entry>> _source(DesktopStorage s) async {
    final raw = s._host.read(s._scope);
    if (raw == null) throw const StorageFailure('choose-root');
    final record = s._decode(raw);
    if (record['phase'] != 'ready' ||
        record['candidate'] != null ||
        jsonEncode(record['databases']) !=
            jsonEncode([PartnerDb.records.name]) ||
        jsonEncode(record['creating'] ?? const []) != '[]') {
      throw const StorageFailure('upgrade-requires-closed-records-only');
    }
    s._published = raw;
    s._required.add(PartnerDb.records);
    final root = s._active = s._paths(record['active']);
    s._assertCurrent(root);
    _onlyRecords(root);
    final entries = await s._scan(root, hash: true);
    s._assertCurrent(root);
    return entries;
  }

  static StorageEstimate _estimate(
    DesktopStorage s,
    Directory parent,
    List<_Entry> entries,
  ) {
    final copy = s._estimate(parent, entries);
    final databaseSize = s._active.databaseFile(PartnerDb.records).lengthSync();
    // The additional space is for rebuilding tables, WAL and a checkpoint.
    return StorageEstimate._(
      copy.destination,
      copy.volume,
      copy.parentId,
      copy.availableBytes,
      copy.peakBytes + databaseSize * 3,
      copy.bytesByFolder,
    );
  }

  static Future<RecordsUpgradeCopy> preview({
    required StorageHost host,
    required DesktopChannel channel,
    required String accountId,
    required String deviceId,
    required Directory parent,
    required StorageCheck inspect,
    Directory? installationDirectory,
  }) async {
    DesktopStorage open() => DesktopStorage._session(
      host,
      channel,
      accountId,
      deviceId,
      inspect,
      installationDirectory,
    );
    final s = open();
    try {
      final entries = await _source(s);
      final digest = _hash(_StorageMigration._manifestBody(entries));
      final selected = s._selectedParent(parent);
      s._proveDerivedPaths(selected);
      final preview = _estimate(s, selected, entries);
      await s._bounded(() => inspect(s._active));
      await s._compareSource(s._active, digest);
      s._assertCurrent(s._active);
      s._confirmParent(selected, preview);
      return RecordsUpgradeCopy._(open, s._published!, digest, preview);
    } finally {
      s.close();
    }
  }

  Future<void> confirm({
    required bool approved,
    required StorageCheck upgradeCopy,
    required StorageCheck verifyCopy,
  }) async {
    if (!approved) throw const StorageFailure('upgrade-not-approved');
    final s = _open();
    try {
      if (s._host.read(s._scope) != _record) {
        throw const StorageFailure('source-changed');
      }
      final entries = await _source(s);
      if (s._published != _record ||
          _hash(_StorageMigration._manifestBody(entries)) != _digest) {
        throw const StorageFailure('source-changed');
      }
      final source = s._active;
      final parent = estimate.destination.parent;
      s._proveDerivedPaths(parent);
      s._confirmParent(parent, estimate);
      final cost = _estimate(s, parent, entries);
      if (!cost.fits) throw const StorageFailure('space');
      s._assertCurrent(source);
      final next = s._create(parent, estimate);
      s._verify(next, partial: true);
      await s._copyEntries(source, next, parent, estimate, entries);
      s._verify(next);
      _onlyRecords(next);
      if (FileSystemEntity.identicalSync(
            source.databaseFile(PartnerDb.records).path,
            next.databaseFile(PartnerDb.records).path,
          ) ||
          _hash(
                _StorageMigration._manifestBody(
                  await s._scan(next, hash: true),
                ),
              ) !=
              _digest) {
        throw const StorageFailure('copy-changed');
      }
      // Never open the original with a writable SQLite handle. No pointer is
      // published until Drift has closed, the file has been reopened read-only
      // and every non-database file still matches the source snapshot.
      s._verify(next);
      _onlyRecords(next);
      await s._bounded(() => upgradeCopy(next));
      s._verify(next);
      _onlyRecords(next);
      final upgraded = await s._scan(next, hash: true);
      final databasePath = p.normalize(PartnerDb.records.relativePath);
      String rest(List<_Entry> tree) => _StorageMigration._manifestBody(
        tree.where((e) => !p.equals(e.relative, databasePath)).toList(),
      );
      if (rest(entries) != rest(upgraded)) {
        throw const StorageFailure('copy-changed');
      }
      final body = _StorageMigration._manifestBody(upgraded);
      final manifest = File(
        p.join(next.directory.path, DesktopStorage._manifest),
      );
      s._newFile(manifest, body);
      s._verify(next);
      _onlyRecords(next);
      await s._bounded(() => verifyCopy(next));
      await s._compare(next, _hash(body));
      await s._compareSource(source, _digest);
      s._assertCurrent(source);
      s._confirmParent(parent, estimate);
      s._verify(next);
      _onlyRecords(next);
      s._publish('ready', next, previous: source);
    } finally {
      s.close();
    }
  }
}
