part of 'backup_service.dart';

/// Explicit personal-edition transfer. No login files, system preferences,
/// pairing keys, screen observations, agent processes or diagnostic logs.
extension OwnerTransfer on BackupService {
  Future<({int databases, int files, String name})> exportOwnerCopy(
    Directory destination,
  ) => BackupService._withRestoreLock(filesDir, () async {
    final base = Directory(filesDir);
    final out = await destination.create(recursive: true);
    final staging = await Directory(p.join(filesDir, PartnerPaths.exportsDir))
        .create(recursive: true);
    final work = await staging.createTemp('usb-');
    final entries = <Map<String, Object>>[];
    final name = 'LingPartner-${DateTime.now().microsecondsSinceEpoch}.zip';
    final transfer = File(p.join(out.path, '$name.part'));
    try {
      Future<void> inventory(File file) async {
        entries.add({
          'file': p.relative(file.path, from: work.path).replaceAll('\\', '/'),
          'bytes': await file.length(),
          'sha256': (await sha256.bind(file.openRead()).first).toString(),
        });
      }

      // Android shared storage can be readable over USB but unsuitable for
      // SQLite locking. Finalize the snapshots on the application's own volume.
      final snapshot = await _snapshotDatabases(work.path);
      if (snapshot.dbCount == 0 || snapshot.sqliteMode != 'vacuum_into') {
        throw StateError('snapshot-unavailable');
      }
      for (final name in snapshot.dbFiles) {
        final file = File(p.join(work.path, PartnerPaths.dbDir, name));
        final copy = sqlite3.open(file.path, mode: OpenMode.readOnly);
        try {
          if (copy.select('PRAGMA quick_check').single.values.first != 'ok') {
            throw StateError('snapshot-damaged');
          }
        } finally {
          copy.dispose();
        }
        await inventory(file);
      }
      final registry = activeCompanionNotifier.value;
      final profiles = File(p.join(work.path, 'companions.json'));
      await profiles.writeAsString(
        jsonEncode({
          'active': registry.activePersonaKey,
          'profiles': registry.profiles.map(
            (key, profile) => MapEntry(key, profile.toJson()),
          ),
        }),
        flush: true,
      );
      await inventory(profiles);

      for (final folder in [
        PartnerPaths.personasDir,
        PartnerPaths.userDir,
        PartnerPaths.inboxDir,
        'file_library',
        'attachments',
      ]) {
        final source = Directory(p.join(base.path, folder));
        if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        await for (final node in source.list(
          recursive: true,
          followLinks: false,
        )) {
          if (node is! File) continue;
          final relative = p.relative(node.path, from: base.path);
          final parts = p.split(relative);
          if (parts.any((v) => v.startsWith('.'))) continue;
          if ((folder == PartnerPaths.personasDir ||
                  folder == PartnerPaths.userDir) &&
              !const {
                '.md',
                '.png',
                '.jpg',
                '.jpeg',
                '.webp',
                '.avif',
              }.contains(p.extension(node.path).toLowerCase()) &&
              !const {
                'binding.yaml',
                'reminder_defaults.yaml',
              }.contains(p.basename(node.path))) {
            continue;
          }
          final target = File(p.join(work.path, relative));
          await target.parent.create(recursive: true);
          await inventory(await node.copy(target.path));
        }
      }
      final manifest = File(p.join(work.path, 'transfer.json'));
      await manifest.writeAsString(
        jsonEncode({
          'format': 1,
          'date': DateTime.now().toUtc().toIso8601String(),
          'files': entries,
        }),
        flush: true,
      );
      // File.copy preserves the private 0600 mode on Android. Create a fresh
      // USB file so the owner's authorized USB connection can read its bytes.
      await transfer.create(exclusive: true);
      final zip = ZipFileEncoder()..create(transfer.path);
      try {
        for (final entry in entries) {
          final path = entry['file']! as String;
          await zip.addFile(File(p.join(work.path, path)), path);
        }
        await zip.addFile(manifest, 'transfer.json');
      } finally {
        await zip.close();
      }
      await transfer.rename(p.join(out.path, name));
      return (databases: snapshot.dbCount, files: entries.length, name: name);
    } finally {
      if (p.equals(work.parent.path, staging.path) && await work.exists()) {
        await work.delete(recursive: true);
      }
      if (await transfer.exists()) await transfer.delete();
    }
  });
}
