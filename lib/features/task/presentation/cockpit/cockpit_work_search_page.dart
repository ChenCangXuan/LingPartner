import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_segmented_control.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../../../widgets/common/partner_surface.dart';
import '../../../../worker/work_query.dart';
import 'cockpit_work_detail_page.dart';
import 'cockpit_work_rows.dart';
import 'cockpit_work_sessions.dart';
import 'work_discussion_gateway.dart';

enum WorkSearchTab {
  current('当前工作', BoardFilter.current),
  recent('最近交付', BoardFilter.recent),
  history('历史', BoardFilter.history);

  const WorkSearchTab(this.label, this.filter);
  final String label;
  final BoardFilter filter;
}

typedef CockpitWorkSearchResolver = Future<WorkPageSnapshot> Function({
  required WorkPageSnapshot source,
  required WorkSearchTab tab,
  required String text,
  required WorkMuteFilter mute,
  String? workspace,
});

/// Search and history use the same authorized snapshot as the cockpit.
///
/// The route owns the text, selection, filters, selected tab and page count.
/// Those values live above the rebuilt result list, so returning from a detail
/// page restores the original result, selection and scroll position.
class CockpitWorkSearchPage extends StatefulWidget {
  const CockpitWorkSearchPage({
    super.key,
    required this.initialSnapshot,
    this.initialTab = WorkSearchTab.current,
    this.openWorkspacePicker = false,
    this.source,
    this.accessChanges,
    this.staleCheck,
    this.onRefresh,
    this.resolver,
    this.onBindOwner,
    this.discussionGatewayBuilder,
    this.sessionLoader,
    this.resolveResult,
  });

  final WorkPageSnapshot initialSnapshot;
  final WorkSearchTab initialTab;
  final bool openWorkspacePicker;
  final WorkPageSnapshot Function()? source;
  final Listenable? accessChanges;
  final bool Function()? staleCheck;
  final Future<void> Function()? onRefresh;
  final CockpitWorkSearchResolver? resolver;
  final WorkOwnerBinder? onBindOwner;
  final WorkDiscussionGatewayBuilder? discussionGatewayBuilder;
  final WorkSessionLoader? sessionLoader;
  final WorkResultResolver? resolveResult;

  @override
  State<CockpitWorkSearchPage> createState() => _CockpitWorkSearchPageState();
}

class _CockpitWorkSearchPageState extends State<CockpitWorkSearchPage> {
  final TextEditingController _text = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final FocusNode _searchFocus = FocusNode();
  final GlobalKey _resultsKey = GlobalKey();
  late WorkPageSnapshot _snapshot;
  late WorkPageSnapshot _source;
  late WorkSearchTab _tab;
  String? _workspace;
  WorkMuteFilter _mute = WorkMuteFilter.any;
  int _pages = 1;
  bool _loading = false;
  bool _failed = false;
  int _request = 0;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.initialSnapshot;
    _source = widget.initialSnapshot;
    _tab = widget.initialTab;
    if (widget.openWorkspacePicker) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _snapshot.authorized) unawaited(_chooseWorkspace());
      });
    }
    widget.accessChanges?.addListener(_onAccessChanged);
    if (_tab != WorkSearchTab.current) unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant CockpitWorkSearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accessChanges != widget.accessChanges) {
      oldWidget.accessChanges?.removeListener(_onAccessChanged);
      widget.accessChanges?.addListener(_onAccessChanged);
    }
  }

  @override
  void dispose() {
    widget.accessChanges?.removeListener(_onAccessChanged);
    _debounce?.cancel();
    _text.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<WorkPageSnapshot> _resolve({
    required WorkPageSnapshot source,
    required WorkSearchTab tab,
    required String text,
    required WorkMuteFilter mute,
    String? workspace,
  }) async {
    final filtered = await source.withFilters(
      filter: tab.filter,
      text: text,
      status: WorkStatusFilter.any,
      mute: mute,
    );
    return workspace == null ? filtered : filtered.withWorkspace(workspace);
  }

  Future<void> _load({bool keepPages = false}) async {
    final text = _text.text.trim();
    final request = ++_request;
    final source = widget.source?.call() ?? _source;
    final tab = _tab;
    final mute = _mute;
    final workspace = _workspace;
    if (!source.authorized) {
      _showRevoked();
      return;
    }
    setState(() {
      _source = source;
      _loading = true;
      _failed = false;
      if (!keepPages) _pages = 1;
    });
    try {
      final next = await (widget.resolver ?? _resolve)(
        source: source,
        tab: tab,
        text: text,
        mute: mute,
        workspace: workspace,
      );
      if (!mounted || request != _request) return;
      final latest = widget.source?.call() ?? source;
      if (!latest.authorized || !next.authorized) {
        _showRevoked();
        return;
      }
      if (next.coverage == BoardCoverage.failed &&
          _snapshot.authorized &&
          _snapshot.page().items.isNotEmpty) {
        setState(() {
          _source = latest;
          _loading = false;
          _failed = true;
        });
        return;
      }
      setState(() {
        _snapshot = next;
        _source = latest;
        _loading = false;
        _failed = next.coverage == BoardCoverage.failed;
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      final latest = widget.source?.call() ?? source;
      if (!latest.authorized) {
        _showRevoked();
        return;
      }
      setState(() {
        _source = latest;
        _loading = false;
        _failed = true;
      });
    }
  }

  Future<void> _recheckAccess() async {
    final source = widget.source?.call() ?? _source;
    if (!source.authorized) {
      _showRevoked();
      return;
    }
    if (source.scope != _snapshot.scope) {
      _handleIdentityShift(source);
      return;
    }
    if (widget.staleCheck?.call() == true) {
      _request++;
      if (mounted) {
        setState(() {
          _loading = false;
          _failed = true;
        });
      }
      return;
    }
    await _load(keepPages: true);
  }

  void _onAccessChanged() {
    _debounce?.cancel();
    final source = widget.source?.call() ?? _source;
    if (!source.authorized) {
      _showRevoked();
      return;
    }
    if (source.scope != _snapshot.scope) {
      _handleIdentityShift(source);
      return;
    }
    if (widget.staleCheck?.call() == true) {
      _request++;
      if (mounted) {
        setState(() {
          _loading = false;
          _failed = true;
        });
      }
      return;
    }
    unawaited(_recheckAccess());
  }

  void _handleIdentityShift(WorkPageSnapshot source) {
    _request++;
    _debounce?.cancel();
    _text.clear();
    _workspace = null;
    _mute = WorkMuteFilter.any;
    _tab = WorkSearchTab.current;
    _pages = 1;
    if (!mounted) return;
    setState(() {
      _snapshot = source;
      _source = source;
      _loading = true;
      _failed = false;
    });
    unawaited(_load());
  }

  void _showRevoked() {
    _request++;
    _debounce?.cancel();
    _text.clear();
    _workspace = null;
    _mute = WorkMuteFilter.any;
    _pages = 1;
    final source = widget.source?.call() ?? _source;
    if (!mounted) return;
    setState(() {
      _snapshot = source;
      _source = source;
      _loading = false;
      _failed = false;
    });
  }

  void _searchChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), () {
      unawaited(_load());
    });
  }

  Future<void> _searchSubmitted(String _) async {
    _debounce?.cancel();
    await _load();
    if (!mounted || !_searchFocus.hasFocus) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    final results = _resultsKey.currentContext;
    if (results != null && results.mounted) {
      Scrollable.ensureVisible(
        results,
        duration: const Duration(milliseconds: 180),
        alignment: 0.15,
      );
    }
  }

  Future<void> _selectTab(WorkSearchTab tab) async {
    if (_tab == tab) return;
    _debounce?.cancel();
    setState(() {
      _tab = tab;
      _pages = 1;
    });
    await _load();
  }

  Future<void> _refresh() async {
    final external = widget.onRefresh;
    if (external != null) {
      await external();
      if (!mounted) return;
    }
    await _recheckAccess();
  }

  Future<void> _open(BoardItem item) async {
    final current = widget.source?.call() ?? _snapshot;
    final offset = _scroll.hasClients ? _scroll.offset : null;
    _searchFocus.unfocus();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CockpitWorkDetailPage(
          snapshot: current,
          workKey: item.key,
          source: widget.source,
          accessChanges: widget.accessChanges,
          staleCheck: widget.staleCheck,
          onRefresh: widget.onRefresh,
          onBindOwner: widget.onBindOwner,
          resolveResult: widget.resolveResult,
          sessionLoader: widget.sessionLoader,
          discussionGatewayBuilder: widget.discussionGatewayBuilder,
        ),
      ),
    );
    if (!mounted) return;
    _restoreOffset(offset);
    if (mounted) await _recheckAccess();
    if (!mounted || offset == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _restoreOffset(offset);
    });
  }

  void _restoreOffset(double? offset) {
    if (offset == null || !_scroll.hasClients) return;
    final position = _scroll.position;
    _scroll.jumpTo(
      offset
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final authorized = _snapshot.authorized;
    final page = _snapshot.page();
    final data = _pageData(_pages);
    final visible = data.rows;
    return Scaffold(
      body: Column(
        children: [
          AppTopBar(
            title: '查找工作',
            centerTitleWhenPossible: true,
            leading: AppTopBarButton.back(context),
            menuItems: const [],
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(
                key: const ValueKey('cockpit_work_search_list'),
                controller: _scroll,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(
                  0,
                  AppSpacing.md,
                  0,
                  AppSpacing.xl,
                ),
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.pageMargin,
                    ),
                    child: AppInput(
                      key: const ValueKey('cockpit_work_search_input'),
                      controller: _text,
                      focusNode: _searchFocus,
                      hint: '标题、旧称、目标、工作区或成果',
                      prefixIcon: AppIcons.search,
                      onChanged: _searchChanged,
                      onSubmitted: (value) =>
                          unawaited(_searchSubmitted(value)),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  AppSegmentedControl.singleValue<WorkSearchTab>(
                    key: const ValueKey('cockpit_work_tabs'),
                    placement: SegmentedPlacement.subToolbar,
                    segments: <SegmentItem<WorkSearchTab>>[
                      for (final tab in WorkSearchTab.values)
                        SegmentItem<WorkSearchTab>(
                          value: tab,
                          label: tab.label,
                        ),
                    ],
                    selectedValue: _tab,
                    onValueChanged: (WorkSearchTab tab) =>
                        unawaited(_selectTab(tab)),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.pageMargin,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Wrap(
                          spacing: AppSpacing.sm,
                          runSpacing: AppSpacing.xs,
                          children: [
                            _FilterChip(
                              label: _workspace == null
                                  ? '全部工作区'
                                  : '工作区：$_workspace',
                              selected: _workspace != null,
                              onPressed: () => _chooseWorkspace(),
                            ),
                            _FilterChip(
                              label: switch (_mute) {
                                WorkMuteFilter.any => '全部状态',
                                WorkMuteFilter.muted => '仅看静音',
                                WorkMuteFilter.unmuted => '隐藏静音',
                              },
                              selected: _mute != WorkMuteFilter.any,
                              onPressed: _cycleMute,
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.md),
                        _CoverageLine(
                          snapshot: _snapshot,
                          total: page.total,
                          failed: _failed,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        KeyedSubtree(
                          key: _resultsKey,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (!authorized)
                                const Text('查看权限已撤回，工作内容已清空')
                              else ...[
                                if (_failed)
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          visible.isEmpty
                                              ? '这次没有读到结果'
                                              : '这次没有读到新结果，已保留上次内容',
                                        ),
                                      ),
                                      AppButton(
                                        label: '重试',
                                        variant: AppButtonVariant.ghost,
                                        size: AppButtonSize.small,
                                        onPressed: () =>
                                            unawaited(_load(keepPages: true)),
                                      ),
                                    ],
                                  ),
                                if (_loading && visible.isEmpty)
                                  const Text('正在查找')
                                else if (visible.isEmpty && !_failed)
                                  Text(
                                    _text.text.trim().isEmpty
                                        ? '这里还没有可查看的工作'
                                        : '没有找到匹配的工作',
                                  )
                                else
                                  for (final item in visible) ...[
                                    CockpitWorkRow(
                                      item: item,
                                      onTap: () => unawaited(_open(item)),
                                    ),
                                    const SizedBox(height: AppSpacing.xs),
                                  ],
                              ],
                            ],
                          ),
                        ),
                        if (authorized && !_failed && data.hasMore) ...[
                          const SizedBox(height: AppSpacing.sm),
                          AppButton(
                            label: '加载更多',
                            variant: AppButtonVariant.ghost,
                            onPressed: () => setState(() => _pages++),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  ({List<BoardItem> rows, bool hasMore}) _pageData(int pages) {
    final rows = <BoardItem>[];
    BoardCursor? cursor;
    for (var index = 0; index < pages; index++) {
      final next = _snapshot.page(after: cursor);
      rows.addAll(next.items);
      cursor = next.after;
      if (cursor == null) break;
    }
    return (rows: rows, hasMore: cursor != null);
  }

  void _cycleMute() {
    setState(() {
      _mute = switch (_mute) {
        WorkMuteFilter.any => WorkMuteFilter.muted,
        WorkMuteFilter.muted => WorkMuteFilter.unmuted,
        WorkMuteFilter.unmuted => WorkMuteFilter.any,
      };
      _pages = 1;
    });
    unawaited(_load());
  }

  Future<void> _chooseWorkspace() async {
    final scope = _snapshot.scope;
    final picked = await AppBottomSheet.show<({String? value})>(
      context,
      title: '选择工作区',
      child: ListenableBuilder(
        listenable: Listenable.merge([widget.accessChanges]),
        builder: (sheetContext, _) {
          if (!mounted) return const SizedBox.shrink();
          final latest = widget.source?.call() ?? _source;
          if (!latest.authorized || latest.scope != scope) {
            return const Text('当前没有查看权限');
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final value in <String?>[null, ...latest.workspaces])
                PartnerActionRow(
                  title: value ?? '全部工作区',
                  selected: value == _workspace,
                  trailing: SizedBox.square(
                    dimension: AppIconSize.lg,
                    child: value == _workspace
                        ? Icon(
                            AppIcons.check,
                            size: AppIconSize.lg,
                            color: sheetContext.tokenColors.primaryText,
                          )
                        : null,
                  ),
                  onTap: () {
                    if (ModalRoute.isCurrentOf(sheetContext) == true) {
                      Navigator.of(sheetContext).pop((value: value));
                    }
                  },
                ),
            ],
          );
        },
      ),
    );
    // 取消不改筛选，显式选择「全部工作区」才清空原值。
    if (!mounted ||
        picked == null ||
        !_snapshot.authorized ||
        _snapshot.scope != scope) {
      return;
    }
    setState(() {
      _workspace = picked.value;
      _pages = 1;
    });
    await _load();
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onPressed,
  });
  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return AppButton(
      label: label,
      variant: selected
          ? AppButtonVariant.secondary
          : AppButtonVariant.neutralText,
      size: AppButtonSize.small,
      onPressed: onPressed,
    );
  }
}

class _CoverageLine extends StatelessWidget {
  const _CoverageLine({
    required this.snapshot,
    required this.total,
    required this.failed,
  });
  final WorkPageSnapshot snapshot;
  final int total;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final time = snapshot.asOf.toLocal();
    final date =
        '${time.month}月${time.day}日 '
        '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}';
    final authorized = snapshot.authorized;
    final status = !authorized
        ? '当前没有查看权限'
        : failed
        ? '这次读取失败，正在显示上次内容 · 更新于 $date'
        : switch (snapshot.coverage) {
            BoardCoverage.complete => '找到 $total 件工作 · 更新于 $date',
            BoardCoverage.unavailable => '当前没有查看权限',
            BoardCoverage.failed => '这次读取失败，上次更新于 $date',
          };
    return Text(
      status,
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: context.tokenColors.textSecondary),
    );
  }
}
