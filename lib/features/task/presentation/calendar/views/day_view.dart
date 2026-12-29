import 'package:drift/drift.dart' as drift show Value;
import 'package:flutter/material.dart';

import '../../../../../widgets/common/app_button.dart';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../../core/providers/module_filter_result_provider.dart';
import '../../../../../core/providers/repository_providers.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../data/models/filter_result.dart';
import '../../../domain/task_filter.dart';
import '../../../domain/task_time_compat.dart';
import '../utils/calendar_actions.dart';
import '../utils/calendar_color_utils.dart';
import '../utils/calendar_drag_controller.dart';
import '../utils/calendar_overlap_layout.dart';
import '../utils/calendar_utils.dart';
import '../utils/edge_page_navigator.dart';
import '../utils/scroll_synchronizer.dart';
import '../utils/sheet_drag_mixin.dart';
import '../providers/calendar_providers.dart'
    show
        CalendarViewType,
        calendarViewTypeProvider,
        calendarFocusDateProvider,
        tasksByDateRangeProvider,
        unscheduledTasksProvider,
        unscheduledSheetRequestProvider;
import '../providers/calendar_settings_provider.dart';
import '../widgets/all_day_task_area.dart';
import '../widgets/calendar_overlap_summary.dart';
import '../widgets/calendar_task_card.dart';
import '../widgets/current_time_indicator.dart';
import '../widgets/date_bar.dart';
import '../widgets/hour_grid_lines.dart';
import '../widgets/time_axis.dart';
import '../widgets/timeline_clip_hint.dart';
import '../widgets/timeline_scroll_hint.dart';
import '../widgets/unscheduled_task_sheet.dart';
import '../../organization/checklist_providers.dart'
    show taskColorMapForCalendarProvider;
import '../../../../../core/logging/app_logger.dart';
import '../../task_sheet/task_sheet.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/partner_theme.dart';
import '../../../../../core/theme/smooth_corner.dart';

part 'day_view_cache.dart';

class DayView extends ConsumerStatefulWidget {
  const DayView({super.key});

  @override
  ConsumerState<DayView> createState() => _DayViewState();
}

class _DayViewState extends ConsumerState<DayView> with SheetDragMixin {
  CalendarDragController? _dragController;
  EdgePageNavigator? _edgeNavigator;

  late PageController _pageController;
  late DateTime _baseDate;
  late ScrollController _timeAxisScrollController;
  late ScrollSynchronizer _scrollSynchronizer;

  // 懒建页；从年历钻入多年以后的日期，回到今天也不能落到负页。
  static const int _initialPage = 36525;
  final Map<int, ({double topOffset, double heightOffset})> _dragStates = {};
  final Map<int, GlobalKey> _taskStackKeys = {};
  final Map<int, GlobalKey> _allDayAreaKeys = {};
  final GlobalKey _dateBarKey = GlobalKey();
  final ValueNotifier<DragGhostState> _ghostNotifier = ValueNotifier(
    DragGhostState.empty,
  );
  bool _isPageChanging = false;
  final Map<int, ScrollController> _pageScrollControllers = {};

  final _dayComputeCache = _DayViewCache();

  bool get _isDark => Theme.of(context).brightness == Brightness.dark;

  Map<String, Color> get _currentTaskColorMap =>
      ref.read(taskColorMapForCalendarProvider);

  // -- SheetDragMixin overrides -----------------------------------------------
  @override
  CalendarDragController? get dragController => _dragController;
  @override
  EdgePageNavigator? get edgeNavigator => _edgeNavigator;
  @override
  PageController get pageController => _pageController;
  @override
  int get initialPage => _initialPage;
  @override
  Map<int, GlobalKey> get taskStackKeys => _taskStackKeys;
  @override
  ValueNotifier<DragGhostState> get ghostNotifier => _ghostNotifier;
  @override
  int get dayCount => 1;
  @override
  List<DateTime> datesFromPageIndex(int pageIndex) {
    return [_dateFromPageIndex(pageIndex)];
  }

  @override
  Map<String, Color> get currentTaskColorMap => _currentTaskColorMap;
  @override
  bool get isDark => _isDark;

  void _showUnscheduledSheet() {
    final tasks = ref.read(unscheduledTasksProvider).value ?? [];
    if (tasks.isEmpty) return;
    if (context.mounted) {
      UnscheduledTaskSheet.show(
        // ignore: use_build_context_synchronously
        context,
        ref,
        tasks: tasks,
        isTimelineView: true,
        taskColorMap: currentTaskColorMap,
        onDragInitiated: onSheetDragInitiated,
        onDragUpdate: onSheetDragUpdate,
        onDragEnd: onSheetDragEnd,
      );
    }
  }

  int _computePageIndex(DateTime target) {
    return _initialPage +
        DateTime.utc(target.year, target.month, target.day)
            .difference(
              DateTime.utc(_baseDate.year, _baseDate.month, _baseDate.day),
            )
            .inDays;
  }

  @override
  void initState() {
    super.initState();
    _baseDate = DateUtils.dateOnly(ref.read(calendarFocusDateProvider));
    _pageController = PageController(initialPage: _initialPage);
    _timeAxisScrollController = ScrollController();
    _scrollSynchronizer = ScrollSynchronizer(
      timeAxisScrollController: _timeAxisScrollController,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final t = CalendarTokens.of(context);
      final settings = ref.read(calendarSettingsProvider);
      _dragController = CalendarDragController(
        dayCount: 1,
        ghostNotifier: _ghostNotifier,
        taskStackKeyGetter: () =>
            _taskStackKeys[_pageController.page?.round() ?? _initialPage],
        allDayAreaKeyGetter: () =>
            _allDayAreaKeys[_pageController.page?.round() ?? _initialPage],
        dateBarKeyGetter: () => _dateBarKey,
        hourHeight: t.hourHeight,
        allDayTaskBarHeight: t.allDayTaskBarHeight,
        startHour: settings.startHour,
        cancelGhostColor: context.tokenColors.textTertiary,
      );
      _edgeNavigator = EdgePageNavigator();
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    for (final ctrl in _pageScrollControllers.values) {
      ctrl.dispose();
    }
    _pageScrollControllers.clear();
    _timeAxisScrollController.dispose();
    _ghostNotifier.dispose();
    _edgeNavigator?.dispose();
    disposeSheetDrag();
    super.dispose();
  }

  DateTime _dateFromPageIndex(int index) {
    final offset = index - _initialPage;
    return DateTime(_baseDate.year, _baseDate.month, _baseDate.day + offset);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DateTime>(calendarFocusDateProvider, (prev, next) {
      if (prev == null || !DateUtils.isSameDay(prev, next)) {
        if (_isPageChanging) {
          AppLogger.instance.d(
            '[DayView] ref.listen skipped: _isPageChanging=true, date=$next',
            tag: LogTag.ui,
          );
          return;
        }
        if (!_pageController.hasClients) return;
        final targetPage = _computePageIndex(next);
        final currentPage = _pageController.page?.round() ?? _initialPage;
        if (targetPage != currentPage) {
          AppLogger.instance.i(
            '[DayView] ref.listen jumpToPage: $currentPage -> $targetPage, date=$next',
            tag: LogTag.ui,
          );
          _pageController.jumpToPage(targetPage);
        }
      }
    });
    ref.listen<int>(unscheduledSheetRequestProvider, (prev, next) {
      if (prev != null &&
          next > prev &&
          ref.read(calendarViewTypeProvider) == CalendarViewType.day) {
        _showUnscheduledSheet();
      }
    });
    final settings = ref.watch(calendarSettingsProvider);
    final taskColorMap = ref.watch(taskColorMapForCalendarProvider);
    final t = CalendarTokens.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hourHeight = t.hourHeight;

    final focusDate = ref.watch(calendarFocusDateProvider);
    final focusDateOnly = DateUtils.dateOnly(focusDate);
    final focusTaskDateSet = buildTaskDateSet(
      ref
              .watch(
                tasksByDateRangeProvider((
                  start: focusDateOnly,
                  end: focusDateOnly,
                )),
              )
              .value ??
          const [],
    );

    return Column(
      children: [
        // 顶栏已经显示同一天，页内日期条只在拖拽进行中渲染：
        // 它同时是「拖到日期条 = 取消落位」的投放区，空闲时收起避免与顶栏重复。
        ValueListenableBuilder<DragGhostState>(
          valueListenable: _ghostNotifier,
          builder: (context, ghost, _) {
            if (!ghost.isActive) return const SizedBox.shrink();
            return DateBar(
              key: _dateBarKey,
              dates: [focusDateOnly],
              showSelectedState: false,
              today: ref.watch(logicalTodayProvider),
              leftPadding: t.timeAxisWidth + t.timeAxisGap,
              singleDateMode: true,
              taskDates: focusTaskDateSet,
              firstDayOfWeek: ref.read(calendarSettingsProvider).firstDayOfWeek,
            );
          },
        ),
        Expanded(
          child: Stack(
            children: [
              NotificationListener<ScrollUpdateNotification>(
                onNotification: (notification) {
                  if (notification.metrics.axis == Axis.vertical) {
                    _scrollSynchronizer.onTaskScrollUpdate(
                      notification.metrics.pixels,
                    );
                  }
                  return false;
                },
                child: PageView.builder(
                  controller: _pageController,
                  allowImplicitScrolling: false,
                  physics:
                      _dragStates.isNotEmpty ||
                          (_dragController?.isAllDayDragging ?? false)
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  onPageChanged: (index) {
                    _isPageChanging = true;
                    final date = _dateFromPageIndex(index);
                    AppLogger.instance.i(
                      '[DayView] onPageChanged: index=$index, date=$date',
                      tag: LogTag.ui,
                    );
                    ref.read(calendarFocusDateProvider.notifier).jumpTo(date);
                    final obsoleteKeys = _pageScrollControllers.keys
                        .where((k) => (k - index).abs() > 3)
                        .toList();
                    for (final k in obsoleteKeys) {
                      _pageScrollControllers[k]?.dispose();
                      _pageScrollControllers.remove(k);
                      _taskStackKeys.remove(k);
                      _allDayAreaKeys.remove(k);
                      _dayComputeCache.remove(k);
                    }
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      _isPageChanging = false;
                      final newCtrl = _pageScrollControllers[index];
                      if (newCtrl != null && newCtrl.hasClients) {
                        final newOffset = newCtrl.offset;
                        if (_timeAxisScrollController.hasClients) {
                          _scrollSynchronizer.onTaskScrollUpdate(newOffset);
                        }
                        if (newOffset == 0.0) {
                          if (_timeAxisScrollController.hasClients) {
                            _scrollSynchronizer.onTaskScrollUpdate(
                              newCtrl.offset,
                            );
                          }
                        }
                      }
                    });
                  },
                  itemBuilder: (context, pageIndex) {
                    final date = _dateFromPageIndex(pageIndex);
                    final tasksAsync = ref.watch(
                      tasksByDateRangeProvider((start: date, end: date)),
                    );
                    AppLogger.instance.i(
                      '[DayView] itemBuilder: pageIndex=$pageIndex, date=$date, tasksAsync=${tasksAsync.isLoading
                          ? "loading"
                          : tasksAsync.hasError
                          ? "error:${tasksAsync.error}"
                          : "data(${tasksAsync.value?.length ?? 0})"}',
                      tag: LogTag.ui,
                    );

                    if (tasksAsync.hasError) {
                      return Center(
                        child: AppButton(
                          variant: AppButtonVariant.text,
                          size: AppButtonSize.small,
                          onPressed: () => ref.invalidate(
                            tasksByDateRangeProvider((start: date, end: date)),
                          ),
                          label: '任务加载失败，点此重试',
                        ),
                      );
                    }
                    final tasks = tasksAsync.value ?? const <Task>[];

                    {
                      // Apply filter before splitting into timed/allDay
                      final filterResult = ref.watch(
                        moduleFilterResultProvider('task'),
                      );
                      final cache = _dayComputeCache.resolve(
                        pageIndex,
                        tasks,
                        filterResult,
                        date,
                        settings.startHour,
                        hourHeight,
                      );
                      final timedTasks = cache.timedTasks;
                      final allDayTasks = cache.allDayTasks;
                      final allDayGrouped = groupAllDayTasksByDate(
                        allDayTasks,
                        [date],
                      );
                      AppLogger.instance.i(
                        '[DayView] RENDER: pageIndex=$pageIndex, date=$date, total=${tasks.length}, allDay=${allDayTasks.length}, timed=${timedTasks.length}, allDayGroupedCounts=${allDayGrouped.map((v) => v.length).toList()}, showAllDay=${settings.showAllDayTasks}',
                        tag: LogTag.ui,
                      );

                      final scrollCtrl = _pageScrollControllers.putIfAbsent(
                        pageIndex,
                        () => ScrollController(),
                      );
                      final taskTopOffsets = cache.topOffsets;
                      final clipTopBound =
                          (settings.endHour - settings.startHour) * hourHeight;
                      final topClipCount = taskTopOffsets
                          .where((t) => t < 0)
                          .length;
                      final bottomClipCount = taskTopOffsets
                          .where((t) => t > clipTopBound)
                          .length;

                      return Column(
                        children: [
                          if (settings.showAllDayTasks)
                            AllDayTaskArea(
                              key: _allDayAreaKeys.putIfAbsent(
                                pageIndex,
                                () =>
                                    GlobalKey(debugLabel: 'allDay_$pageIndex'),
                              ),
                              tasksPerDay: [allDayTasks],
                              dayCount: 1,
                              taskColorMap: taskColorMap,
                              ghostNotifier: _ghostNotifier,
                              isDragTarget:
                                  _dragController?.currentZone ==
                                      DragSourceZone.allDay &&
                                  (_dragController?.isAllDayDragging ?? false),
                              onTaskTap: (task) =>
                                  showTaskSheet(context, ref, task.id),
                              onLongPressStart: (task, globalPosition) {
                                _dragController?.startAllDayDrag(
                                  task,
                                  isDark: isDark,
                                  taskColorMap: taskColorMap,
                                );
                              },
                              onDragUpdate: (task, globalPosition, delta) {
                                _dragController?.handleAllDayDragUpdate(
                                  task,
                                  globalPosition,
                                  delta,
                                  isDark: isDark,
                                  taskColorMap: taskColorMap,
                                );
                                _edgeNavigator?.checkEdgeZone(
                                  globalPosition,
                                  MediaQuery.of(context).size,
                                  () {
                                    final currentPage =
                                        _pageController.page?.round() ??
                                        _initialPage;
                                    final direction =
                                        globalPosition.dx <
                                            MediaQuery.of(context).size.width /
                                                2
                                        ? -1
                                        : 1;
                                    _pageController.animateToPage(
                                      currentPage + direction,
                                      duration: const Duration(
                                        milliseconds: 300,
                                      ),
                                      curve: Curves.easeInOut,
                                    );
                                  },
                                );
                              },
                              onDragEnd: onSheetDragEnd,
                              onLongPressEnd: (task) =>
                                  CalendarActions.showTimeEditor(
                                    context,
                                    ref,
                                    task,
                                  ),
                              onOverflowTap: (tasks) =>
                                  CalendarActions.showAllDayOverflowSheet(
                                    context,
                                    ref,
                                    tasks,
                                    taskColorMap: taskColorMap,
                                    onDragInitiated: onSheetDragInitiated,
                                    onSheetDragUpdate: onSheetDragUpdate,
                                    onSheetDragEnd: onSheetDragEnd,
                                    onLongPressEnd: (task) =>
                                        CalendarActions.showTimeEditor(
                                          context,
                                          ref,
                                          task,
                                        ),
                                  ),
                            ),
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                TimeAxis(
                                  startHour: settings.startHour,
                                  endHour: settings.endHour,
                                  hourHeight: hourHeight,
                                  scrollController: _timeAxisScrollController,
                                ),
                                Expanded(
                                  child: Stack(
                                    children: [
                                      Positioned(
                                        left: 0,
                                        right: t.bodyRightMargin,
                                        top: 0,
                                        child: TimelineClipHint(
                                          direction: ClipHintDirection.top,
                                          clippedCount: topClipCount,
                                          onExpand: () {
                                            final target = expandStartHour(
                                              taskTopOffsets,
                                              settings.startHour,
                                              hourHeight,
                                            );
                                            ref
                                                .read(
                                                  calendarSettingsProvider
                                                      .notifier,
                                                )
                                                .update(
                                                  settings.copyWith(
                                                    startHour: target,
                                                  ),
                                                );
                                          },
                                        ),
                                      ),
                                      SingleChildScrollView(
                                        controller: scrollCtrl,
                                        physics:
                                            _dragStates.isNotEmpty ||
                                                (_dragController
                                                        ?.isAllDayDragging ??
                                                    false)
                                            ? const NeverScrollableScrollPhysics()
                                            : null,
                                        child: Padding(
                                          padding: EdgeInsets.only(
                                            right: t.bodyRightMargin,
                                          ),
                                          child: ClipSmoothRect(
                                            borderRadius: BorderRadius.circular(
                                              context.shape.radiusMd,
                                            ),
                                            child: SizedBox(
                                              key: _taskStackKeys.putIfAbsent(
                                                pageIndex,
                                                () => GlobalKey(
                                                  debugLabel:
                                                      'taskStack_$pageIndex',
                                                ),
                                              ),
                                              height:
                                                  (settings.endHour -
                                                      settings.startHour) *
                                                  hourHeight,
                                              child: LayoutBuilder(
                                                builder: (_, constraints) {
                                                  final timeline =
                                                      CalendarOverlapLayout.compact(
                                                        starts: [
                                                          for (final task
                                                              in timedTasks)
                                                            parseTimeToHours(
                                                              task.startTime,
                                                            ),
                                                        ],
                                                        ends: [
                                                          for (final task
                                                              in timedTasks)
                                                            parseTimeToHours(
                                                              task.endTime,
                                                            ),
                                                        ],
                                                        minDurationHours:
                                                            CalendarTaskCard
                                                                .minPointHeight /
                                                            hourHeight,
                                                        maxColumns:
                                                            (constraints.maxWidth /
                                                                    CalendarTaskCard
                                                                        .minTextColumnWidth)
                                                                .floor(),
                                                      );
                                                  return Stack(
                                                    clipBehavior: Clip.none,
                                                    children: [
                                                      HourGridLines(
                                                        lineCount:
                                                            settings.endHour -
                                                            settings.startHour -
                                                            1,
                                                        hourHeight: hourHeight,
                                                        lineColor: context
                                                            .tokenColors
                                                            .dividerSubtle,
                                                      ),
                                                      Positioned.fill(
                                                        child: GestureDetector(
                                                          behavior:
                                                              HitTestBehavior
                                                                  .translucent,
                                                          onTapUp: (details) {
                                                            final dy = details
                                                                .localPosition
                                                                .dy;
                                                            final snappedHour =
                                                                snapToTime(
                                                                  dy,
                                                                  hourHeight,
                                                                  settings
                                                                      .startHour,
                                                                );
                                                            if (snappedHour <
                                                                0) {
                                                              return;
                                                            }
                                                            showNewTaskSheet(
                                                              context,
                                                              ref,
                                                              initialDate: date,
                                                              initialTime:
                                                                  hoursToTimeString(
                                                                    snappedHour
                                                                        .clamp(
                                                                          0.0,
                                                                          23.75,
                                                                        ),
                                                                  ),
                                                            );
                                                          },
                                                        ),
                                                      ),
                                                      ...timeline.map((group) {
                                                        final slot = group.slot;
                                                        final startHours =
                                                            group.start;
                                                        final endHours =
                                                            group.end;
                                                        if (group
                                                                .members
                                                                .length >
                                                            1) {
                                                          return CalendarOverlapSummary(
                                                            tasks: [
                                                              for (final i
                                                                  in group
                                                                      .members)
                                                                timedTasks[i],
                                                            ],
                                                            date: date,
                                                            start: startHours!,
                                                            slot: slot,
                                                            top:
                                                                (startHours -
                                                                    settings
                                                                        .startHour) *
                                                                hourHeight,
                                                            height:
                                                                (endHours! -
                                                                    startHours) *
                                                                hourHeight,
                                                          );
                                                        }
                                                        final task =
                                                            timedTasks[group
                                                                .members
                                                                .single];
                                                        // 归属色（清单 > 分组）。改造前写死中性默认色，
                                                        // 同屏任务卡全是同一种灰，失去分组线索。
                                                        final color =
                                                            CalendarColorUtils.taskColorOf(
                                                              task: task,
                                                              colorMap:
                                                                  taskColorMap,
                                                              isDark: isDark,
                                                            );

                                                        double top;
                                                        double cardHeight;

                                                        if (startHours !=
                                                            null) {
                                                          top =
                                                              (startHours -
                                                                  settings
                                                                      .startHour) *
                                                              hourHeight;
                                                          if (task.effectiveTimeMode ==
                                                                  'range' &&
                                                              endHours !=
                                                                  null &&
                                                              endHours >
                                                                  startHours) {
                                                            cardHeight =
                                                                (endHours -
                                                                    startHours) *
                                                                hourHeight;
                                                          } else {
                                                            cardHeight = 20.0;
                                                          }
                                                        } else {
                                                          top = 0;
                                                          cardHeight = 20.0;
                                                        }

                                                        final dragState =
                                                            _dragStates[task
                                                                .id];
                                                        final effectiveTop =
                                                            top +
                                                            (dragState
                                                                    ?.topOffset ??
                                                                0);
                                                        final effectiveHeight =
                                                            cardHeight +
                                                            (dragState
                                                                    ?.heightOffset ??
                                                                0);

                                                        return CalendarTaskCard(
                                                          task: task,
                                                          overlapSlot: slot,
                                                          color: color,
                                                          top: effectiveTop,
                                                          height:
                                                              effectiveHeight,
                                                          ghostNotifier:
                                                              _ghostNotifier,
                                                          onTap: () => context.push(
                                                            '/tasks/detail/${task.id}',
                                                          ),
                                                          onDragUpdate: (dragTask, globalPosition, delta) {
                                                            _dragController
                                                                ?.handleTimelineDragUpdate(
                                                                  dragTask,
                                                                  globalPosition,
                                                                  delta,
                                                                  cardHeight,
                                                                  isDark:
                                                                      isDark,
                                                                  taskColorMap:
                                                                      taskColorMap,
                                                                );
                                                            _edgeNavigator?.checkEdgeZone(
                                                              globalPosition,
                                                              MediaQuery.of(
                                                                context,
                                                              ).size,
                                                              () {
                                                                final currentPage =
                                                                    _pageController
                                                                        .page
                                                                        ?.round() ??
                                                                    _initialPage;
                                                                final direction =
                                                                    globalPosition
                                                                            .dx <
                                                                        MediaQuery.of(
                                                                              context,
                                                                            ).size.width /
                                                                            2
                                                                    ? -1
                                                                    : 1;
                                                                _pageController.animateToPage(
                                                                  currentPage +
                                                                      direction,
                                                                  duration:
                                                                      const Duration(
                                                                        milliseconds:
                                                                            300,
                                                                      ),
                                                                  curve: Curves
                                                                      .easeInOut,
                                                                );
                                                              },
                                                            );
                                                          },
                                                          onEdgeDragUpdate: (task, isTop, deltaY) {
                                                            setState(() {
                                                              final current =
                                                                  _dragStates[task
                                                                      .id] ??
                                                                  (
                                                                    topOffset:
                                                                        0.0,
                                                                    heightOffset:
                                                                        0.0,
                                                                  );
                                                              if (isTop) {
                                                                _dragStates[task
                                                                    .id] = (
                                                                  topOffset:
                                                                      current
                                                                          .topOffset +
                                                                      deltaY,
                                                                  heightOffset:
                                                                      current
                                                                          .heightOffset -
                                                                      deltaY,
                                                                );
                                                              } else {
                                                                _dragStates[task
                                                                    .id] = (
                                                                  topOffset: current
                                                                      .topOffset,
                                                                  heightOffset:
                                                                      current
                                                                          .heightOffset +
                                                                      deltaY,
                                                                );
                                                              }
                                                            });
                                                          },
                                                          onStartTimeDragEnd: (task, newStartHour) async {
                                                            // 新 schema：新时刻合成进 plannedStart，日期保留原值。
                                                            final base =
                                                                task.plannedStart ??
                                                                DateTime.now();
                                                            final newStart = DateTime(
                                                              base.year,
                                                              base.month,
                                                              base.day,
                                                              newStartHour
                                                                  .floor(),
                                                              ((newStartHour -
                                                                          newStartHour
                                                                              .floor()) *
                                                                      60)
                                                                  .round(),
                                                            );
                                                            final updatedTask =
                                                                task.copyWith(
                                                                  plannedStart:
                                                                      drift.Value(
                                                                        newStart,
                                                                      ),
                                                                );
                                                            await ref
                                                                .read(
                                                                  tasksRepositoryProvider,
                                                                )
                                                                .updateWithVersion(
                                                                  task,
                                                                  updatedTask,
                                                                );
                                                            await CalendarActions.rescheduleReminder(
                                                              ref,
                                                              task.id,
                                                            );
                                                            setState(() {
                                                              _dragStates
                                                                  .remove(
                                                                    task.id,
                                                                  );
                                                            });
                                                          },
                                                          onEndTimeDragEnd: (task, newEndHour) async {
                                                            // 新 schema：新结束时刻合成进 plannedEnd，
                                                            // 日期沿用 plannedStart 的日期（同日时间段）。
                                                            final base =
                                                                task.plannedStart ??
                                                                DateTime.now();
                                                            final newEnd = DateTime(
                                                              base.year,
                                                              base.month,
                                                              base.day,
                                                              newEndHour
                                                                  .floor(),
                                                              ((newEndHour -
                                                                          newEndHour
                                                                              .floor()) *
                                                                      60)
                                                                  .round(),
                                                            );
                                                            final updatedTask =
                                                                task.copyWith(
                                                                  plannedEnd:
                                                                      drift.Value(
                                                                        newEnd,
                                                                      ),
                                                                );
                                                            await ref
                                                                .read(
                                                                  tasksRepositoryProvider,
                                                                )
                                                                .updateWithVersion(
                                                                  task,
                                                                  updatedTask,
                                                                );
                                                            await CalendarActions.rescheduleReminder(
                                                              ref,
                                                              task.id,
                                                            );
                                                            setState(() {
                                                              _dragStates
                                                                  .remove(
                                                                    task.id,
                                                                  );
                                                            });
                                                          },
                                                          onDragEnd: (task, globalPosition, dragStartTask) async {
                                                            _edgeNavigator
                                                                ?.leaveEdgeZone();
                                                            // 拖到日期条是「取消落位」（ghost 变灰）：只收起拖拽态，不改任务时间。
                                                            if (_dragController
                                                                        ?.currentZone ==
                                                                    DragSourceZone
                                                                        .dateBar ||
                                                                _ghostNotifier
                                                                    .value
                                                                    .isCancelled) {
                                                              _dragStates
                                                                  .remove(
                                                                    task.id,
                                                                  );
                                                              _dragController
                                                                  ?.resetDragState();
                                                              return;
                                                            }
                                                            if (_dragController
                                                                    ?.currentZone ==
                                                                DragSourceZone
                                                                    .allDay) {
                                                              final success = await CalendarActions.onCrossZoneDrop(
                                                                ref: ref,
                                                                task: task,
                                                                sourceZone:
                                                                    DragSourceZone
                                                                        .timeline,
                                                                targetZone:
                                                                    DragSourceZone
                                                                        .allDay,
                                                                targetDate:
                                                                    date,
                                                              );
                                                              if (success) {
                                                                HapticFeedback.mediumImpact();
                                                              } else {
                                                                if (context
                                                                    .mounted) {
                                                                  handleTaskUpdateFailure();
                                                                }
                                                              }
                                                              setState(() {
                                                                _dragStates
                                                                    .remove(
                                                                      task.id,
                                                                    );
                                                              });
                                                              _dragController
                                                                  ?.resetDragState();
                                                              return;
                                                            }

                                                            final settings = ref
                                                                .read(
                                                                  calendarSettingsProvider,
                                                                );
                                                            final stackKey =
                                                                _taskStackKeys[pageIndex];
                                                            final stackRenderBox =
                                                                stackKey?.currentContext
                                                                        ?.findRenderObject()
                                                                    as RenderBox?;
                                                            if (stackRenderBox ==
                                                                null) {
                                                              _dragStates
                                                                  .remove(
                                                                    task.id,
                                                                  );
                                                              _dragController
                                                                  ?.resetDragState();
                                                              return;
                                                            }
                                                            final localPos =
                                                                stackRenderBox
                                                                    .globalToLocal(
                                                                      globalPosition,
                                                                    );
                                                            final relativeHour =
                                                                snapToTime(
                                                                  localPos.dy,
                                                                  t.hourHeight,
                                                                  0,
                                                                );
                                                            final newHour =
                                                                relativeHour +
                                                                settings
                                                                    .startHour;

                                                            if (newHour >= 0 &&
                                                                newHour <= 23) {
                                                              final success =
                                                                  await CalendarActions.onTimedCardDrop(
                                                                    ref: ref,
                                                                    currentTaskId:
                                                                        task.id,
                                                                    dragStartTask:
                                                                        dragStartTask,
                                                                    targetDate:
                                                                        date,
                                                                    targetHour:
                                                                        newHour,
                                                                  );
                                                              if (!success &&
                                                                  context
                                                                      .mounted) {
                                                                handleTaskUpdateFailure();
                                                              }
                                                            }
                                                            setState(() {
                                                              _dragStates
                                                                  .remove(
                                                                    task.id,
                                                                  );
                                                            });
                                                            _dragController
                                                                ?.resetDragState();
                                                          },
                                                        );
                                                      }),
                                                      if (DateUtils.isSameDay(
                                                        date,
                                                        DateTime.now(),
                                                      ))
                                                        CurrentTimeIndicator(
                                                          startHour: settings
                                                              .startHour,
                                                          endHour:
                                                              settings.endHour,
                                                          hourHeight:
                                                              hourHeight,
                                                        ),
                                                      ValueListenableBuilder<
                                                        DragGhostState
                                                      >(
                                                        valueListenable:
                                                            _ghostNotifier,
                                                        builder: (context, ghost, _) {
                                                          if (ghost.top ==
                                                                  null ||
                                                              ghost.height ==
                                                                  null ||
                                                              ghost.task ==
                                                                  null ||
                                                              ghost.color ==
                                                                  null ||
                                                              ghost
                                                                  .isInAllDayArea ||
                                                              ghost.dayIndex !=
                                                                  0) {
                                                            return const SizedBox.shrink();
                                                          }
                                                          return Positioned(
                                                            top: ghost.top,
                                                            left: 0,
                                                            right: 0,
                                                            child: CustomPaint(
                                                              painter: DashedBorderPainter(
                                                                color: ghost
                                                                    .color!
                                                                    .withValues(
                                                                      alpha:
                                                                          0.3,
                                                                    ),
                                                                borderRadius:
                                                                    context
                                                                        .shape
                                                                        .radiusXs,
                                                              ),
                                                              child: Container(
                                                                height: ghost
                                                                    .height,
                                                                decoration: smoothDecoration(
                                                                  color: ghost
                                                                      .color!
                                                                      .withValues(
                                                                        alpha:
                                                                            0.3,
                                                                      ),
                                                                  borderRadius:
                                                                      BorderRadius.circular(
                                                                        context
                                                                            .shape
                                                                            .radiusXs,
                                                                      ),
                                                                ),
                                                              ),
                                                            ),
                                                          );
                                                        },
                                                      ),
                                                    ],
                                                  );
                                                },
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left: 0,
                                        right: t.bodyRightMargin,
                                        bottom: 0,
                                        child: bottomClipCount > 0
                                            ? TimelineClipHint(
                                                direction:
                                                    ClipHintDirection.bottom,
                                                clippedCount: bottomClipCount,
                                                onExpand: () {
                                                  final target = expandEndHour(
                                                    taskTopOffsets,
                                                    settings.startHour,
                                                    settings.endHour,
                                                    hourHeight,
                                                  );
                                                  ref
                                                      .read(
                                                        calendarSettingsProvider
                                                            .notifier,
                                                      )
                                                      .update(
                                                        settings.copyWith(
                                                          endHour: target,
                                                        ),
                                                      );
                                                },
                                              )
                                            : TimelineScrollHint(
                                                scrollController: scrollCtrl,
                                                taskTopOffsets: taskTopOffsets,
                                                clipTopBound: clipTopBound,
                                              ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    }
                  },
                ),
              ),
              if (_edgeNavigator?.isInEdgeZone ?? false)
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: CalendarTokens.of(context).edgeGlowWidth,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primary
                            .withValues(alpha: PartnerTheme.opacityMedium),
                      ),
                    ),
                  ),
                ),
              if (_edgeNavigator?.isInEdgeZone ?? false)
                Positioned(
                  right: 0,
                  top: 0,
                  bottom: 0,
                  width: CalendarTokens.of(context).edgeGlowWidth,
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primary
                            .withValues(alpha: PartnerTheme.opacityMedium),
                      ),
                    ),
                  ),
                ),
              ValueListenableBuilder<Offset?>(
                valueListenable: sheetDragPositionNotifier,
                builder: (context, position, _) {
                  return const SizedBox.shrink();
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}
