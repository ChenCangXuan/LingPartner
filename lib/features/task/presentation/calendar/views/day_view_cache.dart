part of 'day_view.dart';

/// 页码相对日视图的固定起始日。翻页淘汰滚动控制器时一起移除对应计算结果。
class _DayViewCache {
  final _pages = <int, _DayComputeCacheEntry>{};

  void remove(int pageIndex) => _pages.remove(pageIndex);

  /// 任务或筛选结果换了引用，或时间轴起点、每小时高度变化时，重新分组和定位。
  _DayComputeCacheEntry resolve(
    int pageIndex,
    List<Task> tasks,
    FilterResult? filterResult,
    DateTime date,
    int startHour,
    double hourHeight,
  ) {
    final cached = _pages[pageIndex];
    if (cached != null &&
        identical(cached.tasksRef, tasks) &&
        identical(cached.filterResultRef, filterResult) &&
        cached.startHour == startHour &&
        cached.hourHeight == hourHeight) {
      return cached;
    }

    final filteredTasks = TaskFilter.apply(tasks, filterResult);
    final timedTasks = <Task>[];
    final allDayTasks = <Task>[];

    for (final task in filteredTasks) {
      final taskDate = taskDisplayDate(task);
      if (!DateUtils.isSameDay(taskDate, date)) continue;

      if (task.effectiveTimeMode == 'allday' || isCompletedUndated(task)) {
        allDayTasks.add(task);
      } else {
        timedTasks.add(task);
      }
    }

    final topOffsets =
        timedTasks
            .map((t) => parseTimeToHours(t.startTime))
            .whereType<double>()
            .map((h) => (h - startHour) * hourHeight)
            .toList()
          ..sort();

    final entry = _DayComputeCacheEntry(
      tasksRef: tasks,
      filterResultRef: filterResult,
      startHour: startHour,
      hourHeight: hourHeight,
      timedTasks: timedTasks,
      allDayTasks: allDayTasks,
      topOffsets: topOffsets,
    );
    _pages[pageIndex] = entry;
    return entry;
  }
}

class _DayComputeCacheEntry {
  final Object tasksRef;
  final Object? filterResultRef;
  final int startHour;
  final double hourHeight;
  final List<Task> timedTasks;
  final List<Task> allDayTasks;
  final List<double> topOffsets;

  const _DayComputeCacheEntry({
    required this.tasksRef,
    required this.filterResultRef,
    required this.startHour,
    required this.hourHeight,
    required this.timedTasks,
    required this.allDayTasks,
    required this.topOffsets,
  });
}
