/// 回收站：删除的对象移入 .trash/，保留窗口到期后真删（契约 09 §9.7.2）。
///
/// 布局：personas 下每个 persona 各自的 .trash，条目目录是
/// 投递毫秒加三位序号，条目里按原相对路径放 payload，并排一份 _entry.json
/// （原路径、投递时间、大小、sha256）。
/// **保留原相对路径结构**是为了将来能按原位置放回去；清单只读元数据，
/// 不递归遍历对象树——回收站里的一切都不是心智对象。
///
/// 为什么单独成一个服务而不是塞进 MemoryStore：投递动作要绕过路径 jail
/// 的点开头拒绝，而 MemoryStore 的所有写入都必须先过 jail。把例外收在
/// [MemoryPathJail.trashPathFor] 一个方法里，回收站服务是它唯一的调用者；
/// MemoryStore 的删除通道（deleteObject）只调本服务，自己不碰 .trash 路径。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../core/logging/app_logger.dart';
import 'memory_errors.dart';
import 'memory_path_jail.dart';

/// 回收站保留窗口（天）。主控口径：与备份窗口一致，7 天。
const int kTrashRetentionDays = 7;

/// 条目元数据文件名（与 payload 同目录）。
const String kTrashEntryMetaFile = '_entry.json';

/// 回收站里的一条被删对象。
class TrashEntry {
  const TrashEntry({
    required this.entryId,
    required this.originalPath,
    required this.movedAt,
    required this.sizeBytes,
    required this.sha256,
    required this.path,
  });

  /// 条目 ID（时间序前缀，便于人肉判读）。
  final String entryId;

  /// 删除前的相对 persona 根路径（恢复时按它放回）。
  final String originalPath;

  /// 投递到回收站的时间（UTC）。
  final DateTime movedAt;

  /// 文件字节数（投递时量得，不是现在量）。
  final int sizeBytes;

  /// 投递时内容的 sha256（恢复时可比对）。
  final String sha256;

  /// 条目目录的绝对路径。
  final String path;
}

/// 回收站的唯一实现（投递 / 清理 / 清单）。
class MemoryTrashService {
  MemoryTrashService({required this.jail, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  /// 路径 jail：回收站根只能经它拿到（唯一单向例外）。
  final MemoryPathJail jail;

  final DateTime Function() _clock;

  /// 把一条心智对象移入回收站。**不直接 File.delete**：删除要可恢复。
  ///
  /// 失败语义：路径不合法抛 memory-invalid；源文件不存在抛 memory-unavailable
  /// （调用方应先判存在，别把「本来就没有」当「删成功」）。
  Future<void> moveToTrash(String personaKey, String relativePath) async {
    final MemoryPathCheck check = jail.check(personaKey, relativePath);
    if (!check.ok) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'path:${check.verdict.name}',
        pathVerdict: check.verdict,
      );
    }
    final String display = check.normalized;
    final File source = File(p.join(jail.personasRoot, personaKey, display));
    if (!await source.exists()) {
      throw const MemoryWriteException(
        MemoryErrorCode.unavailable,
        detail: 'object_missing',
      );
    }

    // 一次读字节：同时算大小与 sha256。分两次读会看到两个版本。
    final List<int> bytes = await source.readAsBytes();
    final String trashRoot = jail.trashPathFor(personaKey).path;
    final Directory rootDir = Directory(trashRoot);
    await rootDir.create(recursive: true);

    final DateTime at = _clock();
    final String entryId = await _allocateEntryId(rootDir, at);
    final Directory entryDir = Directory(p.join(trashRoot, entryId));
    final File payload = File(p.join(entryDir.path, display));
    await payload.parent.create(recursive: true);

    // 同一卷内 rename 是原子的；跨卷或不支持时才退化为 copy + delete。
    try {
      await source.rename(payload.path);
    } on FileSystemException {
      await source.copy(payload.path);
      await source.delete();
    }

    final Map<String, Object?> meta = <String, Object?>{
      'entryId': entryId,
      'originalPath': display,
      'movedAtMs': at.toUtc().millisecondsSinceEpoch,
      'sizeBytes': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    };
    await File(
      p.join(entryDir.path, kTrashEntryMetaFile),
    ).writeAsString(jsonEncode(meta), flush: true);

    AppLogger.instance.i(
      '回收站投递 entry=$entryId bytes=${bytes.length}',
      tag: LogTag.db,
    );
  }

  /// 列出某 persona 回收站里的条目（按投递时间倒序）。
  ///
  /// 同步读：清单只读一层目录与一个小 JSON，调用方是巡检/清理，不在热路径。
  List<TrashEntry> list(String personaKey) {
    final String trashRoot = jail.trashPathFor(personaKey).path;
    final Directory rootDir = Directory(trashRoot);
    if (!rootDir.existsSync()) return const <TrashEntry>[];
    final List<TrashEntry> out = <TrashEntry>[];
    for (final FileSystemEntity entity in rootDir.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      final TrashEntry? entry = _readEntry(entity);
      if (entry != null) out.add(entry);
    }
    out.sort((TrashEntry a, TrashEntry b) => b.movedAt.compareTo(a.movedAt));
    return out;
  }

  /// 真删到期条目，返回真删条数。
  ///
  /// 判据：投递时间 + [kTrashRetentionDays] 天 <= 现在。元数据读不出来的条目
  /// **不删**（无法证明它到期；宁可留一条待人工判断，也不误删）。
  Future<int> purgeExpired({required DateTime now}) async {
    int removed = 0;
    for (final String personaKey in jail.allowedPersonaKeys) {
      final String trashRoot = jail.trashPathFor(personaKey).path;
      final Directory rootDir = Directory(trashRoot);
      if (!await rootDir.exists()) continue;
      await for (final FileSystemEntity entity
          in rootDir.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final TrashEntry? entry = _readEntry(entity);
        if (entry == null) {
          AppLogger.instance.w(
            '回收站条目元数据不可读，跳过清理 entry=${p.basename(entity.path)}',
            tag: LogTag.db,
          );
          continue;
        }
        final DateTime deadline = entry.movedAt.add(
          const Duration(days: kTrashRetentionDays),
        );
        if (now.isBefore(deadline)) continue;
        try {
          await entity.delete(recursive: true);
          removed++;
        } catch (error) {
          AppLogger.instance.w(
            '回收站条目删除失败 error=${error.runtimeType}',
            tag: LogTag.db,
          );
        }
      }
    }
    if (removed > 0) {
      AppLogger.instance.i(
        '回收站到期清理 removed=$removed',
        tag: LogTag.db,
      );
    }
    return removed;
  }

  /// 占一个唯一条目 ID（同时建好条目目录）。
  ///
  /// 用 create 的失败当冲突判据，而不是先 exists 再 create：两件事之间有窗口，
  /// 同日同级并发投递会撞同一个 ID。
  Future<String> _allocateEntryId(Directory rootDir, DateTime at) async {
    final String millis = at.toUtc().millisecondsSinceEpoch.toString();
    for (int i = 0; i < 1000; i++) {
      final String seq = i.toString().padLeft(3, '0');
      final String candidate = '$millis-$seq';
      final Directory dir = Directory(p.join(rootDir.path, candidate));
      try {
        await dir.create(recursive: false);
        return candidate;
      } on FileSystemException {
        continue;
      }
    }
    throw const MemoryWriteException(
      MemoryErrorCode.unavailable,
      detail: 'trash_entry_id_exhausted',
    );
  }

  /// 读一条元数据；文件缺失或损坏返回 null（不抛）。
  TrashEntry? _readEntry(Directory dir) {
    final File meta = File(p.join(dir.path, kTrashEntryMetaFile));
    if (!meta.existsSync()) return null;
    try {
      final Object? decoded = jsonDecode(meta.readAsStringSync());
      if (decoded is! Map) return null;
      final Object? original = decoded['originalPath'];
      final Object? movedAtMs = decoded['movedAtMs'];
      final Object? size = decoded['sizeBytes'];
      final Object? digest = decoded['sha256'];
      if (original is! String || movedAtMs is! int) return null;
      return TrashEntry(
        entryId: p.basename(dir.path),
        originalPath: original,
        movedAt: DateTime.fromMillisecondsSinceEpoch(movedAtMs, isUtc: true),
        sizeBytes: size is int ? size : 0,
        sha256: digest is String ? digest : '',
        path: dir.path,
      );
    } catch (_) {
      return null;
    }
  }
}
