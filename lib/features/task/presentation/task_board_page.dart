/// Tab 1（我的待办 / 交办的事）与 Tab 2（日历多视图）共享的薄壳容器。
///
/// 具体视图实现已模块化拆解至：
/// - `task_board_mode.dart`：双模枚举、`task_board_view_mode_v2` 持久化与槽位签名；
/// - `control_cockpit_view.dart`：交办视图；
/// - `mission_review_card.dart`：待验收成果卡片、凭证预览弹层与内联返工表单；
/// - `classic_checklist_view.dart`：传统清单（分组树 / 看板 / 日程）、长按拖拽与自动化委托；
/// - `task_board_filter_bar.dart`：日历与清单标题、分组条与看板分桶条；
/// - `task_board_dialogs.dart`：顶栏菜单、显示设置、新建分组与批量操作；
/// - `task_board_chrome.dart`：清单抽屉宿主、底部渐隐条、分桶头与骨架屏。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:dshpartner/widgets/common/partner_directory.dart';

import '../../../app/phone_schedule_binding.dart';
import '../../../app/night_sleep_binding.dart';
import '../../../app/back_dispatcher.dart';
import '../../../app/settings/pages/partner_link_page.dart';
import '../../../app/runtime/app_runtime_container.dart';
import '../../../app/task_automation_port.dart' show checklistAutomation;
import '../../../data/database/task_database.dart';
import './checklist/checklist_projection.dart';
import './organization/checklist_drawer.dart' show ChecklistSelection;
import '../domain/smart_lists.dart';
import './task_directory_icon.dart';
import 'task_list_directory_actions.dart';
import '../../../app/settings/settings_workspaces_page.dart';
import './organization/checklist_providers.dart';
import '../../../core/accessibility/motion_helper.dart';
import '../../../core/shell/shell_chrome_signal.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../../../ui/host_ask_inbox_page.dart' show HostAskInboxPage;
import '../../../devtest/legacy_task_keys.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/toast_inbox_drawer.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../widgets/common/swipe_action_card.dart';
import '../../leads/presentation/leads_roster_page.dart';
import './calendar/calendar_multi_view.dart';
import './calendar/widgets/calendar_view_switcher.dart';
import './calendar/providers/calendar_providers.dart';
import './classic_checklist_view.dart';
import './control_cockpit_view.dart';
import './task_board_chrome.dart';
import './task_board_dialogs.dart';
import './task_board_filter_bar.dart';
import './task_board_mode.dart';
import './task_board_view_model.dart';
import './task_sheet/task_sheet.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

export './task_board_chrome.dart' show ChecklistBottomFade;
export './task_board_mode.dart'
    show
        ControlCockpitBuilder,
        TaskBoardModeStorage,
        TaskBoardViewMode,
        kTaskBoardViewModePrefKey;

part 'task_board_directory.dart';

class TaskBoardPage extends ConsumerStatefulWidget {
  final String? initialView;
  final String? initialDate;

  /// 本实例固定使用的展示模式（清单 / 日历）。
  final TaskDisplayMode? displayMode;

  /// 可选初始双模覆盖（未指定时读取持久化偏好，首次默认 `TaskBoardViewMode.checklist`）。
  final TaskBoardViewMode? initialBoardMode;

  /// 掌控视图插槽构建器（缺省时挂载真实 `ControlCockpitView`）。
  final ControlCockpitBuilder? controlCockpitBuilder;

  /// 从对话临时打开时沿用事项页。普通返回不改双模偏好。
  final ({VoidCallback back, VoidCallback showChecklist})? conversationCockpit;

  /// 可选急事状态覆写（测试用；缺省时按宿主待拍板队列实时推导）。
  final bool? hasUrgentAsk;

  const TaskBoardPage({
    super.key,
    this.initialView,
    this.initialDate,
    this.displayMode,
    this.initialBoardMode,
    this.controlCockpitBuilder,
    this.conversationCockpit,
    this.hasUrgentAsk,
  });

  @override
  ConsumerState<TaskBoardPage> createState() => _TaskBoardPageState();
}

class _TaskBoardPageState extends ConsumerState<TaskBoardPage>
    with BackHandlerMixin {
  final GlobalKey<ChecklistDrawerHostState> _drawerHostKey =
      GlobalKey<ChecklistDrawerHostState>();
  final GlobalKey<ClassicChecklistViewState> _classicViewKey =
      GlobalKey<ClassicChecklistViewState>();
  TaskBoardAutomationAdapter? _automationAdapter;

  late TaskBoardViewMode _preferredMode;
  TaskBoardViewMode get _boardMode => widget.conversationCockpit == null
      ? _preferredMode
      : TaskBoardViewMode.cockpit;
  bool _userSwitchedMode = false;
  bool _hasPendingAsk = false;
  bool _hidShellNavigation = false;
  StreamSubscription<List<HostAskEntry>>? _askSubscription;
  String? _appliedView;
  String? _appliedDate;
  bool _appliedInitialParams = false;

  static bool _isPendingAsk(HostAskEntry entry) =>
      entry.isPending && entry.request.eventId.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _hasPendingAsk = HostAskCoordination.instance.currentEntries.any(
      _isPendingAsk,
    );
    _askSubscription = HostAskCoordination.instance.entries.listen((
      List<HostAskEntry> entries,
    ) {
      final bool pending = entries.any(_isPendingAsk);
      if (pending != _hasPendingAsk) {
        setState(() => _hasPendingAsk = pending);
      }
    });
    final TaskBoardViewMode? syncMode = TaskBoardModeStorage.readSync();
    _preferredMode =
        widget.initialBoardMode ?? syncMode ?? TaskBoardViewMode.checklist;
    if (widget.initialBoardMode == null && syncMode == null) {
      unawaited(_loadPersistedBoardMode());
    }
    if (widget.displayMode != TaskDisplayMode.calendar) {
      assert(() {
        final TaskBoardAutomationAdapter adapter = TaskBoardAutomationAdapter(
          ref: ref,
          drawerHostKey: _drawerHostKey,
          classicViewKey: _classicViewKey,
          readBoardModeWire: () => _boardMode.wireValue,
          ensureChecklistMode: () => _setBoardMode(TaskBoardViewMode.checklist),
        );
        _automationAdapter = adapter;
        checklistAutomation = adapter;
        return true;
      }());
    }
  }

  Future<void> _loadPersistedBoardMode() async {
    final TaskBoardViewMode? loaded = await TaskBoardModeStorage.load();
    if (!mounted || _userSwitchedMode || loaded == null) return;
    if (loaded != _preferredMode) setState(() => _preferredMode = loaded);
  }

  void _setBoardMode(TaskBoardViewMode next) {
    _userSwitchedMode = true;
    if (next == TaskBoardViewMode.checklist) {
      widget.conversationCockpit?.showChecklist();
    }
    if (_preferredMode == next) return;
    if (next == TaskBoardViewMode.cockpit) {
      unawaited(_drawerHostKey.currentState?.close());
      _classicViewKey.currentState?.closeSearch();
      final SelectionModeState sel = ref.read(
        selectionModeProvider('task_board'),
      );
      if (sel.isSelectionMode) {
        ref
            .read(selectionModeProvider('task_board').notifier)
            .exitSelectionMode();
      }
    }
    setState(() => _preferredMode = next);
    unawaited(TaskBoardModeStorage.save(next));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_appliedInitialParams) {
      _appliedInitialParams = true;
      final String? v = widget.initialView;
      final String? d = widget.initialDate;
      if (v != null || d != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          ref
              .read(taskBoardViewModelProvider.notifier)
              .applyDeepLinkParams(
                v,
                d,
                applyDisplayMode: widget.displayMode == null,
              );
        });
      }
    }

    final GoRouterState state;
    try {
      state = GoRouterState.of(context);
    } on GoError {
      return;
    }
    final String? view = state.uri.queryParameters['view'];
    final String? date = state.uri.queryParameters['date'];
    if (view == _appliedView && date == _appliedDate) return;
    _appliedView = view;
    _appliedDate = date;
    if (view == null && date == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref
          .read(taskBoardViewModelProvider.notifier)
          .applyDeepLinkParams(view, date);
    });
  }

  @override
  void dispose() {
    unawaited(_askSubscription?.cancel());
    if (_hidShellNavigation) shellNavHidden.value = false;
    assert(() {
      if (_automationAdapter != null &&
          identical(checklistAutomation, _automationAdapter)) {
        checklistAutomation = null;
      }
      return true;
    }());
    super.dispose();
  }

  // ---------- 返回键分层收口（抽屉 → 左滑卡 → 多选态）----------

  @override
  bool get isBackReachable => super.isBackReachable && _hasPageLocalLayer;

  bool get _hasPageLocalLayer {
    if (_drawerHostKey.currentState?.isOpenForAutomation ?? false) return true;
    if (SwipeActionCard.anyExpanded) return true;
    return widget.conversationCockpit != null ||
        _classicViewKey.currentState?.searchOpen == true ||
        (_boardMode == TaskBoardViewMode.checklist &&
            widget.displayMode != TaskDisplayMode.calendar &&
            ref.read(selectionModeProvider('task_board')).isSelectionMode);
  }

  @override
  bool handleBack() {
    final ChecklistDrawerHostState? drawer = _drawerHostKey.currentState;
    if (drawer != null && drawer.isOpenForAutomation) {
      drawer.close();
      return true;
    }
    if (SwipeActionCard.anyExpanded) {
      SwipeActionCard.collapseAll();
      return true;
    }
    final SelectionModeState sel = ref.read(
      selectionModeProvider('task_board'),
    );
    if (sel.isSelectionMode) {
      ref
          .read(selectionModeProvider('task_board').notifier)
          .exitSelectionMode();
      return true;
    }
    if (_classicViewKey.currentState?.searchOpen == true) {
      _classicViewKey.currentState?.closeSearch();
      return true;
    }
    final visit = widget.conversationCockpit;
    if (visit == null) return false;
    visit.back();
    return true;
  }

  void _onChecklistChosen() {
    ref.read(selectionModeProvider('task_board').notifier).exitSelectionMode();
    _classicViewKey.currentState?.closeSearch();
    ref
        .read(taskListViewTypeProvider.notifier)
        .switchView(TaskListViewType.organized);
  }

  Future<void> _openLeadsRoster() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const LeadsRosterPage()),
    );
  }

  void _reconcileChecklistSelection(
    AsyncValue<ChecklistProjection>? old,
    AsyncValue<ChecklistProjection> next,
  ) {
    final prev = old?.value;
    final projection = next.value;
    if (prev == null || projection == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !identical(ref.read(checklistProjectionProvider).value, projection)) {
        return;
      }
      final selection = ref.read(selectionModeProvider('task_board'));
      if (!selection.isSelectionMode) return;
      final selectionNotifier = ref.read(
        selectionModeProvider('task_board').notifier,
      );
      if (prev.scope != projection.scope) {
        selectionNotifier.exitSelectionMode();
      } else {
        final retained = selection.selectedIds
            .where(projection.visible.containsKey)
            .toList();
        if (retained.length != selection.selectedCount) {
          if (retained.isEmpty) {
            selectionNotifier.exitSelectionMode();
          } else {
            selectionNotifier.setAll(retained, selected: true);
          }
        }
      }
    });
  }

  Future<void> _openCreateTaskSheet({required bool isCalendar}) async {
    final DateTime? date = isCalendar
        ? ref.read(calendarFocusDateProvider)
        : null;
    int? listId;
    int? groupId;
    if (!isCalendar &&
        _boardMode == TaskBoardViewMode.checklist &&
        ref.read(taskListViewTypeProvider) == TaskListViewType.organized) {
      final selected = ChecklistSelection.listIdOf(
        ref.read(activeChecklistProvider),
      );
      final lists = ref.read(taskListsProvider).value;
      if (selected != null &&
          lists?.any((item) => item.id == selected) == true) {
        listId = selected;
        final group = ref.read(activeGroupProvider);
        final groups = ref.read(activeListGroupsProvider).value;
        if (group != null &&
            groups?.any(
                  (item) => item.id == group && item.listId == selected,
                ) ==
                true) {
          groupId = group;
        }
      }
    }
    await showNewTaskSheet(
      context,
      ref,
      initialDate: date,
      initialListId: listId,
      initialGroupId: groupId,
    );
  }

  @override
  Widget build(BuildContext context) {
    final directory = DirectoryScope.maybeOf(context);
    final hasDirectory = directory != null;
    // 只在事项目录存在时保持数据流，手势首帧从已有快照构建。
    if (hasDirectory && widget.displayMode != TaskDisplayMode.calendar) {
      ref.listen(taskListsProvider, (_, _) {});
      ref.listen(visibleSmartListsProvider, (_, _) {});
    }
    final SelectionModeState selState = ref.watch(
      selectionModeProvider('task_board'),
    );
    final SelectionModeNotifier notifier = ref.read(
      selectionModeProvider('task_board').notifier,
    );
    final TaskDisplayMode displayMode =
        widget.displayMode ?? ref.watch(taskDisplayModeProvider);
    final TaskBoardState viewState = ref.watch(taskBoardViewModelProvider);
    final TaskListViewType listViewType = ref.watch(taskListViewTypeProvider);

    final bool isCalendar = displayMode == TaskDisplayMode.calendar;
    final bool isChecklistMode =
        !isCalendar && _boardMode == TaskBoardViewMode.checklist;
    final bool selActive = isChecklistMode && selState.isSelectionMode;
    final projection = isChecklistMode
        ? ref.watch(checklistProjectionProvider)
        : null;
    if (isChecklistMode) {
      ref.listen(checklistProjectionProvider, _reconcileChecklistSelection);
      ref.listen<SelectionModeState>(selectionModeProvider('task_board'), (
        SelectionModeState? previous,
        SelectionModeState next,
      ) {
        _hidShellNavigation = next.isSelectionMode;
        shellNavHidden.value = _hidShellNavigation;
      });
    }
    final activeTasks = projection?.value?.visible ?? const <int, Task>{};
    final int selCount = selState.selectedIds
        .where(activeTasks.containsKey)
        .length;

    final isCockpit = !isCalendar && !isChecklistMode;
    final visit = isCockpit ? widget.conversationCockpit : null;
    final fromChat = visit != null;
    final TaskBoardModeSwitcher modeSwitcher = TaskBoardModeSwitcher(
      mode: _boardMode,
      onChanged: _setBoardMode,
      onOpenUrgent: (widget.hasUrgentAsk ?? _hasPendingAsk)
          ? () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const HostAskInboxPage()),
            )
          : null,
    );
    final Widget titleWidget = selActive
        ? Text('已选 $selCount 项')
        : isCalendar
        ? CalendarViewSwitcher(
            current: ref.watch(calendarViewTypeProvider),
            select: ref.read(calendarViewTypeProvider.notifier).switchView,
          )
        : modeSwitcher;
    void createTask() =>
        unawaited(_openCreateTaskSheet(isCalendar: isCalendar));

    List<DirectoryAction> workLinks() => [
      DirectoryAction(
        '全部交办',
        AppIcons.layers,
        () => _setBoardMode(TaskBoardViewMode.cockpit),
        group: '交办的事',
        selected: isCockpit,
      ),
      DirectoryAction('工作区', AppIcons.folder, () async {
        final session = await currentTaskWorkspaceSession();
        if (!context.mounted) return;
        if (session == null) {
          await openComputerWork(context);
          return;
        }
        await Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (_) => ComputerWorkspacesPage(session: session),
          ),
        );
      }, group: '交办的事'),
      DirectoryAction('负责人', AppIcons.users, _openLeadsRoster, group: '交办的事'),
    ];
    final page = PrimaryPageScaffold(
      contentPadding: PageInset.none,
      topBar: AppTopBar(
        centerTitleWhenPossible: true,
        leading: fromChat
            ? AppTopBarButton(
                icon: AppIcons.chevronLeft,
                tooltip: '返回',
                onPressed: visit.back,
                liftSurface: true,
              )
            : selActive
            ? AppTopBarButton(
                icon: AppIcons.close,
                tooltip: '退出多选',
                liftSurface: true,
                onPressed: notifier.exitSelectionMode,
              )
            : hasDirectory
            ? AppTopBarButton(
                icon: AppIcons.panelLeft,
                tooltip: '打开目录',
                liftSurface: true,
                onPressed: directory.attach(
                  context,
                  (close) => Consumer(
                    builder: (_, reader, _) => PartnerDirectory(
                      title: isCalendar ? '日历' : '事项',
                      onClose: close,
                      groupActions: isCalendar
                          ? const <String, Widget>{}
                          : <String, Widget>{
                              if (reader
                                      .watch(taskListsProvider)
                                      .value
                                      ?.isNotEmpty ??
                                  false)
                                '我的清单': DirectoryTool(
                                  key: const ValueKey('directory.list.create'),
                                  icon: AppIcons.add,
                                  tooltip: '新建清单',
                                  onPressed: () =>
                                      createTaskListFromDirectory(context, ref),
                                ),
                            },
                      items: isCalendar
                          ? [
                              DirectoryAction(
                                '添加提醒',
                                AppIcons.calendarPlus,
                                createTask,
                                key: const ValueKey<String>(
                                  LegacyTaskKeys.taskFabCreate,
                                ),
                              ),
                              DirectoryAction(
                                '回到今天',
                                AppIcons.calendarCheck,
                                () => ref
                                    .read(calendarFocusDateProvider.notifier)
                                    .goToToday(),
                              ),
                              if (supportsPhoneSchedules) ...[
                                DirectoryAction(
                                  '定时安排',
                                  AppIcons.clock,
                                  () => openPhoneSchedules(context),
                                  group: '手机自动化',
                                ),
                                DirectoryAction(
                                  '今晚安睡',
                                  AppIcons.moon,
                                  () => openNightSleep(context),
                                  group: '手机自动化',
                                ),
                              ],
                            ]
                          : [
                              DirectoryAction(
                                '告诉伙伴',
                                AppIcons.navConversation,
                                () => openComputerWork(context, create: true),
                              ),
                              if (isCockpit) ...workLinks(),
                              DirectoryAction(
                                '新建待办',
                                AppIcons.add,
                                () => _openCreateTaskSheet(isCalendar: false),
                                group: '我的待办',
                              ),
                              ..._checklistLinks(reader),
                              if (!isCockpit) ...workLinks(),
                            ],
                    ),
                  ),
                ),
              )
            : isChecklistMode
            ? AppTopBarButton(
                icon: AppIcons.menu,
                tooltip: '清单',
                liftSurface: true,
                onPressed: () => _drawerHostKey.currentState?.open(),
              )
            : AppTopBarButton(
                key: isCalendar
                    ? const ValueKey<String>(LegacyTaskKeys.taskFabCreate)
                    : const ValueKey<String>('taskboard.topbar.createTask'),
                icon: AppIcons.add,
                tooltip: isCockpit ? '新交办' : '新建任务',
                liftSurface: true,
                onPressed: isCockpit
                    ? () => openComputerWork(context, create: true)
                    : createTask,
              ),
        title: fromChat ? '掌控看板' : null,
        titleWidget: fromChat ? null : titleWidget,
        rightSlot: isCockpit
            ? AppTopBarRightSlot.dual
            : AppTopBarRightSlot.single,
        trailing: isCockpit
            ? AppTopBarPair(
                left: AppTopBarButton(
                  key: const ValueKey<String>('taskboard.cockpit.leads'),
                  icon: AppIcons.users,
                  tooltip: '负责人',
                  onPressed: _openLeadsRoster,
                ),
                right: AppTopBarButton(
                  key: const ValueKey<String>(
                    'taskboard.topbar.recentMessages',
                  ),
                  icon: AppIcons.bell,
                  tooltip: '最近消息',
                  onPressed: () => ToastInboxDrawer.open(context),
                ),
              )
            : null,
        menuItems: isCockpit
            ? const <AppOverflowMenuItem>[]
            : buildTaskBoardTopBarMenuItems(
                context: context,
                ref: ref,
                selState: selActive ? selState : const SelectionModeState(),
                notifier: notifier,
                selectableIds: activeTasks.keys,
                isCalendar: isCalendar,
                listViewType: listViewType,
                onCreateNewTask: createTask,
              ),
        liftMenuSurface: true,
      ),
      titleWidget: titleWidget,
      body: Column(
        children: <Widget>[
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => Stack(
                children: <Widget>[
                  AnimatedSwitcher(
                    duration: MotionHelper.effectiveDuration(
                      context,
                      PaletteShape.of(context).pageTransition,
                    ),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeOutCubic,
                    child: _buildPrimaryBody(
                      context: context,
                      isCalendar: isCalendar,
                      selState: selState,
                      notifier: notifier,
                      viewState: viewState,
                    ),
                  ),
                  if (!isCalendar &&
                      !selActive &&
                      // The shell Scaffold has already consumed the inherited
                      // inset by this point. This layout still changes size as
                      // the physical keyboard appears.
                      View.of(context).viewInsets.bottom == 0 &&
                      constraints.maxHeight >= PartnerTheme.sizeTouchTarget * 4)
                    const ChecklistBottomFade(),
                ],
              ),
            ),
          ),
          if (selActive)
            buildTaskBoardBatchActionBar(context, ref, selectedCount: selCount),
        ],
      ),
    );

    return ChecklistDrawerHost(
      key: _drawerHostKey,
      swipeEnabled: isChecklistMode && !hasDirectory,
      onSelect: isChecklistMode ? _onChecklistChosen : null,
      child: page,
    );
  }

  Widget _buildPrimaryBody({
    required BuildContext context,
    required bool isCalendar,
    required SelectionModeState selState,
    required SelectionModeNotifier notifier,
    required TaskBoardState viewState,
  }) {
    if (isCalendar) {
      return const Column(
        key: ValueKey<String>('calendar'),
        children: <Widget>[
          TaskBoardCalendarTitle(key: ValueKey('calendar.period')),
          Expanded(child: CalendarMultiView()),
        ],
      );
    }
    if (_boardMode == TaskBoardViewMode.cockpit) {
      final ControlCockpitBuilder? builder = widget.controlCockpitBuilder;
      final Widget cockpitBody = builder != null
          ? builder(context, () => _setBoardMode(TaskBoardViewMode.checklist))
          : ControlCockpitView(
              onSwitchToChecklist: () =>
                  _setBoardMode(TaskBoardViewMode.checklist),
              workAccessChanges:
                  AppRuntimeContainer.instance.remoteAccountRevision,
            );
      return KeyedSubtree(
        key: const ValueKey<String>('cockpit'),
        child: cockpitBody,
      );
    }
    return ClassicChecklistView(
      key: _classicViewKey,
      selState: selState,
      notifier: notifier,
      onCreateTask: () => _openCreateTaskSheet(isCalendar: false),
      viewState: viewState,
    );
  }
}
