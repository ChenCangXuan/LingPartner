/// 心智对象的写入、共享画像写入、回收站删除与事件追加协作者。
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/events/partner_domain_event_bus.dart';
import '../../../core/logging/app_logger.dart';
import '../memory_document.dart';
import '../memory_errors.dart';
import '../memory_path_jail.dart';
import '../memory_trash.dart';
import '../memory_write_validator.dart';
import 'memory_fs_atomic.dart';
import 'memory_store_models.dart';

/// 写入校验器委托签名（由门面层的 `MemoryWriteValidator.validate` 注入）。
typedef MemoryWriteValidatorFn = Future<void> Function(
  MemoryWriteRequest request, {
  required MemoryValidationContext context,
  required MemoryPathJail? jail,
});

/// 串行写入、共享画像写入与移入回收站删除协作者。
class MemoryWriteOps {
  MemoryWriteOps({
    required this.personasRoot,
    required this.jail,
    required this.sharedUserRoot,
    required this.clock,
    required this.fs,
    required this.resolveWriter,
    required this.validateWrite,
    required this.onWrite,
  });

  final String personasRoot;
  final MemoryPathJail jail;
  final String? sharedUserRoot;
  final DateTime Function() clock;
  final MemoryFsAtomic fs;
  final MemoryTempFileWriter Function() resolveWriter;
  final MemoryWriteValidatorFn validateWrite;
  final void Function(String personaKey) onWrite;

  /// 回收站通道（G4-3）：懒建以避免构造期碰文件系统。
  late final MemoryTrashService _trash = MemoryTrashService(
    jail: jail,
    clock: clock,
  );

  /// 串行执行一次心智对象写入（九步顺序纪律，契约 `04` §4.3.8）。
  Future<MemoryWriteResult> write({
    required String personaKey,
    required String relativePath,
    required Map<String, Object?> frontMatter,
    required String body,
    required int existingRevision,
    bool supersedesSectionActive = false,
    MemoryValidationContextExtra? extra,
    String actorKind = 'consolidation',
    String note = '',
  }) {
    return fs.serialize(personaKey, () async {
      final MemoryWriteRequest request = MemoryWriteRequest(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: body,
        supersedesSectionActive: supersedesSectionActive,
      );

      // 第 1 项的前置：persona 目录必须存在（§4.2.3 第 1 项）。
      final Directory personaDir = Directory(p.join(personasRoot, personaKey));
      if (!personaDir.existsSync()) {
        throw const MemoryWriteException(
          MemoryErrorCode.unavailable,
          detail: 'persona_dir_missing',
        );
      }

      final String display = relativePath.replaceAll(r'\', '/');
      final String targetPath = p.join(personasRoot, personaKey, display);
      final File target = File(targetPath);

      // 第 2 步（§4.3.8）：读当前对象与 revision，以磁盘为准。
      final int diskRevision = await fs.diskRevision(target);
      if (diskRevision != existingRevision) {
        throw MemoryWriteException(
          MemoryErrorCode.conflict,
          detail: 'baseline_stale:claimed=$existingRevision,disk=$diskRevision',
        );
      }

      // 第 3 项：校验器。
      await validateWrite(
        request,
        context: (extra ?? const MemoryValidationContextExtra()).toContext(
          diskRevision,
        ),
        jail: jail,
      );

      final String content = MemoryDocument.renderForWrite(frontMatter, body);
      final String hash = MemoryFsAtomic.sha256Hex(content);
      final String objectId = frontMatter['id']?.toString() ?? '';

      // 第 4 步前：先给旧内容留快照，供崩溃回滚。
      final String? oldContent = await fs.readIfExists(target);
      await fs.writeRevisionSnapshot(
        personaKey: personaKey,
        objectId: objectId,
        revision: diskRevision,
        content: oldContent,
      );

      // 第 4–5 步：临时文件 + fsync + rename 原子替换。
      await fs.atomicReplace(
        target: target,
        content: content,
        writeTemp: resolveWriter(),
      );

      // 第 6 步：本次的 after 快照。一次写入只落一份正文（§4.2.1）。
      await fs.writeRevisionSnapshot(
        personaKey: personaKey,
        objectId: objectId,
        revision: diskRevision + 1,
        content: content,
      );

      // 第 7 步：journal 事件行（提交标记）。
      await fs.appendJournal(
        personaKey,
        JournalEvent(
          at: clock(),
          kind: diskRevision == 0 ? 'write' : 'revision',
          objectId: objectId,
          path: display,
          revision: diskRevision + 1,
          afterHash: hash,
          actorKind: actorKind,
          note: note,
        ),
      );

      // 第 8 步：回读比对 sha256。
      final String readBack = await target.readAsString();
      final String readHash = MemoryFsAtomic.sha256Hex(readBack);
      if (readHash != hash) {
        throw MemoryWriteException(
          MemoryErrorCode.conflict,
          detail: 'readback_mismatch:${readHash.substring(0, 12)}',
        );
      }

      AppLogger.instance.i(
        '心智写入 path=$display rev=${diskRevision + 1} bytes=${content.length}',
        tag: LogTag.db,
      );
      onWrite(personaKey);
      PartnerDomainEventBus.shared.emit(
        MemoryChangedEvent(
          personaKey: personaKey,
          path: display,
          action: diskRevision == 0 ? 'create' : 'update',
          occurredAt: clock(),
        ),
      );
      return MemoryWriteResult(
        objectId: objectId,
        revision: diskRevision + 1,
        path: display,
        contentHash: hash,
      );
    });
  }

  /// 向用户共享根目录写入 L4 画像快照（串行锁 + 原子写 + sha256 回读）。
  Future<MemoryWriteResult> writeSharedPortrait({
    required String sourcePersonaKey,
    required String relativePath,
    required Map<String, Object?> frontMatter,
    required String body,
    required int existingRevision,
    MemoryValidationContextExtra? extra,
  }) {
    const String lockKey = '__user_portrait__';
    return fs.serialize(lockKey, () async {
      final String? root = sharedUserRoot;
      if (root == null || root.isEmpty) {
        throw const MemoryWriteException(
          MemoryErrorCode.unavailable,
          detail: 'shared_user_root_missing',
        );
      }
      final Directory rootDir = Directory(root);
      if (!rootDir.existsSync()) {
        rootDir.createSync(recursive: true);
      }
      final MemoryPathCheck check = jail.checkUserRelative(relativePath);
      if (!check.ok) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'path:${check.verdict.name}',
          pathVerdict: check.verdict,
        );
      }
      final MemoryPathVerdict realVerdict = await jail.checkUserRealPath(
        root,
        check.normalized,
      );
      if (realVerdict != MemoryPathVerdict.ok) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'path:${realVerdict.name}',
          pathVerdict: realVerdict,
        );
      }

      final String display = check.normalized;
      final String targetPath = p.join(root, display);
      final File target = File(targetPath);
      final int diskRevision = await fs.diskRevision(target);
      if (diskRevision != existingRevision) {
        throw MemoryWriteException(
          MemoryErrorCode.conflict,
          detail: 'baseline_stale:claimed=$existingRevision,disk=$diskRevision',
        );
      }

      final MemoryWriteRequest request = MemoryWriteRequest(
        personaKey: sourcePersonaKey,
        relativePath: display,
        frontMatter: frontMatter,
        body: body,
      );
      await validateWrite(
        request,
        context: (extra ?? const MemoryValidationContextExtra()).toContext(
          diskRevision,
        ),
        jail: null,
      );

      final String content = MemoryDocument.renderForWrite(frontMatter, body);
      final String hash = MemoryFsAtomic.sha256Hex(content);
      final String objectId = frontMatter['id']?.toString() ?? '';

      await fs.atomicReplace(
        target: target,
        content: content,
        writeTemp: resolveWriter(),
      );

      final String readBack = await target.readAsString();
      final String readHash = MemoryFsAtomic.sha256Hex(readBack);
      if (readHash != hash) {
        throw MemoryWriteException(
          MemoryErrorCode.conflict,
          detail: 'readback_mismatch:${readHash.substring(0, 12)}',
        );
      }
      AppLogger.instance.i(
        '共享用户画像写入 path=$display source=$sourcePersonaKey rev=${diskRevision + 1} bytes=${content.length}',
        tag: LogTag.db,
      );
      onWrite(sourcePersonaKey);
      PartnerDomainEventBus.shared.emit(
        MemoryChangedEvent(
          personaKey: sourcePersonaKey,
          path: display,
          action: 'portrait_write',
          occurredAt: clock(),
        ),
      );
      return MemoryWriteResult(
        objectId: objectId,
        revision: diskRevision + 1,
        path: display,
        contentHash: hash,
      );
    });
  }

  /// 追加一条 journal 事件（串行化，防止并发追加交错成半行）。
  Future<void> appendEvent(String personaKey, JournalEvent event) =>
      fs.serialize(personaKey, () => fs.appendJournal(personaKey, event));

  /// 删除一个心智对象：移入回收站并记录 delete 事件（G4-3）。
  Future<bool> deleteObject({
    required String personaKey,
    required String relativePath,
    String actorKind = 'manual',
    String note = 'trash',
  }) {
    return fs.serialize(personaKey, () async {
      final MemoryPathCheck check = jail.check(personaKey, relativePath);
      if (!check.ok) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'path:${check.verdict.name}',
          pathVerdict: check.verdict,
        );
      }
      final String display = check.normalized;
      final File target = File(p.join(personasRoot, personaKey, display));
      if (!await target.exists()) return false;

      final String? raw = await fs.readIfExists(target);
      final MemoryDocument? doc =
          raw == null ? null : MemoryDocument.tryParse(raw);
      final String objectId = doc?.id ?? '';
      final int revision = doc?.revision ?? 0;

      await _trash.moveToTrash(personaKey, display);
      await fs.appendJournal(
        personaKey,
        JournalEvent(
          at: clock(),
          kind: kJournalKindDelete,
          objectId: objectId.isEmpty
              ? p.basenameWithoutExtension(display)
              : objectId,
          path: display,
          revision: revision,
          afterHash: 'none',
          actorKind: actorKind,
          note: note,
        ),
      );
      AppLogger.instance.i(
        '心智删除 path=$display rev=$revision',
        tag: LogTag.db,
      );
      onWrite(personaKey);
      PartnerDomainEventBus.shared.emit(
        MemoryChangedEvent(
          personaKey: personaKey,
          path: display,
          action: 'delete',
          occurredAt: clock(),
        ),
      );
      return true;
    });
  }
}
