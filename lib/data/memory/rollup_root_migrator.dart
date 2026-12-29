import 'dart:io';

import 'package:path/path.dart' as p;

/// rollups 根目录迁移结果码（闭集，五种，不再扩展）。
///
/// 契约 `04` §4.2.1：`rollups.json` 落 `$APP_CACHE/personas/<persona_key>/`。
/// 换根之后旧根（`filesDir/cache`）里的产物不再可见，所以启动期要做一次
/// **单向**迁移：把旧根整目录搬进新根，搬完不删旧根。
enum RollupMigrationCode {
  /// 已迁移：旧根有数据、新根为空，复制完成。
  migrated,

  /// 跳过：新根已经有 `rollups.json`，不动任何东西。
  skipped,

  /// 旧根没有可迁移的数据（目录不存在或没有 `rollups.json`）。
  legacyMissing,

  /// 取不到目标根（`getApplicationCacheDirectory` 抛异常或返回空路径）。
  /// 这时候 **不写任何东西**，索引留空。
  cacheUnavailable,

  /// 迁移过程出错（复制失败等），已保留旧根原样。
  failed,
}

/// 一次迁移的结果。
class RollupRootMigration {
  const RollupRootMigration._(this.code, {this.movedFiles = 0, this.detail});

  /// 迁移成功，`movedFiles` 是复制过去的文件数。
  const RollupRootMigration.migrated(int movedFiles)
    : this._(RollupMigrationCode.migrated, movedFiles: movedFiles);

  /// 新根已有数据，未迁移。
  const RollupRootMigration.skipped() : this._(RollupMigrationCode.skipped);

  /// 旧根没有数据可搬。
  const RollupRootMigration.legacyMissing()
    : this._(RollupMigrationCode.legacyMissing);

  /// 目标根取不到（缓存目录不可用），未写入任何东西。
  const RollupRootMigration.cacheUnavailable()
    : this._(RollupMigrationCode.cacheUnavailable);

  /// 迁移失败，`detail` 记稳定原因（异常类型名）。
  const RollupRootMigration.failed(String detail)
    : this._(RollupMigrationCode.failed, detail: detail);

  /// 结果码。
  final RollupMigrationCode code;

  /// 迁移过去的文件数；其余码一律为 0。
  final int movedFiles;

  /// 失败原因（稳定标识，不含路径与正文）。
  final String? detail;

  /// 是否真的搬了数据。
  bool get isMigrated => code == RollupMigrationCode.migrated;

  /// 目标根是否可以被 RollupStore 读取和继续写入。
  ///
  /// `skipped` 表示目标已有完整产物，`legacyMissing` 表示目标本身可用但
  /// 无需迁移。失败和取不到缓存根都必须让启动装配层关闭 Rollup 索引。
  bool get targetUsable =>
      code != RollupMigrationCode.failed &&
      code != RollupMigrationCode.cacheUnavailable;
}

/// rollups 根目录迁移器（契约 `04` §4.2.1）。
///
/// 数据层不引平台通道（`lib/data/**` 零 import `path_provider`），所以这里
/// 只接收调用方已经取好的两个根目录；取缓存目录的动作留在装配层。
class RollupRootMigrator {
  const RollupRootMigrator._();

  /// 把旧根 `legacyRoot` 里的 rollups 产物单向搬到新根 `targetRoot`。
  ///
  /// 规则（与裁定一致）：
  /// - `targetRoot` 为空 → 缓存目录取不到，**不写任何东西**，返回
  ///   [RollupMigrationCode.cacheUnavailable]；
  /// - 新根已有 `rollups.json` → 不迁移，返回 [RollupMigrationCode.skipped]；
  /// - 旧根没有 `rollups.json` → 返回 [RollupMigrationCode.legacyMissing]；
  /// - 旧根有、新根没有 → 整目录复制（**不删旧根**），返回
  ///   [RollupMigrationCode.migrated] 与复制文件数；
  /// - 复制过程出错 → 返回 [RollupMigrationCode.failed]，旧根保持原样。
  static Future<RollupRootMigration> migrate({
    required String legacyRoot,
    required String targetRoot,
    Future<void> Function()? beforePublish,
  }) async {
    if (targetRoot.trim().isEmpty) {
      return const RollupRootMigration.cacheUnavailable();
    }
    try {
      final Directory target = Directory(targetRoot);
      final Directory parent = target.parent;
      await parent.create(recursive: true);
      await _recoverInterruptedPublish(target);
      if (await _hasRollupsFile(target)) {
        return const RollupRootMigration.skipped();
      }
      if (!await _hasRollupsFile(Directory(legacyRoot))) {
        return const RollupRootMigration.legacyMissing();
      }
      final int moved = await _publishTree(
        Directory(legacyRoot),
        target,
        beforePublish: beforePublish,
      );
      return RollupRootMigration.migrated(moved);
    } catch (error) {
      return RollupRootMigration.failed(error.runtimeType.toString());
    }
  }

  /// 目录下是否已经存在 `rollups.json`（任意层级）。
  static Future<bool> _hasRollupsFile(Directory dir) async {
    if (!dir.existsSync()) {
      return false;
    }
    try {
      await for (final FileSystemEntity entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File && p.basename(entity.path) == 'rollups.json') {
          return true;
        }
      }
    } on FileSystemException {
      return false;
    }
    return false;
  }

  /// Copy into a sibling staging root, verify every byte, then publish once.
  /// The final root is never created before the complete tree is proven.
  static Future<int> _publishTree(
    Directory source,
    Directory target, {
    Future<void> Function()? beforePublish,
  }) async {
    final Directory parent = target.parent;
    final String targetName = p.basename(target.path);
    final Directory staging = Directory(
      p.join(parent.path, '.$targetName.migrating'),
    );
    final Directory previous = Directory(
      p.join(parent.path, '.$targetName.previous'),
    );
    var stagingCreated = false;
    var movedToPrevious = false;
    var published = false;
    try {
      if (await staging.exists()) {
        await staging.delete(recursive: true);
      }
      await staging.create();
      stagingCreated = true;
      if (await target.exists()) {
        await _copyTree(target, staging);
      }
      final int moved = await _copyTree(source, staging);
      await _assertTreeCopied(source, staging, allowExtraFiles: true);
      if (beforePublish != null) await beforePublish();
      if (await previous.exists()) {
        await previous.delete(recursive: true);
      }
      if (await target.exists()) {
        await target.rename(previous.path);
        movedToPrevious = true;
      }
      try {
        await staging.rename(target.path);
        published = true;
        if (await previous.exists()) {
          await previous.delete(recursive: true);
        }
        return moved;
      } on Object {
        if (await previous.exists() && !await target.exists()) {
          await previous.rename(target.path);
        }
        rethrow;
      }
    } finally {
      if (!published) {
        if (stagingCreated && await staging.exists()) {
          await staging.delete(recursive: true);
        }
        if (movedToPrevious &&
            await previous.exists() &&
            !await target.exists()) {
          await previous.rename(target.path);
        }
      }
    }
  }

  /// Recover the only unsafe window in the directory swap: the previous root
  /// was renamed away, but the verified staging root was not published yet.
  static Future<void> _recoverInterruptedPublish(Directory target) async {
    final String targetName = p.basename(target.path);
    final Directory previous = Directory(
      p.join(target.parent.path, '.$targetName.previous'),
    );
    final Directory staging = Directory(
      p.join(target.parent.path, '.$targetName.migrating'),
    );
    if (!await target.exists() && await previous.exists()) {
      await previous.rename(target.path);
    } else if (await target.exists() && await previous.exists()) {
      await previous.delete(recursive: true);
    }
    if (await staging.exists()) {
      await staging.delete(recursive: true);
    }
  }

  /// 整目录复制，保留相对结构；不删除源目录。
  static Future<int> _copyTree(Directory source, Directory target) async {
    int moved = 0;
    await for (final FileSystemEntity entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) {
        continue;
      }
      final String relative = p.relative(entity.path, from: source.path);
      final File destination = File(p.join(target.path, relative));
      await destination.parent.create(recursive: true);
      await entity.copy(destination.path);
      moved++;
    }
    return moved;
  }

  static Future<void> _assertTreeCopied(
    Directory source,
    Directory target, {
    bool allowExtraFiles = false,
  }) async {
    final List<File> sourceFiles = <File>[];
    await for (final FileSystemEntity entity in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) sourceFiles.add(entity);
    }
    final List<File> targetFiles = <File>[];
    await for (final FileSystemEntity entity in target.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) targetFiles.add(entity);
    }
    if (!allowExtraFiles && sourceFiles.length != targetFiles.length) {
      throw FileSystemException('rollup copy count mismatch');
    }
    for (final File sourceFile in sourceFiles) {
      final String relative = p.relative(sourceFile.path, from: source.path);
      final File copied = File(p.join(target.path, relative));
      if (!await copied.exists() ||
          sourceFile.lengthSync() != copied.lengthSync()) {
        throw FileSystemException('rollup copy mismatch: $relative');
      }
      final List<int> left = await sourceFile.readAsBytes();
      final List<int> right = await copied.readAsBytes();
      if (left.length != right.length) {
        throw FileSystemException('rollup copy mismatch: $relative');
      }
      for (var i = 0; i < left.length; i++) {
        if (left[i] != right[i]) {
          throw FileSystemException('rollup copy mismatch: $relative');
        }
      }
    }
  }
}

/// 顶层入口，便于装配层直接调用。
Future<RollupRootMigration> migrateRollupRoot({
  required String legacyRoot,
  required String targetRoot,
}) =>
    RollupRootMigrator.migrate(legacyRoot: legacyRoot, targetRoot: targetRoot);
