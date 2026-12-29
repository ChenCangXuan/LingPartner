import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/providers/module_filter_result_provider.dart';
import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/models/filter_result.dart';
import '../../../../data/models/filter_models.dart';
import '../../domain/smart_lists.dart';
import '../../domain/task_filter.dart';
import '../../domain/task_organization.dart';
import '../../domain/task_time_compat.dart';
import '../calendar/providers/calendar_providers.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart';
import '../task_board_view_model.dart';

enum ChecklistSort {
  manual('手动顺序', null),
  due(
    '截止时间',
    SortOption(field: 'dueDate', label: '截止时间', direction: SortDirection.asc),
  ),
  priority(
    '优先级',
    SortOption(field: 'priority', label: '优先级', direction: SortDirection.asc),
  );

  const ChecklistSort(this.label, this.option);
  final String label;
  final SortOption? option;
}

enum ChecklistStatus {
  standard('默认'),
  pending('未完成'),
  completed('已完成');

  const ChecklistStatus(this.label);
  final String label;
}

typedef ChecklistOptions = ({
  String query,
  ChecklistSort sort,
  ChecklistStatus status,
  String? priority,
});

const defaultChecklistOptions = (
  query: '',
  sort: ChecklistSort.manual,
  status: ChecklistStatus.standard,
  priority: null as String?,
);

class ChecklistOptionsNotifier extends Notifier<ChecklistOptions> {
  @override
  ChecklistOptions build() => defaultChecklistOptions;
  void search(String query) => state = (
    query: query.trim().toLowerCase(),
    sort: state.sort,
    status: state.status,
    priority: state.priority,
  );

  void apply({
    required ChecklistSort sort,
    required ChecklistStatus status,
    required String? priority,
  }) => state = (
    query: state.query,
    sort: sort,
    status: status,
    priority: priority,
  );

  void resetFilters() => apply(
    sort: ChecklistSort.manual,
    status: ChecklistStatus.standard,
    priority: null,
  );
}

final checklistOptionsProvider =
    NotifierProvider<ChecklistOptionsNotifier, ChecklistOptions>(
      ChecklistOptionsNotifier.new,
    );

// 日程日期独立于任务模块的通用筛选，切回分组清单时不改变拖动范围。
final checklistScheduleRangeProvider = moduleFilterResultProvider(
  'task.schedule',
);

/// Only a reading preference; no change to selection scope is persisted.
final checklistAllLevelsProvider =
    NotifierProvider<ChecklistReadingNotifier, bool>(
      ChecklistReadingNotifier.new,
    );

class ChecklistReadingNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void showAll(bool value) => state = value;
}

/// 唯一的显示投影：行、分桶、全选、批操作均用同一批条目。
final checklistProjectionProvider = Provider<AsyncValue<ChecklistProjection>>((
  Ref ref,
) {
  final options = ref.watch(checklistOptionsProvider);
  final view = ref.watch(taskListViewTypeProvider);
  final state = ref.watch(taskBoardViewModelProvider);
  final activeKey = ref.watch(activeChecklistProvider);
  final activeGroup = ref.watch(activeGroupProvider);
  final date = ref.watch(logicalTodayProvider);
  final allLevels = ref.watch(checklistAllLevelsProvider);
  final external = ref.watch(moduleFilterResultProvider('task'));
  final scheduleFilter = view == TaskListViewType.schedule
      ? ref.watch(checklistScheduleRangeProvider)
      : null;
  return ref
      .watch(taskBoardBucketedProvider)
      .whenData(
        (buckets) => ChecklistProjection.build(
          buckets: buckets,
          options: options,
          view: view,
          activeKey: activeKey,
          activeGroup: activeGroup,
          date: date,
          external: external,
          scheduleFilter: scheduleFilter,
          state: state,
          mainItemsFirst: !allLevels,
        ),
      );
});

const checklistBucketOrder = <String>[
  'overdue',
  'today',
  'thisWeek',
  'thisMonth',
  'further',
  'unscheduled',
  'completedThisWeek',
];

final class ChecklistProjection {
  ChecklistProjection._({
    required this.scope,
    required this.all,
    required this.dates,
    required this.depths,
    required this.ambiguous,
    required this.childCounts,
    required this.organized,
    required this.flatBuckets,
    required this.bucketChoices,
    required this.searchRows,
    required this.originGroups,
    required this.visible,
    required this.dragEligible,
    required this.rootOverview,
  });

  // 展开主事项只增加可见行，多选仍按当前清单、分组和筛选范围保留。
  final Object scope;
  Object get dragScope => (scope, rootOverview);
  // Full in-memory shape for gesture witnesses. Never use it as the
  // selection, batch scope or permission to expose additional rows.
  final Map<int, Task> all;
  final Map<int, String> dates;
  final Map<int, int> depths;
  final Set<int> ambiguous;
  final Map<int, ({int done, int total})> childCounts;
  final Map<String, List<TaskDisplayNode>> organized;
  final Map<String, List<Task>> flatBuckets;
  final Map<String, List<Task>> bucketChoices;
  final List<Task> searchRows;
  final Map<int, int> originGroups;
  final Map<int, Task> visible;
  final bool dragEligible;
  final bool rootOverview;

  static ChecklistProjection build({
    required Map<String, List<Task>> buckets,
    required ChecklistOptions options,
    required TaskListViewType view,
    required String activeKey,
    required int? activeGroup,
    required DateTime date,
    required FilterResult? external,
    required TaskBoardState state,
    FilterResult? scheduleFilter,
    bool mainItemsFirst = false,
  }) {
    final namedList = ChecklistSelection.listIdOf(activeKey);
    final smart = ChecklistSelection.smartIdOf(activeKey);
    final group = namedList == null ? null : activeGroup;
    final sort = options.sort.option ?? external?.sortOption;
    final hasExternal = external?.isNotEmpty ?? false;
    final rootOverview =
        mainItemsFirst &&
        namedList != null &&
        view == TaskListViewType.organized &&
        options == defaultChecklistOptions &&
        !hasExternal;
    final scope = (
      view,
      activeKey,
      group,
      view == TaskListViewType.kanban ? state.selectedBucket : null,
      options,
      date,
      external,
      scheduleFilter?.dateRange,
    );

    bool optionMatches(Task task) {
      if (options.priority != null && (task.priority == 'high') != (options.priority == 'high')) {
        return false;
      }
      return switch (options.status) {
        ChecklistStatus.standard => true,
        ChecklistStatus.pending =>
          task.status != 'completed' && task.status != 'dropped',
        ChecklistStatus.completed => task.status == 'completed',
      };
    }

    bool searchMatches(Task task) =>
        task.title.toLowerCase().contains(options.query) ||
        task.content.toLowerCase().contains(options.query);

    List<Task> unique(Iterable<Task> tasks) => <int, Task>{
      for (final t in tasks)
        if (t.deletedAt == null) t.id: t,
    }.values.toList();

    List<Task> sortRows(Iterable<Task> tasks) => _stableSort(tasks, sort);

    const done = 'completed';
    const doneThisWeek = 'completedThisWeek';
    final open = unique(
      buckets.entries
          .where((e) => e.key != done && e.key != doneThisWeek)
          .expand((e) => e.value),
    );
    final completed = unique(<Task>[
      ...?buckets[done],
      ...?buckets[doneThisWeek],
    ]);
    final weekComplete = buckets[doneThisWeek] ?? const <Task>[];
    final wantsDone = options.status == ChecklistStatus.completed;
    final wantsSearch = options.query.isNotEmpty;
    final Map<String, List<TaskDisplayNode>> organized = {};
    final Map<String, List<Task>> flat = {};
    final Map<String, List<Task>> choices = {};
    final Map<int, Task> displayed = {};
    List<Task> search = const [];

    // A completed parent is not a row, but it still participates in
    // ownership, date grouping and cycle detection.
    final Map<int, Task> byId = {
      for (final task in [...open, ...completed]) task.id: task,
    };
    int rootId(Task task) {
      Set<int> visited = {task.id};
      while (task.parentTaskId != null) {
        final parent = byId[task.parentTaskId];
        if (parent == null || !visited.add(parent.id)) break;
        task = parent;
      }
      return task.id;
    }

    final roots = smart == null
        ? const <int>{}
        : SmartLists.aggregateOf(smart, [...open, ...completed], date);
    bool inScope(Task task) {
      if (namedList != null) {
        return task.listId == namedList &&
            (group == null || byId[rootId(task)]?.listGroupId == group);
      }
      return smart == null ||
          roots.contains(task.id) ||
          roots.contains(rootId(task));
    }

    // 只改变排布。日程、看板与清单共用同一个父子归属和已选范围。
    bool inOtherView(Task task) => smart == SmartLists.allOpen || inScope(task);
    switch (view) {
      case TaskListViewType.organized:
        final mayIncludeDone = wantsDone || wantsSearch;
        final all = <Task>[
          ...open.where((task) => task.status != 'dropped'),
          if (mayIncludeDone) ...completed,
        ];
        final scoped = all.where(inScope).toList();
        final rootBuckets = <int, String>{
          for (final key in checklistBucketOrder)
            if (key != doneThisWeek)
              for (final task in buckets[key] ?? const <Task>[]) task.id: key,
        };
        final filtered = TaskFilter.apply(
          scoped,
          external,
        ).where(optionMatches);
        if (wantsSearch) {
          search = sortRows(filtered.where(searchMatches));
        } else if (wantsDone) {
          flat[done] = sortRows(filtered);
        } else {
          final forest = TaskOrganization.buildDisplayForest(filtered);
          for (final node in forest) {
            final key =
                rootBuckets[rootId(node.task)] ??
                rootBuckets[node.task.id] ??
                'unscheduled';
            organized.putIfAbsent(key, () => []).add(node);
          }
          for (final key in checklistBucketOrder) {
            final nodes = organized[key];
            if (nodes == null) continue;
            if (sort != null) organized[key] = _sortTree(nodes, sort);
            void addTree(TaskDisplayNode node) {
              displayed[node.task.id] = node.task;
              if (rootOverview ||
                  state.collapsedNodeIds.contains(node.task.id)) {
                return;
              }
              for (final child in node.children) {
                addTree(child);
              }
            }

            for (final node in organized[key]!) {
              addTree(node);
            }
          }
        }
      case TaskListViewType.kanban:
        final selectedBucket = state.selectedBucket;
        for (final key in checklistBucketOrder) {
          final raw = key == doneThisWeek
              ? (wantsDone ? completed : weekComplete)
              : buckets[key] ?? const <Task>[];
          final matching = key == doneThisWeek && !wantsDone
              ? TaskBoardViewModel.filterCompletedBucket(
                  TaskFilter.apply(raw, external),
                  null,
                  date,
                )
              : TaskFilter.apply(raw, external);
          choices[key] = sortRows(
            unique(matching).where(inOtherView).where(optionMatches),
          );
        }
        for (final entry in choices.entries) {
          if (selectedBucket == null || selectedBucket == entry.key) {
            flat[entry.key] = entry.value;
          }
        }
        if (wantsSearch) {
          search = unique(flat.values.expand((x) => x))
              .where(searchMatches)
              .toList();
        }
      case TaskListViewType.schedule:
        final filters = external?.fieldValues ?? const <String, Set<String>>{};
        final includesLegacyCompletion =
            filters['completedAt']?.isNotEmpty == true ||
            filters['status']?.contains(done) == true;
        final scopedOpen = TaskFilter.apply(open, external);
        final scopedDone = TaskFilter.apply(completed, external);
        final candidates = unique([
          ...scopedOpen,
          if (wantsDone || wantsSearch || includesLegacyCompletion)
            ...scopedDone
          else
            ...TaskFilter.apply(weekComplete, external),
        ]);
        final rows = sortRows(
          TaskFilter.apply(
            candidates,
            scheduleFilter,
          ).where(inOtherView).where(optionMatches),
        );
        if (wantsSearch) {
          search = rows.where(searchMatches).toList();
        } else {
          flat.addAll(
            TaskBoardViewModel.groupByDueDate(
              rows,
              completedAtActive: filters['completedAt']?.isNotEmpty == true,
            ),
          );
        }
    }

    final all = {
      for (final task in [...open, ...completed]) task.id: task,
    };
    final originGroups = <int, int>{};
    final depths = <int, int>{};
    final counts = <int, ({int done, int total})>{};
    for (final task in all.values) {
      final p = task.parentTaskId;
      if (p != null) {
        final existing = counts[p] ?? (done: 0, total: 0);
        counts[p] = (
          done: existing.done + (task.status == 'completed' ? 1 : 0),
          total: existing.total + 1,
        );
      }
      final visited = <int>{};
      var cursor = task;
      while (cursor.parentTaskId != null && visited.add(cursor.id)) {
        final next = all[cursor.parentTaskId];
        if (next == null) break;
        cursor = next;
      }
      depths[task.id] = visited.length;
      if (cursor.listGroupId case final group?) originGroups[task.id] = group;
    }
    if (wantsSearch) {
      displayed.addEntries(search.map((task) => MapEntry(task.id, task)));
    } else {
      for (final bucket in flat.entries) {
        if (view == TaskListViewType.kanban &&
            state.collapsedBuckets.contains(bucket.key)) {
          continue;
        }
        displayed.addEntries(
          bucket.value.map((task) => MapEntry(task.id, task)),
        );
      }
    }

    final labels = <String, int>{};
    final ambiguous = <int>{};
    for (final task in displayed.values) {
      final name = task.title.trim().toLowerCase();
      final previous = labels[name];
      if (previous != null) ambiguous.addAll([previous, task.id]);
      labels[name] = task.id;
    }
    return ChecklistProjection._(
      scope: scope,
      all: all,
      depths: depths,
      ambiguous: ambiguous,
      childCounts: counts,
      dates: {
        for (final e in buckets.entries)
          for (final task in e.value) task.id: e.key,
      },
      organized: organized,
      flatBuckets: flat,
      bucketChoices: choices,
      searchRows: search,
      originGroups: originGroups,
      visible: displayed,
      rootOverview: rootOverview,
      dragEligible:
          view == TaskListViewType.organized &&
          !wantsSearch &&
          sort == null &&
          !hasExternal &&
          options.priority == null &&
          options.status == ChecklistStatus.standard,
    );
  }

  static List<Task> _stableSort(Iterable<Task> tasks, SortOption? sort) {
    if (sort == null) return tasks.toList();
    int compareDate(DateTime? a, DateTime? b) {
      if (a == null) return b == null ? 0 : 1;
      if (b == null) return -1;
      final c = a.compareTo(b);
      return sort.direction == SortDirection.asc ? c : -c;
    }

    final ordered = tasks.indexed.toList()
      ..sort((left, right) {
        final (i, a) = left;
        final (j, b) = right;
        final p = TaskBoardViewModel.priorityOrder(a.priority)
            .compareTo(TaskBoardViewModel.priorityOrder(b.priority));
        final c = switch (sort.field) {
          'dueDate' => compareDate(a.dueDate, b.dueDate),
          'completedAt' => compareDate(a.completedAt, b.completedAt),
          'priority' => sort.direction == SortDirection.asc ? p : -p,
          _ => 0,
        };
        return c == 0 ? i.compareTo(j) : c;
      });
    return ordered.map((entry) => entry.$2).toList();
  }

  static List<TaskDisplayNode> _sortTree(
    List<TaskDisplayNode> nodes,
    SortOption sort,
  ) {
    final byId = {for (final node in nodes) node.task.id: node};
    return [
      for (final task in _stableSort(nodes.map((node) => node.task), sort))
        TaskDisplayNode(
          task: task,
          depth: byId[task.id]!.depth,
          childCount: byId[task.id]!.childCount,
          children: _sortTree(byId[task.id]!.children, sort),
        ),
    ];
  }
}
