import 'dart:async';

import 'package:drift/drift.dart'
    show OrderingTerm, TableUpdate, TableUpdateQuery, Value;

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';

import '../business/file_library_item.dart';
import '../business/records_literal_search_page.dart';
import '../core/events/partner_domain_event_bus.dart';
import '../core/extensions/context_extension.dart';
import '../core/shell/shell_chrome_signal.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../data/db/databases.dart';
import '../core/logging/app_logger.dart';
import '../data/db/record_tables_v2.dart';
import '../data/repositories/file_library_repository.dart';
import '../features/file_library/widgets/file_library_grid_item.dart';
import '../features/file_library/widgets/file_library_search_bar.dart';
import '../services/file_library/file_storage_service.dart';
import '../services/file_library/original_image_cache.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_segmented_control.dart';
import '../core/theme/folio_tokens.dart';
import '../widgets/common/app_skeleton.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/record_grid_scaffold.dart';
import 'file_library_detail_route.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_empty_state.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 资料库列表页（契约 `12` §12.6.3；常驻五件之一）。
///
/// **源码级迁移自 SymNex `features/file_library/pages/file_library_list_page.dart`**
/// （289 行）+ `widgets/file_library_grid_item.dart`（528 行）+
/// `widgets/file_library_search_bar.dart`（126 行）。
///
/// 资料库按可用宽度与字号选择双列或图文单列。搜索、类型过滤和分页
/// 共享同一代查询；变更筛选后不拼回旧结果，翻页不清空已选条目。
class FileLibraryListPage extends StatefulWidget {
  const FileLibraryListPage({
    super.key,
    required this.database,
    this.cache,
    this.storage,
    this.showOwnTopBar = true,
    this.reloadTick = 0,
    this.onAddMaterial,
  });

  final RecordsDatabase database;

  /// 原图磁盘缓存（注入给每个格子）。
  final OriginalImageCache? cache;

  /// 热层文件存储（注入给每个格子）。
  final FileStorageService? storage;

  /// 是否自建顶栏。挂在「记录」页时传 false（顶栏由外面上提）。
  final bool showOwnTopBar;

  /// 外部要求刷新的信号（**每变一次查一次**）。
  ///
  /// 为什么需要它：本页的列表由 `RecordGridScaffold` 用**内部 future** 驱动，
  /// 外部的 `setState` 不会让它重查——实测「添加资料」落库成功、提示也弹了，
  /// 但列表还是空的（用户以为没存进去）。父页面每次入库后把 tick 加一，
  /// 本页在 `didUpdateWidget` 里看到变化就递增自己的 `_reloadCounter`。
  final int reloadTick;

  /// 空态里的主动作：加一份资料。
  ///
  /// 选文件与入库是**页面级**流程（原生选择器 + 去重 + 落库 + 刷新整条链），
  /// 当二级页挂在「记录」页时这条链的持有者是外面（`RecordsPage._addMaterial`）。
  /// 所以本页只接受一个回调，不自己再拼一套——否则两处各写一遍，
  /// 去重与刷新口径会漂移。
  ///
  /// 默认 null = 保持既有独立打开行为（不渲染这个按钮）。
  final VoidCallback? onAddMaterial;

  @override
  State<FileLibraryListPage> createState() => _FileLibraryListPageState();
}

class _FileLibraryListPageState extends State<FileLibraryListPage> {
  final TextEditingController _searchController = TextEditingController();
  bool _searchExpanded = false;
  String _searchKeyword = '';
  bool _searchPending = false;
  String? _fileTypeFilter;
  Timer? _debounce;
  int _reloadCounter = 0;

  StreamSubscription<Set<TableUpdate>>? _librarySubscription;
  StreamSubscription<FileLibraryChangedEvent>? _domainEventSub;
  Timer? _libraryDebounce;

  /// 稳定的 loader 闭包（`RecordGridScaffold` 按闭包身份判断是否重查）。
  Future<List<FileLibraryItem>> Function()? _stableLoader;
  String _loaderKey = '';
  int _generation = 0;

  // 格子接收累计结果整表，不以单独下一页替换既有条目。
  final List<FileLibraryItem> _loaded = <FileLibraryItem>[];
  int _nextOffset = 0;
  bool _hasMore = true;

  /// 累积列表对应的筛选 key：key 不符说明筛选变了，必须整表重置。
  String _loadedKey = '';

  /// 是否有一页正在加载（**单飞闸**：同一时刻只允许一次翻页）。
  bool _loadingMore = false;

  /// 注入缺失时的兜底实例（缓存目录与热层存储都要 `filesDir`，需异步取）。
  ///
  /// **缺失不是错误**：本页被当二级页挂在「记录」页时，宿主持有的服务
  /// 可能还没装配好。兜底实例走 `App` 私有目录下的同名子目录，
  /// 与生产入口同路径口径——两处各建一个实例不会互相看不见文件。
  OriginalImageCache? _fallbackCache;
  FileStorageService? _fallbackStorage;
  bool _fallbackRequested = false;

  OriginalImageCache? get _cache => widget.cache ?? _fallbackCache;
  FileStorageService get _storage =>
      widget.storage ?? (_fallbackStorage ??= FileStorageService());

  void _ensureFallbackCache() {
    if (widget.cache != null || _fallbackRequested) return;
    _fallbackRequested = true;
    unawaited(() async {
      final OriginalImageCache created = await OriginalImageCache.create();
      if (!mounted) return;
      setState(() => _fallbackCache = created);
    }());
  }

  @override
  void initState() {
    super.initState();
    _subscribeToLibraryChanges();
  }

  void _scheduleLibraryReload() {
    _libraryDebounce?.cancel();
    _libraryDebounce = Timer(const Duration(milliseconds: 150), () {
      if (!mounted) return;
      // loader 的 key 含 _reloadCounter，身份一变 RecordGridScaffold 才会重查。
      setState(() => _reloadCounter++);
    });
  }

  /// 别处新增或软删资料后，列表必须自己跟着变；同时订阅数据库表变更与域事件总线。
  void _subscribeToLibraryChanges() {
    _domainEventSub = PartnerDomainEventBus.shared
        .on<FileLibraryChangedEvent>()
        .listen((_) {
          _scheduleLibraryReload();
        });
    _librarySubscription = widget.database
        .tableUpdates(
          TableUpdateQuery.onTable(widget.database.fileLibraryEntriesV2),
        )
        .listen((_) => _scheduleLibraryReload());
  }

  @override
  void didUpdateWidget(covariant FileLibraryListPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 订阅挂在 initState 那一刻的库上：换库（例如测试注入新实例）必须重指向，
    // 否则新库的写入一条都收不到，页面看起来「不刷新」。
    if (!identical(widget.database, oldWidget.database)) {
      _libraryDebounce?.cancel();
      _librarySubscription?.cancel();
      _domainEventSub?.cancel();
      _subscribeToLibraryChanges();
    }
    if (!identical(widget.database, oldWidget.database) ||
        widget.reloadTick != oldWidget.reloadTick) {
      _reloadCounter++;
    }
  }

  @override
  void dispose() {
    _libraryDebounce?.cancel();
    _librarySubscription?.cancel();
    _domainEventSub?.cancel();
    _searchController.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    final keyword = value.trim();
    if (!_searchPending && keyword == _searchKeyword) return;
    requestShellSelectionExit();
    setState(() {
      _searchPending = true;
      _generation++;
    });
    _debounce = Timer(const Duration(milliseconds: 300), () {
      setState(() {
        _searchPending = false;
        _searchKeyword = keyword;
        _reloadCounter++;
      });
    });
  }

  void _clearKeyword({bool collapse = false}) {
    _debounce?.cancel();
    final changed = _searchPending || _searchKeyword.isNotEmpty;
    if (changed) requestShellSelectionExit();
    if (!changed && !collapse) return;
    setState(() {
      if (collapse) _searchExpanded = false;
      _searchController.clear();
      _searchPending = false;
      _searchKeyword = '';
      if (changed) _reloadCounter++;
    });
  }

  /// 原排序下的已筛选数据槽；坏行保留 null 位置，只在展示/匹配时跳过。
  Future<List<FileLibraryItem?>> _fileSlots(
    RecordsDatabase database, {
    required String? type,
    required int limit,
    required int offset,
    required bool Function() isCurrent,
  }) async {
    final query = FileLibraryRepository(database).visibleEntries();
    if (type != null) query.where((t) => t.fileType.equals(type));
    query
      ..orderBy([
        (t) => OrderingTerm.desc(t.updatedAt),
        (t) => OrderingTerm.asc(t.id),
      ])
      ..limit(limit, offset: offset);
    try {
      return (await query.get()).map(FileLibraryItem.fromRow).toList();
    } on FormatException {
      if (!isCurrent()) return const [];
      return _loadFilesTolerantly(
        database,
        type: type,
        limit: limit,
        offset: offset,
        isCurrent: isCurrent,
      );
    }
  }

  /// 原筛选与原排序的逐条容错分支；与 typed query 的槽数必须一致。
  Future<List<FileLibraryItem?>> _loadFilesTolerantly(
    RecordsDatabase database, {
    required String? type,
    required int limit,
    required int offset,
    required bool Function() isCurrent,
  }) async {
    final repository = FileLibraryRepository(database);
    // 仓储先只取可见来源的 id：不触发 drift 对整行的类型转换，坏行不会在这一步
    // 炸掉整个查询。
    final List<String> ids = await repository.visibleIds(
      fileType: type,
      limit: limit,
      offset: offset,
    );

    final items = <FileLibraryItem?>[];
    int skipped = 0;
    for (final String id in ids) {
      if (!isCurrent()) return const [];
      try {
        final FileLibraryEntryV2Row? row =
            await (database.select(database.fileLibraryEntriesV2)
                  ..where((FileLibraryEntriesV2 t) => t.id.equals(id)))
                .getSingleOrNull();
        items.add(
          row != null &&
                  FileLibraryRepository.isVisible(row) &&
                  (type == null || row.fileType == type)
              ? FileLibraryItem.fromRow(row)
              : null,
        );
      } on FormatException catch (error) {
        items.add(null);
        // 只记类型与 id：坏行的正文不进日志（`09` 证据纪律）。
        // 类型名先取到局部变量：文案面不再拼接异常对象字段（W1-4 门禁）。
        final Type failureType = error.runtimeType;
        skipped += 1;
        AppLogger.instance.w(
          '资料库条目读取失败 id=$id type=$failureType',
          tag: LogTag.db,
        );
      }
    }
    if (skipped > 0) {
      AppLogger.instance.w('资料库本轮跳过 $skipped 条损坏记录（其余正常显示）', tag: LogTag.db);
    }
    return items;
  }

  /// 计算筛选 key：只有过滤条件变化才重置累积列表。
  String _computeLoaderKey() =>
      '${_fileTypeFilter ?? ''}|$_searchKeyword|$_reloadCounter';

  bool _isCurrent(int generation, String key) =>
      mounted &&
      !_searchPending &&
      generation == _generation &&
      key == _computeLoaderKey();

  Future<LiteralSearchPage<FileLibraryItem>?> _readPage(
    int offset,
    int generation,
    String key,
  ) async {
    final database = widget.database;
    final type = _fileTypeFilter;
    final needle = _searchKeyword.toLowerCase();
    bool current() => _isCurrent(generation, key);
    Future<List<FileLibraryItem?>> read(int next, int limit) => _fileSlots(
      database,
      type: type,
      limit: limit,
      offset: next,
      isCurrent: current,
    );
    if (needle.isNotEmpty) {
      return readLiteralSearchPage<FileLibraryItem>(
        offset: offset,
        pageSize: _kPageSize,
        read: read,
        matches: (f) =>
            f.originalFileName.toLowerCase().contains(needle) ||
            f.title.toLowerCase().contains(needle) ||
            f.extractedText.toLowerCase().contains(needle) ||
            f.summary.toLowerCase().contains(needle),
        keyOf: (f) => f.id,
        isCurrent: current,
        previousKeys: offset == 0 ? const [] : _loaded.map((f) => f.id),
      );
    }
    final slots = await read(offset, _kPageSize);
    if (!current()) return null;
    return (
      rows: slots.whereType<FileLibraryItem>().toList(),
      nextOffset: offset + slots.length,
      hasMore: slots.length >= _kPageSize,
    );
  }

  Future<List<FileLibraryItem>> _loadFirstPage() async {
    final generation = ++_generation;
    final key = _computeLoaderKey();
    _loadingMore = false;
    if (_searchPending) return const [];
    final page = await _readPage(0, generation, key);
    if (page == null || !_isCurrent(generation, key)) return const [];
    _loaded
      ..clear()
      ..addAll(page.rows);
    _nextOffset = page.nextOffset;
    _hasMore = page.hasMore;
    _loadedKey = key;
    return List<FileLibraryItem>.unmodifiable(_loaded);
  }

  /// 续页已读完，网格在本帧直接使用追加后的长度计算滚动范围。
  /// 每次追加仍需更换加载闭包，通知 RecordGridScaffold 更新。
  Future<List<FileLibraryItem>> _emitLoaded() =>
      SynchronousFuture(List<FileLibraryItem>.unmodifiable(_loaded));

  /// 上拉加载下一页（**单飞**：在飞时直接返回）。
  Future<void> _loadMore() async {
    if (_searchPending || _loadingMore || !_hasMore) return;
    final generation = _generation;
    final key = _computeLoaderKey();
    if (_loadedKey != key) return;
    _loadingMore = true;
    try {
      final page = await _readPage(_nextOffset, generation, key);
      if (page == null || !_isCurrent(generation, key)) return;
      _nextOffset = page.nextOffset;
      _loaded.addAll(page.rows);
      _hasMore = page.hasMore;
      setState(() {
        _stableLoader = () => _emitLoaded();
        _loaderKey = key;
      });
    } catch (error) {
      if (!_isCurrent(generation, key)) return;
      AppLogger.instance.w(
        '资料库加载下一页失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
    } finally {
      if (_isCurrent(generation, key)) _loadingMore = false;
    }
  }

  Future<List<FileLibraryItem>> Function() _getLoader() {
    final String key = _computeLoaderKey();
    if (key != _loaderKey) {
      _loaderKey = key;
      // 筛选变了：重置累积列表，从第一页重来。
      // **每次都要新建闭包**：实例方法 tear-off 在 VM 上按「接收者+方法」
      // 缓存，直接写 `_stableLoader = _loadFirstPage` 会与首屏那个闭包同一
      // 身份，`RecordGridScaffold.didUpdateWidget` 认不出变化就不重查——
      // 现象是切了类型筛选，旧类型的条目还留在格子里（实测过）。
      _stableLoader = () => _loadFirstPage();
    }
    _stableLoader ??= () => _loadFirstPage();
    return _stableLoader!;
  }

  @override
  Widget build(BuildContext context) {
    final bool isFilterActive = _fileTypeFilter != null;
    final Widget grid = LayoutBuilder(
      builder: (context, box) => RecordGridScaffold<FileLibraryItem, String>(
        futureLoader: _getLoader(),
        appending: !_searchPending && _loadedKey == _computeLoaderKey(),
        itemBuilder: (BuildContext ctx, FileLibraryItem file) {
          final OriginalImageCache? cache = _cache;
          if (cache == null) {
            // 缓存还没建好（首帧）：先画占位，建好后 setState 重建格子。
            _ensureFallbackCache();
            return const AppSkeleton(height: FolioTokens.thumbSkeleton);
          }
          return FileLibraryGridItem(
            data: file,
            cache: cache,
            storage: _storage,
          );
        },
        onTap: (FileLibraryItem file) =>
            openFileLibraryDetail(context, item: file, storage: _storage),
        idSelector: (FileLibraryItem file) => file.id,
        crossAxisCount: FolioTokens.libraryColumns(context, box.maxWidth),
        mainAxisSpacing: FolioTokens.gutter,
        crossAxisSpacing: FolioTokens.gutter,
        selectionKey: 'file_library_list',
        moduleKey: 'file_library',
        onBatchDelete: _batchDelete,
        showOwnTopBar: false,

        emptyState: _emptyState(
          isFilterActive: isFilterActive,
          isSearchActive: _searchKeyword.isNotEmpty,
        ),
      ),
    );

    // **上拉加载的接线点**：`MasonryGridView` 在 `RecordGridScaffold` 内部，
    // 本页拿不到它的 `ScrollController`，也不该为了翻页去改那个公共组件。
    // 用 `NotificationListener` 在页面侧监听冒泡上来的滚动通知即可——
    // 滚到底前 200 像素就提前取下一页，避免用户看到等待。
    final Widget scrollableGrid = NotificationListener<ScrollNotification>(
      onNotification: (ScrollNotification notification) {
        final ScrollMetrics metrics = notification.metrics;
        if (notification.depth == 0 &&
            metrics.axis == Axis.vertical &&
            metrics.extentAfter <= _kLoadMoreThreshold) {
          // 不 await：`_loadMore` 自带单飞闸，连发多次也只会有一次真正在飞。
          unawaited(_loadMore());
        }
        return false;
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Keep the grid/selection owner mounted while hiding old snapshots.
          Visibility(
            visible: !_searchPending,
            maintainState: true,
            child: grid,
          ),
          if (_searchPending) const AppLoadingState(),
        ],
      ),
    );

    if (!widget.showOwnTopBar) {
      return Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.sm,
              AppSpacing.lg,
              AppSpacing.xs,
            ),
            child: FileLibrarySearchBar(
              key: const ValueKey<String>('file_library.embeddedSearch'),
              controller: _searchController,
              hint: '搜索文件名、标题或摘要',
              onChanged: _onSearchChanged,
              onCleared: () => _clearKeyword(),
            ),
          ),
          _buildEmbeddedFilterStrip(),
          Expanded(child: scrollableGrid),
        ],
      );
    }
    // 自建顶栏：`AppTopBar` + 网格（契约 08 §8.17.3）。
    return Column(
      children: <Widget>[
        _buildNormalTopBar(isFilterActive),
        Expanded(child: scrollableGrid),
      ],
    );
  }

  static String _typeLabel(String type, {bool compact = false}) =>
      switch (type) {
        'pdf' => compact ? 'PDF' : 'PDF 文档',
        'image' => '图片',
        'html' => compact ? '网页' : '网页视图',
        'other' => compact ? '其他' : '其他文件',
        _ => type,
      };

  void _selectFilter(String? type) {
    if (_fileTypeFilter == type) return;
    requestShellSelectionExit();
    setState(() {
      _fileTypeFilter = type;
      _reloadCounter++;
    });
  }

  Widget _buildEmbeddedFilterStrip() => AppSegmentedControl<String?>(
    placement: SegmentedPlacement.groupToolbar,
    segments: [
      for (final type in const [null, 'pdf', 'image', 'html', 'other'])
        SegmentItem<String?>(
          labelKey: ValueKey<String>('file_library_filter_${type ?? 'all'}'),
          value: type,
          label: type == null ? '全部' : _typeLabel(type, compact: true),
        ),
    ],
    selected: {_fileTypeFilter},
    onSelectionChanged: (values) => _selectFilter(values.single),
  );

  /// 批量删除（**真删除，不是占位提示**）。
  ///
  /// 泛型化 `RecordGridScaffold.idSelector` 之后，id 就是资料库的 `String` 主键，
  /// 于是这里可以直接按 id 逐条删除。删除走**软删**（`deletedAt` 置位）：
  /// 契约 `12` §12.6.3 的「冷热存储」与回收语义要求原件不物理消失。
  Future<void> _batchDelete(List<String> ids) async {
    if (ids.isEmpty) return;
    try {
      for (final String id in ids) {
        await (widget.database.update(
          widget.database.fileLibraryEntriesV2,
        )..where((FileLibraryEntriesV2 t) => t.id.equals(id))).write(
          FileLibraryEntriesV2Companion(
            deletedAt: Value<DateTime?>(DateTime.now()),
            updatedAt: Value<DateTime>(DateTime.now()),
          ),
        );
      }
      // 刷新列表（`RecordGridScaffold` 的 `_reload` 由它自己的删除流程触发，
      // 但我们的写入绕过了它，所以这里主动加一次 reload 计数）。
      if (!mounted) return;
      setState(() => _reloadCounter++);
      AppToast.show(context, message: '已删除 ${ids.length} 项');
    } catch (error) {
      if (!mounted) return;
      // 用户只看到可执行的结论；异常类型进日志，不拼进提示文案（W1-4 门禁）。
      AppLogger.instance.w(
        '资料库条目删除失败 type=${error.runtimeType}',
        tag: LogTag.db,
      );
      AppToast.show(context, message: '删除失败（详情见日志）', type: ToastType.error);
    }
  }

  /// 空态三态：库本身空 / 类型筛选生效 / 搜索关键词生效。
  ///
  /// 修前只有「类型筛选是否生效」一个分支：筛选或搜索把结果筛空时，说明仍写
  /// 「保存的文件会出现在这里」，主动作也只有「添加文件/图片」——文案与现状
  /// 矛盾，且用户没有一键回到全量的退路。
  Widget _emptyState({
    required bool isFilterActive,
    required bool isSearchActive,
  }) {
    final bool narrowed = isFilterActive || isSearchActive;
    final String title = isFilterActive && isSearchActive
        ? '这个类型下没有匹配的文件'
        : isFilterActive
        ? '这个类型下还没有文件'
        : isSearchActive
        ? '没有找到匹配的文件'
        : '资料库还是空的';
    return AppEmptyState(
      icon: narrowed ? AppIcons.filterClear : AppIcons.folderOpen,
      title: title,
      description: narrowed ? '换个条件，或直接看全部文件' : '保存的文件会出现在这里',
      // 主动作只在有宿主提供入库流程时出现：独立打开本页时
      // （`onAddMaterial == null`）加个点了没反应的按钮比没有更糟。
      primaryActionLabel: narrowed ? '看全部文件' : '添加文件/图片',
      primaryActionIcon: narrowed ? null : AppIcons.add,
      primaryActionKey: narrowed
          ? const ValueKey<String>('library.emptyShowAll')
          : const ValueKey<String>('library.emptyAddMaterial'),
      onPrimaryAction: narrowed ? _resetNarrowing : widget.onAddMaterial,
      secondaryActionLabel: narrowed ? '添加文件/图片' : null,
      onSecondaryAction: narrowed ? widget.onAddMaterial : null,
    );
  }

  /// 空态里的「看全部文件」：一次清掉类型筛选与搜索关键词。
  void _resetNarrowing() {
    _debounce?.cancel();
    setState(() {
      _fileTypeFilter = null;
      _searchController.clear();
      _searchPending = false;
      _searchKeyword = '';
      _reloadCounter++;
    });
  }

  /// 顶栏（契约 08 §8.17.3）：中为标题/搜索框，右侧**唯一**一个「更多」。
  Widget _buildNormalTopBar(bool isFilterActive) => AppTopBar(
    leading: (Navigator.maybeOf(context)?.canPop() ?? false)
        ? AppTopBarButton.back(context, liftSurface: true)
        : null,
    liftMenuSurface: true,
    title: '资料库',
    titleWidget: _searchExpanded
        ? SizedBox(
            height: PartnerTheme.sizeTouchTarget,
            child: FileLibrarySearchBar(
              controller: _searchController,
              onChanged: _onSearchChanged,
            ),
          )
        : null,
    menuItems: <AppOverflowMenuItem>[
      if (_searchExpanded)
        AppOverflowMenuItem(
          icon: AppIcons.arrowLeft,
          label: '收起搜索',
          onTap: () => _clearKeyword(collapse: true),
        )
      else
        AppOverflowMenuItem(
          icon: AppIcons.search,
          label: '搜索',
          onTap: () => setState(() => _searchExpanded = true),
        ),
      AppOverflowMenuItem(
        icon: AppIcons.filter,
        label: isFilterActive ? '类型筛选（已生效）' : '类型筛选',
        onTap: _showTypeFilter,
      ),
      AppOverflowMenuItem(
        icon: AppIcons.refresh,
        label: '刷新',
        onTap: () => setState(() => _reloadCounter++),
      ),
    ],
  );

  /// 类型过滤（**只保留这一个自足的维度**）。
  Future<void> _showTypeFilter() async {
    // **中央弹窗**（`07` §7.17 第 3 条）：原底部抽屉改中央弹窗，
    // 不占屏幕下缘、不遮底部导航栏。
    final String? picked = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '按类型筛选',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final String t in <String>['pdf', 'image', 'html', 'other'])
            _FilterOptionRow(
              label: _typeLabel(t),
              selected: _fileTypeFilter == t,
              onTap: () => Navigator.of(context).pop(t),
            ),
          _FilterOptionRow(
            leading: const Icon(AppIcons.layers, size: AppIconSize.sm),
            label: '全部',
            selected: _fileTypeFilter == null,
            onTap: () => Navigator.of(context).pop(''),
          ),
        ],
      ),
    );
    if (!mounted || picked == null) return;
    _selectFilter(picked.isEmpty ? null : picked);
  }
}

class _FilterOptionRow extends StatelessWidget {
  const _FilterOptionRow({
    this.leading,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Widget? leading;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppTapTarget(
      onTap: onTap,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: DecoratedBox(
        decoration: smoothDecoration(
          color: selected ? tokens.primaryTint1 : Colors.transparent,
          radius: context.shape.listItemRadius,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.md,
          ),
          child: Row(
            children: <Widget>[
              if (leading != null) ...<Widget>[
                leading!,
                const SizedBox(width: AppSpacing.sm),
              ],
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? tokens.primaryText : tokens.textPrimary,
                  ),
                ),
              ),
              if (selected)
                Icon(
                  AppIcons.check,
                  size: AppIconSize.sm,
                  color: tokens.primaryText,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 每页条数：首屏与上拉加载共用同一口径。
const int _kPageSize = 50;

/// 距列表底部多少像素时提前触发上拉加载。
const double _kLoadMoreThreshold = 200;
