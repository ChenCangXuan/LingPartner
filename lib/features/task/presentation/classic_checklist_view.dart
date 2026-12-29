/// 传统清单主视图：完整承接分组清单（含长按拖拽换组与层级跳变）、看板分桶与日程列表。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/task_automation_port.dart'
    show ChecklistAutomationPort, ChecklistDragHoldPort;
import '../../../core/logging/frame_diagnostics.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../widgets/common/animated_item.dart';
import '../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../widgets/common/swipe_action_card.dart';
import './calendar/providers/calendar_providers.dart'
    show TaskListViewType, taskListViewTypeProvider;
import './checklist/checklist_bucket_section.dart';
import './checklist/checklist_drag_automation.dart';
import './checklist/checklist_drag_coordinator.dart';
import './checklist/checklist_cross_group_view.dart';
import './checklist/checklist_drag_shelf.dart';
import './checklist/checklist_kanban_and_schedule.dart';
import './checklist/checklist_projection.dart';
import './checklist/checklist_toolbar.dart';
import '../../../widgets/common/app_error_state.dart';
import '../../../core/theme/app_spacing.dart';
import './drag/task_drag_controller.dart';
import './organization/checklist_drawer.dart' show ChecklistSelection;
import './organization/checklist_providers.dart';
import './task_board_chrome.dart';
import './task_board_view_model.dart';

/// 传统清单视图（分组树 / 看板分桶 / 日程列表三合一），完整保留拖拽与自动化接口。
class ClassicChecklistView extends ConsumerStatefulWidget {
  const ClassicChecklistView({
    super.key,
    required this.selState,
    required this.notifier,
    required this.onCreateTask,
    required this.viewState,
  });

  final SelectionModeState selState;
  final SelectionModeNotifier notifier;
  final VoidCallback onCreateTask;
  final TaskBoardState viewState;

  @override
  ConsumerState<ClassicChecklistView> createState() =>
      ClassicChecklistViewState();
}

class ClassicChecklistViewState extends ConsumerState<ClassicChecklistView>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late AnimationController _staggerController;
  final ScrollController _kanbanScrollController = ScrollController();
  final TextEditingController _search = TextEditingController();
  bool _searching = false;
  bool _hasAnimated = false;
  bool _staggerComplete = false;
  final Set<int> _viewportAnimatedIndices = <int>{};

  late final ChecklistDragCoordinator _dragCoordinator;
  late final ChecklistDragAutomationRunner _automationRunner;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _staggerController = AnimationController(
      vsync: this,
      duration:
          PartnerTheme.normal +
          const Duration(milliseconds: 30 * AnimatedItem.maxStaggerItems),
    );
    _staggerController.addStatusListener((AnimationStatus status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() => _staggerComplete = true);
      }
    });
    _dragCoordinator = ChecklistDragCoordinator(
      onDragChanged: _onDragChanged,
      onStateChanged: () {
        if (mounted) setState(() {});
      },
    );
    _automationRunner = ChecklistDragAutomationRunner(
      coordinator: _dragCoordinator,
      ref: ref,
      readContext: () => context,
      isMounted: () => mounted,
      requestRebuild: () {
        if (mounted) setState(() {});
      },
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _dragCoordinator.cancelActiveDrag();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dragCoordinator.dispose();
    _staggerController.dispose();
    _kanbanScrollController.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onDragChanged() {
    if (!mounted) return;
    if (_dragCoordinator.drag.state.phase == TaskDragPhase.dragging &&
        !_dragCoordinator.pressWasSelectionMode) {
      final SelectionModeState sel = ref.read(
        selectionModeProvider('task_board'),
      );
      if (sel.isSelectionMode) {
        ref
            .read(selectionModeProvider('task_board').notifier)
            .exitSelectionMode();
      }
    }
    setState(() {});
  }

  void _ensureScheduleAnimated(BuildContext bodyContext) {
    if (_hasAnimated) return;
    _hasAnimated = true;
    AnimatedItem.syncStaggerDuration(
      _staggerController,
      PaletteShape.of(bodyContext),
    );
    _staggerController.forward(from: 0.0);
    FrameDiagnostics.markNavEnd('task_board');
  }

  bool get searchOpen => _searching;

  void closeSearch() {
    if (!_searching || !mounted) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _search.clear();
    ref.read(checklistOptionsProvider.notifier).search('');
    setState(() => _searching = false);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(checklistOptionsProvider, (previous, next) {
      if (previous != next) _dragCoordinator.cancelActiveDrag();
    });
    final options = ref.watch(checklistOptionsProvider);
    ref.listen(taskListViewTypeProvider, (previous, next) {
      if (previous != next) _dragCoordinator.cancelActiveDrag();
    });
    final listViewType = ref.watch(taskListViewTypeProvider);
    final searchProjection = options.query.isEmpty
        ? null
        : ref.watch(checklistProjectionProvider);
    return LayoutBuilder(
      builder: (context, constraints) {
        final scopeInResults =
            _searching &&
            constraints.maxHeight < PartnerTheme.sizeTouchTarget * 4;
        final Widget content = scopeInResults && options.query.isEmpty
            ? ListView(
                children: [
                  ChecklistSearchScope(
                    selectionActive: widget.selState.isSelectionMode,
                  ),
                ],
              )
            : searchProjection != null
            ? searchProjection.when(
                loading: () => const TaskBoardSkeleton(showHeading: false),
                error: (_, _) => AppErrorState(
                  title: '暂时读不到任务',
                  description: '你的任务没有被清空，可以重新载入。',
                  onRetry: () => ref.invalidate(taskBoardBucketedProvider),
                ),
                data: (projection) => ChecklistFlatResult(
                  tasks: projection.searchRows,
                  title: '搜索结果',
                  isSearch: true,
                  originGroups: projection.originGroups,
                  selState: widget.selState,
                  emptyLabel: '未找到任务',
                  scopeSummary: scopeInResults
                      ? ChecklistSearchScope(
                          selectionActive: widget.selState.isSelectionMode,
                        )
                      : null,
                ),
              )
            : switch (listViewType) {
                TaskListViewType.schedule => ChecklistScheduleBody(
                  selState: widget.selState,
                  staggerController: _staggerController,
                  staggerComplete: _staggerComplete,
                  viewportAnimatedIndices: _viewportAnimatedIndices,
                  onEnsureAnimated: _ensureScheduleAnimated,
                ),
                TaskListViewType.organized => ChecklistOrganizedBody(
                  selState: widget.selState,
                  viewState: widget.viewState,
                  coordinator: _dragCoordinator,
                  isHostMounted: () => mounted,
                ),
                TaskListViewType.kanban => ChecklistKanbanBody(
                  selState: widget.selState,
                  viewState: widget.viewState,
                  scrollController: _kanbanScrollController,
                  showAllCompleted: options.status == ChecklistStatus.completed,
                ),
              };

        // Several Android keyboards leave less than one text row on short
        // screens. The header remains operable there without passing an
        // unbounded height to either results list.
        final toolbar = ChecklistToolbar(
          searching: _searching,
          controller: _search,
          onSearch: () => setState(() => _searching = true),
          onCloseSearch: closeSearch,
          onCreate: widget.onCreateTask,
          selectionActive: widget.selState.isSelectionMode,
          includeSummary: !scopeInResults,
        );
        return Column(
          children: <Widget>[
            if (constraints.maxHeight >= PartnerTheme.sizeTouchTarget)
              const SizedBox(height: AppSpacing.xs),
            _dragCoordinator.crossGroup != null
                ? const SizedBox.shrink()
                : ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight:
                          constraints.maxHeight >= PartnerTheme.sizeTouchTarget
                          ? constraints.maxHeight - AppSpacing.xs
                          : constraints.maxHeight,
                    ),
                    child: SingleChildScrollView(
                      primary: false,
                      child: ChecklistDragShelf(
                        coordinator: _dragCoordinator,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: widget.selState.isSelectionMode &&
                                    listViewType == TaskListViewType.organized &&
                                    !_searching
                                ? PartnerTheme.sizeTouchTarget
                                : 0,
                          ),
                          child: toolbar,
                        ),
                      ),
                    ),
                  ),
            Expanded(key: const ValueKey('checklist.body'), child: content),
            if (_dragCoordinator.crossResult != null &&
                constraints.maxHeight >= PartnerTheme.sizeTouchTarget * 3)
              ChecklistCrossReceipt(coordinator: _dragCoordinator),
          ],
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // ChecklistAutomationPort & ChecklistDragHoldPort 内部委托薄转发
  // ---------------------------------------------------------------------------

  Map<String, dynamic> automationSnapshot({required bool drawerOpen}) {
    return _automationRunner.snapshot(drawerOpen: drawerOpen);
  }

  Map<String, dynamic> automationSwitchGroup(String groupId) {
    return _automationRunner.switchGroup(groupId);
  }

  Future<Map<String, dynamic>> automationDragTask({
    required int taskId,
    required Offset from,
    required Offset to,
  }) {
    return _automationRunner.dragTask(taskId: taskId, from: from, to: to);
  }

  Future<Map<String, dynamic>> automationDragHold({
    required int taskId,
    required Offset from,
    required Offset to,
  }) {
    return _automationRunner.dragHold(taskId: taskId, from: from, to: to);
  }

  Future<Map<String, dynamic>> automationDragRelease() {
    return _automationRunner.dragRelease();
  }
}

/// 将 [ChecklistAutomationPort] 与 [ChecklistDragHoldPort] 转发至传统清单与抽屉宿主。
///
/// 保持 `task_board_page.dart` 为薄壳：当自动化触发抽屉或切换分组时，
/// 若当前处在掌控模式则自动切换回清单模式后再执行，保证既有自动化脚本零中断。
class TaskBoardAutomationAdapter
    implements ChecklistAutomationPort, ChecklistDragHoldPort {
  TaskBoardAutomationAdapter({
    required this.ref,
    required this.drawerHostKey,
    required this.classicViewKey,
    required this.readBoardModeWire,
    required this.ensureChecklistMode,
  });

  final WidgetRef ref;
  final GlobalKey<ChecklistDrawerHostState> drawerHostKey;
  final GlobalKey<ClassicChecklistViewState> classicViewKey;
  final String Function() readBoardModeWire;
  final VoidCallback ensureChecklistMode;

  @override
  Map<String, dynamic> automationSnapshot() {
    final bool drawerOpen =
        drawerHostKey.currentState?.isOpenForAutomation ?? false;
    final ClassicChecklistViewState? classic = classicViewKey.currentState;
    if (classic != null) {
      return <String, dynamic>{
        ...classic.automationSnapshot(drawerOpen: drawerOpen),
        'boardMode': readBoardModeWire(),
      };
    }
    final String activeKey = ref.read(activeChecklistProvider);
    return <String, dynamic>{
      'boardMode': readBoardModeWire(),
      'activeListId': ChecklistSelection.listIdOf(activeKey),
      'activeSmartListId': ChecklistSelection.isSmart(activeKey)
          ? ChecklistSelection.smartIdOf(activeKey)
          : null,
      'activeGroupKey': ref.read(activeGroupProvider),
      'drawerOpen': drawerOpen,
      'taskCount': 0,
      'groupNames': const <String>[],
      'visibleTaskIds': const <int>[],
      'dragPhase': 'idle',
      'draggingIds': const <int>[],
      'depthDelta': 0,
      'depthLabel': null,
      'swipeExpandedCount': SwipeActionCard.expandedCount,
    };
  }

  @override
  Future<bool> automationSetDrawer({required bool open}) async {
    if (open) ensureChecklistMode();
    final ChecklistDrawerHostState? state = drawerHostKey.currentState;
    if (state == null) return false;
    if (open) {
      await state.open();
    } else {
      await state.close();
    }
    return state.isOpenForAutomation;
  }

  @override
  Map<String, dynamic> automationSwitchGroup(String groupId) {
    ensureChecklistMode();
    final ClassicChecklistViewState? classic = classicViewKey.currentState;
    if (classic != null) return classic.automationSwitchGroup(groupId);
    if (groupId == 'all') {
      ref.read(activeGroupProvider.notifier).select(null);
      return <String, dynamic>{'ok': true, 'activeGroupKey': null};
    }
    final int? gid = int.tryParse(groupId);
    if (gid == null) {
      return <String, dynamic>{'ok': false, 'code': 'bad_group_id'};
    }
    ref.read(activeGroupProvider.notifier).select(gid);
    return <String, dynamic>{'ok': true, 'activeGroupKey': gid};
  }

  @override
  Future<Map<String, dynamic>> automationDragTask({
    required int taskId,
    required Offset from,
    required Offset to,
  }) async {
    final ClassicChecklistViewState? classic = classicViewKey.currentState;
    if (classic == null) {
      return <String, dynamic>{'ok': false, 'code': 'not_checklist_mode'};
    }
    return classic.automationDragTask(taskId: taskId, from: from, to: to);
  }

  @override
  Future<Map<String, dynamic>> automationDragHold({
    required int taskId,
    required Offset from,
    required Offset to,
  }) async {
    final ClassicChecklistViewState? classic = classicViewKey.currentState;
    if (classic == null) {
      return <String, dynamic>{'ok': false, 'code': 'not_checklist_mode'};
    }
    return classic.automationDragHold(taskId: taskId, from: from, to: to);
  }

  @override
  Future<Map<String, dynamic>> automationDragRelease() async {
    final ClassicChecklistViewState? classic = classicViewKey.currentState;
    if (classic == null) {
      return <String, dynamic>{'ok': false, 'code': 'not_checklist_mode'};
    }
    return classic.automationDragRelease();
  }
}
