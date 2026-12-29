/// 她的记忆浏览器：伙伴档案页「她的记忆」段的内嵌视图。
///
/// 只读记忆目录，不写任何人格层内容：先拿元信息按写入时间倒序，再**只对
/// 当前页**解析 front-matter；「全部」视图把六类元信息汇总后统一倒序再解析。
/// 详情是半页弹窗，展示完整正文、状态、更新时间与 `sources` 溯源；「移入回收站」
/// 二次确认后走 `MemoryStore.deleteObject`（进回收站，不直接删文件），
/// 不新增任何写接口。
///
/// 外层档案页已有滚动容器，所以本组件自己内部滚动：样式为
/// Column[筛选条, 搜索框, Expanded(ListView)]。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/accessibility/motion_helper.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/partner_theme.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import '../core/utils/task_date_utils.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_pill.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import 'memory_display.dart';
import 'runtime/app_runtime_container.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'partner_memory_browser_detail.dart';
part 'partner_memory_browser_meta.dart';
/// 六类记忆的可筛可搜可溯源浏览器。
///
/// 由档案页「她的记忆」段内嵌使用。
class PartnerMemoryBrowser extends StatefulWidget {
  const PartnerMemoryBrowser({super.key, this.store, this.personaKey});

  /// 记忆库；为空时回落 [AppRuntimeContainer] 的伙伴数据层。
  final MemoryStore? store;

  /// 人格键；为空时回落当前活跃伙伴。
  final String? personaKey;

  @override
  State<PartnerMemoryBrowser> createState() => _PartnerMemoryBrowserState();
}

class _PartnerMemoryBrowserState extends State<PartnerMemoryBrowser> {
  /// 六类记忆，顺序即胶囊顺序。
  static const List<MemoryArea> _areas = <MemoryArea>[
    MemoryArea.workContext,
    MemoryArea.environmentFacts,
    MemoryArea.episodes,
    MemoryArea.impressions,
    MemoryArea.beliefs,
    MemoryArea.actionExperience,
  ];

  /// 每页条数。
  static const int _pageSize = 50;

  /// 列表底部剩余多少像素时提前加载下一页。
  static const double _loadMoreExtentAfter = 400;

  /// 搜索防抖。
  static const Duration _searchDebounce = Duration(milliseconds: 250);

  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();

  Timer? _debounceTimer;

  MemoryStore? _store;
  String? _personaKey;

  /// 当前筛选；null 表示「全部」。
  MemoryArea? _area;

  String _query = '';
  bool _resolved = false;
  bool _loading = true;
  bool _failed = false;
  bool _loadingMore = false;
  bool _searchingAll = false;

  List<_MemoryMeta> _metas = const <_MemoryMeta>[];
  final List<_MemoryEntry> _entries = <_MemoryEntry>[];
  int _parsedCount = 0;

  /// 本页读不出来（文件被移走、front-matter 坏掉）的条数。
  ///
  /// 这些条目**不伪造、不占位**：直接不进行表，但要在列表上方说一句「另有 N 条
  /// 读不出来」。否则用户只会看到「少了几条」而不知道是盘上的问题（I8）。
  int _skippedCount = 0;

  /// 每次重载自增：晚到的旧结果按它丢弃，避免切人格后旧条目窜回列表。
  int _generation = 0;

  /// 本组件自己弹出、还没关掉的浮层路由（详情半页、删除确认）。
  ///
  /// 换人时按这份清单精确移除，不按栈批量 pop：用户在详情之上自己开的页
  /// 不该因为换了伙伴被一起弹掉，被 PopScope 挡住的页也不会卡住收尾。
  final Set<Route<dynamic>> _ownedRoutes = <Route<dynamic>>{};

  /// 这些浮层挂在哪个导航器上（首次登记时记下，之后一致）。
  NavigatorState? _ownedNavigator;

  /// 来源代际：换人 / 换库时自增，用来判定「这次操作还属不属于眼前这个人」。
  int _sourceEpoch = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    activeCompanionNotifier.addListener(_onActiveCompanionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_reload());
    });
  }

  @override
  void didUpdateWidget(PartnerMemoryBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 调用方点名的人格换了（档案页切人、同一位置复用本组件）：必须当场换绑。
    // 只靠 initState 读一次会让新人格沿用旧人格的列表与筛选。
    if (oldWidget.personaKey != widget.personaKey ||
        !identical(oldWidget.store, widget.store)) {
      _rebindToWidget();
    }
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_onActiveCompanionChanged);
    _debounceTimer?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    // 组件被卸载时不能只清句柄：用户还看得见的浮层得真的关掉，
    // 否则它们会留在新的页面上，点确认就是对下一位执行。
    _closeOwnedRoutes();
    _ownedNavigator = null;
    _searchController.dispose();
    super.dispose();
  }

  // ============================================================
  // 目标解析
  // ============================================================

  void _resolveTargets() {
    final PartnerDataLayer? layer = AppRuntimeContainer
        .instance
        .partnerDataLayer;
    final MemoryStore? store = widget.store ?? layer?.memoryStore;
    _store = store;
    final String? pinned = widget.personaKey;
    if (pinned != null && pinned.isNotEmpty) {
      _personaKey = pinned;
      return;
    }
    final Iterable<String> available = store != null
        ? store.jail.allowedPersonaKeys
        : (layer?.personaKeys ?? const <String>{});
    _personaKey = available.isEmpty
        ? null
        : CompanionProfileStore.resolveActiveKey(available);
  }

  // ============================================================
  // 数据装载
  // ============================================================

  Future<void> _reload() async {
    final int generation = ++_generation;
    _resolveTargets();
    if (!mounted) return;
    setState(() {
      _resolved = true;
      _loading = true;
      _failed = false;
      _loadingMore = false;
      _searchingAll = false;
      _metas = const <_MemoryMeta>[];
      _entries.clear();
      _parsedCount = 0;
      _skippedCount = 0;
    });

    final MemoryStore? store = _store;
    final String? personaKey = _personaKey;
    if (store == null || personaKey == null) {
      if (!mounted) return;
      setState(() => _loading = false);
      return;
    }

    final MemoryArea? area = _area;
    final List<_MemoryMeta> collected = <_MemoryMeta>[];
    try {
      final List<MemoryArea> areas = area == null
          ? _areas
          : <MemoryArea>[area];
      for (final MemoryArea one in areas) {
        final List<({String relativePath, int mtimeMs})> rows =
            await store.listAreaMeta(personaKey, one);
        for (final ({String relativePath, int mtimeMs}) row in rows) {
          collected.add(
            _MemoryMeta(
              area: one,
              relativePath: row.relativePath,
              mtimeMs: row.mtimeMs,
            ),
          );
        }
      }
    } catch (_) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
      return;
    }
    if (!mounted || generation != _generation) return;

    // 元信息自带路径序，浏览器要的是「新的在前」，这里统一倒序。
    collected.sort(
      (_MemoryMeta a, _MemoryMeta b) => b.mtimeMs.compareTo(a.mtimeMs),
    );
    setState(() => _metas = collected);
    await _loadNextPage(generation);
  }

  Future<void> _loadNextPage([int? expectedGeneration]) async {
    final int generation = expectedGeneration ?? _generation;
    if (_loadingMore) return;
    if (_parsedCount >= _metas.length) {
      if (mounted && _loading) setState(() => _loading = false);
      return;
    }
    final MemoryStore? store = _store;
    final String? personaKey = _personaKey;
    if (store == null || personaKey == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }

    _loadingMore = true;
    final int start = _parsedCount;
    final int end = _metas.length - start > _pageSize
        ? start + _pageSize
        : _metas.length;
    final List<_MemoryEntry> parsed = <_MemoryEntry>[];
    int skipped = 0;
    bool failed = false;
    try {
      for (int i = start; i < end; i++) {
        final _MemoryMeta meta = _metas[i];
        final String? raw = await store.readRaw(personaKey, meta.relativePath);
        if (raw == null) {
          skipped++;
          continue;
        }
        final MemoryDocument? document = MemoryDocument.tryParse(raw);
        if (document == null) {
          skipped++;
          continue;
        }
        parsed.add(_MemoryEntry(meta: meta, document: document));
      }
    } catch (_) {
      failed = true;
    }
    if (!mounted || generation != _generation) {
      // 代际已过期时不要复位 _loadingMore：这个标志现在归新人格的请求所有，
      // 在这里清掉会让新人格的并发保护失效。
      return;
    }
    setState(() {
      _entries.addAll(parsed);
      _skippedCount += skipped;
      _parsedCount = end;
      _loading = false;
      _loadingMore = false;
      if (failed && _entries.isEmpty) _failed = true;
    });
  }

  // ============================================================
  // 交互
  // ============================================================

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.extentAfter < _loadMoreExtentAfter) {
      unawaited(_loadNextPage());
    }
  }

  void _onQueryChanged(String value) {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_searchDebounce, () {
      if (!mounted) return;
      setState(() => _query = value);
      if (value.trim().isNotEmpty && _parsedCount < _metas.length) {
        unawaited(_ensureAllLoadedForSearch(_generation));
      }
    });
  }

  /// 搜索关键词非空时将剩余未分页解析的记忆全部装载进内存索引，突破首屏 50 条限制。
  Future<void> _ensureAllLoadedForSearch(int generation) async {
    if (_searchingAll || _parsedCount >= _metas.length) return;
    if (mounted) setState(() => _searchingAll = true);
    try {
      while (mounted &&
          generation == _generation &&
          _query.trim().isNotEmpty &&
          _parsedCount < _metas.length) {
        if (_loadingMore) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
          continue;
        }
        await _loadNextPage(generation);
        // 让出帧片，确保长记忆库全文检索期间输入与滚动保持流畅。
        await Future<void>.delayed(Duration.zero);
      }
    } finally {
      if (mounted && generation == _generation && _searchingAll) {
        setState(() => _searchingAll = false);
      }
    }
  }

  void _onActiveCompanionChanged() {
    if (!mounted) return;
    // 外部把人格钉死时不跟随全局切换。
    if (widget.personaKey != null) return;
    _closeOwnedRoutes();
    _sourceEpoch++;
    _resetViewState();
    unawaited(_reload());
  }

  /// 登记本组件弹出的浮层路由。
  void _trackOwnedRoute(Route<dynamic>? route) {
    if (route == null) return;
    _ownedRoutes.add(route);
  }

  /// 浮层正常关掉时注销自己那一层。
  void _untrackOwnedRoute(Route<dynamic>? route) {
    if (route == null) return;
    _ownedRoutes.remove(route);
  }

  /// 收起本组件弹出、仍然活着的浮层（详情与其上的删除确认）。
  ///
  /// 逐个 `removeRoute` 而不是 `popUntil`：后者会把用户自己开在详情之上的
  /// 任意页一起弹掉，遇到带 `PopScope` 的页还会卡住。只动自己登记过的路由，
  /// 别人的页一概不碰。
  void _closeOwnedRoutes() {
    final NavigatorState? navigator = _ownedNavigator;
    final List<Route<dynamic>> routes = _ownedRoutes.toList(growable: false);
    _ownedRoutes.clear();
    if (navigator == null || routes.isEmpty) return;
    // 换人可能发生在构建期，直接动导航器会撞「构建中改路由」，推到帧后。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!navigator.mounted) return;
      for (final Route<dynamic> route in routes) {
        if (!route.isActive) continue;
        navigator.removeRoute(route);
      }
    });
  }

  /// 换人时把筛选、搜索词与未落地的解析结果一并清掉。
  ///
  /// 只换 key 不清状态的话，新人格会顶着旧人格的筛选与搜索词打开，
  /// 看起来像「换过去了但内容没变」。
  void _resetViewState({bool clearSearchField = true}) {
    _area = null;
    _query = '';
    if (clearSearchField) _searchController.clear();
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }

  /// 调用方点名的人格或存储换了：当场清空并整段重读。
  ///
  /// 这里在 didUpdateWidget 里执行，紧接着就是本帧的 build，所以直接改字段
  /// 而不 setState（此时再标脏是多余的）。同时先自增 [_generation]：上一位
  /// 的请求即使下一秒才回来，也会在代际检查处被丢弃，不会写进新人格的列表。
  void _rebindToWidget() {
    // 上一位的详情半页还开着：收掉它和压在上面的确认框，别让正文挂在新名字下面。
    _closeOwnedRoutes();
    _sourceEpoch++;
    // 此刻正在构建中，清输入框会同步触发它的监听者，故延到本帧之后再清。
    _resetViewState(clearSearchField: false);
    _generation++;
    _metas = const <_MemoryMeta>[];
    _entries.clear();
    _parsedCount = 0;
    _skippedCount = 0;
    _resolved = false;
    _loading = true;
    _failed = false;
    _loadingMore = false;
    _searchingAll = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _searchController.clear();
      unawaited(_reload());
    });
  }

  void _selectArea(MemoryArea? area) {
    if (_area == area) return;
    _area = area;
    unawaited(_reload());
  }

  // 分段下的短屏错误、空态和重试按钮可以完整滚读。
  Widget _notice(Widget child) => Center(
    child: SingleChildScrollView(primary: false, child: child),
  );

  @override
  Widget build(BuildContext context) {
    if (!_resolved) return _notice(const AppLoadingState());
    if (_store == null || _personaKey == null) {
      return _notice(const AppErrorState(
        title: '读不到记忆目录',
        description: '等伙伴档案打开后再来看。',
      ));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _filterBar(context),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.xs,
            AppSpacing.pageMargin,
            AppSpacing.sm,
          ),
          child: AppInput(
            key: AutomationKeys.partnerMemorySearch,
            hint: '搜记忆内容',
            controller: _searchController,
            prefixIcon: AppIcons.search,
            isDense: true,
            onChanged: _onQueryChanged,
          ),
        ),
        Expanded(child: _body(context)),
      ],
    );
  }

  Widget _filterBar(BuildContext context) {
    final List<MemoryArea?> choices = <MemoryArea?>[null, ..._areas];
    return SingleChildScrollView(
      key: AutomationKeys.partnerMemoryFilterTabs,
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Row(
        spacing: AppSpacing.xs,
        children: <Widget>[
          for (final MemoryArea? area in choices)
            AppPill(
              label: _pillLabel(area),
              tone: _area == area
                  ? AppPillTone.filterActive
                  : AppPillTone.filterIdle,
              onTap: () => _selectArea(area),
            ),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loading) return _notice(const AppLoadingState());
    if (_failed) {
      return _notice(AppErrorState(
        title: '读不到记忆',
        description: '稍后再试一次。',
        onRetry: () => unawaited(_reload()),
      ));
    }
    final List<_MemoryEntry> visible = _visibleEntries();
    if (visible.isEmpty) {
      if (_query.trim().isNotEmpty) {
        if (_searchingAll) return _notice(const AppLoadingState());
        return _notice(const AppEmptyState(
          compact: true,
          title: '没搜到相关记忆',
          description: '换个说法再试试。',
        ));
      }
      final broken = _skippedCount > 0;
      return _notice(AppEmptyState(
        compact: true,
        title: broken ? '这 $_skippedCount 条读不出来' : '这一类还没有记忆',
        description: broken
            ? '文件在，但内容不是${PartnerCopy.pronoun}记忆的样子。'
            : '聊到的时候${PartnerCopy.pronoun}会记下来。',
      ));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_skippedCount > 0) _skippedNotice(context),
        Expanded(
          child: ListView.separated(
            key: AutomationKeys.partnerMemoryList,
            controller: _scrollController,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.xs,
              AppSpacing.pageMargin,
              AppSpacing.xl,
            ),
            itemCount: visible.length,
            separatorBuilder: (BuildContext context, int index) =>
                const SizedBox(height: AppSpacing.sm),
            itemBuilder: (BuildContext context, int index) =>
                _row(context, visible[index]),
          ),
        ),
      ],
    );
  }

  /// 「另有 N 条读不出来」的固定提示（I8：缺文件与坏 front-matter 如实显示）。
  ///
  /// 不显示相对路径与解析异常：用户认不出路径，异常原文还会把内部格式漏出去。
  Widget _skippedNotice(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        0,
      ),
      child: Text(
        '另有 $_skippedCount 条读不出来（文件被移走或内容不完整）',
        key: AutomationKeys.partnerMemorySkippedNotice,
        style: TextStyle(
          fontSize: PartnerTypography.uiSmall,
          color: tokens.textTertiary,
        ),
      ),
    );
  }

  List<_MemoryEntry> _visibleEntries() {
    final String query = _query.trim().toLowerCase();
    if (query.isEmpty) return List<_MemoryEntry>.unmodifiable(_entries);
    return _entries
        .where((_MemoryEntry entry) => entry.matches(query))
        .toList(growable: false);
  }

  Widget _row(BuildContext context, _MemoryEntry entry) {
    final PartnerTokenColors tokens = context.tokenColors;
    final MemoryDocument document = entry.document;
    final String statusWire = document.status?.wire ?? '';
    return AppCard(
      key: ValueKey<String>(
        '${AutomationKeys.partnerMemoryRowPrefix}${entry.objectId}',
      ),
      inset: AppCardInset.compact,
      // 显式接收者：扩展方法不会在类体内被当作自身成员解析。
      onTap: () => unawaited(_openDetail(context, entry)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              AppInfoPill(
                label: memoryTypeWord(document.type?.wire ?? ''),
                tone: AppInfoPillTone.primary,
                compact: true,
              ),
              const SizedBox(width: AppSpacing.xs),
              AppInfoPill(
                label: memoryStatusWord(statusWire),
                tone: _statusPillTone(statusWire),
                compact: true,
              ),
              const Spacer(),
              Text(
                _formatTime(entry.mtimeMs),
                style: PartnerTypography.monoNum(
                  tokens.textTertiary,
                  size: PartnerTypography.label,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            entry.preview,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: PartnerTypography.uiBase,
              color: tokens.textPrimary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
      ),
    );
  }

  static AppInfoPillTone _statusPillTone(String wire) => switch (wire) {
    'active' => AppInfoPillTone.secondary,
    'stale' => AppInfoPillTone.warning,
    'retracted' || 'archived' => AppInfoPillTone.tertiary,
    _ => AppInfoPillTone.secondary,
  };

  // ============================================================
  // 详情
  // ============================================================

  /// 详情半页：占可用高度的 0.55，正文过长时弹窗内部滚动。
  ///
  /// 「半页」而不是整页或小卡片，是因为正文往往是一条完整的记忆对象（几百字
  /// 到上千字），小卡片放不下；而整页会盖住档案页，用户回不到四段上下文。
  /// 移入回收站：二次确认后走 `deleteObject`，**不直接删文件、不走整轮遗忘**；删除前固定当前详情路由，成功后只收那一层。
  ///
  /// 走 `forget` 会扫全库引用并改写其它对象（标 stale、写审计），是语义级「忘掉」；
  /// 这里点单条只表达「这一条挪走」，口径见实施计划组B。`deleteObject` 只将该条移入回收站。
  Future<void> _forget(
    BuildContext dialogContext,
    _MemoryEntry entry, {
    required MemoryStore? store,
    required String? personaKey,
    required int epoch,
  }) async {
    final Route<dynamic>? detailRoute = ModalRoute.of(dialogContext);
    if (store == null || personaKey == null) return;
    // 打开详情之后换过人：这次操作已经不属于眼前这位，连确认框都不弹。
    if (!_isSameSource(store: store, personaKey: personaKey, epoch: epoch)) {
      return;
    }

    final bool confirmed = await _confirmForget(dialogContext, entry) ?? false;
    if (!confirmed) return;
    if (!mounted) return;
    // 确认框停留期间换了人（含 A→B→A）：这条属于上一位，不能在别人的名字下删。
    if (!_isSameSource(store: store, personaKey: personaKey, epoch: epoch)) {
      return;
    }

    bool removed = false;
    String message;
    try {
      removed = await store.deleteObject(
        personaKey: personaKey,
        relativePath: entry.relPath,
        actorKind: 'manual',
        note: 'trash',
      );
      message = removed ? '已移入回收站。' : '这条已经不在盘上了。';
    } on MemoryWriteException catch (error) {
      message = _deleteFailureWord(error.code);
    } catch (_) {
      message = _deleteFailureWord(MemoryErrorCode.unavailable);
    }
    if (!mounted) return;
    // 删除期间换了人或换了库：这次结果不属于眼前这位，既不提示也不动导航。
    if (!_isSameSource(store: store, personaKey: personaKey, epoch: epoch)) {
      return;
    }
    AppToast.show(
      context,
      message: message,
      type: removed ? ToastType.success : ToastType.error,
    );
    if (!removed) return;
    // 只收发起这次删除的那一层详情，不弹用户后来开的页或新详情。
    _closeDetailAfterForget(detailRoute);
    await _reload();
  }

  /// 这次操作是否仍属同一个来源（同库、同人格、同代际）。
  bool _isSameSource({
    required MemoryStore? store,
    required String? personaKey,
    required int epoch,
  }) =>
      mounted &&
      _sourceEpoch == epoch &&
      _personaKey == personaKey &&
      identical(_store, store);

  /// 弹出删除确认，并把这一层浮层登记为本组件所有。
  ///
  /// 自持路由（而不是只等 `AppConfirmDialog.show` 的返回值）是为了换人时能把它
  /// 一并精确收掉：确认框留在新人格页面上，点「确定」就成了对下一位执行。
  Future<bool?> _confirmForget(
    BuildContext dialogContext,
    _MemoryEntry entry,
  ) async {
    final NavigatorState navigator = Navigator.of(dialogContext);
    // 必须用 RawDialogRoute 而不是 DialogRoute：后者不接受 transitionDuration
    // （它只认 AnimationStyle），这里要在减少动画时把时长压到最短。
    final RawDialogRoute<bool> route = RawDialogRoute<bool>(
      barrierDismissible: true,
      barrierLabel: MaterialLocalizations.of(
        dialogContext,
      ).modalBarrierDismissLabel,
      barrierColor: dialogContext.tokenColors.surfaceBase.withValues(
        alpha: 0.6,
      ),
      transitionDuration: MotionHelper.functionalDuration(
        dialogContext,
        PartnerTheme.medium,
      ),
      transitionBuilder:
          (
            BuildContext context,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
            Widget child,
          ) {
            final CurvedAnimation curved = CurvedAnimation(
              parent: animation,
              curve: MotionHelper.effectiveCurve(context, Curves.easeOut),
            );
            return FadeTransition(
              opacity: curved,
              child: ScaleTransition(
                scale: Tween<double>(
                  begin: MotionHelper.shouldReduceMotion(context) ? 1.0 : 0.95,
                  end: 1.0,
                ).animate(curved),
                child: child,
              ),
            );
          },
      pageBuilder:
          (
            BuildContext context,
            Animation<double> animation,
            Animation<double> secondaryAnimation,
          ) => SafeArea(
            // DialogRoute 默认带 SafeArea，换成 RawDialogRoute 后要自己补上。
            child: AppConfirmDialog(
              title: '移入回收站',
              content: '「${entry.preview}」\n移入后保留七天，不能从回收站恢复。',
              confirmLabel: '移入回收站',
              confirmKey: AutomationKeys.partnerMemoryForgetConfirm,
              onConfirm: () => Navigator.of(context).pop(true),
            ),
          ),
    );
    _ownedNavigator = navigator;
    _trackOwnedRoute(route);
    try {
      return await navigator.push<bool>(route);
    } finally {
      _untrackOwnedRoute(route);
    }
  }

  /// 删除失败的固定人话（[MemoryErrorCode] 五码闭集，不拼异常原文与路径）。
  static String _deleteFailureWord(MemoryErrorCode code) => switch (code) {
    MemoryErrorCode.conflict => '没删成：盘上和刚才读到的不一样，刷新后再试',
    MemoryErrorCode.unavailable => '没删成：现在写不进去，稍后再试',
    MemoryErrorCode.storageFull => '没删成：这台设备的空间不够了，清理后重试',
    MemoryErrorCode.invalid || MemoryErrorCode.unknownCommit => '没删成',
  };

  // ============================================================
  // 文案
  // ============================================================

  String _pillLabel(MemoryArea? area) =>
      area == null ? '全部' : memoryAreaWord(area);

  /// 界面日期唯一入口（契约 08 §8.12a.5）：只给 MM-dd HH:mm，跨年补年份。
  String _formatTime(int mtimeMs) {
    return DateTime.fromMillisecondsSinceEpoch(
      mtimeMs,
    ).toLocal().toUiDateTime();
  }
}

/// 并排按钮之间的 1dp 竖分隔线（契约 08 §8.12b.1）。
///
/// 破坏性入口与常规入口并排时靠这条线分开：按钮本身一律中性色，不加底色
/// 或描边，分隔线是唯一允许的区分手段。
class _ButtonDivider extends StatelessWidget {
  const _ButtonDivider();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: AppSpacing.dividerWidth,
      height: AppSpacing.lg,
      color: context.tokenColors.dividerLine,
    );
  }
}
