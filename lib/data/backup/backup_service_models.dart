part of 'backup_service.dart';

/// 恢复后封面偏好轮换钩子：恢复成功即让题画代次前进，避免旧封面继续命中缓存。
typedef NoteCoverRestoreRotation = Future<bool> Function({String? filesDir});

Future<bool> _rotateNoteCoverEpochDefault({String? filesDir}) =>
    rotateNoteCoverEpochAfterRestore(filesDir: filesDir);

/// [BackupService._snapshotDatabases] 的内部汇总，避免用多个 out 参数。
final class SnapshotOutcome {
  const SnapshotOutcome({
    required this.dbCount,
    required this.sqliteMode,
    required this.dbFiles,
  });

  final int dbCount;
  final String sqliteMode;
  final List<String> dbFiles;
}

/// 从本地备份恢复的结果。
final class BackupRestoreResult {
  const BackupRestoreResult({
    required this.ok,
    required this.restoredFiles,
    this.restoredDatabases = 0,
    required this.message,
  });

  final bool ok;
  final int restoredFiles;
  final int restoredDatabases;
  final String message;
}

final class _BackupDbValidationException implements Exception {
  const _BackupDbValidationException(this.message);

  final String message;
}
