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
import '../widgets/calendar_task_card.dart';
import '../widgets/calendar_overlap_summary.dart';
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

class ThreeDayView extends ConsumerStatefulWidget {
  const ThreeDayView({super.key});

  @override
  ConsumerState<ThreeDayView> createState() => _ThreeDayViewState();
}

class _ThreeDayViewState extends ConsumerState<ThreeDayView>
    with SheetDragMixin {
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

  /// 缓存三日任务分组（tasksByDate/allDay）与位置偏移计算，避免每次 build 重复计算
  final Map<int, _ThreeDayComputeCacheEntry> _dayComputeCache = {};

  bool get _isDark => Theme.of(context).brightness == Brightness.dark;

  // -- SheetDragMixin overrides ------------------------------------------------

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
  int get dayCount => 3;
  @override
  List<DateTime> datesFromPageIndex(int pageIndex) {
    final segmentStart = _threeDayStartFromPageIndex(pageIndex);
    return _datesOfSegment(segmentStart);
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

  // ---------------------------------------------------------------------------

  Map<String, Color> get _currentTaskColorMap =>
      ref.read(taskColorMapForCalendarProvider);

  /// 使用 .floor() 而非 ~/ 是因为 floor 向负无穷取整，
  /// 而 ~/ 向零取整，对负差值会产生错误页索引。
  int _computePageIndex(DateTime target) {
    return _initialPage + (DateTime.utc(target.year, target.month, target.day)
        .difference(DateTime.utc(_baseDate.year, _baseDate.month, _baseDate.day)).inDays / 3).floor();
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
        dayCount: 3,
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

  DateTime _threeDayStartFromPageIndex(int index) {
    final offset = index - _initialPage;
    return DateTime(
      _baseDate.year,
      _baseDate.month,
      _baseDate.day + offset * 3,
    );
  }

  List<DateTime> _datesOfSegment(DateTime segmentStart) {
    return List.generate(3, (i) => DateTime(segmentStart.year, segmentStart.month, segmentStart.day + i));
  }

  /// 获取三日任务分组（tasksByDate/allDay）与位置偏移的缓存。
  /// 通过引用比较 tasks/filterResult 与值比较 startHour/hourHeight
  /// 判断依赖是否变化，任一变化则重新计算并更新缓存。
  _ThreeDayComputeCacheEntry _getThreeDayComputeCache(
    int pageIndex,
    List<Task> tasks,
    FilterResult? filterResult,
    List<DateTime> dates,
    int startHour,
    double hourHeight,
  ) {
    final cached = _dayComputeCache[pageIndex];
    if (cached != null &&
        identical(cached.tasksRef, tasks) &&
        identical(cached.filterResultRef, filterResult) &&
        cached.startHour == startHour &&
        cached.hourHeight == hourHeight) {
      return cached;
    }

    final filteredTasks = TaskFilter.apply(tasks, filterResult);
    final tasksByDate = <DateTime, List<_DayTaskSegment>>{};
    final allDayTasks = <Task>[];

    for (final task in filteredTasks) {
      final taskDate = taskDisplayDate(task);
      final key = DateTime(taskDate.year, taskDate.month, taskDate.day);
      if (task.effectiveTimeMode == 'allday' || isCompletedUndated(task)) {
        allDayTasks.add(task);
        continue;
      }

      // 判断是否跨天：range 模式下 endTime < startTime 表示跨到次日
      final startHours = parseTimeToHours(task.startTime);
      final endHours = parseTimeToHours(task.endTime);
      final isCrossDay =
          task.effectiveTimeMode == 'range' &&
          startHours != null &&
          endHours != null &&
          endHours <= startHours;

      if (!isCrossDay) {
        tasksByDate
            .putIfAbsent(key, () => [])
            .add(
              _DayTaskSegment(
                task: task,
                renderStartHours: startHours,
                renderEndHours: endHours,
              ),
            );
      } else {
        tasksByDate
            .putIfAbsent(key, () => [])
            .add(
              _DayTaskSegment(
                task: task,
                renderStartHours: startHours,
                renderEndHours: 24.0,
              ),
            );

        final totalHours = (24.0 - startHours) + endHours;
        final totalDays = (totalHours / 24.0).ceil();

        for (int d = 1; d <= totalDays; d++) {
          final day = DateTime(key.year, key.month, key.day + d);
          final dayKey = DateTime(day.year, day.month, day.day);
          final isLastDay = d == totalDays;
          tasksByDate
              .putIfAbsent(dayKey, () => [])
              .add(
                _DayTaskSegment(
                  task: task,
                  renderStartHours: 0.0,
                  renderEndHours: isLastDay ? endHours : 24.0,
                ),
              );
        }
      }
    }

    final topOffsetsByDay = <int, List<double>>{};
    for (var i = 0; i < dates.length; i++) {
      final dateKey = DateTime(dates[i].year, dates[i].month, dates[i].day);
      final dayList = tasksByDate[dateKey];
      if (dayList != null && dayList.isNotEmpty) {
        topOffsetsByDay[i] =
            dayList
                .map((t) => t.renderStartHours)
                .whereType<double>()
                .map((h) => (h - startHour) * hourHeight)
                .toList()
              ..sort();
      }
    }

    final entry = _ThreeDayComputeCacheEntry(
      tasksRef: tasks,
      filterResultRef: filterResult,
      startHour: startHour,
      hourHeight: hourHeight,
      tasksByDate: tasksByDate,
      allDayTasks: allDayTasks,
      topOffsetsByDay: topOffsetsByDay,
    );
    _dayComputeCache[pageIndex] = entry;
    return entry;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DateTime>(calendarFocusDateProvider, (prev, next) {
      if (prev == null || !DateUtils.isSameDay(prev, next)) {
        if (_isPageChanging) {
          AppLogger.instance.d(
            '[3DayView] ref.listen skipped: _isPageChanging=true, date=$next',
            tag: LogTag.ui,
          );
          return;
        }
        if (!_pageController.hasClients) return;
        final targetPage = _computePageIndex(next);
        final currentPage = _pageController.page?.round() ?? _initialPage;
        if (targetPage != currentPage) {
          AppLogger.instance.i(
            '[3DayView] ref.listen jumpToPage: $currentPage -> $targetPage, date=$next',
            tag: LogTag.ui,
          );
          _pageController.jumpToPage(targetPage);
        }
      }
    });
    ref.listen<int>(unscheduledSheetRequestProvider, (prev, next) {
      if (prev != null && next > prev &&
          ref.read(calendarViewTypeProvider) == CalendarViewType.threeDay) {
        _showUnscheduledSheet();
      }
    });
    final settings = ref.watch(calendarSettingsProvider);
    final taskColorMap = ref.watch(taskColorMapForCalendarProvider);
    final t = CalendarTokens.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hourHeight = t.hourHeight;

    final focusDate = ref.watch(calendarFocusDateProvider);
    final focusSegmentStart = _threeDayStartFromPageIndex(
      _computePageIndex(focusDate),
    );
    final focusDates = _datesOfSegment(focusSegmentStart);
    final focusSegmentEnd = focusDates.last;
    final focusTaskDateCounts = buildTaskDateCounts(TaskFilter.apply(
      ref
              .watch(
                tasksByDateRangeProvider((
                  start: focusSegmentStart,
                  end: focusSegmentEnd,
                )),
              )
              .value ??
          const [],
      ref.watch(moduleFilterResultProvider('task')),
    ));

    return Column(
      children: [
        DateBar(
          key: _dateBarKey,
          dates: focusDates,
          showSelectedState: false,
          today: ref.watch(logicalTodayProvider),
          leftPadding: t.timeAxisWidth + t.timeAxisGap,
          taskCounts: focusTaskDateCounts,
          firstDayOfWeek: ref.read(calendarSettingsProvider).firstDayOfWeek,
          onDateTap: (date) {
            ref.read(calendarFocusDateProvider.notifier).jumpTo(date);
            ref
                .read(calendarViewTypeProvider.notifier)
                .switchView(CalendarViewType.day);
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
                    final segmentStart = _threeDayStartFromPageIndex(index);
                    // 点标题箭头 / 回今天已定好焦点；手势换页时才移动到新段首日。
                    final selected = ref.read(calendarFocusDateProvider);
                    AppLogger.instance.i(
                      '[3DayView] onPageChanged: index=$index, start=$segmentStart',
                      tag: LogTag.ui,
                    );
                    if (_computePageIndex(selected) != index) {
                      ref.read(calendarFocusDateProvider.notifier).jumpTo(segmentStart);
                    }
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
                    final segmentStart = _threeDayStartFromPageIndex(pageIndex);
                    final dates = _datesOfSegment(segmentStart);
                    final segmentEnd = dates.last;
                    final tasksAsync = ref.watch(
                      tasksByDateRangeProvider((
                        start: segmentStart,
                        end: segmentEnd,
                      )),
                    );
                    AppLogger.instance.i(
                      '[3DayView] itemBuilder: pageIndex=$pageIndex, start=$segmentStart, tasksAsync=${tasksAsync.isLoading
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
                          onPressed: () => ref.invalidate(tasksByDateRangeProvider((
                            start: segmentStart, end: segmentEnd,
                          ))),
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
                      final cache = _getThreeDayComputeCache(
                        pageIndex,
                        tasks,
                        filterResult,
                        dates,
                        settings.startHour,
                        hourHeight,
                      );
                      final tasksByDate = cache.tasksByDate;
                      final allDayTasks = cache.allDayTasks;

                      final allDayGrouped = groupAllDayTasksByDate(
                        allDayTasks,
                        dates,
                      );
                      AppLogger.instance.i(
                        '[3DayView] RENDER: pageIndex=$pageIndex, total=${tasks.length}, allDay=${allDayTasks.length}, timed=${tasksByDate.length}, allDayGroupedCounts=${allDayGrouped.map((v) => v.length).toList()}, showAllDay=${settings.showAllDayTasks}',
                        tag: LogTag.ui,
                      );

                      final scrollCtrl = _pageScrollControllers.putIfAbsent(
                        pageIndex,
                        () => ScrollController(),
                      );
                      final taskTopOffsetsByDay = cache.topOffsetsByDay;
                      final clipTopBound =
                          (settings.endHour - settings.startHour) * hourHeight;
                      // 多列共享设置，扩档取全局最早/最晚
                      final allTops = taskTopOffsetsByDay.values
                          .expand((l) => l)
                          .toList();

                      return Column(
                        children: [
                          if (settings.showAllDayTasks)
                            AllDayTaskArea(
                              key: _allDayAreaKeys.putIfAbsent(
                                pageIndex,
                                () =>
                                    GlobalKey(debugLabel: 'allDay_$pageIndex'),
                              ),
                              tasksPerDay: groupAllDayTasksByDate(
                                allDayTasks,
                                dates,
                              ),
                              dayCount: 3,
                              taskColorMap: taskColorMap,
                              todayDayIndex: dates.indexWhere(
                                (d) => DateUtils.isSameDay(
                                  d,
                                  ref.watch(logicalTodayProvider),
                                ),
                              ),
                              highlightedDayIndex:
                                  _dragController?.allDayDragTargetIndex,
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
                              onDragEnd: (task, globalPosition) async {
                                _edgeNavigator?.leaveEdgeZone();
                                // 拖到日期条是「取消落位」（ghost 变灰）：只收起拖拽态，不改任务时间。
                                if (_dragController?.currentZone == DragSourceZone.dateBar ||
                                    _ghostNotifier.value.isCancelled) {
                                  _dragStates.remove(task.id);
                                  _dragController?.resetDragState();
                                  return;
                                }
                                final dayIndex =
                                    _ghostNotifier.value.dayIndex?.clamp(
                                      0,
                                      2,
                                    ) ??
                                    0;
                                final targetDate = dates[dayIndex];
                                if (_dragController?.currentZone ==
                                    DragSourceZone.timeline) {
                                  final stackKey = _taskStackKeys[pageIndex];
                                  final stackRenderBox =
                                      stackKey?.currentContext
                                              ?.findRenderObject()
                                          as RenderBox?;
                                  if (stackRenderBox != null) {
                                    final stackLocalPos = stackRenderBox
                                        .globalToLocal(globalPosition);
                                    final relativeHour = snapToTime(
                                      stackLocalPos.dy,
                                      t.hourHeight,
                                      0,
                                    );
                                    final newHour =
                                        (relativeHour + settings.startHour)
                                            .clamp(0.0, 23.0);
                                    final success =
                                        await CalendarActions.onCrossZoneDrop(
                                          ref: ref,
                                          task: task,
                                          sourceZone: DragSourceZone.allDay,
                                          targetZone: DragSourceZone.timeline,
                                          targetDate: targetDate,
                                          targetHour: newHour,
                                        );
                                    if (success) {
                                      HapticFeedback.mediumImpact();
                                    } else {
                                      if (context.mounted) {
                                        handleTaskUpdateFailure();
                                      }
                                    }
                                  }
                                } else {
                                  final success =
                                      await CalendarActions.onCrossZoneDrop(
                                        ref: ref,
                                        task: task,
                                        sourceZone: DragSourceZone.allDay,
                                        targetZone: DragSourceZone.allDay,
                                        targetDate: targetDate,
                                      );
                                  if (success) {
                                    HapticFeedback.lightImpact();
                                  } else {
                                    if (context.mounted) {
                                      handleTaskUpdateFailure();
                                    }
                                  }
                                }
                                _dragController?.resetDragState();
                              },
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
                                        child: Row(
                                          children: List.generate(dates.length, (
                                            dayIndex,
                                          ) {
                                            final dayTops =
                                                taskTopOffsetsByDay[dayIndex] ??
                                                const <double>[];
                                            final topClipCount = dayTops
                                                .where((t) => t < 0)
                                                .length;
                                            return Expanded(
                                              child: Center(
                                                child: TimelineClipHint(
                                                  direction:
                                                      ClipHintDirection.top,
                                                  clippedCount: topClipCount,
                                                  onExpand: () {
                                                    final target =
                                                        expandStartHour(
                                                          allTops,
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
                                            );
                                          }),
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
                                              borderRadius:
                                                  BorderRadius.circular(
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
                                                child: Row(
                                                  children: dates.map((date) {
                                                    final colIndex = dates.indexOf(date);
                                                    final dateKey = DateTime(
                                                      date.year,
                                                      date.month,
                                                      date.day,
                                                    );
                                                    final dayTasks = tasksByDate[dateKey] ?? [];
                                                        final timeline = CalendarOverlapLayout.compact(
                                                      starts: dayTasks.map((s) => s.renderStartHours).toList(),
                                                      ends: dayTasks.map((s) => s.renderEndHours).toList(),
                                                      minDurationHours: CalendarTaskCard.minPointHeight / hourHeight,
                                                    );

                                                    return Expanded(
                                                      child: Stack(
                                                        clipBehavior: Clip.none,
                                                        children: [
                                                          if (colIndex > 0)
                                                            Positioned(
                                                              left: 0,
                                                              top: 0,
                                                              bottom: 0,
                                                              child: SizedBox(
                                                                width: PartnerTheme.borderWidthThin,
                                                                child: ColoredBox(color: context.tokenColors.dividerSubtle),
                                                              ),
                                                            ),
                                                          HourGridLines(
                                                            lineCount:
                                                                settings
                                                                    .endHour -
                                                                settings
                                                                    .startHour -
                                                                1,
                                                            hourHeight:
                                                                hourHeight,
                                                            lineColor:
                                                                context.tokenColors.dividerSubtle,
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
                                                                if (snappedHour < 0) {
                                                                  return;
                                                                }
                                                                showNewTaskSheet(
                                                                  context,
                                                                  ref,
                                                                  initialDate: date,
                                                                  initialTime: hoursToTimeString(
                                                                    snappedHour.clamp(0.0, 23.75),
                                                                  ),
                                                                );
                                                              },
                                                            ),
                                                          ),
                                                          ...timeline.map((group) {
                                                            final slot = group.slot;
                                                            if (group.members.length > 1) {
                                                              return CalendarOverlapSummary(
                                                                tasks: [for (final i in group.members) dayTasks[i].task],
                                                                date: date, start: group.start!, slot: slot,
                                                                top: (group.start! - settings.startHour) * hourHeight,
                                                                height: (group.end! - group.start!) * hourHeight,
                                                              );
                                                            }
                                                            final segment = dayTasks[group.members.single];
                                                            final task = segment.task;
                                                            final renderStart = segment.renderStartHours;
                                                            final renderEnd = segment.renderEndHours;
                                                            // 归属色（清单 > 分组），与列表/详情同源。
                                                            final color =
                                                                CalendarColorUtils.taskColorOf(
                                                                  task: task,
                                                                  colorMap:
                                                                      taskColorMap,
                                                                  isDark: isDark,
                                                                );

                                                            double top;
                                                            double cardHeight;

                                                            if (renderStart !=
                                                                null) {
                                                              top =
                                                                  (renderStart -
                                                                      settings
                                                                          .startHour) *
                                                                  hourHeight;
                                                              if (task.effectiveTimeMode ==
                                                                      'range' &&
                                                                  renderEnd !=
                                                                      null &&
                                                                  renderEnd >
                                                                      renderStart) {
                                                                cardHeight =
                                                                    (renderEnd -
                                                                        renderStart) *
                                                                    hourHeight;
                                                              } else {
                                                                cardHeight =
                                                                    20.0;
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
                                                              onTap: () =>
                                                                  context.push(
                                                                    '/tasks/detail/${task.id}',
                                                                  ),
                                                              onDragUpdate:
                                                                  (
                                                                    dragTask,
                                                                    globalPosition,
                                                                    delta,
                                                                  ) {
                                                                    _dragController?.handleTimelineDragUpdate(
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
                                                                            _pageController.page?.round() ??
                                                                            _initialPage;
                                                                        final direction =
                                                                            globalPosition.dx <
                                                                                MediaQuery.of(
                                                                                      context,
                                                                                    ).size.width /
                                                                                    2
                                                                            ? -1
                                                                            : 1;
                                                                        _pageController.animateToPage(
                                                                          currentPage +
                                                                              direction,
                                                                          duration: const Duration(
                                                                            milliseconds:
                                                                                300,
                                                                          ),
                                                                          curve:
                                                                              Curves.easeInOut,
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
                                                                      topOffset:
                                                                          current
                                                                              .topOffset,
                                                                      heightOffset:
                                                                          current
                                                                              .heightOffset +
                                                                          deltaY,
                                                                    );
                                                                  }
                                                                });
                                                              },
                                                              onStartTimeDragEnd:
                                                                  (
                                                                    task,
                                                                    newStartHour,
                                                                  ) async {
                                                                    // 新 schema：新时刻合成进 plannedStart，日期保留原值。
                                                                    final base = task.plannedStart ?? DateTime.now();
                                                                    final newStart = DateTime(
                                                                      base.year,
                                                                      base.month,
                                                                      base.day,
                                                                      newStartHour.floor(),
                                                                      ((newStartHour - newStartHour.floor()) * 60).round(),
                                                                    );
                                                                    final updatedTask = task.copyWith(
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
                                                                // 日期沿用 plannedStart 的日期。
                                                                final base = task.plannedStart ?? DateTime.now();
                                                                final newEnd =
                                                                    DateTime(
                                                                  base.year,
                                                                  base.month,
                                                                  base.day,
                                                                  newEndHour.floor(),
                                                                  ((newEndHour - newEndHour.floor()) * 60).round(),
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
                                                              onDragEnd:
                                                                  (
                                                                    task,
                                                                    globalPosition,
                                                                    dragStartTask,
                                                                  ) async {
                                                                    _edgeNavigator
                                                                        ?.leaveEdgeZone();
                                                                    // 拖到日期条是「取消落位」（ghost 变灰）：只收起拖拽态，不改任务时间。
                                                                    if (_dragController?.currentZone == DragSourceZone.dateBar ||
                                                                        _ghostNotifier.value.isCancelled) {
                                                                      _dragStates.remove(task.id);
                                                                      _dragController?.resetDragState();
                                                                      return;
                                                                    }
                                                                    final dayIndex =
                                                                        _ghostNotifier
                                                                            .value
                                                                            .dayIndex
                                                                            ?.clamp(
                                                                              0,
                                                                              2,
                                                                            ) ??
                                                                        0;
                                                                    final targetDate =
                                                                        dates[dayIndex];
                                                                    if (_dragController
                                                                            ?.currentZone ==
                                                                        DragSourceZone
                                                                            .allDay) {
                                                                      final success = await CalendarActions.onCrossZoneDrop(
                                                                        ref:
                                                                            ref,
                                                                        task:
                                                                            task,
                                                                        sourceZone:
                                                                            DragSourceZone.timeline,
                                                                        targetZone:
                                                                            DragSourceZone.allDay,
                                                                        targetDate:
                                                                            targetDate,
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
                                                                        _dragStates.remove(
                                                                          task.id,
                                                                        );
                                                                      });
                                                                      _dragController
                                                                          ?.resetDragState();
                                                                      return;
                                                                    }

                                                                    final settings =
                                                                        ref.read(
                                                                          calendarSettingsProvider,
                                                                        );
                                                                    final stackKey =
                                                                        _taskStackKeys[pageIndex];
                                                                    final stackRenderBox =
                                                                        stackKey?.currentContext?.findRenderObject()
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
                                                                        stackRenderBox.globalToLocal(
                                                                          globalPosition,
                                                                        );
                                                                    final relativeHour =
                                                                        snapToTime(
                                                                          localPos
                                                                              .dy,
                                                                          t.hourHeight,
                                                                          0,
                                                                        );
                                                                    final newHour =
                                                                        relativeHour +
                                                                        settings
                                                                            .startHour;

                                                                    if (newHour >=
                                                                            0 &&
                                                                        newHour <=
                                                                            23) {
                                                                      final success = await CalendarActions.onTimedCardDrop(
                                                                        ref:
                                                                            ref,
                                                                        currentTaskId:
                                                                            task.id,
                                                                        dragStartTask:
                                                                            dragStartTask,
                                                                        targetDate:
                                                                            targetDate,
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
                                                              endHour: settings
                                                                  .endHour,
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
                                                                  ghost.dayIndex !=
                                                                      dates.indexOf(
                                                                        date,
                                                                      )) {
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
                                                                      borderRadius: BorderRadius.circular(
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
                                                      ),
                                                    );
                                                  }).toList(),
                                                ),
                                              ),
                                            ),
                                        ),
                                      ),
                                      Positioned(
                                        left: 0,
                                        right: t.bodyRightMargin,
                                        bottom: 0,
                                        child: Row(
                                          children: List.generate(dates.length, (
                                            dayIndex,
                                          ) {
                                            return Expanded(
                                              child: Center(
                                                child:
                                                    taskTopOffsetsByDay
                                                        .containsKey(dayIndex)
                                                    ? (taskTopOffsetsByDay[dayIndex]!
                                                              .any(
                                                                (t) =>
                                                                    t >
                                                                    clipTopBound,
                                                              )
                                                          ? TimelineClipHint(
                                                              direction:
                                                                  ClipHintDirection
                                                                      .bottom,
                                                              clippedCount:
                                                                  taskTopOffsetsByDay[dayIndex]!
                                                                      .where(
                                                                        (t) =>
                                                                            t >
                                                                            clipTopBound,
                                                                      )
                                                                      .length,
                                                              onExpand: () {
                                                                final target =
                                                                    expandEndHour(
                                                                      allTops,
                                                                      settings
                                                                          .startHour,
                                                                      settings
                                                                          .endHour,
                                                                      hourHeight,
                                                                    );
                                                                ref
                                                                    .read(
                                                                      calendarSettingsProvider
                                                                          .notifier,
                                                                    )
                                                                    .update(
                                                                      settings.copyWith(
                                                                        endHour:
                                                                            target,
                                                                      ),
                                                                    );
                                                              },
                                                            )
                                                          : TimelineScrollHint(
                                                              scrollController:
                                                                  scrollCtrl,
                                                              taskTopOffsets:
                                                                  taskTopOffsetsByDay[dayIndex]!,
                                                              clipTopBound:
                                                                  clipTopBound,
                                                            ))
                                                    : const SizedBox.shrink(),
                                              ),
                                            );
                                          }),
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
              ValueListenableBuilder<Offset?>(
                valueListenable: sheetDragPositionNotifier,
                builder: (context, position, _) {
                  return const SizedBox.shrink();
                },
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
                        color: Theme.of(context).colorScheme.primary.withValues(
                          alpha: PartnerTheme.opacityMedium,
                        ),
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
                        color: Theme.of(context).colorScheme.primary.withValues(
                          alpha: PartnerTheme.opacityMedium,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 跨天任务在单日列中的渲染片段
class _DayTaskSegment {
  final Task task;
  final double? renderStartHours;
  final double? renderEndHours;

  const _DayTaskSegment({
    required this.task,
    this.renderStartHours,
    this.renderEndHours,
  });
}

/// 三日视图任务分组与位置偏移缓存条目。
/// 通过引用比较判断 tasks/filterResult 是否变化，
/// 通过值比较判断 startHour/hourHeight 是否变化。
class _ThreeDayComputeCacheEntry {
  final Object tasksRef;
  final Object? filterResultRef;
  final int startHour;
  final double hourHeight;
  final Map<DateTime, List<_DayTaskSegment>> tasksByDate;
  final List<Task> allDayTasks;
  final Map<int, List<double>> topOffsetsByDay;

  const _ThreeDayComputeCacheEntry({
    required this.tasksRef,
    required this.filterResultRef,
    required this.startHour,
    required this.hourHeight,
    required this.tasksByDate,
    required this.allDayTasks,
    required this.topOffsetsByDay,
  });
}
