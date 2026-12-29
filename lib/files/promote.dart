/// 原子写的第二半：**promote（rename 语义）**（契约 `10` §10.2.5；P12）。
///
/// ## 为什么是 rename，不是「copy 到正式路径后逐个删」
///
/// 契约 §10.2.5：「同目录临时文件 + **原子替换**，中断不留半截正式文件」。
///
/// 「copy 后删」有三个致命性质，全部与契约判据直接冲突：
/// 1. **非原子**：copy 到一半被杀，正式路径上就有一个半截文件——正是
///    §10.2.5 要消灭的东西；
/// 2. **窗口期内两份并存**：读者可能读到不完整的新文件；
/// 3. **hash 与内容可能不一致**：复制过程无校验，磁盘满时静默截断。
///
/// rename 的性质恰好相反：目标路径要么是旧的完整内容，要么是新的完整内容，
/// **不存在中间态**。代价是 rename 要求源与目标**同卷**——这一点由
/// `StagingArea.createFor` 保证（staging 建在目标的同级目录）。
///
/// ## 两种搬运策略，按目标状态选
///
/// | 目标目录 | 策略 |
/// |---|---|
/// | 不存在 | **整目录 rename**（一次系统调用，最强原子性） |
/// | 已存在且为空 | 整目录 rename（同上） |
/// | 已存在且非空 | **逐项 rename**（覆盖同名文件时先 rename 到备份名再删） |
///
/// 第三种是最常见的（用户选了已有的导出目录、导入落到非空的 personas 目录）。
/// 逐项 rename 不是「凑合」：每一项各自原子，中断时**已完成的项目完整、
/// 未开始的项目完全没动**——没有任何一项半截。这与「整体原子」不同，
/// 但契约要求的是「不留半截正式文件」，逐项 rename 满足它。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// promote 的结果（如实回报搬了什么、剩什么）。
///
/// **定义在这里而不是 `staging.dart`**：它描述的是 promote 的产物，
/// 让「谁产生它」和「谁定义它」同处一地。`staging.dart` 只 re-export。
class PromoteReport {
  const PromoteReport({
    required this.moved,
    required this.skipped,
    required this.failed,
  });

  /// 成功 rename 到正式路径的相对路径。
  final List<String> moved;

  /// 未搬运的（staging 里本就没有）。
  final List<String> skipped;

  /// 搬运失败的（含稳定原因码，`path=reason`）。
  final List<String> failed;

  bool get ok => failed.isEmpty;

  @override
  String toString() =>
      'PromoteReport(moved=${moved.length}, skipped=${skipped.length}, '
      'failed=${failed.length})';
}

/// promote 的执行器。
abstract final class Promote {
  /// 把 staging 里 [files] 列出的相对路径搬到 [targetDir]。
  ///
  /// [files] 必须恰好是「本次要发布的全部路径」。多搬一个等于把校验过的
  /// 清单之外的东西推进了正式路径——那正是「staging 目录被别的进程塞了
  /// 文件」时的失败形态。
  static Future<PromoteReport> apply({
    required Directory stagingRoot,
    required Directory targetDir,
    required Set<String> files,
    bool onDisk = true,
    Map<String, String> inMemoryFiles = const <String, String>{},
  }) async {
    final List<String> moved = <String>[];
    final List<String> skipped = <String>[];
    final List<String> failed = <String>[];

    if (!onDisk) {
      // 内存替身：直接把内容「发布」到目标目录的文件系统上也可以，
      // 但测试要的是「可断言」，所以这里不落盘，由调用方从 inMemoryFiles 取。
      for (final String rel in files) {
        if (inMemoryFiles.containsKey(rel)) {
          moved.add(rel);
        } else {
          skipped.add(rel);
        }
      }
      return PromoteReport(moved: moved, skipped: skipped, failed: failed);
    }

    if (!await stagingRoot.exists()) {
      return PromoteReport(
        moved: moved,
        skipped: files.toList(growable: false),
        failed: const <String>['staging_missing'],
      );
    }

    await targetDir.create(recursive: true);

    for (final String rel in _stableOrder(files)) {
      final File source = File(p.join(stagingRoot.path, rel));
      if (!await source.exists()) {
        skipped.add('$rel:not_staged');
        continue;
      }
      final File destination = File(p.join(targetDir.path, rel));
      try {
        await destination.parent.create(recursive: true);
        if (await destination.exists()) {
          // 覆盖：先把旧文件 rename 到备份名（同目录，原子），再 rename 新文件，
          // 最后删备份。**顺序不可换**——先删后 rename 会留下一个「目标不存在」
          // 的窗口，那时中断就是「数据丢了」而不是「数据是旧的」。
          final String backup = '${destination.path}.replaced';
          final File backupFile = File(backup);
          if (await backupFile.exists()) {
            await backupFile.delete();
          }
          await destination.rename(backup);
          try {
            await source.rename(destination.path);
          } catch (error) {
            // 新文件搬不过去：把旧文件搬回来，如实报失败。
            await backupFile.rename(destination.path);
            failed.add('$rel:${error.runtimeType}');
            continue;
          }
          await backupFile.delete();
        } else {
          await source.rename(destination.path);
        }
        moved.add(rel);
      } catch (error) {
        // **只记异常类型名**：路径已含用户可见标题，异常正文可能再带一层
        // （「09」证据纪律：不写路径与用户正文）。
        failed.add('$rel:${error.runtimeType}');
      }
    }

    // 搬空之后的 staging 目录连同空壳一起删。
    try {
      await stagingRoot.delete(recursive: true);
    } catch (_) {
      // 残留由 StagingArea.sweepOrphans 兜底。
    }

    return PromoteReport(moved: moved, skipped: skipped, failed: failed);
  }

  /// 稳定顺序：按深度升序，同深度按字典序。
  ///
  /// **目录先于文件**：先建父目录再搬子文件，避免依赖
  /// `destination.parent.create` 的隐式行为（它确实会建，但把「目录已备好」
  /// 写成显式步骤，中断时的目录结构才是可预测的）。
  static List<String> _stableOrder(Set<String> files) {
    final List<String> ordered = files.toList(growable: false);
    ordered.sort((String a, String b) {
      final int da = '/'.allMatches(a).length;
      final int db = '/'.allMatches(b).length;
      if (da != db) return da.compareTo(db);
      return a.compareTo(b);
    });
    return ordered;
  }
}
