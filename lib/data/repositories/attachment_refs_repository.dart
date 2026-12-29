/// 附件引用仓储（契约 `09` §9.6.3「附件引用的往返」）。
///
/// ## 这张表管什么
///
/// `AttachmentRefs` 只有两列：`record_id` + `attachment_id`（复合主键）。
/// 它表达的是「某个东西挂了这个文件」这一条**关系**，不是文件本身——
/// 文件在资料库（`FileLibraryEntriesV2`），引用只是指向它。
///
/// `attachment_id` 指向资料库行的 `id`（稳定字符串）。`record_id` 的形态由
/// 调用方决定，本仓储**不猜前缀**：任务侧拼 `task:<本机任务 id>`（本项目
/// 自有设计，不为任务域改表结构），记录侧直接用记录 id。
///
/// ## 为什么写之前先查资料库
///
/// 引用行指向一个不存在的文件是**孤儿引用**：界面上会出现一行点不开、
/// 导出的包里会带一个空 `attachments` 键。所以 [attach] 先确认资料库真有
/// 这一行，没有就返回 `false` 且**不写行**——把「挂不上」如实告诉调用方，
/// 而不是先写进去再指望以后有人清理。
///
/// ## 异常不吞
///
/// 本仓储不 catch 任何异常：库坏了要冒到调用方，由那里决定是提示还是重试。
/// 「静默成功」是数据层最坏的失败形态。
library;

import 'package:drift/drift.dart';

import '../db/databases.dart';
import '../db/record_tables_v2.dart';
import '../db/tables.dart';

/// 附件引用仓储（`record_id` + `attachment_id`）。
class AttachmentRefsRepository {
  AttachmentRefsRepository(this._db);

  final RecordsDatabase _db;

  /// 把资料库文件 [attachmentId] 挂到 [recordId] 上。
  ///
  /// 返回 `true` 表示引用行已存在（重复挂不算错，幂等）；
  /// 返回 `false` 表示资料库里没有这个文件，**没有写任何行**。
  Future<bool> attach({
    required String recordId,
    required String attachmentId,
  }) async {
    final FileLibraryEntryV2Row? file =
        await (_db.select(_db.fileLibraryEntriesV2)
              ..where((FileLibraryEntriesV2 t) => t.id.equals(attachmentId))
              ..limit(1))
            .getSingleOrNull();
    if (file == null) return false;
    await _db
        .into(_db.attachmentRefs)
        .insertOnConflictUpdate(
          AttachmentRefsCompanion.insert(
            recordId: recordId,
            attachmentId: attachmentId,
          ),
        );
    return true;
  }

  /// 摘掉一条引用。
  ///
  /// 幂等：本来就没有这一行也算成功（用户点了「摘掉」之后界面要能立刻
  /// 显示空态，不该因为「本来就没有」而报错）。
  Future<void> detach({
    required String recordId,
    required String attachmentId,
  }) async {
    await (_db.delete(_db.attachmentRefs)..where(
          (AttachmentRefs t) =>
              t.recordId.equals(recordId) &
              t.attachmentId.equals(attachmentId),
        ))
        .go();
  }

  /// 列出挂在 [recordId] 上的全部资料库 id，按 `attachmentId` 升序。
  ///
  /// 排序在库里做而不是在界面做：导出包里的 `attachments` 数组要可复现，
  /// 同一批引用两次导出必须得到同样的顺序。
  Future<List<String>> listFor(String recordId) async {
    final List<AttachmentRefRow> rows =
        await (_db.select(_db.attachmentRefs)
              ..where((AttachmentRefs t) => t.recordId.equals(recordId))
              ..orderBy(<OrderClauseGenerator<$AttachmentRefsTable>>[
                (AttachmentRefs t) => OrderingTerm.asc(t.attachmentId),
              ]))
            .get();
    return <String>[for (final AttachmentRefRow row in rows) row.attachmentId];
  }

  /// 删掉挂在 [recordId] 上的**全部**引用（软删连带清理用）。
  Future<void> detachAll(String recordId) async {
    await (_db.delete(
      _db.attachmentRefs,
    )..where((AttachmentRefs t) => t.recordId.equals(recordId))).go();
  }
}
