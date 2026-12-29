part of 'backup_service.dart';

/// Staging and validation for backup SQLite files. Every staged database is
/// proven readable before any live file is replaced.
extension _BackupRestoreDatabase on BackupService {
  Future<List<String>> _stageAndVerifyBackupDatabases({
    required String backupDbDirPath,
    required Directory stageDir,
  }) async {
    final Directory backupDbDir = Directory(backupDbDirPath);
    if (!backupDbDir.existsSync()) return const <String>[];

    final List<String> stagedNames = <String>[];
    for (final String fileName in PartnerPaths.allDbFileNames) {
      final File binFile = File(p.join(backupDbDirPath, fileName));
      final File sqlFile = File(p.join(backupDbDirPath, '$fileName.sql'));
      if (!binFile.existsSync() && !sqlFile.existsSync()) continue;

      if (!stageDir.existsSync()) {
        stageDir.createSync(recursive: true);
      }
      final File stagedFile = File(p.join(stageDir.path, fileName));
      if (binFile.existsSync()) {
        await binFile.copy(stagedFile.path);
      } else {
        await _rebuildSqliteFromSqlDump(sqlFile, stagedFile);
      }
      _verifySqliteFileOrThrow(stagedFile, fileName);
      stagedNames.add(fileName);
    }
    return stagedNames;
  }

  Future<void> _rebuildSqliteFromSqlDump(
    File sqlFile,
    File targetDbFile,
  ) async {
    if (targetDbFile.existsSync()) targetDbFile.deleteSync();
    final String sqlText = await sqlFile.readAsString();
    final Database db = sqlite3.open(targetDbFile.path);
    try {
      db.execute(sqlText);
    } on Object {
      throw const _BackupDbValidationException('备份数据库文本快照损坏，已取消恢复并保留当前数据');
    } finally {
      db.dispose();
    }
  }

  void _verifySqliteFileOrThrow(File file, String fileName) {
    if (!file.existsSync()) {
      throw const _BackupDbValidationException('备份数据库文件缺失，已取消恢复并保留当前数据');
    }
    final RandomAccessFile raf = file.openSync(mode: FileMode.read);
    final List<int> header;
    try {
      header = raf.readSync(_kSqliteFormat3Magic.length);
    } finally {
      raf.closeSync();
    }
    if (header.length < _kSqliteFormat3Magic.length) {
      throw const _BackupDbValidationException('备份数据库文件头损坏，已取消恢复并保留当前数据');
    }
    for (int i = 0; i < _kSqliteFormat3Magic.length; i++) {
      if (header[i] != _kSqliteFormat3Magic[i]) {
        throw const _BackupDbValidationException('备份数据库格式校验未通过，已取消恢复并保留当前数据');
      }
    }
    Database? db;
    try {
      db = sqlite3.open(file.path, mode: OpenMode.readOnly);
      final ResultSet result = db.select('PRAGMA quick_check');
      final bool ok =
          result.length == 1 &&
          result.first.values.isNotEmpty &&
          result.first.values.first?.toString().toLowerCase() == 'ok';
      if (!ok) {
        throw const _BackupDbValidationException('备份数据库完整性检查未通过，已取消恢复并保留当前数据');
      }
    } on _BackupDbValidationException {
      rethrow;
    } on Object {
      throw const _BackupDbValidationException('备份数据库无法读取或已损坏，已取消恢复并保留当前数据');
    } finally {
      db?.dispose();
    }
  }

  Future<void> _atomicReplaceFile(File stagedSource, File destination) async {
    final File swapFile = File(
      p.join(
        destination.parent.path,
        '.swap_${p.basename(destination.path)}_'
        '${_clock().millisecondsSinceEpoch}',
      ),
    );
    await stagedSource.copy(swapFile.path);
    if (destination.existsSync()) await destination.delete();
    await swapFile.rename(destination.path);
  }
}
