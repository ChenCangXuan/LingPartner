part of 'backup_service.dart';

/// Creation-only backup helpers. Restore orchestration and its rollback
/// boundary stay in [BackupService], so this split cannot alter recovery.
extension _BackupArtifacts on BackupService {
  Archive _buildArchiveFromDirectory(Directory sourceDir) {
    final Archive archive = Archive();
    final List<File> files =
        sourceDir
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((File a, File b) => a.path.compareTo(b.path));
    for (final File file in files) {
      final String rel = p
          .relative(file.path, from: sourceDir.path)
          .replaceAll(r'\', '/');
      final List<int> data = file.readAsBytesSync();
      archive.addFile(ArchiveFile(rel, data.length, data));
    }
    return archive;
  }

  /// 只收用户共享区 `user/` 下的 `.md`，保持相对结构拷到 `<backupDir>/user/`。
  Future<int> _copyUserMarkdown(String userRootPath, String backupDir) async {
    final Directory userRoot = Directory(userRootPath);
    if (!userRoot.existsSync()) return 0;
    int count = 0;
    for (final FileSystemEntity child in userRoot.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (child is! File || !child.path.endsWith('.md')) continue;
      final String relative = p.relative(child.path, from: userRootPath);
      if (p.split(relative).any((String segment) => segment.startsWith('.'))) {
        continue;
      }
      final String destination = p.join(
        backupDir,
        PartnerPaths.userDir,
        relative,
      );
      Directory(p.dirname(destination)).createSync(recursive: true);
      await child.copy(destination);
      count++;
    }
    return count;
  }

  /// 只收 `personas/<key>/` 下的 `.md`，保持相对结构拷到 `<backupDir>/personas/`。
  Future<int> _copyMarkdown(String personasRootPath, String backupDir) async {
    int count = 0;
    final Directory personasRoot = Directory(personasRootPath);
    for (final FileSystemEntity entity in personasRoot.listSync()) {
      if (entity is! Directory) continue;
      final String key = p.basename(entity.path);
      if (key.startsWith('.')) continue;
      for (final FileSystemEntity child in entity.listSync(recursive: true)) {
        if (child is! File || !child.path.endsWith('.md')) continue;
        final String relative = p.relative(child.path, from: personasRootPath);
        if (p
            .split(relative)
            .any((String segment) => segment.startsWith('.'))) {
          continue;
        }
        final String destination = p.join(
          backupDir,
          PartnerPaths.personasDir,
          relative,
        );
        Directory(p.dirname(destination)).createSync(recursive: true);
        await child.copy(destination);
        count++;
      }
    }
    return count;
  }

  /// 四个库的快照。不存在的库跳过；VACUUM INTO 失败退化为 SQL 文本。
  Future<SnapshotOutcome> _snapshotDatabases(String backupDir) async {
    final String sourceDbDir = p.join(filesDir, PartnerPaths.dbDir);
    if (!Directory(sourceDbDir).existsSync()) {
      return const SnapshotOutcome(
        dbCount: 0,
        sqliteMode: 'none',
        dbFiles: <String>[],
      );
    }

    int dbCount = 0;
    String mode = 'none';
    final List<String> dbFiles = <String>[];
    for (final String fileName in PartnerPaths.allDbFileNames) {
      final File source = File(p.join(sourceDbDir, fileName));
      if (!source.existsSync()) continue;

      final String targetDir = p.join(backupDir, PartnerPaths.dbDir);
      Directory(targetDir).createSync(recursive: true);
      final String target = p.join(targetDir, fileName);
      try {
        _vacuumInto(source.path, target);
        mode = _mergeMode(mode, 'vacuum_into');
        dbFiles.add(fileName);
      } on Object {
        final File partial = File(target);
        if (partial.existsSync()) partial.deleteSync();
        final String dumpPath = '$target.sql';
        await _dumpToSql(source.path, dumpPath);
        mode = _mergeMode(mode, 'sql_dump');
        dbFiles.add('$fileName.sql');
      }
      dbCount++;
    }
    return SnapshotOutcome(
      dbCount: dbCount,
      sqliteMode: mode,
      dbFiles: dbFiles,
    );
  }

  /// 单条 `VACUUM INTO`，目标路径里的单引号按 SQL 规则翻倍。
  void _vacuumInto(String sourcePath, String targetPath) {
    final Database db = sqlite3.open(sourcePath);
    try {
      final String q = String.fromCharCode(39);
      final String escaped = targetPath.replaceAll(q, q + q);
      db.execute('VACUUM INTO $q$escaped$q');
    } finally {
      db.dispose();
    }
  }

  /// 退化路径：sqlite_master 的 CREATE 语句 + 每张表逐行 INSERT。
  Future<void> _dumpToSql(String sourcePath, String dumpPath) async {
    final Database db = sqlite3.open(sourcePath, mode: OpenMode.readOnly);
    try {
      final StringBuffer out = StringBuffer();
      out.writeln('-- SQLite SQL dump: ${p.basename(sourcePath)}');

      final String q = String.fromCharCode(39);
      final ResultSet master = db.select(
        'SELECT type, name, sql FROM sqlite_master WHERE type IN '
        '(${q}table$q, ${q}index$q) AND sql IS NOT NULL '
        'ORDER BY type ASC, name ASC',
      );
      final List<String> tableNames = <String>[];
      for (final Row row in master) {
        final String type = row['type'] as String;
        final String name = row['name'] as String;
        final String sql = row['sql'] as String;
        out.writeln('$sql;');
        if (type == 'table') tableNames.add(name);
      }

      for (final String name in tableNames) {
        final String quotedTable = _quoteIdentifier(name);
        final ResultSet rows = db.select('SELECT * FROM $quotedTable');
        for (final Row row in rows) {
          final String columns = row.keys.map(_quoteIdentifier).join(', ');
          final String values = row.values.map(_sqlLiteral).join(', ');
          out.writeln('INSERT INTO $quotedTable ($columns) VALUES ($values);');
        }
      }
      await File(dumpPath).writeAsString(out.toString());
    } finally {
      db.dispose();
    }
  }

  /// SQL 标识符（表名/列名）加双引号，内嵌双引号翻倍。
  String _quoteIdentifier(String name) {
    final String dq = String.fromCharCode(34);
    return dq + name.replaceAll(dq, dq + dq) + dq;
  }

  /// SQL 字面量：NULL / 整数 / 浮点 / 文本 / 二进制。
  String _sqlLiteral(Object? value) {
    if (value == null) return 'NULL';
    if (value is int) return value.toString();
    if (value is double) return value.toString();
    if (value is String) {
      final String q = String.fromCharCode(39);
      return q + value.replaceAll(q, q + q) + q;
    }
    if (value is List<int>) {
      final String q = String.fromCharCode(39);
      final String hex = value
          .map((int byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      return 'X$q$hex$q';
    }
    throw StateError('不支持的 SQLite 值类型：${value.runtimeType}');
  }

  /// 混合路径如实降级：只要出现过 sql_dump，整体就是 sql_dump。
  String _mergeMode(String current, String next) {
    if (current == 'none') return next;
    if (current == next) return current;
    return 'sql_dump';
  }
}
