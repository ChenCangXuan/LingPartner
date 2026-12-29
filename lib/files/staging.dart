/// 原子写的第一半：**staging 区**（契约 `10` §10.2.5、§10.5.1 第 8 条；P12）。
///
/// ## 为什么必须两段而不是直接写正式路径
///
/// 契约 §10.2.5：「同目录临时文件 + 原子替换，中断不留半截正式文件」。
/// §10.5.1 第 8 条同一条纪律也管导入（「导入同样先落临时再替换」）。
///
/// 「半截正式文件」的后果不是「文件少了一半」，而是**它看起来是完整的**：
/// 一个被截断的 `tasks.md` 仍然是合法 Markdown，导入侧会读到一棵少了几支的
/// 任务树并把它当成事实。这比导出失败严重得多——失败可重试，静默残缺不可。
///
/// ## 两段的分工
///
/// - 本文件（[StagingArea]）：在一个**独立的 staging 目录**里把整包写完；
/// - [Promote]：校验通过后，用 rename 把 staging 里的每一项搬到正式路径。
///
/// **staging 目录必须与目标同卷**，否则 rename 会退化成跨卷复制（不再是
/// 原子操作）。这一点由 [StagingArea.createFor] 断言。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'promote.dart';

// promote 的结果类型定义在 `promote.dart`（它描述的是 promote 的产物，
// 让「谁产生它」和「谁定义它」同处一地）。这里 re-export 是为了让只 import
// `staging.dart` 的调用方能直接用，不必记住两个文件。
export 'promote.dart' show PromoteReport;

/// 一次 staging 会话。
///
/// 用法（导出与导入同构）：
/// ```dart
/// final staging = await StagingArea.createFor(targetDir);
/// try {
///   await staging.writeText('任务/tasks.md', text);
///   ...
///   await staging.promoteTo(targetDir);   // 校验全过之后
/// } finally {
///   await staging.discard();              // promote 成功后是 no-op
/// }
/// ```
class StagingArea {
  StagingArea._({
    required this.root,
    required this.targetDir,
    required this.onDisk,
  });

  /// staging 根目录（绝对路径）。
  final Directory root;

  /// 最终目标目录（绝对路径）。
  final Directory targetDir;

  /// 是否在磁盘上（内存实现的测试替身没有）。
  final bool onDisk;

  /// 记录已写入的相对路径 → 字节数（promote 与清单校验用）。
  final Map<String, int> written = <String, int>{};

  bool _promoted = false;
  bool _discarded = false;

  /// 在 [targetDir] 的**同级**建一个 staging 目录。
  ///
  /// 「同级」不是随手选的：rename 只在同卷内原子。若 staging 建在
  /// 系统临时目录（`/tmp`、App cache），而目标是用户选的 SAF 目录，
  /// 两者几乎必然不同卷——那时 rename 会失败或退化成复制，
  /// 而「复制到一半」正是本文件要消灭的东西。
  ///
  /// 目录名带 `.staging-` 前缀与**进程内单调序号**：导出中断后残留的 staging
  /// 可被下次启动识别并清理（[StagingArea.sweepOrphans]）。
  ///
  /// ## 为什么不能只用时间戳（2026-11-07 实测缺陷）
  ///
  /// 原实现用 `DateTime.now().microsecondsSinceEpoch` 当唯一后缀。Windows 上
  /// 这个时钟的**实际分辨率是毫秒级**（实测连读 40 次只得到 2 个不同值，
  /// 最长连续 39 次相同）。而 `BundleExporter.exportTo` 会在同一个同步段里
  /// 连续建**两个** staging（bundle 一个、`日志/` 一个）——两者落在同一个
  /// 微秒刻度时得到**同一个根目录**，后建的那个 `create(recursive: true)`
  /// 直接复用前者的目录。
  ///
  /// 后果不是报错，是**静默丢文件**：先 promote 的那一个在
  /// `Promote.apply` 末尾会 `delete(recursive: true)` 掉整个 staging 根，
  /// 于是另一个里已写好、还没 promote 的文件（实测是 `日志/index.yaml`）
  /// 一起被删。表现是「导出成功、日志目录在、index.yaml 不在」——
  /// 读者拿到的包缺了唯一能解释日志的那一页，而日志层不会报任何错。
  ///
  /// 复现（同一进程内反复建两个 staging，命中同一刻度时 1/1 丢文件）：
  /// `temp/_probe_collide2.dart` 实测 `ROUNDS=17 COLLISIONS=1 LOST_INDEX_YAML=1`。
  ///
  /// 修法：时间戳保留（人类可读、便于 sweepOrphans 判新旧），但唯一性由
  /// **进程内自增序号**保证——它不依赖时钟分辨率。跨进程撞名只可能发生在
  /// 同一微秒写同一目录，而两个进程写同一个 exportRoot 本身就不受支持。
  static int _seq = 0;

  static Future<StagingArea> createFor(Directory targetDir) async {
    await targetDir.create(recursive: true);
    final String stamp = DateTime.now().microsecondsSinceEpoch.toString();
    final String uniq = '${++_seq}';
    final Directory staging = Directory(
      p.join(targetDir.parent.path, '.staging-$stamp-$uniq'),
    );
    await staging.create(recursive: true);
    return StagingArea._(
      root: staging,
      targetDir: targetDir,
      onDisk: true,
    );
  }

  /// 只用于测试：不需要磁盘的替身。
  ///
  /// **它仍然模拟 staging 语义**（先写进 `files`，promote 时才可见），
  /// 否则测试断言的「中断不留半截」就没有被测对象。
  static StagingArea inMemoryForTesting(Directory targetDir) {
    final Directory root = Directory(
      p.join(targetDir.parent.path, '.staging-mem-${_memSeq++}'),
    );
    return StagingArea._(root: root, targetDir: targetDir, onDisk: false);
  }

  static int _memSeq = 0;

  /// 内存替身的文件内容（只在 [onDisk] 为 false 时有值）。
  final Map<String, String> inMemoryFiles = <String, String>{};

  /// 写一个文本文件（UTF-8 无 BOM、LF）。
  ///
  /// **编码纪律**：`File.writeAsString` 默认 UTF-8 无 BOM；换行由调用方
  /// 保证是 LF。BOM 写进去会让 `contentSha256` 与原文不一致——那是
  /// P2「往返一致」最常见的失败原因，而且是隐形的。
  Future<void> writeText(String relativePath, String text) async {
    _assertWritable();
    final String rel = _normalize(relativePath);
    final List<int> bytes = _encodeUtf8(text);
    if (onDisk) {
      final File file = File(p.join(root.path, rel));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    } else {
      inMemoryFiles[rel] = text;
    }
    written[rel] = bytes.length;
  }

  /// 写一个二进制文件（包内原件、ZIP）。
  Future<void> writeBytes(String relativePath, List<int> bytes) async {
    _assertWritable();
    final String rel = _normalize(relativePath);
    if (onDisk) {
      final File file = File(p.join(root.path, rel));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    } else {
      inMemoryFiles[rel] = String.fromCharCodes(bytes);
    }
    written[rel] = bytes.length;
  }

  /// staging 里是否已写过某路径。
  bool has(String relativePath) => written.containsKey(_normalize(relativePath));

  /// 读出已写内容（校验用；只在内存替身或磁盘都可用）。
  Future<String?> readText(String relativePath) async {
    final String rel = _normalize(relativePath);
    if (!onDisk) return inMemoryFiles[rel];
    final File file = File(p.join(root.path, rel));
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  /// 把 staging 的内容**整体 rename** 到正式路径（见 `promote.dart`）。
  ///
  /// 只在这里留一个薄入口：真正的搬运策略（整目录 rename 还是逐项 rename、
  /// 冲突怎么办）在 [Promote] 里，因为导入侧还要复用它。
  Future<PromoteReport> promoteTo(Directory target) async {
    _assertWritable();
    final PromoteReport report = await Promote.apply(
      stagingRoot: root,
      targetDir: target,
      files: written.keys.toSet(),
      onDisk: onDisk,
      inMemoryFiles: inMemoryFiles,
    );
    _promoted = true;
    return report;
  }

  /// 丢弃 staging（promote 成功或异常路径都调）。
  ///
  /// **不吞异常之外的东西**：清理失败不该让一次成功的导出看起来失败，
  /// 但残留的 staging 目录必须能被下次启动扫出来（[sweepOrphans]）。
  Future<void> discard() async {
    if (_discarded) return;
    _discarded = true;
    if (_promoted) {
      // promote 用整目录 rename 时 staging 已不存在；逐项 rename 时残留空目录。
      await _deleteQuietly(root);
      return;
    }
    await _deleteQuietly(root);
  }

  /// 清理目标目录父级下的残留 staging（进程被强杀后）。
  ///
  /// **判据**：目录名以 `.staging-` 开头、且名字里的时间戳早于 [olderThan]。
  /// 不清理刚建出来的（那可能是另一个并发导出正在用的）。
  static Future<int> sweepOrphans(
    Directory targetDir, {
    Duration olderThan = const Duration(hours: 1),
  }) async {
    final Directory parent = targetDir.parent;
    if (!await parent.exists()) return 0;
    final DateTime cutoff = DateTime.now().subtract(olderThan);
    int removed = 0;
    await for (final FileSystemEntity entity in parent.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final String name = p.basename(entity.path);
      if (!name.startsWith('.staging-')) continue;
      final String stamp = name.substring('.staging-'.length);
      // 目录名形如 `.staging-<micros>-<seq>`。**只解析前导数字段**：
      // 2026-11-07 给名字加了序号后缀（见 [createFor] 的注释），
      // 直接 `int.tryParse('175...-3')` 会得 null 而被静默跳过——
      // 后果是残留 staging 永远清不掉，磁盘只增不减。
      final String stampDigits = stamp.split('-').first;
      final int? micros = int.tryParse(stampDigits);
      if (micros == null) continue;
      final DateTime at = DateTime.fromMicrosecondsSinceEpoch(micros);
      if (at.isAfter(cutoff)) continue;
      await _deleteQuietly(entity);
      removed += 1;
    }
    return removed;
  }

  void _assertWritable() {
    if (_promoted) {
      throw StateError('staging 已 promote，不能再写入或重复 promote');
    }
    if (_discarded) {
      throw StateError('staging 已 discard，不能再写入');
    }
  }

  /// 包内路径规范化：拒绝绝对路径、`..`、空段（§10.2.5）。
  ///
  /// **在写入侧就拒绝**：只在导入侧拒绝等于「导出时先写出去、导入时才报」，
  /// 而那时包已经在用户手里了。
  static String _normalize(String relativePath) {
    final String unified = relativePath.replaceAll(r'\', '/');
    if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      throw ArgumentError('包内路径必须相对：$relativePath');
    }
    final List<String> segments = <String>[];
    for (final String segment in unified.split('/')) {
      if (segment.isEmpty || segment == '.') continue;
      if (segment == '..') {
        throw ArgumentError('包内路径不得含 `..`：$relativePath');
      }
      if (segment.startsWith('.')) {
        throw ArgumentError('包内路径不得含点目录：$relativePath');
      }
      segments.add(segment);
    }
    if (segments.isEmpty) throw ArgumentError('包内路径为空：$relativePath');
    return segments.join('/');
  }

  static List<int> _encodeUtf8(String text) {
    // `dart:convert` 的 utf8.encode 不写 BOM，正是我们要的。
    return utf8.encode(text);
  }

  static Future<void> _deleteQuietly(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // 清理失败由 sweepOrphans 兜底，不影响主流程。
    }
  }
}

