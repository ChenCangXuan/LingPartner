/// 心智存储的底层文件系统协作者：原子写与 fsync、per-persona 串行锁、
/// revision 快照读写与裁剪、journal 追加/读取与目录遍历。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../memory_document.dart';
import '../memory_errors.dart';
import '../memory_path_jail.dart';
import 'memory_store_models.dart' show JournalEvent;

/// 落盘临时文件的写入回调签名。
typedef MemoryTempFileWriter = Future<void> Function(File temp, String content);

/// 底层原子写、快照、journal 与串行队列协作者。
class MemoryFsAtomic {
  MemoryFsAtomic({
    required this.personasRoot,
    required this.clock,
    required this.isDerivedSnapshotObjectFn,
  });

  final String personasRoot;
  final DateTime Function() clock;
  final bool Function(String objectId) isDerivedSnapshotObjectFn;

  /// 每个 persona 的串行队列（§4.3.4：锁粒度是 persona，不是对象）。
  ///
  /// 用 Future 链而不是 Lock 对象：链天然排队，异常会传播给该次调用，
  /// 下一次继续执行——不需要在异常路径上记得释放，那是最常见的死锁来源。
  final Map<String, Future<void>> _tails = <String, Future<void>>{};

  /// 串行化：把本次调用挂到该 persona 的 Future 链尾。
  Future<T> serialize<T>(String personaKey, Future<T> Function() action) async {
    final Future<void> previous = _tails[personaKey] ?? Future<void>.value();
    final Completer<void> done = Completer<void>();
    _tails[personaKey] = previous.then((_) => done.future);
    await previous;
    try {
      return await action();
    } finally {
      done.complete();
    }
  }

  /// 写临时文件并 flush，再 rename 覆盖目标（禁止原地截断）。
  Future<void> atomicReplace({
    required File target,
    required String content,
    required MemoryTempFileWriter writeTemp,
  }) async {
    await target.parent.create(recursive: true);
    final File temp = File('${target.path}.${tempSuffix()}.tmp');
    try {
      await writeTemp(temp, content);
      await temp.rename(target.path);
    } catch (error) {
      // 先清临时文件再抛：盘满时留下的 .tmp 只会让下一次更容易失败，
      // 而「失败必留垃圾」正是要避免的那半个缺陷（契约 04 §4.3.2）。
      await deleteQuietly(temp);
      if (isStorageFull(error)) {
        throw const MemoryWriteException(
          MemoryErrorCode.storageFull,
          detail: 'write_failed:storage_full',
        );
      }
      throw MemoryWriteException(
        MemoryErrorCode.unavailable,
        detail: 'write_failed:${error.runtimeType}',
      );
    }
  }

  /// 默认落盘实现：打开文件写入后显式 flush 并关闭。
  Future<void> writeAndFsync(File file, String content) async {
    final RandomAccessFile raf = await file.open(mode: FileMode.write);
    try {
      await raf.writeString(content);
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  /// 落盘失败是不是「设备没空间了」（契约 `04` §4.3.2 的 `memory-storage-full`）。
  ///
  /// 判据只有一条：**系统给的错误码**，不去调 `df` / `GetDiskFreeSpace` 之类的
  /// 探针。四个码来自两个平台族：Windows 的 `ERROR_DISK_FULL`(112) 与
  /// `ERROR_HANDLE_DISK_FULL`(39)，POSIX 的 `ENOSPC`(28) 与 `EDQUOT`(122)。
  static bool isStorageFull(Object error) {
    if (error is! FileSystemException) return false;
    final int? code = error.osError?.errorCode;
    if (code == null) return false;
    return code == _osErrorDiskFull ||
        code == _osErrorHandleDiskFull ||
        code == _osErrorNoSpace ||
        code == _osErrorDiskQuota;
  }

  /// Windows `ERROR_DISK_FULL`。
  static const int _osErrorDiskFull = 112;

  /// Windows `ERROR_HANDLE_DISK_FULL`。
  static const int _osErrorHandleDiskFull = 39;

  /// POSIX `ENOSPC`。
  static const int _osErrorNoSpace = 28;

  /// POSIX `EDQUOT`（配额用尽）。
  static const int _osErrorDiskQuota = 122;

  /// 派生量对象：只留最近 N 份快照。
  ///
  /// 判定用 id 前缀（契约 §4.1.3 的 id 前缀表）：`ss-` 是 `self_state`。
  static bool isDerivedSnapshotObject(String objectId) =>
      objectId.startsWith('ss-');

  /// 派生量保留的快照份数（契约 `04` §4.2.1：「最近 5 份」）。
  static const int derivedSnapshotKeep = 5;

  /// 写入某个对象某 revision 的快照，并对派生量对象按保留数裁剪。
  Future<void> writeRevisionSnapshot({
    required String personaKey,
    required String objectId,
    required int revision,
    required String? content,
  }) async {
    if (revision <= 0 || objectId.isEmpty || content == null) return;
    // journal/revisions/<objectId>/<revision>.md —— 唯一允许两级嵌套的位置。
    final String safeId = objectId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final Directory dir = Directory(
      p.join(personasRoot, personaKey, 'journal', 'revisions', safeId),
    );
    await dir.create(recursive: true);
    final File file = File(p.join(dir.path, '$revision.md'));
    if (await file.exists()) return; // 幂等：同一 revision 不重写
    await file.writeAsString(content, flush: true);

    // `self_state` 只留最近 5 份快照（契约 `04` §4.2.1）；L3 对象历史不裁。
    if (isDerivedSnapshotObjectFn(objectId)) {
      await pruneRevisionSnapshots(dir, keep: derivedSnapshotKeep);
    }
  }

  /// 删掉超出保留份数的旧快照（按 revision 数字升序，留最大的 N 个）。
  static Future<void> pruneRevisionSnapshots(
    Directory dir, {
    required int keep,
  }) async {
    final List<File> files = <File>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.endsWith('.md')) continue;
      final int? rev = int.tryParse(name.substring(0, name.length - 3));
      if (rev == null) continue;
      files.add(entity);
    }
    if (files.length <= keep) return;
    files.sort((File a, File b) {
      final int ra = int.tryParse(p.basenameWithoutExtension(a.path)) ?? 0;
      final int rb = int.tryParse(p.basenameWithoutExtension(b.path)) ?? 0;
      return ra.compareTo(rb);
    });
    for (final File old in files.take(files.length - keep)) {
      try {
        await old.delete();
      } catch (_) {
        // 删不掉不阻断写入：下次重算会再试。
      }
    }
  }

  /// 能回退到的上一 revision 快照；`revision <= 1` 或磁盘上没有时返回 null。
  Future<File?> restorableSnapshot(
    String personaKey,
    MemoryDocument doc,
  ) async {
    final String objectId = doc.id ?? '';
    final int revision = doc.revision ?? 0;
    if (objectId.isEmpty || revision <= 1) return null;
    final File candidate = File(
      p.join(
        personasRoot,
        personaKey,
        'journal',
        'revisions',
        objectId,
        '${revision - 1}.md',
      ),
    );
    return await candidate.exists() ? candidate : null;
  }

  /// 目标文件当前 revision；文件不存在返回 0，解析不出返回 -1。
  Future<int> diskRevision(File target) async {
    if (!await target.exists()) return 0;
    final String raw = await target.readAsString();
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) return -1;
    return doc.revision ?? -1;
  }

  /// 追加一行事件到 `journal/events.md`。
  Future<void> appendJournal(String personaKey, JournalEvent event) async {
    final Directory dir = Directory(
      p.join(personasRoot, personaKey, 'journal'),
    );
    await dir.create(recursive: true);
    final File file = File(p.join(dir.path, 'events.md'));
    await file.writeAsString(
      '${event.format()}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  /// 当前 journal 的最后一条非空事件行（崩溃恢复的判据）。
  Future<String?> lastJournalLine(String personaKey) async {
    final File journal = File(
      p.join(personasRoot, personaKey, 'journal', 'events.md'),
    );
    if (!await journal.exists()) return null;
    final List<String> lines = await journal.readAsLines();
    for (int i = lines.length - 1; i >= 0; i--) {
      if (lines[i].trim().isNotEmpty) return lines[i];
    }
    return null;
  }

  /// 读 journal 事件（`since` 闭区间、`until` 开区间，坏行跳过不抛）。
  Future<List<JournalEvent>> readJournal(
    String personaKey, {
    DateTime? since,
    DateTime? until,
  }) async {
    final File journal = File(
      p.join(personasRoot, personaKey, 'journal', 'events.md'),
    );
    if (!await journal.exists()) return const <JournalEvent>[];
    final List<JournalEvent> out = <JournalEvent>[];
    for (final String line in await journal.readAsLines()) {
      if (line.trim().isEmpty) continue;
      final JournalEvent? event = JournalEvent.parseLine(line);
      if (event == null) continue;
      if (since != null && event.at.isBefore(since)) continue;
      if (until != null && !event.at.isBefore(until)) continue;
      out.add(event);
    }
    return out;
  }

  /// 从 `journal/events.md` 解析每个对象路径最近一次提交的完整 64 位 hash。
  Future<Map<String, String>> lastHashByObject(String personaKey) async {
    final File journal = File(
      p.join(personasRoot, personaKey, 'journal', 'events.md'),
    );
    if (!await journal.exists()) return const <String, String>{};
    final Map<String, String> out = <String, String>{};
    for (final String line in await journal.readAsLines()) {
      // 必须是完整 64 位 sha256：短 hash 会让崩溃恢复把正常写入误判成未提交。
      final RegExpMatch? m = RegExp(
        r'path=(\S+).*hash=([0-9a-f]{64})',
      ).firstMatch(line);
      if (m == null) continue;
      out[m.group(1)!] = m.group(2)!;
    }
    return out;
  }

  /// 列出某个目录型 area 下的全部 `.md` 相对路径（已排序）。
  Future<List<String>> listArea(String personaKey, MemoryArea area) async {
    if (!area.isDirectory) return const <String>[];
    final Directory dir = Directory(
      p.join(personasRoot, personaKey, area.segment),
    );
    if (!await dir.exists()) return const <String>[];
    final List<String> out = <String>[];
    await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      if (!name.endsWith('.md')) continue;
      if (name.contains('.tmp')) continue;
      out.add('${area.segment}/$name');
    }
    out.sort(); // 稳定顺序：装配器无跨轮内存态（M10）要求可复现
    return out;
  }

  /// 全量对象相对路径（不含 journal 自身；含顶层单文件，已排序）。
  Future<List<String>> allObjectPaths(String personaKey) async {
    final List<String> out = <String>[];
    for (final MemoryArea area in MemoryArea.values) {
      if (area == MemoryArea.journal) continue;
      if (area.isFile) {
        out.add(area.segment);
        continue;
      }
      out.addAll(await listArea(personaKey, area));
    }
    out.sort();
    return out;
  }

  Future<String?> readIfExists(File file) async =>
      await file.exists() ? file.readAsString() : null;

  Future<void> deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 清理失败不影响主流程；残留 .tmp 会由观察清理。
    }
  }

  String tempSuffix() =>
      '${clock().microsecondsSinceEpoch}${DateTime.now().microsecond}';

  static String sha256Hex(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  static String sha256Bytes(List<int> bytes) =>
      sha256.convert(bytes).toString();
}
