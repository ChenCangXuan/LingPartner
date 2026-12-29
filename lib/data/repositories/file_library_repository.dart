/// 用户资料库的可见来源规则与只读查询入口。
///
/// `file_library_entries_v2` 同时承载资料库收藏、笔记正文原件和备份导入资产。
/// 是否进入用户资料库只由写入时记录的真实来源决定，不按文件名、后缀、路径或
/// 冷热归档状态推断：
///
/// - `user` / `partner` / `desktop-manual` / `desktop-chat`：本人手选或明确
///   交代伙伴收藏；
/// - `import`：旧版备份导入没有保留更细的来源，保留为可读的旧资料；
/// - `desktop-note`、`bundle-attachment`、未知来源：只服务其原始业务，不进入
///   用户资料库。
///
/// 查询采用白名单而不是排除名单，因此以后新增工作区扫描、聊天临时文件或系统
/// 自动归档来源时，不会仅因共用同一张表就出现在用户资料库里。
library;

import 'package:drift/drift.dart';

import '../db/databases.dart';
import '../db/record_tables_v2.dart';

/// `file_library_entries_v2.source` 的已知来源值。
abstract final class FileLibrarySource {
  /// 手机端本人手选“添加资料”。
  static const String manual = 'user';

  /// 手机端伙伴明确执行 `material_save` 收藏。
  static const String partner = 'partner';

  /// 电脑端本人手选文件加入资料库。
  static const String desktopManual = 'desktop-manual';

  /// 电脑端伙伴在用户明确要求收藏时写入。
  static const String desktopChat = 'desktop-chat';

  /// 旧备份导入或恢复的收藏；旧包没有更细来源时也落在这里。
  static const String imported = 'import';

  /// 只随电脑笔记正文或篇末资料保存，不属于用户资料库。
  static const String desktopNote = 'desktop-note';

  /// 旧版独立附件表随备份迁入，只服务原业务引用。
  static const String bundleAttachment = 'bundle-attachment';

  /// 可以出现在两端资料库、资料选择器和资料库搜索中的收藏来源。
  static const List<String> visible = <String>[
    manual,
    partner,
    desktopManual,
    desktopChat,
    imported,
  ];
}

/// 用户资料库的只读查询。
///
/// 业务引用、正文打开、单篇分享和备份仍按记录 id 直接读取原件；本仓储只约束
/// “作为资料库资产被用户浏览或选择”的入口。
class FileLibraryRepository {
  FileLibraryRepository(this._database);

  final RecordsDatabase _database;

  static bool isVisible(FileLibraryEntryV2Row row) =>
      row.deletedAt == null && FileLibrarySource.visible.contains(row.source);

  /// 只包含未软删且来源明确属于用户资料库的条目。
  ///
  /// 返回查询对象供列表页继续追加类型筛选、排序和分页；调用方不得在这些查询
  /// 上绕过来源条件。
  SimpleSelectStatement<$FileLibraryEntriesV2Table, FileLibraryEntryV2Row>
  visibleEntries() {
    final SimpleSelectStatement<
      $FileLibraryEntriesV2Table,
      FileLibraryEntryV2Row
    >
    query = _database.select(_database.fileLibraryEntriesV2);
    query.where(
      (FileLibraryEntriesV2 table) =>
          table.deletedAt.isNull() &
          table.source.isIn(FileLibrarySource.visible),
    );
    return query;
  }

  /// 最近更新的可见资料，供对话和任务选择器使用。
  Future<List<FileLibraryEntryV2Row>> latestVisible({int limit = 40}) async {
    if (limit <= 0) return const <FileLibraryEntryV2Row>[];
    final query = visibleEntries()
      ..orderBy(<OrderClauseGenerator<$FileLibraryEntriesV2Table>>[
        (FileLibraryEntriesV2 table) => OrderingTerm.desc(table.updatedAt),
        (FileLibraryEntriesV2 table) => OrderingTerm.asc(table.id),
      ])
      ..limit(limit);
    return query.get();
  }

  /// 容错读取时只先取可见条目的 id，避免损坏的单行阻断整页。
  Future<List<String>> visibleIds({
    String? fileType,
    required int limit,
    required int offset,
  }) async {
    if (limit <= 0 || offset < 0) return const <String>[];
    final String sourceFilter = FileLibrarySource.visible
        .map((String source) => "'${source.replaceAll("'", "''")}'")
        .join(', ');
    final List<QueryRow> rows;
    if (fileType == null) {
      rows = await _database
          .customSelect(
            'SELECT id FROM file_library_entries_v2 '
            'WHERE deleted_at IS NULL AND source IN ($sourceFilter) '
            'ORDER BY updated_at DESC, id ASC LIMIT ?1 OFFSET ?2',
            variables: <Variable<Object>>[
              Variable<int>(limit),
              Variable<int>(offset),
            ],
          )
          .get();
    } else {
      rows = await _database
          .customSelect(
            'SELECT id FROM file_library_entries_v2 '
            'WHERE deleted_at IS NULL AND source IN ($sourceFilter) '
            'AND file_type = ?1 '
            'ORDER BY updated_at DESC, id ASC LIMIT ?2 OFFSET ?3',
            variables: <Variable<Object>>[
              Variable.withString(fileType),
              Variable<int>(limit),
              Variable<int>(offset),
            ],
          )
          .get();
    }
    final ids = <String>[];
    for (final QueryRow row in rows) {
      final Object? id = row.data['id'];
      if (id is String && id.isNotEmpty) ids.add(id);
    }
    return ids;
  }
}
