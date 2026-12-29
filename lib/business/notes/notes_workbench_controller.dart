/// 笔记工作台的状态与数据访问（契约 `12` §12.6.2；源码级迁移自 SymNex
/// `features/notes/domain/notes_workbench_providers.dart`）。
///
/// ## 迁移原则：**状态容器换掉，语义逐条保留**
///
/// 旧实现用 riverpod（`Notifier` / `StreamProvider` / `FutureProvider`）。
/// 本工程不引入 riverpod（用户裁定 2026-11-03：只管最后截图级一致，
/// 实现方式由主代理定）。所以换成 `ChangeNotifier` + 显式订阅。
///
/// **换的是容器，不是语义**。逐条对照：
///
/// | 旧 | 新 | 语义 |
/// |---|---|---|
/// | `NotesFilterNotifier.setType` | `NotesWorkbenchController.setType` | 换类型时**清空 kind 与文件夹**（kind 只在 note 内有效；文件夹命名空间按 type 隔离） |
/// | `notesRecordsProvider` | `records` 属性 + `notifyListeners()` | 过滤条件变即重查 |
/// | `notesFolderTreeProvider` | `folderTree()` | 纯路径聚合，计数向上累加 |
/// | `notesUnfiledCountProvider` | `unfiledCount()` | 「未归档」虚拟节点计数 |
/// | `notesActiveTypesProvider` | `activeTypes()` | 按 `sortOrder` 升序 |
/// | `notesKindsProvider` | `kindsFor()` | 从 `schemaJson` 的 `kinds` 读，无则内置四种 |
///
/// ## 三条不能丢的旧实现细节
///
/// 1. **点父文件夹要看到子文件夹的记录**：旧实现用
///    `folderPath == normalized || folderPath like '$normalized/%'`。
///    少了后半句，用户点「工作」会看到一个空列表（而「工作/周报」里有内容）。
/// 2. **文件夹计数向上累加**：`工作` 的计数包含 `工作/周报` 的记录数。
///    只算直接命中会让父节点显示 0，而它明明有内容。
/// 3. **换类型清空 kind 与文件夹**：否则会拿 note 的 kind 去过滤 diary 类型，
///    结果是空列表。
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import '../../data/partner_data_layer.dart'
    show ensureBuiltinNoteRecordTypeSeeded;
import '../folder_path.dart';
import '../records_literal_search_page.dart';
import 'note_read_gate.dart';

/// 笔记工作台的状态（契约 §12.6.2）。
class NotesWorkbenchFilter {
  const NotesWorkbenchFilter({
    this.type = 'note',
    this.kind,
    this.folderPath,
    this.unfiledOnly = false,
    this.searchQuery = '',
  });

  /// 当前浏览的类型（默认 note）。
  final String type;

  /// kind 过滤（只在 note 内有效；null = 全部 kind）。
  final String? kind;

  /// 当前文件夹（null = 全部；空串语义用 [unfiledOnly]）。
  final String? folderPath;

  /// 只看未归档。
  final bool unfiledOnly;

  /// 搜索关键词（非空时列表来自全文搜索而非文件夹浏览）。
  final String searchQuery;

  bool get isSearching => searchQuery.trim().isNotEmpty;

  NotesWorkbenchFilter copyWith({
    String? type,
    Object? kind = _absent,
    Object? folderPath = _absent,
    bool? unfiledOnly,
    String? searchQuery,
  }) => NotesWorkbenchFilter(
    type: type ?? this.type,
    kind: kind == _absent ? this.kind : kind as String?,
    folderPath: folderPath == _absent ? this.folderPath : folderPath as String?,
    unfiledOnly: unfiledOnly ?? this.unfiledOnly,
    searchQuery: searchQuery ?? this.searchQuery,
  );

  static const Object _absent = Object();
}

/// 文件夹树节点（纯命名路径聚合，**不建 folders 表**）。
class NotesFolderNode {
  const NotesFolderNode({
    required this.path,
    required this.name,
    required this.depth,
    required this.count,
  });

  final String path;
  final String name;
  final int depth;

  /// 该节点**及其子树**的记录数。
  final int count;
}

/// 工作台数据访问（**只读聚合**；写入走 `RecordRepository`）。
class NotesWorkbenchRepository {
  NotesWorkbenchRepository(this.db, {NoteReadGate? readGate})
    : readGate = readGate ?? NoteReadGate(database: db);

  final RecordsDatabase db;
  final NoteReadGate readGate;

  /// 统一列表：按类型 + kind + 文件夹过滤，更新时间降序。
  ///
  /// [limit] 有上限：工作台是浏览面，不是全库导出。[offset] 供上拉加载翻页。
  ///
  /// ## 2026-11-27（W3-1 §4.8）：过滤条件真的下到 SQL 里
  ///
  /// 修前这里有一处**白算**：上面把 `kind` / `folderPath` / `unfiledOnly`
  /// 的 where 一条条加到了 typed query 上，然后**没有执行它**——真正跑的是
  /// 一句只带 `type` 与 `LIMIT` 的 `customSelect`，取回 id 之后再在内存里
  /// 重新过滤一遍。
  ///
  /// 后果不是「结果不对」（内存那遍补上了），而是**分页会骗人**：SQL 取的是
  /// 「该类型最新 N 条」，内存过滤后可能只剩几条；翻到第二页时，前面被内存
  /// 丢掉的那些行已经在第一页的 N 条里被消耗掉了，于是第二页会**跳过**一批
  /// 本该出现的记录。数据越多、过滤越窄，漏得越狠。
  ///
  /// 现在的口径：
  ///
  /// 1. 先跑 typed query 的 `.get()`——过滤与分页都在 SQL 里，翻页不再漏；
  /// 2. 只有它抛 `FormatException`（坏行：时间列被写成字符串）才退回
  ///    「`customSelect` 取 id + 逐条 `getSingleOrNull`」的老路，坏行跳过、
  ///    好行照常显示，日志口径不变。
  ///
  /// 为什么还留着兜底：坏数据来自旧版本 / 外部工具 / 迁移中间态，绕过了
  /// 类型化 API，且**无法提前知道库里有没有**。没有兜底，一条坏行就让整个
  /// 笔记页变空白骨架屏（设备实测过，见 `notes_workbench_tolerance_test`）。
  Future<List<RecordV2Row>> records({
    required String type,
    String? kind,
    String? folderPath,
    bool unfiledOnly = false,
    int limit = 200,
    int offset = 0,
  }) async {
    final slots = await _recordSlots(
      type: type,
      kind: kind,
      folderPath: folderPath,
      unfiledOnly: unfiledOnly,
      limit: limit,
      offset: offset,
    );
    return slots.whereType<RecordV2Row>().toList();
  }

  Future<List<RecordV2Row?>> _recordSlots({
    required String type,
    required String? kind,
    required String? folderPath,
    required bool unfiledOnly,
    required int limit,
    required int offset,
    bool Function()? isCurrent,
  }) async {
    final SimpleSelectStatement<$RecordsV2Table, RecordV2Row> query = db.select(
      db.recordsV2,
    )..where((RecordsV2 r) => r.deletedAt.isNull() & r.typeKey.equals(type));
    if (kind != null) {
      query.where((RecordsV2 r) => r.kind.equals(kind));
    }
    String? normalized;
    if (unfiledOnly) {
      query.where((RecordsV2 r) => r.folderPath.isNull());
    } else if (folderPath != null) {
      normalized = FolderPathRules.normalize(folderPath).path;
      if (normalized != null) {
        // **选中父文件夹时同时展示子文件夹内的记录**：用户点「工作」期望看到
        // 「工作/周报」里的内容，而不是一个空列表。
        final String prefix = normalized;
        query.where(
          (RecordsV2 r) =>
              r.folderPath.equals(prefix) |
              FunctionCallExpression<int>('instr', [
                r.folderPath,
                Variable<String>('$prefix/'),
              ]).equals(1),
        );
      }
    }
    query
      ..orderBy(<OrderingTerm Function(RecordsV2)>[
        (RecordsV2 r) => OrderingTerm.desc(r.updatedAt),
        (RecordsV2 r) => OrderingTerm.asc(r.id),
      ])
      ..limit(limit, offset: offset);

    try {
      final List<RecordV2Row> rows = await query.get();
      return await readGate.filterVisibleSlots(List<RecordV2Row?>.of(rows));
    } on FormatException {
      // 落到下面逐条容错的老路。
    }

    if (isCurrent?.call() == false) return const [];

    // **逐条容错**：一条坏记录不该让整个笔记页变成空白骨架屏。
    //
    // drift 在读行时做类型转换，任一行 created_at / updated_at 不是整数就抛
    // FormatException，整个列表一条都显示不出来。设备实测：插一行字符串
    // 时间戳后，笔记页停在骨架屏 + 未捕获 FormatException（连错误文案都没有）。
    //
    // 兜底 SQL 必须与上面 typed query 的过滤条件**逐条对齐**（含子树匹配与
    // 分页），否则「坏行存在时」和「坏行不存在时」会给出两份不同的列表。
    final List<Variable<Object>> variables = <Variable<Object>>[
      Variable<String>(type),
      Variable<int>(limit),
      Variable<int>(offset),
    ];
    final StringBuffer where = StringBuffer(
      'WHERE deleted_at IS NULL AND type_key = ?1',
    );
    if (kind != null) {
      variables.add(Variable<String>(kind));
      where.write(' AND kind = ?${variables.length}');
    }
    if (unfiledOnly) {
      where.write(' AND folder_path IS NULL');
    } else if (normalized != null) {
      variables.add(Variable<String>(normalized));
      final int at = variables.length;
      where.write(
        ' AND (folder_path = ?$at OR instr(folder_path, ?$at || \'/\') = 1)',
      );
    }
    final List<dynamic> idRows = await db
        .customSelect(
          'SELECT id FROM records_v2 $where '
          'ORDER BY updated_at DESC, id ASC LIMIT ?2 OFFSET ?3',
          variables: variables,
        )
        .get();
    final List<String> ids = <String>[
      for (final dynamic r in idRows) r.data['id']! as String,
    ];

    final rows = <RecordV2Row?>[];
    int skipped = 0;
    for (final String id in ids) {
      if (isCurrent?.call() == false) return const [];
      try {
        final RecordV2Row? row = await (db.select(
          db.recordsV2,
        )..where((RecordsV2 r) => r.id.equals(id))).getSingleOrNull();
        final folder = row?.folderPath;
        final inScope =
            row != null &&
            row.deletedAt == null &&
            row.typeKey == type &&
            (kind == null || row.kind == kind) &&
            (unfiledOnly
                ? folder == null
                : normalized == null ||
                      folder == normalized ||
                      (folder?.startsWith('$normalized/') ?? false));
        rows.add(inScope ? row : null);
      } on FormatException catch (error) {
        rows.add(null);
        skipped += 1;
        AppLogger.instance.w(
          '笔记读取失败 id=$id type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }
    if (skipped > 0) {
      AppLogger.instance.w('笔记列表跳过 $skipped 条损坏记录（其余正常显示）', tag: LogTag.db);
    }
    return readGate.filterVisibleSlots(rows);
  }

  /// 聚合文件夹树（当前类型下的所有 folderPath）。
  ///
  /// 纯路径聚合：没有 folders 表，也就没有空文件夹、颜色、独立排序
  /// （契约 §12.6.1 明确裁定）。返回按路径排序的扁平列表，[depth] 供 UI 缩进。
  Future<List<NotesFolderNode>> folderTree({
    required String type,
    String? kind,
  }) async {
    final table = db.recordsV2;
    final count = table.id.count();
    final query = db.selectOnly(table)
      ..addColumns([table.folderPath, count])
      ..where(
        table.deletedAt.isNull() &
            table.typeKey.equals(type) &
            table.folderPath.isNotNull(),
      )
      ..groupBy([table.folderPath]);
    if (kind != null) query.where(table.kind.equals(kind));
    final Set<String> blocked = await readGate.blockedIds();
    if (blocked.isNotEmpty) {
      query.where(table.id.isNotIn(blocked));
    }

    // 只取目录与计数，不解析正文或损坏的时间字段。
    final directCounts = <String, int>{};
    for (final row in await query.get()) {
      final path = row.read(table.folderPath);
      if (path != null && path.isNotEmpty) {
        directCounts[path] = row.read(count)!;
      }
    }

    // 展开成全部前缀节点（含中间层级），**计数向上累加**。
    final Map<String, int> nodeCounts = <String, int>{};
    for (final MapEntry<String, int> entry in directCounts.entries) {
      final List<String> segments = entry.key.split('/');
      for (int i = 1; i <= segments.length; i++) {
        final String prefix = segments.take(i).join('/');
        nodeCounts[prefix] = (nodeCounts[prefix] ?? 0) + entry.value;
      }
    }

    final List<String> paths = nodeCounts.keys.toList()..sort();
    return <NotesFolderNode>[
      for (final String path in paths)
        NotesFolderNode(
          path: path,
          name: path.split('/').last,
          depth: path.split('/').length - 1,
          count: nodeCounts[path]!,
        ),
    ];
  }

  /// 未归档记录数（虚拟节点「未归档」的计数）。
  Future<int> unfiledCount({required String type, String? kind}) async {
    final table = db.recordsV2;
    final count = table.id.count();
    final query = db.selectOnly(table)
      ..addColumns([count])
      ..where(
        table.deletedAt.isNull() &
            table.typeKey.equals(type) &
            table.folderPath.isNull(),
      );
    if (kind != null) query.where(table.kind.equals(kind));
    final Set<String> blocked = await readGate.blockedIds();
    if (blocked.isNotEmpty) {
      query.where(table.id.isNotIn(blocked));
    }
    return (await query.getSingle()).read(count)!;
  }

  /// 幂等预置 `note` 内置记录类型种子（`INSERT OR IGNORE`，不改 `schemaVersion`）。
  Future<bool> ensureBuiltinNoteSeeded({DateTime Function()? clock}) =>
      ensureBuiltinNoteRecordTypeSeeded(db, clock: clock);

  /// 已注册类型（供类型过滤动态生成；首次调用幂等预置内置 `note` 类型种子）。
  Future<List<RecordTypeV2Row>> activeTypes() async {
    await ensureBuiltinNoteSeeded();
    return (db.select(db.recordTypesV2)
          ..where((RecordTypesV2 t) => t.isActive.equals(true))
          ..orderBy(<OrderingTerm Function(RecordTypesV2)>[
            (RecordTypesV2 t) => OrderingTerm.asc(t.sortOrder),
          ]))
        .get();
  }

  /// 该类型的可用 kind（从 `schemaJson` 读取，无则内置四种）。
  Future<List<String>> kindsFor(String type) async {
    final RecordTypeV2Row? row = await (db.select(
      db.recordTypesV2,
    )..where((RecordTypesV2 t) => t.typeKey.equals(type))).getSingleOrNull();
    if (row == null) return kRecordKindAll;
    final List<String> kinds = _kindsFromSchema(row.schemaJson);
    return kinds.isEmpty ? kRecordKindAll : kinds;
  }

  static List<String> _kindsFromSchema(String schemaJson) {
    try {
      final Object? decoded = jsonDecode(schemaJson);
      if (decoded is! Map) return const <String>[];
      final Object? raw = decoded['kinds'];
      if (raw is! List) return const <String>[];
      return <String>[
        for (final Object? item in raw)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ];
    } catch (_) {
      return const <String>[];
    }
  }
}

/// 内置 kind 闭集（契约 §12.6.1：note 的 kind 内置四值）。
const List<String> kRecordKindAll = <String>[
  'memo',
  'diary',
  'review',
  'knowledge',
];

/// 工作台控制器（**riverpod `Notifier` 的等价替换**）。
///
/// 用 `ChangeNotifier` 而不是 riverpod：本工程不引入该依赖
/// （用户裁定 2026-11-03）。语义逐条对齐旧 `NotesFilterNotifier`：
/// `setType` / `setKind` / `setFolder` / `setSearch` / `clearFolder`。
class NotesWorkbenchController extends ChangeNotifier {
  NotesWorkbenchController({required this.repository}) {
    // 同时订阅记录表、记录类型表与域事件总线，200ms 窗口吸收同一事务内的多行写。
    _recordsSubscription = repository.db
        .tableUpdates(
          TableUpdateQuery.onAllTables(<TableInfo<Table, Object?>>[
            repository.db.recordsV2,
            repository.db.recordTypesV2,
          ]),
        )
        .listen((_) => _scheduleDebouncedRefresh());
    _recordTypesEventSubscription = PartnerDomainEventBus.shared
        .on<RecordTypesChangedEvent>()
        .listen((_) => _scheduleDebouncedRefresh());
    _backupRestoredSubscription = PartnerDomainEventBus.shared
        .on<BackupRestoredEvent>()
        .listen((_) => _scheduleDebouncedRefresh());
  }

  final NotesWorkbenchRepository repository;

  StreamSubscription<Set<TableUpdate>>? _recordsSubscription;
  StreamSubscription<RecordTypesChangedEvent>? _recordTypesEventSubscription;
  StreamSubscription<BackupRestoredEvent>? _backupRestoredSubscription;
  Timer? _recordsDebounce;
  bool _disposed = false;
  int _generation = 0;

  void _scheduleDebouncedRefresh() {
    _recordsDebounce?.cancel();
    _recordsDebounce = Timer(const Duration(milliseconds: 200), () {
      if (_disposed) return;
      unawaited(refresh());
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _recordsDebounce?.cancel();
    _recordsSubscription?.cancel();
    _recordTypesEventSubscription?.cancel();
    _backupRestoredSubscription?.cancel();
    super.dispose();
  }

  NotesWorkbenchFilter _filter = const NotesWorkbenchFilter();
  NotesWorkbenchFilter get filter => _filter;

  List<RecordV2Row> _records = const <RecordV2Row>[];
  List<RecordV2Row> get records => _records;

  List<NotesFolderNode> _folderTree = const <NotesFolderNode>[];
  List<NotesFolderNode> get folderTree => _folderTree;

  int _unfiledCount = 0;
  int get unfiledCount => _unfiledCount;

  List<RecordTypeV2Row> _activeTypes = const <RecordTypeV2Row>[];
  List<RecordTypeV2Row> get activeTypes => _activeTypes;

  List<String> _kinds = kRecordKindAll;
  List<String> get kinds => _kinds;

  bool _loading = true;
  bool get loading => _loading;

  /// 下一条未读/未匹配的源数据偏移，而非已显示条数。
  int _offset = 0;

  /// 单页条数（首屏与后续每页同值）。
  static const int kPageSize = 50;

  /// 有未检查的源记录时仍可取下一页。
  bool _hasMore = true;
  bool get hasMore => _hasMore;

  /// 是否有一页正在加载（**单飞闸**：同一时刻只允许一次 `loadMore`）。
  ///
  /// 没有它，快速滑动会并发发起多次 `loadMore`，同一个 offset 被读两遍、
  /// 列表里出现重复行，而 offset 只推进一次。
  bool _loadingMore = false;
  bool get loadingMore => _loadingMore;

  /// 上一次加载的失败类型（`null` = 成功）。
  ///
  /// 有它，页面才能在加载失败时显示可读原因，而不是永久骨架屏。
  String? _loadError;
  String? get loadError => _loadError;
  bool _searchReadFailed = false;
  bool get searchReadFailed => _searchReadFailed;

  /// 换类型时**清空 kind 与文件夹**：kind 只在 note 内有效，
  /// 文件夹命名空间按 type 隔离（契约 §12.6.1）。
  Future<void> setType(String type) async {
    _filter = NotesWorkbenchFilter(type: type);
    await refresh();
  }

  Future<void> setKind(String? kind) async {
    _filter = _filter.copyWith(kind: kind);
    await refresh();
  }

  Future<void> setFolder(String? folderPath, {bool unfiledOnly = false}) async {
    _filter = _filter.copyWith(
      folderPath: folderPath,
      unfiledOnly: unfiledOnly,
    );
    await refresh();
  }

  Future<void> setSearch(String query) async {
    _filter = _filter.copyWith(searchQuery: query);
    await refresh();
  }

  Future<void> clearFolder() async {
    _filter = _filter.copyWith(folderPath: null, unfiledOnly: false);
    await refresh();
  }

  bool _isCurrent(int generation) => !_disposed && generation == _generation;

  Future<LiteralSearchPage<RecordV2Row>?> _readPage(
    NotesWorkbenchFilter filter,
    int offset,
    int generation,
  ) async {
    final needle = filter.searchQuery.trim().toLowerCase();
    bool current() => _isCurrent(generation);
    if (needle.isEmpty) {
      final rows = await repository.records(
        type: filter.type,
        kind: filter.kind,
        folderPath: filter.folderPath,
        unfiledOnly: filter.unfiledOnly,
        limit: kPageSize,
        offset: offset,
      );
      if (!current()) return null;
      return (
        rows: rows,
        nextOffset: offset + rows.length,
        hasMore: rows.length >= kPageSize,
      );
    }
    return readLiteralSearchPage<RecordV2Row>(
      offset: offset,
      pageSize: kPageSize,
      read: (next, limit) => repository._recordSlots(
        type: filter.type,
        kind: filter.kind,
        folderPath: filter.folderPath,
        unfiledOnly: filter.unfiledOnly,
        limit: limit,
        offset: next,
        isCurrent: current,
      ),
      matches: (row) =>
          row.title.toLowerCase().contains(needle) ||
          row.content.toLowerCase().contains(needle),
      keyOf: (row) => row.id,
      isCurrent: current,
      previousKeys: offset == 0 ? const [] : _records.map((row) => row.id),
    );
  }

  /// 重新加载全部派生视图（等价于旧 riverpod 的 provider 失效重算）。
  Future<void> refresh() async {
    if (_disposed) return;
    final generation = ++_generation;
    final f = _filter;
    _loading = true;
    _loadError = null;
    _searchReadFailed = false;
    _offset = 0;
    _hasMore = true;
    _loadingMore = false;
    notifyListeners();
    var firstPageRead = false;
    try {
      if (!_isCurrent(generation)) return;
      final first = await _readPage(f, 0, generation);
      if (first == null || !_isCurrent(generation)) return;
      firstPageRead = true;
      _records = first.rows;
      _offset = first.nextOffset;
      _hasMore = first.hasMore;
      final tree = await repository.folderTree(type: f.type, kind: f.kind);
      if (!_isCurrent(generation)) return;
      final unfiled = await repository.unfiledCount(type: f.type, kind: f.kind);
      if (!_isCurrent(generation)) return;
      final types = await repository.activeTypes();
      if (!_isCurrent(generation)) return;
      final kinds = await repository.kindsFor(f.type);
      if (!_isCurrent(generation)) return;
      _folderTree = tree;
      _unfiledCount = unfiled;
      _activeTypes = types;
      _kinds = kinds;
    } catch (error) {
      if (!_isCurrent(generation)) return;
      _searchReadFailed = f.isSearching && !firstPageRead;
      _loadError = error.runtimeType.toString();
      AppLogger.instance.w(
        '笔记工作台加载失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    } finally {
      if (_isCurrent(generation)) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  /// 上拉只追加一页；换范围或关键词后不能再拼入旧请求。
  Future<void> loadMore() async {
    if (_disposed || _loadingMore || !_hasMore || _loading) return;
    final generation = _generation;
    final f = _filter;
    _loadingMore = true;
    notifyListeners();
    try {
      if (!_isCurrent(generation)) return;
      final page = await _readPage(f, _offset, generation);
      if (page == null || !_isCurrent(generation)) return;
      _records = <RecordV2Row>[..._records, ...page.rows];
      _offset = page.nextOffset;
      _hasMore = page.hasMore;
    } catch (error) {
      if (!_isCurrent(generation)) return;
      AppLogger.instance.w(
        '笔记加载下一页失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    } finally {
      if (_isCurrent(generation)) {
        _loadingMore = false;
        notifyListeners();
      }
    }
  }

  /// 首次进入时初始化。
  Future<void> initialize() => refresh();
}
