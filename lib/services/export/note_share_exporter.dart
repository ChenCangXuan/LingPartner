/// 单篇分享和 Markdown 导出共用阅读权限与本篇资料关系。
/// 正文只提供摆放位置，绝不拿正文里的路径或其他笔记的资料 ID 读取原件。
library;

import 'dart:typed_data';

import '../../business/notes/note_read_gate.dart';
import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import '../../data/repositories/attachment_refs_repository.dart';
import 'portable_note_exporter.dart';

export 'portable_note_exporter.dart';

class NoteShareExporter {
  NoteShareExporter({
    required this.database,
    NoteReadGate? readGate,
    this.portable = false,
  }) : readGate = readGate ?? NoteReadGate(database: database);

  final RecordsDatabase database;
  final NoteReadGate readGate;

  /// “导出 Markdown”使用与桌面一致的 assets/。原“分享这一篇”保留附件目录名。
  final bool portable;
  static const String materialDirName = '附件';
  static const _exporter = PortableNoteExporter();

  Future<NoteSharePlan> plan(
    String recordId, {
    bool withMaterials = true,
    Map<String, Uint8List> recovered = const {},
    Map<String, String> recoveredPaths = const {},
  }) async {
    final record =
        await (database.select(database.recordsV2)
              ..where((RecordsV2 t) => t.id.equals(recordId))
              ..where((RecordsV2 t) => t.deletedAt.isNull())
              ..limit(1))
            .getSingleOrNull();
    if (record == null || !await readGate.canRead(recordId, row: record)) {
      return const NoteSharePlan(code: 'record_not_found');
    }
    if (record.typeKey != 'note') {
      return const NoteSharePlan(code: 'not_a_note');
    }

    final ids = await AttachmentRefsRepository(database).listFor(record.id);
    final rows = ids.isEmpty
        ? const <FileLibraryEntryV2Row>[]
        : await (database.select(
            database.fileLibraryEntriesV2,
          )..where((FileLibraryEntriesV2 t) => t.id.isIn(ids))).get();
    final byId = {for (final row in rows) row.id: row};
    // 引用表按 id 排序，旧篇末资料的编号配套文件需要还原入库顺序。
    if (rows.any((r) => r.fileType == 'html')) {
      ids.sort((a, b) {
        final left = byId[a], right = byId[b];
        if (left == null || right == null) {
          return left == null ? (right == null ? a.compareTo(b) : 1) : -1;
        }
        final time = left.createdAt.compareTo(right.createdAt);
        return time == 0 ? a.compareTo(b) : time;
      });
    }
    return _exporter.plan(
      title: record.title,
      body: record.content,
      attachments: [for (final id in ids) _original(id, byId[id])],
      withMaterials: withMaterials,
      recovered: recovered,
      recoveredPaths: recoveredPaths,
      legacyShare: !portable,
    );
  }

  PortableNoteAttachment _original(String id, FileLibraryEntryV2Row? row) {
    if (row == null || row.deletedAt != null) {
      return PortableNoteAttachment(
        id: id,
        originalName: row?.title ?? '已删除的资料',
        path: '',
      );
    }
    return PortableNoteAttachment(
      id: id,
      originalName: row.originalFileName.trim().isEmpty
          ? row.title
          : row.originalFileName,
      label: row.title,
      path: row.originalFileUri.trim(),
      expectedSize: row.originalFileSize,
      expectedSha256: row.contentSha256,
    );
  }

  static String renderMarkdown({
    required RecordV2Row record,
    required List<NoteShareMaterial> materials,
    required List<String> missing,
    bool missingByChoice = false,
  }) => PortableNoteExporter.renderShare(
    title: record.title,
    body: record.content,
    materials: materials,
    missing: missing,
    missingByChoice: missingByChoice,
  );

  static String rewriteBodyPaths(
    String body,
    List<NoteShareMaterial> materials,
  ) => PortableNoteExporter.renderShare(body: body, materials: materials);

  /// 确认后重查阅读权、正文和附件，不将新出现的资料悄悄加到用户确认的包中。
  Future<NoteShareExport> export({
    required String recordId,
    required String parentDir,
    bool includeMaterials = true,
    bool allowPartial = false,
    bool zip = false,
    NoteSharePlan? confirmedPlan,
    Map<String, Uint8List> recovered = const {},
    Map<String, String> recoveredPaths = const {},
  }) async {
    final current = await plan(
      recordId,
      withMaterials: includeMaterials,
      recovered: recovered,
      recoveredPaths: recoveredPaths,
    );
    if (!current.ok) return NoteShareExport(code: current.code);
    if (confirmedPlan != null &&
        (confirmedPlan.sourceFingerprint != current.sourceFingerprint ||
            (includeMaterials && !confirmedPlan.sameDeliveryAs(current)))) {
      return NoteShareExport(code: 'note_changed', missing: current.missing);
    }
    return _exporter.export(
      plan: current,
      parentDir: parentDir,
      zip: zip,
      // 旧版在原件全缺时仍可直接生成仅含缺件说明与正文的本地副本。
      // 两个手机入口均传入确认过的计划，导出缺件必须由用户主动选择。
      allowPartial:
          allowPartial ||
          (!portable && confirmedPlan == null && !current.hasMaterials),
    );
  }
}
