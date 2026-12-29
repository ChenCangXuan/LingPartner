part of 'backup_service.dart';

/// Restore helpers stay private to [BackupService]. They cover rollback
/// snapshots and Markdown publication so orchestration and SQLite validation
/// can be reviewed independently.
extension _BackupRestoreRollback on BackupService {
  Future<Set<String>> _snapshotLiveDatabasesForRollback({
    required String liveDbDirPath,
    required String rollbackDbDirPath,
  }) async {
    final Set<String> copied = <String>{};
    final Directory liveDir = Directory(liveDbDirPath);
    if (!liveDir.existsSync()) return copied;
    for (final String fileName in PartnerPaths.allDbFileNames) {
      final File liveFile = File(p.join(liveDbDirPath, fileName));
      if (!liveFile.existsSync()) continue;
      Directory(rollbackDbDirPath).createSync(recursive: true);
      final String targetPath = p.join(rollbackDbDirPath, fileName);
      try {
        _vacuumInto(liveFile.path, targetPath);
        copied.add(fileName);
      } on Object {
        final File partial = File(targetPath);
        if (partial.existsSync()) {
          try {
            partial.deleteSync();
          } catch (_) {}
        }
      }
    }
    return copied;
  }

  Future<void> _copyRemainingLiveDatabasesForRollback({
    required String liveDbDirPath,
    required String rollbackDbDirPath,
    required Set<String> alreadyCopied,
  }) async {
    final Directory liveDir = Directory(liveDbDirPath);
    if (!liveDir.existsSync()) return;
    for (final String fileName in PartnerPaths.allDbFileNames) {
      if (alreadyCopied.contains(fileName)) continue;
      final File liveFile = File(p.join(liveDbDirPath, fileName));
      if (!liveFile.existsSync()) continue;
      Directory(rollbackDbDirPath).createSync(recursive: true);
      await liveFile.copy(p.join(rollbackDbDirPath, fileName));
    }
  }

  Future<bool> _rollbackDatabasesFromSnapshot({
    required String rollbackDbDirPath,
    required String liveDbDirPath,
  }) async {
    var complete = true;
    try {
      _deleteSqliteSidecars(liveDbDirPath);
      for (final String fileName in PartnerPaths.allDbFileNames) {
        final File saved = File(p.join(rollbackDbDirPath, fileName));
        final File live = File(p.join(liveDbDirPath, fileName));
        try {
          if (saved.existsSync()) {
            await _atomicReplaceFile(saved, live);
          } else if (live.existsSync()) {
            await live.delete();
          }
        } catch (_) {
          complete = false;
        }
      }
    } on Object {
      complete = false;
    }
    return complete;
  }

  Future<bool> _rollbackMarkdownFromSnapshot({
    required Directory rollbackPersonasDir,
    required Directory rollbackUserDir,
    required Directory livePersonasDir,
    required Directory liveUserDir,
    required Directory backupPersonasDir,
    required Directory backupUserDir,
  }) async {
    try {
      final Set<String> savedPersonas = await _markdownPaths(
        rollbackPersonasDir,
      );
      final Set<String> savedUser = await _markdownPaths(rollbackUserDir);
      final Set<String> backupPersonas = await _markdownPaths(
        backupPersonasDir,
      );
      final Set<String> backupUser = await _markdownPaths(backupUserDir);
      await _copyDirectoryMarkdownIfExists(
        rollbackPersonasDir,
        livePersonasDir,
      );
      await _copyDirectoryMarkdownIfExists(rollbackUserDir, liveUserDir);
      for (final String relative in backupPersonas.difference(savedPersonas)) {
        final File added = File(p.join(livePersonasDir.path, relative));
        if (FileSystemEntity.typeSync(added.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await added.delete();
        }
      }
      for (final String relative in backupUser.difference(savedUser)) {
        final File added = File(p.join(liveUserDir.path, relative));
        if (FileSystemEntity.typeSync(added.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await added.delete();
        }
      }
      return true;
    } on Object {
      return false;
    }
  }

  Future<Set<String>> _markdownPaths(Directory root) async {
    if (!root.existsSync()) return const <String>{};
    final paths = <String>{};
    await for (final FileSystemEntity entity in root.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || !entity.path.endsWith('.md')) continue;
      paths.add(p.relative(entity.path, from: root.path));
    }
    return paths;
  }

  Future<void> _tryReopenGroup(HotReloadableDatabaseGroup group) async {
    try {
      await group.reopenAllAfterRestore();
    } catch (_) {
      // 回滚重连失败不掩盖原始恢复失败返回。
    }
  }

  void _deleteSqliteSidecars(String dbDirPath) {
    final Directory dir = Directory(dbDirPath);
    if (!dir.existsSync()) return;
    for (final String fileName in PartnerPaths.allDbFileNames) {
      _deleteSqliteSidecarsForFile(p.join(dbDirPath, fileName));
    }
  }

  void _deleteSqliteSidecarsForFile(String dbFilePath) {
    for (final String suffix in const <String>['-wal', '-shm']) {
      final File sidecar = File('$dbFilePath$suffix');
      if (sidecar.existsSync()) {
        try {
          sidecar.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<int> _copyDirectoryMarkdownIfExists(
    Directory source,
    Directory target,
  ) async {
    if (!source.existsSync()) return 0;
    int copied = 0;
    await for (final FileSystemEntity entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File || !entity.path.endsWith('.md')) continue;
      final String rel = p.relative(entity.path, from: source.path);
      final File dest = File(p.join(target.path, rel));
      await dest.parent.create(recursive: true);
      await entity.copy(dest.path);
      copied += 1;
    }
    return copied;
  }
}
