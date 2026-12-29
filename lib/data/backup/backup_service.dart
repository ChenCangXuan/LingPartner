/// 每日备份服务（契约 `09` §9.6.1，任务书 `docs/reports/2026-11-18-批G4-任务书.md` §二 / G4-2）。
///
/// 补什么：把「每日一份、保留 7 天、只备份 Markdown 与 SQLite 快照、不备份密钥」
/// 从契约文字变成数据层可执行能力，暴露 [BackupService.runOnce] 与 [BackupResult]。
///
/// 为什么同日覆盖：落点是 `exports/backups/<YYYY-MM-DD>/`，同一天重复跑必须覆盖
/// 同一目录（先清空再写）。否则 7 天窗口会被同一天的 N 份备份挤掉，
/// 表现为「明明天天在备份，真要用时只剩最近几小时的几份重复品」。
///
/// 为什么保留 7 天：契约 `09` §9.6.1 把保留期定为 7 天，按日期目录名排序滚动清理；
/// 只删 `backups/` 下名字形如 `YYYY-MM-DD` 的目录，不碰 `exports/` 下其它目录，
/// 避免把 bundle 导出物（契约 `09` §9.6.3）连带清掉。
///
/// 为什么排除凭据：备份的目的是「这台设备坏了还能恢复」，不是把整盘复制走。
/// `dshpartner_secure.xml`、`FlutterSharedPreferences.xml` 里可能含 `mail.password.*`
/// 凭据，进备份等于把凭据再抄一份到导出目录；因此本服务只按白名单取
/// `personas/<key>/` 下的 `.md` 与 `lib/data/db/db_names.dart::PartnerPaths.allDbFileNames`
/// 指定的库文件，其余目录（keys/、runtime/、tools/、shared_prefs/）一律不读不拷。
///
/// SQLite 快照优先 `VACUUM INTO`：单条语句产出一致快照、不阻塞读；
/// 运行期不支持时退化为 sqlite_master 的 DDL 加逐行 INSERT 文本（`sql_dump`），
/// 两条路都失败则抛错，绝不静默成功；[BackupResult.sqliteMode] 如实回报走了哪条。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/storage/note_cover_epoch.dart';
import '../db/db_names.dart';
import '../partner_data_layer.dart';

part 'backup_service_models.dart';
part 'backup_artifacts.dart';
part 'owner_transfer.dart';
part 'backup_restore_database.dart';
part 'backup_restore_helpers.dart';

/// 每日备份窗口长度（单卷 zip 滚动保留最近 5 份）。
const int kBackupRetentionDays = 5;

final RegExp _kDateNamePattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final RegExp _kZipArchiveNamePattern = RegExp(
  r'^(?:backup-)?(\d{4}-\d{2}-\d{2})\.zip$',
);

/// SQLite 3 文件头固定 16 字节魔数（`SQLite format 3\0`）。
const List<int> _kSqliteFormat3Magic = <int>[
  0x53,
  0x51,
  0x4C,
  0x69,
  0x74,
  0x65,
  0x20,
  0x66,
  0x6F,
  0x72,
  0x6D,
  0x61,
  0x74,
  0x20,
  0x33,
  0x00,
];

/// 一次 [BackupService.runOnce] 的结果。
///
/// [sqliteMode] 取值：`vacuum_into` / `sql_dump` / `none`（本轮无库文件）。
/// 多库中只要有一个退化，整体报 `sql_dump`，不把混合路径含糊成成功。
final class BackupResult {
  const BackupResult({
    required this.dirPath,
    required this.fileCount,
    required this.dbCount,
    required this.skipped,
    required this.skipReason,
    required this.sqliteMode,
  });

  /// 本轮备份目录绝对路径。skipped 时为 null。
  final String? dirPath;

  /// 拷入的 Markdown 文件数。
  final int fileCount;

  /// 成功快照的库文件数。
  final int dbCount;

  /// 是否因前置条件不满足而跳过（不抛异常）。
  final bool skipped;

  /// 跳过原因。非跳过时为 null。
  final String? skipReason;

  /// 实际走的 SQLite 快照方式。
  final String sqliteMode;
}

/// 盘上一份已有备份的只读摘要（G7-1，备份页的数据源）。
///
/// **只读展示，不参与备份流程**：它回答「现在盘上有哪几份、各多大」，
/// 不改任何文件、不触发备份、不清理旧目录。
///
/// [date] 取**目录名**而不是 manifest 里的同名字段：排序与 7 天保留窗口的
/// 真源是目录名（[BackupService._pruneOldBackups] 按目录名滚动删除），
/// 两处若各认一份，就会出现「页面说保留 7 个、清理时删掉的是另一个」。
/// [sqliteMode] 未知取值原样保留，由界面翻人话，不在数据层猜。
final class BackupSummary {
  const BackupSummary({
    required this.date,
    required this.createdAt,
    required this.fileCount,
    required this.dbCount,
    required this.sqliteMode,
    required this.sizeBytes,
    required this.dirPath,
  });

  /// 日期目录名 `YYYY-MM-DD`。
  final String date;

  /// manifest 里的创建时刻；读不出或解析失败为 null（不编造）。
  final DateTime? createdAt;

  /// 该份备份里的 Markdown 文件数。
  final int fileCount;

  /// 该份备份里的库文件数。
  final int dbCount;

  /// 该份备份走的 SQLite 快照方式：`vacuum_into` / `sql_dump` / `none`，
  /// 以及读不出时的 `unknown`。四个取值界面都要有人话，不许把枚举名甩给用户。
  final String sqliteMode;

  /// 该日期目录递归求和得到的字节数（含 manifest.json 自身）。
  final int sizeBytes;

  /// 日期目录绝对路径。
  final String dirPath;
}

/// 每日备份本体。纯数据层：不 import `lib/present`、`lib/app`、`lib/main.dart`（分层门禁）。
final class BackupService {
  BackupService({
    required this.filesDir,
    DateTime Function()? clock,
    this.databaseGroup,
    NoteCoverRestoreRotation? noteCoverEpochRotation,
  }) : _clock = clock ?? DateTime.now,
       _rotateNoteCoverEpoch =
           noteCoverEpochRotation ?? _rotateNoteCoverEpochDefault;

  /// App 私有目录（filesDir），由构造参数注入，便于真临时目录单测。
  final String filesDir;

  /// 时间源：构造参数注入的 clock 优先于 DateTime.now()。
  final DateTime Function() _clock;

  final NoteCoverRestoreRotation _rotateNoteCoverEpoch;

  /// 可选显式注入的在线四库分组；缺省时按 [filesDir] 自动从活跃注册表查找。
  final HotReloadableDatabaseGroup? databaseGroup;

  /// 进程内按 `filesDir` 分桶的排他锁链，防止并发恢复交错读写同一套库文件。
  static final Map<String, Future<void>> _restoreLocks =
      <String, Future<void>>{};

  static String _lockKey(String dir) =>
      p.normalize(p.absolute(dir)).toLowerCase();

  static Future<T> _withRestoreLock<T>(
    String dir,
    Future<T> Function() action,
  ) {
    final String key = _lockKey(dir);
    final Future<void> previous = _restoreLocks[key] ?? Future<void>.value();
    final Completer<void> gate = Completer<void>();
    _restoreLocks[key] = gate.future;
    return () async {
      await previous;
      try {
        return await action();
      } finally {
        if (!gate.isCompleted) {
          gate.complete();
        }
        if (identical(_restoreLocks[key], gate.future)) {
          _restoreLocks.remove(key);
        }
      }
    }();
  }

  /// 单日压缩备份文件名 `backup-<YYYY-MM-DD>.zip`。
  static String backupArchiveName(String date) => 'backup-$date.zip';

  /// 备份根目录 `exports/backups/`。
  ///
  /// 单一表达式：写入落点（[runOnce]）、旧文件清理（[_pruneOldBackups]）与
  /// 只读清单（[listExisting]）都从这里取。三处各写一份拼法迟早漂移，
  /// 那时页面列出的条目与实际被清理的条目就不是同一批了。
  String get backupsRoot =>
      p.join(filesDir, PartnerPaths.exportsDir, 'backups');

  /// 盘上已有的备份清单（按日期倒序，只读）。
  ///
  /// 同时兼容新版单卷 `.zip`（`backup-YYYY-MM-DD.zip` / `YYYY-MM-DD.zip`）与
  /// 尚未清理的旧版散落日期目录（`YYYY-MM-DD/`）；同日并存时以 `.zip` 为准。
  /// 单个损坏压缩包或损坏目录整份跳过，不拖垮整张清单。
  List<BackupSummary> listExisting() {
    final Directory root = Directory(backupsRoot);
    if (!root.existsSync()) return const <BackupSummary>[];
    final Map<String, BackupSummary> byDate = <String, BackupSummary>{};
    final List<FileSystemEntity> entities = root.listSync();

    // 1. 先扫旧版日期子目录（供尚未运行过压缩清理的设备或升级前备份可读）。
    for (final FileSystemEntity entity in entities) {
      if (entity is! Directory) continue;
      final String date = p.basename(entity.path);
      if (!_kDateNamePattern.hasMatch(date)) continue;
      final BackupSummary? summary = _readLegacyDirectorySummary(entity, date);
      if (summary != null) {
        byDate[date] = summary;
      }
    }

    // 2. 再扫新版单卷 zip（同日覆盖目录视图）。
    for (final FileSystemEntity entity in entities) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      final RegExpMatch? match = _kZipArchiveNamePattern.firstMatch(name);
      if (match == null) continue;
      final String date = match.group(1)!;
      final BackupSummary? summary = _readZipSummary(entity, date);
      if (summary != null) {
        byDate[date] = summary;
      }
    }

    final List<BackupSummary> out = byDate.values.toList()
      ..sort((BackupSummary a, BackupSummary b) => b.date.compareTo(a.date));
    return out;
  }

  BackupSummary? _readLegacyDirectorySummary(Directory entity, String date) {
    try {
      final File manifestFile = File(p.join(entity.path, 'manifest.json'));
      if (!manifestFile.existsSync()) return null;
      final Object? decoded = jsonDecode(manifestFile.readAsStringSync());
      if (decoded is! Map) return null;

      int sizeBytes = 0;
      for (final FileSystemEntity child in entity.listSync(recursive: true)) {
        if (child is! File) continue;
        sizeBytes += child.lengthSync();
      }
      return _buildSummaryFromManifest(
        date: date,
        decoded: decoded,
        sizeBytes: sizeBytes,
        path: entity.path,
      );
    } on Object {
      return null;
    }
  }

  BackupSummary? _readZipSummary(File zipFile, String date) {
    try {
      final List<int> bytes = zipFile.readAsBytesSync();
      if (bytes.isEmpty) return null;
      final Archive archive = ZipDecoder().decodeBytes(bytes);
      ArchiveFile? manifestEntry;
      for (final ArchiveFile entry in archive.files) {
        if (!entry.isFile) continue;
        final String norm = entry.name.replaceAll(r'\', '/');
        if (norm == 'manifest.json') {
          manifestEntry = entry;
          break;
        }
      }
      if (manifestEntry == null) return null;
      final Object? decoded = jsonDecode(
        utf8.decode(manifestEntry.content as List<int>),
      );
      if (decoded is! Map) return null;
      return _buildSummaryFromManifest(
        date: date,
        decoded: decoded,
        sizeBytes: zipFile.lengthSync(),
        path: zipFile.path,
      );
    } on Object {
      return null;
    }
  }

  BackupSummary _buildSummaryFromManifest({
    required String date,
    required Map<dynamic, dynamic> decoded,
    required int sizeBytes,
    required String path,
  }) {
    final Object? rawCreatedAt = decoded['createdAt'];
    final Object? rawFileCount = decoded['fileCount'];
    final Object? rawDbCount = decoded['dbCount'];
    final Object? rawMode = decoded['sqliteMode'];
    return BackupSummary(
      date: date,
      createdAt: rawCreatedAt is String
          ? DateTime.tryParse(rawCreatedAt)
          : null,
      fileCount: rawFileCount is num ? rawFileCount.toInt() : 0,
      dbCount: rawDbCount is num ? rawDbCount.toInt() : 0,
      sqliteMode: rawMode is String && rawMode.isNotEmpty ? rawMode : 'unknown',
      sizeBytes: sizeBytes,
      dirPath: path,
    );
  }

  /// 跑一次备份：在 `exports/backups/` 下产出单卷 `backup-<YYYY-MM-DD>.zip`，
  /// 滚动保留最近 [kBackupRetentionDays]（5）份，并自动清理旧版散落日期子目录。
  Future<BackupResult> runOnce({DateTime? now}) async {
    final DateTime effectiveNow = now ?? _clock();

    final Directory filesRoot = Directory(filesDir);
    if (!filesRoot.existsSync()) {
      return _skip('filesDir 不存在：$filesDir');
    }
    final String personasRootPath = p.join(filesDir, PartnerPaths.personasDir);
    final Directory personasRoot = Directory(personasRootPath);
    if (!personasRoot.existsSync()) {
      return _skip('personas 根不存在：$personasRootPath');
    }

    final String date = _dateKey(effectiveNow);
    final String backupsRoot = this.backupsRoot;
    Directory(backupsRoot).createSync(recursive: true);

    final Directory stagingDir = Directory(
      p.join(
        backupsRoot,
        '.staging_${date}_${effectiveNow.millisecondsSinceEpoch}',
      ),
    );
    if (stagingDir.existsSync()) {
      stagingDir.deleteSync(recursive: true);
    }
    stagingDir.createSync(recursive: true);

    final String targetZipPath = p.join(backupsRoot, backupArchiveName(date));
    final File tmpZipFile = File(
      p.join(
        backupsRoot,
        '.tmp_${date}_${effectiveNow.millisecondsSinceEpoch}.zip',
      ),
    );

    try {
      final int personaFiles = await _copyMarkdown(
        personasRootPath,
        stagingDir.path,
      );
      final int userFiles = await _copyUserMarkdown(
        p.join(filesDir, PartnerPaths.userDir),
        stagingDir.path,
      );
      final int fileCount = personaFiles + userFiles;
      final SnapshotOutcome snapshot = await _snapshotDatabases(
        stagingDir.path,
      );

      final Map<String, Object?> manifest = <String, Object?>{
        'date': date,
        'createdAt': effectiveNow.toIso8601String(),
        'fileCount': fileCount,
        'dbCount': snapshot.dbCount,
        'sqliteMode': snapshot.sqliteMode,
        'dbFiles': snapshot.dbFiles,
        'format': 'zip',
      };
      await File(p.join(stagingDir.path, 'manifest.json'))
          .writeAsString(jsonEncode(manifest));

      final Archive archive = _buildArchiveFromDirectory(stagingDir);
      final List<int> zipBytes = ZipEncoder().encode(archive);
      await tmpZipFile.writeAsBytes(zipBytes, flush: true);

      // 同日覆盖：替换当日 zip，并移除同日旧式 `<date>.zip` / `<date>/`。
      final File targetZip = File(targetZipPath);
      if (targetZip.existsSync()) {
        await targetZip.delete();
      }
      await tmpZipFile.rename(targetZipPath);

      final File altZip = File(p.join(backupsRoot, '$date.zip'));
      if (altZip.existsSync()) {
        try {
          altZip.deleteSync();
        } catch (_) {}
      }

      _pruneOldBackups(backupsRoot);

      return BackupResult(
        dirPath: targetZipPath,
        fileCount: fileCount,
        dbCount: snapshot.dbCount,
        skipped: false,
        skipReason: null,
        sqliteMode: snapshot.sqliteMode,
      );
    } finally {
      _deleteDirectoryQuietly(stagingDir);
      if (tmpZipFile.existsSync()) {
        try {
          tmpZipFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<bool> _extractZipToDirectory(File zipFile, Directory targetDir) async {
    try {
      final List<int> bytes = await zipFile.readAsBytes();
      final Archive archive = ZipDecoder().decodeBytes(bytes);
      final String rootCanon = p.canonicalize(targetDir.path);
      for (final ArchiveFile entry in archive.files) {
        if (!entry.isFile) continue;
        final String rel = entry.name.replaceAll(r'\', '/');
        if (rel.isEmpty || rel.startsWith('/') || rel.contains('..')) {
          return false;
        }
        final String destPath = p.joinAll(<String>[
          targetDir.path,
          ...rel.split('/'),
        ]);
        final String destCanon = p.canonicalize(destPath);
        if (!p.isWithin(rootCanon, destCanon)) {
          return false;
        }
        final File outFile = File(destPath);
        await outFile.parent.create(recursive: true);
        await outFile.writeAsBytes(entry.content as List<int>, flush: true);
      }
      return File(p.join(targetDir.path, 'manifest.json')).existsSync();
    } on Object {
      return false;
    }
  }

  BackupResult _skip(String reason) => BackupResult(
    dirPath: null,
    fileCount: 0,
    dbCount: 0,
    skipped: true,
    skipReason: reason,
    sqliteMode: 'none',
  );

  /// 本地日期键 `YYYY-MM-DD`。手算而不用 intl，避免把格式交给区域设置。
  String _dateKey(DateTime value) {
    final String year = value.year.toString().padLeft(4, '0');
    final String month = value.month.toString().padLeft(2, '0');
    final String day = value.day.toString().padLeft(2, '0');
    return '$year-$month-$day';
  }

  /// 从指定日期的本地备份原子热恢复人格记忆、共享画像与四套 SQLite 数据库（D193）。
  ///
  /// 六步原子闭环：
  /// 1. 获取按 `filesDir` 分桶的排他锁（并与在线 [HotReloadableDatabaseGroup] 锁串行）；
  /// 2. 将当前 `personas/`、`user/` 与 `filesDir/db/*.db` 快照留存于
  ///    `exports/backups/pre_restore_<ms>/` 防回滚；
  /// 3. 安全关闭四套在线 Drift 连接并清理残余 `-wal`/`-shm`；
  /// 4. 将 `<backupDir>/db/` 下数据库拷入 `.restore_tmp_<ms>/`（含 `.db.sql` 重建），
  ///    逐库校验 SQLite 魔数（`SQLite format 3\0`）与 `PRAGMA quick_check == ok`；
  /// 5. 原子覆盖 `filesDir/db/` 与记忆/画像 Markdown，中途失败自动从 `pre_restore_<ms>/` 回滚；
  /// 6. 热重连四套在线 Drift 连接并向 `PartnerDomainEventBus.shared` 派发
  ///    [BackupRestoredEvent]（无需重启进程即刻生效）。
  Future<BackupRestoreResult> restoreFromDate(String date) async {
    if (!_kDateNamePattern.hasMatch(date)) {
      return const BackupRestoreResult(
        ok: false,
        restoredFiles: 0,
        restoredDatabases: 0,
        message: '备份日期格式无效',
      );
    }
    final File primaryZip = File(p.join(backupsRoot, backupArchiveName(date)));
    final File altZip = File(p.join(backupsRoot, '$date.zip'));
    final File? zipSource = primaryZip.existsSync()
        ? primaryZip
        : (altZip.existsSync() ? altZip : null);
    final Directory legacyDir = Directory(p.join(backupsRoot, date));
    final File legacyManifest = File(p.join(legacyDir.path, 'manifest.json'));

    if (zipSource == null &&
        (!legacyDir.existsSync() || !legacyManifest.existsSync())) {
      return const BackupRestoreResult(
        ok: false,
        restoredFiles: 0,
        restoredDatabases: 0,
        message: '找不到该日期的完整备份文件',
      );
    }

    final HotReloadableDatabaseGroup? group =
        databaseGroup ?? HotReloadableDatabaseGroup.forFilesDir(filesDir);

    Future<BackupRestoreResult> execute() async {
      if (zipSource != null) {
        final Directory extractDir = Directory(
          p.join(
            backupsRoot,
            '.restore_extract_${_clock().millisecondsSinceEpoch}',
          ),
        );
        try {
          extractDir.createSync(recursive: true);
          final bool ok = await _extractZipToDirectory(zipSource, extractDir);
          if (!ok) {
            return const BackupRestoreResult(
              ok: false,
              restoredFiles: 0,
              restoredDatabases: 0,
              message: '备份压缩包损坏或不完整，已取消恢复并保留当前数据',
            );
          }
          return await _restoreFromDateLocked(
            date: date,
            sourceDir: extractDir,
            group: group,
          );
        } finally {
          _deleteDirectoryQuietly(extractDir);
        }
      }
      return _restoreFromDateLocked(
        date: date,
        sourceDir: legacyDir,
        group: group,
      );
    }

    // ① 获取排他锁（文件目录级 + 在线数据库分组级双重串行）。
    return _withRestoreLock(
      filesDir,
      () => group != null ? group.runExclusive(execute) : execute(),
    );
  }

  Future<BackupRestoreResult> _restoreFromDateLocked({
    required String date,
    required Directory sourceDir,
    required HotReloadableDatabaseGroup? group,
  }) async {
    final int stampMs = _clock().millisecondsSinceEpoch;
    final String rollbackDir = p.join(backupsRoot, 'pre_restore_$stampMs');
    final String liveDbDirPath = p.join(filesDir, PartnerPaths.dbDir);
    final String rollbackDbDirPath = p.join(rollbackDir, PartnerPaths.dbDir);
    final Directory stageDir = Directory(
      p.join(liveDbDirPath, '.restore_tmp_$stampMs'),
    );

    bool connectionsClosed = false;
    bool liveDbsMutated = false;
    bool markdownMutated = false;

    try {
      final String personasTarget = p.join(filesDir, PartnerPaths.personasDir);
      final String userTarget = p.join(filesDir, PartnerPaths.userDir);

      // ② 快照当前 personas/、user/ 与 filesDir/db/*.db 到 pre_restore_<ms>/ 防回滚。
      await _copyDirectoryMarkdownIfExists(
        Directory(personasTarget),
        Directory(p.join(rollbackDir, PartnerPaths.personasDir)),
      );
      await _copyDirectoryMarkdownIfExists(
        Directory(userTarget),
        Directory(p.join(rollbackDir, PartnerPaths.userDir)),
      );
      final Set<String> snapshottedLiveDbs =
          await _snapshotLiveDatabasesForRollback(
            liveDbDirPath: liveDbDirPath,
            rollbackDbDirPath: rollbackDbDirPath,
          );

      // ③ 安全关闭四套在线 Drift 连接并清理残余 -wal / -shm。
      if (group != null && group.canHotReconnect) {
        await group.closeAllForRestore();
        connectionsClosed = true;
      }
      _deleteSqliteSidecars(liveDbDirPath);
      // 关库后补齐之前未能 VACUUM INTO 的原库字节副本，确保回滚点完整。
      await _copyRemainingLiveDatabasesForRollback(
        liveDbDirPath: liveDbDirPath,
        rollbackDbDirPath: rollbackDbDirPath,
        alreadyCopied: snapshottedLiveDbs,
      );

      // ④ 将备份 <backupDir>/db/ 拷入 .restore_tmp 校验魔数与 PRAGMA quick_check == ok。
      final String backupDbDirPath = p.join(sourceDir.path, PartnerPaths.dbDir);
      final List<String> stagedDbNames = await _stageAndVerifyBackupDatabases(
        backupDbDirPath: backupDbDirPath,
        stageDir: stageDir,
      );

      // ⑤ 原子覆盖 filesDir/db/ 与记忆/画像 Markdown。
      if (stagedDbNames.isNotEmpty) {
        Directory(liveDbDirPath).createSync(recursive: true);
        liveDbsMutated = true;
        for (final String fileName in stagedDbNames) {
          final File stagedFile = File(p.join(stageDir.path, fileName));
          final String livePath = p.join(liveDbDirPath, fileName);
          _deleteSqliteSidecarsForFile(livePath);
          await _atomicReplaceFile(stagedFile, File(livePath));
        }
      }

      markdownMutated = true;
      int restoredFiles = 0;
      restoredFiles += await _copyDirectoryMarkdownIfExists(
        Directory(p.join(sourceDir.path, PartnerPaths.personasDir)),
        Directory(personasTarget),
      );
      restoredFiles += await _copyDirectoryMarkdownIfExists(
        Directory(p.join(sourceDir.path, PartnerPaths.userDir)),
        Directory(userTarget),
      );

      // ⑥ 热重连四库并派发 BackupRestoredEvent（无需重启进程）。
      if (connectionsClosed && group != null) {
        await group.reopenAllAfterRestore();
        connectionsClosed = false;
      }
      try {
        await _rotateNoteCoverEpoch(filesDir: filesDir);
      } on Object {
        // 封面偏好失效属于附属能力，任何失败都不能把已成功的数据恢复改报失败。
      }
      final int restoredDbs = stagedDbNames.length;
      PartnerDomainEventBus.shared.emit(
        BackupRestoredEvent(
          backupDate: date,
          restoredFiles: restoredFiles,
          restoredDatabases: restoredDbs,
          occurredAt: _clock(),
        ),
      );

      final String summaryMessage = restoredDbs > 0
          ? '已恢复 $date 的 $restoredFiles 个记忆文件与 $restoredDbs 个数据库，无需重启已生效。'
          : '已恢复 $date 的 $restoredFiles 个记忆文件，无需重启已生效。';
      return BackupRestoreResult(
        ok: true,
        restoredFiles: restoredFiles,
        restoredDatabases: restoredDbs,
        message: summaryMessage,
      );
    } on _BackupDbValidationException catch (error) {
      if (connectionsClosed && group != null) {
        await _tryReopenGroup(group);
      }
      return BackupRestoreResult(
        ok: false,
        restoredFiles: 0,
        restoredDatabases: 0,
        message: error.message,
      );
    } catch (_) {
      var rolledBack = true;
      if (liveDbsMutated) {
        rolledBack =
            await _rollbackDatabasesFromSnapshot(
              rollbackDbDirPath: rollbackDbDirPath,
              liveDbDirPath: liveDbDirPath,
            ) &&
            rolledBack;
      }
      if (markdownMutated) {
        rolledBack =
            await _rollbackMarkdownFromSnapshot(
              rollbackPersonasDir: Directory(
                p.join(rollbackDir, PartnerPaths.personasDir),
              ),
              rollbackUserDir: Directory(
                p.join(rollbackDir, PartnerPaths.userDir),
              ),
              livePersonasDir: Directory(
                p.join(filesDir, PartnerPaths.personasDir),
              ),
              liveUserDir: Directory(p.join(filesDir, PartnerPaths.userDir)),
              backupPersonasDir: Directory(
                p.join(sourceDir.path, PartnerPaths.personasDir),
              ),
              backupUserDir: Directory(
                p.join(sourceDir.path, PartnerPaths.userDir),
              ),
            ) &&
            rolledBack;
      }
      if (connectionsClosed && group != null) {
        await _tryReopenGroup(group);
      }
      return BackupRestoreResult(
        ok: false,
        restoredFiles: 0,
        restoredDatabases: 0,
        message: rolledBack
            ? '恢复过程中发生读写错误，已退回恢复前的数据，请稍后重试'
            : '恢复过程中发生读写错误，自动回滚未完成。恢复前快照保留在 '
                  '$rollbackDir，请先核对再重试',
      );
    } finally {
      _deleteDirectoryQuietly(stageDir);
    }
  }

  void _deleteDirectoryQuietly(Directory dir) {
    if (!dir.existsSync()) return;
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }

  /// 清理旧版散落日期子目录，并对单卷 zip 滚动保留最近 [kBackupRetentionDays]（5）份。
  ///
  /// 只碰 `YYYY-MM-DD/` 与 `(backup-)?YYYY-MM-DD.zip`，不碰 `pre_restore_*` 与 `exports/` 其它目录。
  void _pruneOldBackups(String backupsRoot) {
    final Directory root = Directory(backupsRoot);
    if (!root.existsSync()) return;

    // 1. 清理历史遗留的散落日期子目录（治理零散文件堆积），绝不碰 pre_restore_*。
    for (final FileSystemEntity entity in root.listSync()) {
      if (entity is! Directory) continue;
      final String name = p.basename(entity.path);
      if (!_kDateNamePattern.hasMatch(name)) continue;
      _deleteDirectoryQuietly(entity);
    }

    // 2. 单卷 zip 按日期升序滚动保留最近 kBackupRetentionDays 份。
    final List<({String date, File file})> archives =
        <({String date, File file})>[];
    for (final FileSystemEntity entity in root.listSync()) {
      if (entity is! File) continue;
      final RegExpMatch? match = _kZipArchiveNamePattern.firstMatch(
        p.basename(entity.path),
      );
      if (match == null) continue;
      archives.add((date: match.group(1)!, file: entity));
    }
    archives.sort((a, b) {
      final int byDate = a.date.compareTo(b.date);
      if (byDate != 0) return byDate;
      return a.file.path.compareTo(b.file.path);
    });

    final List<String> uniqueAscDates = <String>[];
    for (final item in archives) {
      if (uniqueAscDates.isEmpty || uniqueAscDates.last != item.date) {
        uniqueAscDates.add(item.date);
      }
    }
    final Set<String> retained = uniqueAscDates.length <= kBackupRetentionDays
        ? uniqueAscDates.toSet()
        : uniqueAscDates
              .sublist(uniqueAscDates.length - kBackupRetentionDays)
              .toSet();

    for (final item in archives) {
      if (!retained.contains(item.date)) {
        try {
          item.file.deleteSync();
        } catch (_) {}
      }
    }
  }
}
