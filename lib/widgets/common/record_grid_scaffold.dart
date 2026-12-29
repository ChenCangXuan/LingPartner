import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';

import '../../core/shell/shell_chrome_signal.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../services/error/partner_error_reporter.dart';
import 'app_button.dart';
import 'app_card.dart';
import 'app_confirm_dialog.dart';
import 'app_empty_state.dart';
import 'app_error_state.dart';
import 'app_loading_state.dart';
import 'app_toast.dart';

import 'app_top_bar.dart';
import 'batch_action_bar.dart';
import 'common_copy.dart';
import 'module_copy.dart';
import 'primary_page_scaffold.dart';
import 'selection_mode_controller.dart';
import 'selection_mode_back_scope.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 瀑布流记录脚手架。
///
/// 基于 [FutureBuilder] + [MasonryGridView] 实现，复用 [SelectionModeController]
/// 多选体系（与 [RecordListScaffold] 一致），但布局层换为瀑布流。
///
/// 适用于卡片高度不一致的场景（如资料库、相册、笔记卡片）。
class RecordGridScaffold<T, I> extends StatefulWidget {
  /// 数据加载器。闭包身份变化时会重新拉取。
  final Future<List<T>> Function() futureLoader;

  /// 仅在同一查询追加下一页时打开。换搜索词和筛选条件时不沿用旧结果。
  final bool appending;

  /// 单项内容构建器。返回的 Widget 会被 [AppCard] 包裹以处理选中态。
  final Widget Function(BuildContext, T) itemBuilder;

  /// 单项点击（非多选模式下）。
  final void Function(T) onTap;

  /// 单项稳定 id 选择器，用于多选去重。
  final I Function(T) idSelector;

  /// 瀑布流列数。
  final int crossAxisCount;

  /// 主轴间距（纵向）。
  final double mainAxisSpacing;

  /// 交叉轴间距（横向）。
  final double crossAxisSpacing;

  /// 多选状态隔离 key（family provider 参数）。
  final String selectionKey;

  /// 模块 key，用于错误态/空态人格化文案。
  final String moduleKey;

  /// 批量删除回调，传入选中的 id 列表。
  final Future<void> Function(List<I> ids) onBatchDelete;

  /// 可选的批量分享回调。传入时显示分享按钮。
  final Future<void> Function(List<I> ids)? onBatchShare;

  /// 自定义 AppBar。未传入时使用默认 AppBar（含选择态标题与全选按钮）。
  final PreferredSizeWidget? appBar;

  /// 是否自建 `Scaffold` 与顶栏。
  ///
  /// `false` = 本组件被挂在「记录」页（`RecordsPage`）里当二级页用：
  /// 顶栏由外面上提，本组件只画网格。**不为 false 时再画一条顶栏**——
  /// 契约 08 §8.17.3 只允许一条，两条叠着是肉眼可见的错。
  final bool showOwnTopBar;

  /// 自定义空态 Widget。未传入时使用 [AppEmptyState] 默认空态。
  final Widget? emptyState;

  /// 默认空态标题。
  final String? emptyTitle;

  /// 默认空态描述。
  final String? emptyDescription;

  /// 默认空态图标。
  final IconData emptyIcon;

  /// 非多选模式下 AppBar 右侧操作按钮。
  final List<Widget>? appBarActions;

  const RecordGridScaffold({
    super.key,
    required this.futureLoader,
    this.appending = false,
    required this.itemBuilder,
    required this.onTap,
    required this.idSelector,
    required this.crossAxisCount,
    required this.selectionKey,
    required this.moduleKey,
    required this.onBatchDelete,
    this.mainAxisSpacing = AppSpacing.sm,
    this.crossAxisSpacing = AppSpacing.sm,
    this.onBatchShare,
    this.appBar,
    this.emptyState,
    this.emptyTitle,
    this.emptyDescription,
    this.emptyIcon = AppIcons.layoutGrid,
    this.appBarActions,
    this.showOwnTopBar = true,
  });

  @override
  State<RecordGridScaffold<T, I>> createState() =>
      _RecordGridScaffoldState<T, I>();
}

class _RecordGridScaffoldState<T, I> extends State<RecordGridScaffold<T, I>> {
  late Future<List<T>> _currentFuture;

  /// 选择模式控制器（与 riverpod `selectionModeProvider` 同语义的局部实现）。
  ///
  /// 旧实现用 `selectionModeProvider(selectionKey)` 按 key 分实例；
  /// 这里改为「谁用谁创建」——生命周期由本 State 持有，资料库的多选态
  /// 因此不会被任务清单的多选态串到。语义逐条对齐：
  /// `state` / `exitSelectionMode` / `toggleSelectAll` 等。
  final SelectionModeController<I> _selection = SelectionModeController<I>();

  @override
  void initState() {
    super.initState();
    _currentFuture = widget.futureLoader();
    _selection.addListener(_onSelectionChanged);
    shellSelectionExitRequest.addListener(_onExitRequested);
  }

  void _onSelectionChanged() {
    // 多选态整体收起壳层底栏（2026-12-06 裁定）：批量栏独占屏幕底部。
    shellNavHidden.value = _selection.state.isSelectionMode;
    shellSelectionCount.value = _selection.state.isSelectionMode
        ? _selection.state.selectedCount
        : 0;
    if (mounted) setState(() {});
  }

  /// 宿主页顶栏的「退出多选」按钮走信号请求退出（见 [requestShellSelectionExit]）。
  void _onExitRequested() {
    if (!mounted) return;
    if (_selection.state.isSelectionMode) _selection.exitSelectionMode();
  }

  @override
  void dispose() {
    _selection.removeListener(_onSelectionChanged);
    shellSelectionExitRequest.removeListener(_onExitRequested);
    // 未在多选的后台网格不应复位其他页面正在使用的导航。
    if (_selection.state.isSelectionMode) {
      shellNavHidden.value = false;
      shellSelectionCount.value = 0;
    }
    _selection.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant RecordGridScaffold<T, I> oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 闭包身份变化时重新拉取，避免每次 build 创建新闭包导致死循环。
    if (widget.futureLoader != oldWidget.futureLoader) {
      _currentFuture = widget.futureLoader();
    }
  }

  void _reload() {
    setState(() {
      _currentFuture = widget.futureLoader();
    });
  }

  Future<void> _confirmDelete() async {
    final selState = _selection.state;
    final notifier = _selection;
    final confirmed = await AppConfirmDialog.show(
      context,
      title: CommonCopy.batchDeleteTitle,
      content: '确定要删除 ${selState.selectedCount} 项吗？',
      confirmLabel: CommonCopy.delete,
      cancelLabel: CommonCopy.cancel,
      destructive: true,
      irreversible: true,
    );
    if (!mounted || confirmed != true) return;
    try {
      await widget.onBatchDelete(selState.selectedIds.toList());
      if (!mounted) return;
      notifier.exitSelectionMode();
      _reload();
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          message: PartnerErrorReporter.toUserMessage(e).description,
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _batchShare() async {
    final onBatchShare = widget.onBatchShare;
    if (onBatchShare == null) return;
    final selState = _selection.state;
    final notifier = _selection;
    try {
      await onBatchShare(selState.selectedIds.toList());
      if (!mounted) return;
      notifier.exitSelectionMode();
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          message: PartnerErrorReporter.toUserMessage(e).description,
          type: ToastType.error,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final selState = _selection.state;
    final notifier = _selection;

    return SelectionModeBackScope(
      controller: _selection,
      child: FutureBuilder<List<T>>(
        future: _currentFuture,
        builder: (context, snapshot) {
          final items = snapshot.data ?? const [];
          final Widget body = _buildBody(snapshot, items, selState, notifier);
          if (!widget.showOwnTopBar) return body;
          return Scaffold(
            appBar:
                widget.appBar ?? _buildDefaultAppBar(selState, notifier, items),
            body: body,
          );
        },
      ),
    );
  }

  PreferredSizeWidget _buildDefaultAppBar(
    SelectionModeState selState,
    SelectionModeController<I> notifier,
    List<T> items,
  ) {
    final allIds = items.map(widget.idSelector).toList();
    return AppBar(
      leading: selState.isSelectionMode
          ? AppTopBarButton(
              icon: AppIcons.close,
              tooltip: '退出多选',
              onPressed: notifier.exitSelectionMode,
            )
          : null,
      title: selState.isSelectionMode
          ? Text('已选 ${selState.selectedCount} 项')
          : const SizedBox.shrink(),
      actions: selState.isSelectionMode
          ? [
              AppButton(
                variant: AppButtonVariant.text,
                label: selState.isAllSelected(allIds) ? '取消全选' : '全选',
                onPressed: () => notifier.toggleSelectAll(allIds),
              ),
            ]
          : widget.appBarActions,
    );
  }

  Widget _buildBody(
    AsyncSnapshot<List<T>> snapshot,
    List<T> items,
    SelectionModeState selState,
    SelectionModeController<I> notifier,
  ) {
    final keepingGrid = widget.appending && items.isNotEmpty;
    if (snapshot.connectionState == ConnectionState.waiting && !keepingGrid) {
      return const AppLoadingState();
    }
    if (snapshot.hasError) {
      final errorSet = ModuleCopy.errorFor(widget.moduleKey);
      return Center(
        child: SingleChildScrollView(
          primary: false,
          child: AppErrorState(
            onRetry: _reload,
            title: errorSet.title,
            description: PartnerErrorReporter.toUserMessage(snapshot.error!)
                .description,
          ),
        ),
      );
    }
    if (items.isEmpty) {
      return widget.emptyState ?? _buildDefaultEmptyState();
    }
    return _buildGrid(items, selState, notifier);
  }

  Widget _buildDefaultEmptyState() {
    return AppEmptyState(
      icon: widget.emptyIcon,
      title: widget.emptyTitle ?? CommonCopy.emptyGeneric,
      description: widget.emptyDescription ?? CommonCopy.emptyGenericDesc,
    );
  }

  Widget _buildGrid(
    List<T> items,
    SelectionModeState selState,
    SelectionModeController<I> notifier,
  ) {
    return Column(
      children: [
        Expanded(
          child: PageListEdge(
            child: MasonryGridView.count(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                AppSpacing.sm,
                AppSpacing.pageMargin,
                AppSpacing.lg,
              ),
              crossAxisCount: widget.crossAxisCount,
              mainAxisSpacing: widget.mainAxisSpacing,
              crossAxisSpacing: widget.crossAxisSpacing,
              itemCount: items.length,
              itemBuilder: (context, index) {
                final item = items[index];
                return _buildItem(context, item, selState, notifier);
              },
            ),
          ),
        ),
        if (selState.isSelectionMode)
          BatchActionBar(
            selectedCount: selState.selectedCount,
            actions: [
              if (widget.onBatchShare != null)
                BatchActionItem(
                  icon: AppIcons.share,
                  label: '分享',
                  onTap: _batchShare,
                ),
              BatchActionItem(
                icon: AppIcons.delete,
                label: CommonCopy.delete,
                onTap: _confirmDelete,
                isDestructive: true,
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildItem(
    BuildContext context,
    T item,
    SelectionModeState selState,
    SelectionModeController<I> notifier,
  ) {
    final id = widget.idSelector(item);
    final isSelected = selState.isSelected(id);
    final cardKey = 'card_${widget.selectionKey}_$id';

    return Semantics(
      selected: selState.isSelectionMode ? isSelected : null,
      child: AppCard(
        key: ValueKey(cardKey),
        inset: AppCardInset.none,
        // 选中三件套（底色/描边色/线宽）收进 AppCardSelection 闭集：
        // 改造前这三个值由本文件自己组合，与任务卡那套写成了两种线宽。
        selection: isSelected
            ? AppCardSelection.active
            : AppCardSelection.paper,
        onTap: selState.isSelectionMode
            ? () => notifier.toggleSelection(id)
            : () => widget.onTap(item),
        onLongPress: () {
          HapticFeedback.mediumImpact();
          if (selState.isSelectionMode) {
            notifier.toggleSelection(id);
          } else {
            FocusScope.of(context).unfocus();
            notifier.enterSelectionMode(id);
          }
        },
        // 预留选中描边的同等厚度；切换多选时图宽、标题与滚动锚点不动。
        child: Padding(
          padding: isSelected
              ? EdgeInsets.zero
              : const EdgeInsets.all(PartnerTheme.borderWidthThick),
          child: widget.itemBuilder(context, item),
        ),
      ),
    );
  }
}
