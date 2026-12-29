/// 心智对象遗忘与未决对象批量转正协作者。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/logging/app_logger.dart';
import '../memory_document.dart';
import '../memory_errors.dart';
import '../memory_path_jail.dart';
import '../memory_types.dart';
import 'memory_fs_atomic.dart';
import 'memory_query_ops.dart';
import 'memory_store_models.dart';
import 'memory_write_ops.dart';

/// 遗忘（G4-4）与批量转正未决对象（`09` §9.4.4 第 2 档出口）协作者。
class MemoryForgetOps {
  MemoryForgetOps({
    required this.personasRoot,
    required this.clock,
    required this.fs,
    required this.writeOps,
    required this.queryOps,
    required this.onWrite,
    required this.onForget,
  });

  final String personasRoot;
  final DateTime Function() clock;
  final MemoryFsAtomic fs;
  final MemoryWriteOps writeOps;
  final MemoryQueryOps queryOps;
  final void Function(String personaKey) onWrite;
  final void Function(String personaKey, String objectId) onForget;

  /// 遗忘一个心智对象（G4-4，任务书 §四）。
  ///
  /// 四步：找全部引用 / 删对象走回收站 / 引用版本标 stale / 记 forgotten 审计；
  /// 外加索引连带。不在外层包 `fs.serialize`，内部调用 `deleteObject` 与 `write`
  /// 各自拿同一把 persona 锁。
  Future<ForgetReport> forget({
    required String personaKey,
    required String objectId,
    required String requestedBy,
    Future<void> Function(String personaKey)? rebuildIndex,
  }) async {
    final List<String> failed = <String>[];

    final List<String> paths;
    try {
      paths = await fs.allObjectPaths(personaKey);
    } catch (error) {
      return ForgetReport(
        objectRemoved: false,
        staleMarked: 0,
        auditWritten: false,
        failedParts: failed..add('scan:${error.runtimeType}'),
      );
    }

    // 第一步：把全部对象读一遍，同时建 ID 全集（标记 stale 时的校验上下文）。
    final Map<String, MemoryDocument> docs = <String, MemoryDocument>{};
    final Set<String> knownIds = <String>{};
    String? targetPath;
    int targetRevision = 0;
    for (final String path in paths) {
      final String? raw = await fs.readIfExists(
        File(p.join(personasRoot, personaKey, path)),
      );
      if (raw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) continue; // 坏对象不参与引用扫描，也不参与改写
      docs[path] = doc;
      final String id = doc.id ?? '';
      if (id.isEmpty) continue;
      knownIds.add(id);
      if (id == objectId) {
        targetPath = path;
        targetRevision = doc.revision ?? 0;
      }
    }

    // 引用扫描要在删除之前做：删掉目标后仍能扫，但少一份「它自己」的排除判据。
    final List<String> referencing = <String>[];
    for (final MapEntry<String, MemoryDocument> entry in docs.entries) {
      if (entry.key == targetPath) continue;
      if (_referencesObject(entry.value, objectId)) {
        referencing.add(entry.key);
      }
    }
    referencing.sort();

    // 第二步：删对象（L0 锚点不许删——契约 04 §4.1.2 人可写层）。
    bool removed = false;
    if (targetPath == null) {
      failed.add('target_not_found');
    } else if (_isTopLevelAnchor(targetPath)) {
      failed.add('l0_anchor');
    } else {
      try {
        removed = await writeOps.deleteObject(
          personaKey: personaKey,
          relativePath: targetPath,
          actorKind: 'manual',
          note: 'forgotten:$objectId',
        );
      } catch (_) {
        failed.add('delete:$targetPath');
      }
    }

    // 第三步：引用方版本标 stale（保留正文，只改 front-matter）。
    int staleMarked = 0;
    for (final String path in referencing) {
      final MemoryDocument doc = docs[path]!;
      if (doc.status == MemoryStatus.stale) {
        staleMarked++;
        continue; // 已经是 stale：不为了「看起来像做过」再写一次
      }
      try {
        final Map<String, Object?> frontMatter = Map<String, Object?>.of(
          doc.frontMatter,
        );
        frontMatter['status'] = MemoryStatus.stale.wire;
        frontMatter['revision'] = (doc.revision ?? 0) + 1;
        frontMatter['updated_at'] = clock().toUtc().toIso8601String();
        await writeOps.write(
          personaKey: personaKey,
          relativePath: path,
          frontMatter: frontMatter,
          body: doc.body,
          existingRevision: doc.revision ?? -1,
          extra: _extraForRewriting(doc, knownIds),
          actorKind: 'manual',
          note: 'forgotten:$objectId',
        );
        staleMarked++;
      } catch (_) {
        // portrait 等 status 闭集不含 stale 的对象会走到这里：如实记缺口。
        failed.add('stale:$path');
      }
    }

    // 第四步：审计。note 单行化，部分失败如实进 note（D124）。
    final int staleFailed =
        failed.where((String part) => part.startsWith('stale:')).length;
    bool auditWritten = false;
    try {
      await writeOps.appendEvent(
        personaKey,
        JournalEvent(
          at: clock(),
          kind: kJournalKindForgotten,
          objectId: objectId,
          path: targetPath ?? 'unknown',
          revision: targetRevision,
          afterHash: 'none',
          actorKind: 'manual',
          note: _forgetNote(
            requestedBy,
            referencing.length,
            staleMarked,
            removed: removed,
            staleFailed: staleFailed,
          ),
        ),
      );
      auditWritten = true;
    } catch (_) {
      failed.add('audit');
    }

    // 索引连带：生产入口传 rebuildIndex；无回调时走行级移除兜底。
    try {
      if (rebuildIndex != null) {
        await rebuildIndex(personaKey);
      } else {
        await _removeFromResidentIndex(
          personaKey: personaKey,
          objectId: objectId,
          knownIds: knownIds,
        );
      }
    } catch (_) {
      failed.add('index');
    }

    if (removed || staleMarked > 0) {
      onWrite(personaKey);
      onForget(personaKey, objectId);
    }

    return ForgetReport(
      objectRemoved: removed,
      staleMarked: staleMarked,
      auditWritten: auditWritten,
      failedParts: failed,
    );
  }

  /// 批量转正当前「可疑版本」（`09` §9.4.4 第 2 档出口的批量形状）。
  ///
  /// 不在外层包 `fs.serialize`，内部 `write` 自带 persona 锁，审计行差值由
  /// `_appendConfirmKeptAudit` 自己在一次临界区内计量。
  Future<DismissUnresolvedResult> dismissUnresolvedObjects({
    required String personaKey,
    required Iterable<String> objectIds,
    String actorKind = 'system',
  }) async {
    final Set<String> requested = <String>{};
    for (final String id in objectIds) {
      if (id.isEmpty) continue;
      requested.add(id);
    }
    if (requested.isEmpty) {
      return const DismissUnresolvedResult(
        dismissed: 0,
        auditAppended: false,
        failures: <DismissFailure>[],
      );
    }

    final List<MemoryRepairOutcome> pending =
        await queryOps.pendingKeptUnsnapshotted(personaKey);
    final Map<String, MemoryRepairOutcome> byId =
        <String, MemoryRepairOutcome>{};
    for (final MemoryRepairOutcome outcome in pending) {
      if (outcome.objectId.isEmpty) continue;
      byId.putIfAbsent(outcome.objectId, () => outcome);
    }

    final List<DismissFailure> failures = <DismissFailure>[];
    bool auditAppended = false;
    int succeeded = 0;
    for (final String objectId in requested) {
      final MemoryRepairOutcome? target = byId[objectId];
      if (target == null) continue; // 不在未决集合里：既不算失败也不计数
      final String relativePath = target.relativePath;

      MemoryDocument? doc;
      try {
        final String? raw = await queryOps.readRaw(personaKey, relativePath);
        if (raw == null) {
          failures.add(
            DismissFailure(
              relativePath: relativePath,
              objectId: objectId,
              code: MemoryErrorCode.unavailable.wire,
              detail: 'raw_missing',
            ),
          );
          continue;
        }
        doc = MemoryDocument.tryParse(raw);
      } on MemoryWriteException catch (error) {
        failures.add(_dismissFailure(relativePath, objectId, error));
        continue;
      } on Object {
        failures.add(
          DismissFailure(
            relativePath: relativePath,
            objectId: objectId,
            code: MemoryErrorCode.unavailable.wire,
            detail: 'raw_unreadable',
          ),
        );
        continue;
      }
      if (doc == null) {
        failures.add(
          DismissFailure(
            relativePath: relativePath,
            objectId: objectId,
            code: MemoryErrorCode.invalid.wire,
            detail: 'parse_failed',
          ),
        );
        continue;
      }

      final int current = doc.revision ?? 0;
      final Map<String, Object?> frontMatter = Map<String, Object?>.of(
        doc.frontMatter,
      );
      frontMatter['revision'] = current + 1;

      final MemoryWriteResult written;
      try {
        written = await writeOps.write(
          personaKey: personaKey,
          relativePath: relativePath,
          frontMatter: frontMatter,
          body: doc.body,
          existingRevision: current,
          extra: _contextForDismiss(doc),
          actorKind: actorKind,
          note: 'inspector:confirm_kept',
        );
      } on MemoryWriteException catch (error) {
        failures.add(_dismissFailure(relativePath, objectId, error));
        continue;
      } on Object {
        failures.add(
          DismissFailure(
            relativePath: relativePath,
            objectId: objectId,
            code: MemoryErrorCode.invalid.wire,
            detail: 'write_failed',
          ),
        );
        continue;
      }
      succeeded += 1;

      try {
        final bool appended = await _appendConfirmKeptAudit(
          personaKey: personaKey,
          objectId: written.objectId,
          relativePath: relativePath,
          revision: written.revision,
          contentHash: written.contentHash,
        );
        if (appended) auditAppended = true;
      } on Object catch (error) {
        AppLogger.instance.w(
          '批量转正审计行没写进去 path=$relativePath（${error.runtimeType}）',
          tag: LogTag.db,
        );
      }
    }

    // dismissed 以重查未决集合的差值为准，不数自己的循环。
    final List<MemoryRepairOutcome> remaining =
        await queryOps.pendingKeptUnsnapshotted(personaKey);
    final int resolved = pending.length - remaining.length;
    final int dismissed = resolved < 0 ? 0 : resolved;
    if (dismissed != succeeded) {
      AppLogger.instance.w(
        '批量转正计数不一致 resolved=$resolved success=$succeeded',
        tag: LogTag.db,
      );
    }
    AppLogger.instance.i(
      '批量转正 dismissed=$dismissed requested=${requested.length} '
      'failed=${failures.length}',
      tag: LogTag.db,
    );
    return DismissUnresolvedResult(
      dismissed: dismissed,
      auditAppended: auditAppended,
      failures: failures,
    );
  }

  /// 追加一条「确认保留」审计行，并在同一次串行临界区内量事件条数差。
  Future<bool> _appendConfirmKeptAudit({
    required String personaKey,
    required String objectId,
    required String relativePath,
    required int revision,
    required String contentHash,
  }) {
    return fs.serialize(personaKey, () async {
      final int before = (await fs.readJournal(personaKey)).length;
      await queryOps.recordInspectionAudit(
        personaKey: personaKey,
        objectId: objectId,
        relativePath: relativePath,
        revision: revision,
        contentHash: contentHash,
        note: 'inspector:confirm_kept path=$relativePath',
      );
      final int after = (await fs.readJournal(personaKey)).length;
      return after > before;
    });
  }

  static DismissFailure _dismissFailure(
    String relativePath,
    String objectId,
    MemoryWriteException error,
  ) =>
      DismissFailure(
        relativePath: relativePath,
        objectId: objectId,
        code: error.code.wire,
        detail: error.detail,
      );

  /// 批量转正用的校验上下文：只从该对象自己的 front-matter 播种。
  MemoryValidationContextExtra _contextForDismiss(MemoryDocument doc) {
    final Set<String> baseIds = <String>{};
    final String? id = doc.id;
    if (id != null && id.isNotEmpty) baseIds.add(id);
    return _seedSourceContext(doc, baseIds, skipEmptySource: true);
  }

  /// 改写引用方时用的校验上下文：从它自己的 sources 反向播种已知集合。
  MemoryValidationContextExtra _extraForRewriting(
    MemoryDocument doc,
    Set<String> knownIds,
  ) =>
      _seedSourceContext(doc, knownIds, skipEmptySource: false);

  static MemoryValidationContextExtra _seedSourceContext(
    MemoryDocument doc,
    Set<String> initialObjectIds, {
    required bool skipEmptySource,
  }) {
    final Set<String> objectIds = <String>{...initialObjectIds};
    final Set<String> causeIds = <String>{};
    final Set<String> taskIds = <String>{};
    final Set<String> recordIds = <String>{};
    final Set<String> filePaths = <String>{};
    final Set<String> sessionIds = <String>{};
    for (final String source in doc.sources ?? const <String>[]) {
      if (skipEmptySource && source.isEmpty) continue;
      final int colon = source.indexOf(':');
      if (colon <= 0) {
        objectIds.add(source);
        continue;
      }
      final String kind = source.substring(0, colon);
      final String value = source.substring(colon + 1);
      if (value.isEmpty) continue;
      switch (kind) {
        case 'session':
          sessionIds.add(value);
        case 'event':
          causeIds.add(value);
        case 'task':
          taskIds.add(value);
        case 'record':
          recordIds.add(value);
        case 'file':
          filePaths.add(value);
        case 'day':
          break; // 日期形态由校验器自己判
        default:
          objectIds.add(source); // 未知前缀按对象 ID 处理（与校验器同口径）
      }
    }
    return MemoryValidationContextExtra(
      knownObjectIds: objectIds,
      knownCauseIds: causeIds,
      knownTaskIds: taskIds,
      knownRecordIds: recordIds,
      knownFilePaths: filePaths,
      knownSessionIds: sessionIds,
    );
  }

  /// 一个对象是否引用了 [objectId]（遗忘的引用扫描口径，G4-4）。
  static bool _referencesObject(MemoryDocument doc, String objectId) {
    if (objectId.isEmpty) return false;
    final List<Map<String, Object?>>? refs = doc.evidenceRefs;
    if (refs != null) {
      for (final Map<String, Object?> ref in refs) {
        if (ref['id']?.toString() == objectId) return true;
      }
    }
    final RegExp bare = RegExp(
      '(^|[^A-Za-z0-9_-])${RegExp.escape(objectId)}(\$|[^A-Za-z0-9_-])',
    );
    return bare.hasMatch(doc.body);
  }

  /// forgotten 事件的 note：单行、稳定、不带正文（D124）。
  static String _forgetNote(
    String requestedBy,
    int refs,
    int stale, {
    required bool removed,
    required int staleFailed,
  }) {
    final String clean = requestedBy
        .replaceAll(' | ', '/')
        .replaceAll(String.fromCharCode(10), ' ')
        .replaceAll(String.fromCharCode(13), ' ');
    final StringBuffer out = StringBuffer()
      ..write('requestedBy=$clean;refs=$refs;stale=$stale');
    if (!removed) out.write(';removed=false');
    if (staleFailed > 0) out.write(';stale_failed=$staleFailed');
    return out.toString();
  }

  /// 顶层锚点（SOUL.md / MEMORY.md / self_state.md）：遗忘不许删。
  static bool _isTopLevelAnchor(String relativePath) =>
      relativePath == MemoryArea.soul.segment ||
      relativePath == MemoryArea.memoryIndex.segment ||
      relativePath == MemoryArea.selfState.segment;

  /// 索引连带（无 rebuildIndex 回调时的兜底）：把 MEMORY.md 里含该 ID 的行删掉。
  Future<void> _removeFromResidentIndex({
    required String personaKey,
    required String objectId,
    required Set<String> knownIds,
  }) async {
    final String indexPath = MemoryArea.memoryIndex.segment;
    final String? raw = await fs.readIfExists(
      File(p.join(personasRoot, personaKey, indexPath)),
    );
    if (raw == null || objectId.isEmpty) return;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) throw StateError('index_unparsable');
    final String lf = String.fromCharCode(10);
    final List<String> kept = <String>[];
    bool hit = false;
    for (final String line in doc.body.split(lf)) {
      if (line.contains(objectId)) {
        hit = true;
        continue;
      }
      kept.add(line);
    }
    if (!hit) return;
    final Map<String, Object?> frontMatter = Map<String, Object?>.of(
      doc.frontMatter,
    );
    frontMatter['revision'] = (doc.revision ?? 0) + 1;
    frontMatter['updated_at'] = clock().toUtc().toIso8601String();
    await writeOps.write(
      personaKey: personaKey,
      relativePath: indexPath,
      frontMatter: frontMatter,
      body: kept.join(lf),
      existingRevision: doc.revision ?? -1,
      extra: _extraForRewriting(doc, knownIds),
      actorKind: 'system',
      note: 'forgotten:$objectId',
    );
  }
}
