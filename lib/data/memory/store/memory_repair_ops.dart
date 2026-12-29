/// 心智存储的启动崩溃恢复协作者（三档处置、不一致扫描与坏对象隔离）。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/logging/app_logger.dart';
import '../memory_document.dart';
import 'memory_fs_atomic.dart';
import 'memory_store_models.dart';

/// 坏对象原地隔离回调签名（由门面层接入以保持符号锚点与真实调用链路一致）。
typedef QuarantineCorruptFn = Future<MemoryRepairOutcome> Function(
  String personaKey,
  String display,
  File file,
);

/// 一个「盘上内容与 journal 末条 hash 不一致」的对象（§9.4.4 三档的共同判定）。
///
/// 判定与处置分开：本类只描述现场——解析出的文档（解析不出为 null）、盘上实算
/// 哈希、能回退到的快照——怎么处置由调用方决定。
class MismatchedMemoryObject {
  const MismatchedMemoryObject({
    required this.relativePath,
    required this.hash,
    required this.doc,
    required this.restorableSnapshot,
  });

  /// persona 根相对的路径（已统一为 `/`）。
  final String relativePath;

  /// 盘上内容实算的完整 64 位 sha256。
  final String hash;

  /// 解析出的文档；解析不出为 null（第 3 档：隔离）。
  final MemoryDocument? doc;

  /// 可回退的上一 revision 快照；没有为 null（第 2 档：留作可疑版本）。
  final File? restorableSnapshot;
}

/// 启动崩溃恢复协作者（契约 `09` §9.4.4、`04` §4.3.3）。
class MemoryRepairOps {
  MemoryRepairOps({
    required this.personasRoot,
    required this.clock,
    required this.fs,
    required this.quarantineCorrupt,
  });

  final String personasRoot;
  final DateTime Function() clock;
  final MemoryFsAtomic fs;
  final QuarantineCorruptFn quarantineCorrupt;

  /// 崩溃恢复（返回被修复的相对路径清单）。
  Future<List<String>> repairOnStart(
    String personaKey,
    Iterable<String> relativePaths,
  ) async {
    final MemoryRepairReport report = await repairOnStartDetailed(
      personaKey,
      relativePaths,
    );
    return report.paths;
  }

  /// 崩溃恢复的三档明细版（契约 `09` §9.4.4、`04` §4.3.3）。
  ///
  /// 三档都不删对象文件，每档修复后回读重算完整 64 位 sha256 再记 journal。
  Future<MemoryRepairReport> repairOnStartDetailed(
    String personaKey,
    Iterable<String> relativePaths,
  ) async {
    final List<MemoryRepairOutcome> outcomes = <MemoryRepairOutcome>[];
    final List<MismatchedMemoryObject> mismatched = await scanMismatchedObjects(
      personaKey,
      relativePaths,
    );
    for (final MismatchedMemoryObject object in mismatched) {
      final String display = object.relativePath;
      final File file = File(p.join(personasRoot, personaKey, display));
      final MemoryDocument? doc = object.doc;
      if (doc == null) {
        // 第 3 档：解析不出，同目录原地改名隔离，内容不动。
        outcomes.add(await quarantineCorrupt(personaKey, display, file));
        continue;
      }
      final String objectId = doc.id ?? '';
      final int revision = doc.revision ?? 0;
      final File? snapshot = object.restorableSnapshot;
      if (snapshot != null && objectId.isNotEmpty && revision > 1) {
        // 第 1 档：回退到上一 revision 的快照，再回读重算。
        await snapshot.copy(file.path);
        final String restoredRaw = await file.readAsString();
        final String afterHash = MemoryFsAtomic.sha256Hex(restoredRaw);
        final int afterRevision =
            MemoryDocument.tryParse(restoredRaw)?.revision ??
                (revision > 1 ? revision - 1 : 1);
        await fs.appendJournal(
          personaKey,
          JournalEvent(
            at: clock(),
            kind: 'system_repair',
            objectId: objectId,
            path: display,
            revision: afterRevision,
            afterHash: afterHash,
            actorKind: 'system',
            note: 'rollback_to_$afterRevision',
          ),
        );
        outcomes.add(
          MemoryRepairOutcome(
            relativePath: display,
            tier: MemoryRepairTier.restoredFromSnapshot,
            objectId: objectId,
            revisionAfter: afterRevision,
            hashAfter: afterHash,
          ),
        );
        continue;
      }
      // 第 2 档：没快照可退，但内容解析得了——保留且不补写 revision 快照。
      await fs.appendJournal(
        personaKey,
        JournalEvent(
          at: clock(),
          kind: 'system_repair',
          objectId: objectId,
          path: display,
          revision: revision,
          afterHash: object.hash,
          actorKind: 'system',
          note: 'kept_unsnapshotted',
        ),
      );
      outcomes.add(
        MemoryRepairOutcome(
          relativePath: display,
          tier: MemoryRepairTier.keptUnsnapshotted,
          objectId: objectId,
          revisionAfter: revision,
          hashAfter: object.hash,
        ),
      );
    }
    return MemoryRepairReport(outcomes);
  }

  /// 第 3 档：把解析不出的对象原地改名隔离（同目录、内容不动）。
  Future<MemoryRepairOutcome> quarantineCorruptObject(
    String personaKey,
    String display,
    File file,
  ) async {
    final String stamp = _timestampSuffix(clock());
    String target = '$display.corrupt-$stamp';
    File quarantined = File(p.join(personasRoot, personaKey, target));
    int counter = 1;
    while (await quarantined.exists()) {
      target = '$display.corrupt-$stamp-$counter';
      quarantined = File(p.join(personasRoot, personaKey, target));
      counter += 1;
    }
    await file.rename(quarantined.path);
    final String emptyHash = MemoryFsAtomic.sha256Hex('');
    await fs.appendJournal(
      personaKey,
      JournalEvent(
        at: clock(),
        kind: 'system_repair',
        objectId: '',
        path: display,
        revision: 0,
        afterHash: emptyHash,
        actorKind: 'system',
        note: 'quarantined_corrupt',
      ),
    );
    AppLogger.instance.w(
      '心智对象无法解析，已原地隔离 path=$target',
      tag: LogTag.db,
    );
    return MemoryRepairOutcome(
      relativePath: display,
      tier: MemoryRepairTier.quarantinedCorrupt,
      objectId: '',
      revisionAfter: 0,
      hashAfter: emptyHash,
      quarantinedPath: target,
    );
  }

  /// 扫描盘上内容与 journal 末条 hash 不一致的对象（三档与只读视图的共同入口）。
  Future<List<MismatchedMemoryObject>> scanMismatchedObjects(
    String personaKey,
    Iterable<String> relativePaths,
  ) async {
    final Map<String, String> lastHashes =
        await fs.lastHashByObject(personaKey);
    final List<MismatchedMemoryObject> out = <MismatchedMemoryObject>[];
    for (final String relative in relativePaths) {
      final String display = relative.replaceAll(r'\', '/');
      final File file = File(p.join(personasRoot, personaKey, display));
      if (!await file.exists()) continue;
      final String raw = await file.readAsString();
      final String current = MemoryFsAtomic.sha256Hex(raw);
      final String? recorded = lastHashes[display];
      // 没有账本行（首装）或两边一致（正常写完）：都不是「崩在两步之间」。
      if (recorded == null || recorded == current) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      final File? snapshot =
          doc == null ? null : await fs.restorableSnapshot(personaKey, doc);
      out.add(
        MismatchedMemoryObject(
          relativePath: display,
          hash: current,
          doc: doc,
          restorableSnapshot: snapshot,
        ),
      );
    }
    return out;
  }

  /// `yyyyMMddTHHmmss`：隔离文件名的后缀，人肉可读且按名字即可排序。
  static String _timestampSuffix(DateTime at) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${at.year}${two(at.month)}${two(at.day)}T'
        '${two(at.hour)}${two(at.minute)}${two(at.second)}';
  }
}
