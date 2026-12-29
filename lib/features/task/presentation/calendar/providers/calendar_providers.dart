import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/providers/app_providers.dart';
import '../../../../../core/providers/repository_providers.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../../data/database/task_database.dart';

enum CalendarViewType {
  day,
  threeDay,
  weekGrid,
  month,
  year;

  static CalendarViewType? parse(String? raw) => switch (raw) {
    'list' || 'singleDayList' || 'day' => day,
    'threeDay' => threeDay,
    'weekTimeline' || 'week' || 'weekGrid' => weekGrid,
    'month' => month,
    'year' => year,
    _ => null,
  };
}

extension CalendarViewTypeX on CalendarViewType {
  /// 是否为时间轴视图（有 TimeAxis + 可拖拽任务卡片）
  bool get isTimelineView =>
      this == CalendarViewType.day || this == CalendarViewType.threeDay;
}

enum TaskDisplayMode { list, calendar }

class CalendarViewNotifier extends Notifier<CalendarViewType> {
  static const _prefKey = 'calendar_view';

  @override
  CalendarViewType build() {
    final prefs = ref.read(sharedPreferencesProvider);

    final saved = prefs.getString(_prefKey);
    final oldWeek = prefs.getString('week_sub_style');
    final view =
        CalendarViewType.parse(saved) ??
        (oldWeek != null ? CalendarViewType.weekGrid : CalendarViewType.month);
    if (oldWeek != null) prefs.remove('week_sub_style');
    if (oldWeek != null || (saved != null && view.name != saved)) {
      prefs.setString(_prefKey, view.name);
    }
    return view;
  }

  void switchView(CalendarViewType type) {
    state = type;
    final prefs = ref.read(sharedPreferencesProvider);
    prefs.setString(_prefKey, type.name);
  }
}

class TaskDisplayModeNotifier extends Notifier<TaskDisplayMode> {
  static const _prefKey = 'task_display_mode';

  @override
  TaskDisplayMode build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final saved = prefs.getString(_prefKey);
    if (saved != null) {
      return TaskDisplayMode.values.firstWhere(
        (v) => v.name == saved,
        orElse: () => TaskDisplayMode.list,
      );
    }
    return TaskDisplayMode.list;
  }

  void switchMode(TaskDisplayMode mode) {
    state = mode;
    final prefs = ref.read(sharedPreferencesProvider);
    prefs.setString(_prefKey, mode.name);
  }
}

class CalendarFocusDateNotifier extends Notifier<DateTime> {
  @override
  DateTime build() {
    // 只让停留在“今天”的用户跟随日界；正在回看/规划别的日期时保持焦点。
    ref.listen(logicalTodayProvider, (previous, next) {
      if (DateUtils.isSameDay(previous, state)) jumpTo(next);
    });
    return DateUtils.dateOnly(ref.read(logicalTodayProvider));
  }

  void jumpTo(DateTime date) => state = DateUtils.dateOnly(date.toLocal());

  void goToToday() => jumpTo(ref.read(logicalTodayProvider));

  void step(CalendarViewType view, int direction) =>
      jumpTo(stepCalendarDate(state, view, direction));
}

/// 预览和实际翻页按同一条日历规则跨周、月和年，短月停在月末。
DateTime stepCalendarDate(DateTime date, CalendarViewType view, int direction) {
  if (view == CalendarViewType.year || view == CalendarViewType.month) {
    final month =
        date.month + direction * (view == CalendarViewType.year ? 12 : 1);
    final last = DateTime(date.year, month + 1, 0).day;
    return DateTime(date.year, month, date.day.clamp(1, last));
  }
  final days = view == CalendarViewType.weekGrid
      ? 7
      : (view == CalendarViewType.threeDay ? 3 : 1);
  return DateTime(date.year, date.month, date.day + direction * days);
}

final calendarViewTypeProvider =
    NotifierProvider<CalendarViewNotifier, CalendarViewType>(
      CalendarViewNotifier.new,
    );

final taskDisplayModeProvider =
    NotifierProvider<TaskDisplayModeNotifier, TaskDisplayMode>(
      TaskDisplayModeNotifier.new,
    );

/// 清单模式保留 organized 名称以兼容已有偏好和深链。
enum TaskListViewType { kanban, schedule, organized }

class TaskListViewTypeNotifier extends Notifier<TaskListViewType> {
  static const _prefKey = 'task_list_view';

  /// 默认视图：**`organized`（清单）**，不是 `kanban`（看板）。
  ///
  /// ## 为什么改默认（2026-11-10）
  ///
  /// 用户给的参照图是「清单」形态：按逾期/今日/本周分组 + **任务层级树**
  /// （父任务卡内嵌子任务，带缩进与竖线）。
  ///
  /// 而 `kanban` 分支的 `_buildBucket` 是**逐条平铺**、完全不建树
  /// （`task_board_page.dart` 的 `_buildBucket` 里 `tasks.map(...)`）。
  /// 于是默认落在 kanban 时，用户看到的是：
  /// - 三级子任务被平铺成独立卡片，看不出父子关系；
  /// - 「拖拽测试树 B」这张父卡和它的 5 个子项散落在同一屏的不同位置。
  ///
  /// 实测证据：`docs/evidence/screens-2026-11-10-taskboard-live/`。
  ///
  /// ## 已保存偏好优先
  ///
  /// 用户自己切过视图就以偏好为准（下面两个 `if` 先判）。只有**从未选过**
  /// 的新用户/新装才落 `organized`——那正是参照图的形态。
  @override
  TaskListViewType build() {
    final prefs = ref.read(sharedPreferencesProvider);
    final saved = prefs.getString(_prefKey);
    if (saved == 'schedule') return TaskListViewType.schedule;
    if (saved == 'kanban') return TaskListViewType.kanban;
    if (saved == 'organized') return TaskListViewType.organized;
    // 从未选过：默认清单（参照图形态）。
    return TaskListViewType.organized;
  }

  void switchView(TaskListViewType type) {
    if (state == type) return;
    state = type;
    final prefs = ref.read(sharedPreferencesProvider);
    prefs.setString(_prefKey, type.name);
  }
}

final taskListViewTypeProvider =
    NotifierProvider<TaskListViewTypeNotifier, TaskListViewType>(
      TaskListViewTypeNotifier.new,
    );

final calendarFocusDateProvider =
    NotifierProvider<CalendarFocusDateNotifier, DateTime>(
      CalendarFocusDateNotifier.new,
    );

final tasksByDateRangeProvider = StreamProvider.autoDispose
    .family<List<Task>, ({DateTime start, DateTime end})>((ref, range) {
      final repo = ref.watch(tasksRepositoryProvider);
      return repo.watchByDateRangeMerged(range.start, range.end);
    });

final unscheduledTasksProvider = StreamProvider.autoDispose<List<Task>>((ref) {
  final repo = ref.watch(tasksRepositoryProvider);
  return repo.watchUndated();
});

/// 待排期 Sheet 请求计数器。每次点击待排期按钮时递增，
/// 各时间轴视图 ref.listen 此 provider 后弹出 Sheet。
final unscheduledSheetRequestProvider =
    NotifierProvider<UnscheduledSheetRequestNotifier, int>(
      UnscheduledSheetRequestNotifier.new,
    );

class UnscheduledSheetRequestNotifier extends Notifier<int> {
  @override
  int build() => 0;

  void increment() => state++;
}
