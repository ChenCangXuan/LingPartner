// Task board view model: state + business logic extracted from task_board_page.dart
//
// 构成：
// 1) taskBoardBucketedProvider —— 数据流 Provider（从 page 迁出）
// 2) TaskBoardState —— 页面级 UI 状态（collapsedBuckets / selectedBucket）
// 3) TaskBoardViewModel —— 状态变更 + 数据操作 + 纯函数辅助
//
// 设计原则：
// - 动画 / 滚动控制器留在 page（依赖 TickerProvider / State 生命周期）
// - 需要 BuildContext 的对话框 / Toast 留在 page，ViewModel 只负责数据操作
// - 纯函数（过滤 / 排序 / 分组 / 日期文案）作为 static 方法，便于测试

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../business/task_repository.dart' show ChecklistPlacementResult;
import '../../../core/providers/repository_providers.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/providers/module_filter_result_provider.dart';
import '../../../core/providers/filter_config_provider.dart'
    show saveFilterStateProvider;
import '../../../core/settings/logical_day_settings_provider.dart';
import '../../../data/database/task_database.dart';
import '../../../data/models/filter_models.dart';
import '../../../data/models/filter_result.dart';
import '../../../data/repositories/tasks_repository_adapter.dart'
    show ChecklistTaskPlacement;
import '../domain/task_filter.dart';
import '../domain/task_organization.dart';
import '../domain/task_time_compat.dart';
import '../../../services/foreground_task_service.dart';
import '../../../core/logging/app_logger.dart';
import '../../../services/notification/active_task_notification_service.dart';
import '../../../widgets/common/date_range_selector.dart';
import './calendar/providers/calendar_providers.dart';
import './calendar/utils/calendar_utils.dart';
import '../domain/smart_lists.dart' show SmartLists;
import '../../../services/notification/reminder_scheduler.dart';

part 'checklist_batch_writer.dart';

// —— 数据流 Provider（从 task_board_page.dart 迁出，原 _bucketedProvider / _taskTagsMapProvider） ——

final taskBoardBucketedProvider =
    StreamProvider.autoDispose<Map<String, List<Task>>>((ref) {
      final repo = ref.watch(tasksRepositoryProvider);
      final settings = ref.watch(logicalDaySettingsProvider);
      final logicalToday = ref.watch(logicalTodayProvider);
      return repo.watchBucketed(logicalToday, settings);
    });

// —— State ——

/// TaskBoard 页面级 UI 状态（不可变）。
/// 仅持有原 _TaskBoardPageState 中的页面级字段；任务列表 / 筛选 / 选择模式
/// 仍由各自的 Provider 作为单一真相源管理。
@immutable
class TaskBoardState {
  /// 看板视图中已收起的分桶 key 集合。
  final Set<String> collapsedBuckets;

  /// 当前选中的分桶 key（null 表示"全部"）。
  final String? selectedBucket;

  /// 清单视图当前选中的清单键（smart: 智能清单 id / list: 数字清单 id）。
  final String selectedListKey;

  /// 清单视图中被显式**收起**的任意层级任务 id。
  ///
  /// 默认空集 = 全展开，与参照图（事件结构树整棵树铺开）一致：父子关系
  /// 是清单的核心信息，默认收起会让用户根本看不到层级。
  ///
  /// 记录「收起」而非「展开」还有一个语义好处：新增/新挂的子任务自动可见，
  /// 不需要在每次数据变化时补写展开集合。
  final Set<int> collapsedNodeIds;

  /// 清单视图中已收起的根分组键。
  final Set<String> collapsedGroupKeys;

  const TaskBoardState({
    this.collapsedBuckets = const {},
    this.selectedBucket,
    this.selectedListKey = 'smart:${SmartLists.allOpen}',
    this.collapsedNodeIds = const {},
    this.collapsedGroupKeys = const {},
  });

  TaskBoardState copyWith({
    Set<String>? collapsedBuckets,
    String? selectedBucket,
    bool clearSelectedBucket = false,
    String? selectedListKey,
    Set<int>? collapsedNodeIds,
    Set<String>? collapsedGroupKeys,
  }) {
    return TaskBoardState(
      collapsedBuckets: collapsedBuckets ?? this.collapsedBuckets,
      selectedBucket: clearSelectedBucket
          ? null
          : (selectedBucket ?? this.selectedBucket),
      selectedListKey: selectedListKey ?? this.selectedListKey,
      collapsedNodeIds: collapsedNodeIds ?? this.collapsedNodeIds,
      collapsedGroupKeys: collapsedGroupKeys ?? this.collapsedGroupKeys,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is TaskBoardState &&
        _setEq(collapsedBuckets, other.collapsedBuckets) &&
        selectedBucket == other.selectedBucket &&
        selectedListKey == other.selectedListKey &&
        _setEq(collapsedNodeIds, other.collapsedNodeIds) &&
        _setEq(collapsedGroupKeys, other.collapsedGroupKeys);
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(collapsedBuckets),
    selectedBucket,
    selectedListKey,
    Object.hashAll(collapsedNodeIds),
    Object.hashAll(collapsedGroupKeys),
  );
}

bool _setEq<T>(Set<T> a, Set<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final v in a) {
    if (!b.contains(v)) return false;
  }
  return true;
}

// —— ViewModel ——

class TaskBoardViewModel extends Notifier<TaskBoardState> {
  @override
  TaskBoardState build() => const TaskBoardState();

  // — 状态变更 —

  /// 切换某分桶的收起 / 展开状态。
  /// 收起当前选中分桶时，反向联动把 selectedBucket 重置为 null（"全部"）。
  void toggleBucket(String bucketKey) {
    final collapsed = Set<String>.from(state.collapsedBuckets);
    String? selected = state.selectedBucket;
    if (collapsed.contains(bucketKey)) {
      collapsed.remove(bucketKey);
    } else {
      collapsed.add(bucketKey);
      if (selected == bucketKey) {
        selected = null;
      }
    }
    state = TaskBoardState(
      collapsedBuckets: collapsed,
      selectedBucket: selected,
      selectedListKey: state.selectedListKey,
      collapsedNodeIds: state.collapsedNodeIds,
      collapsedGroupKeys: state.collapsedGroupKeys,
    );
  }

  /// 选择分桶：传入 'all' 或 null 表示"全部"；否则展开对应分桶。
  void selectBucket(String? rawValue) {
    final value = rawValue == 'all' ? null : rawValue;
    final collapsed = Set<String>.from(state.collapsedBuckets);
    if (value != null) {
      collapsed.remove(value);
    }
    state = TaskBoardState(
      collapsedBuckets: collapsed,
      selectedBucket: value,
      selectedListKey: state.selectedListKey,
      collapsedNodeIds: state.collapsedNodeIds,
      collapsedGroupKeys: state.collapsedGroupKeys,
    );
  }

  /// 清单视图：切换当前清单。
  void selectList(String listKey) {
    if (state.selectedListKey == listKey) return;
    state = state.copyWith(selectedListKey: listKey);
  }

  /// 清单视图：展开/收起**任意层级**节点的子树。
  ///
  /// 默认全展开，故这里记录的是「被用户收起」的节点；每层按自身 id 独立
  /// 判断，收起第二层不影响第一层与第三层。
  void toggleNodeCollapsed(int taskId) {
    final next = Set<int>.from(state.collapsedNodeIds);
    if (!next.remove(taskId)) next.add(taskId);
    state = state.copyWith(collapsedNodeIds: next);
  }

  /// 清单视图：展开/收起某个根分组。
  void toggleGroupExpanded(String groupKey) {
    final next = Set<String>.from(state.collapsedGroupKeys);
    if (!next.remove(groupKey)) next.add(groupKey);
    state = state.copyWith(collapsedGroupKeys: next);
  }

  // — 数据操作 —

  /// 应用深链参数：切换日历视图模式 / 列表事件视图 / 跳转焦点日期。
  ///
  /// [applyDisplayMode] 为 false 时不碰全局 `taskDisplayModeProvider`：
  /// 一级导航的清单/日历两个 tab 各自钉死了自己的模式（`TaskBoardPage`
  /// 的 `displayMode` 构造参数），一个 tab 的深链不该把另一个 tab 掰过去，
  /// 也不该把模式写进 SharedPreferences 覆盖用户偏好。
  void applyDeepLinkParams(
    String? initialView,
    String? initialDate, {
    bool applyDisplayMode = true,
  }) {
    if (initialView != null) {
      switch (initialView) {
        case 'organized':
          // v55 清单视图深链入口（自动化与外部跳转用）。
          ref
              .read(taskListViewTypeProvider.notifier)
              .switchView(TaskListViewType.organized);
          if (applyDisplayMode) {
            ref
                .read(taskDisplayModeProvider.notifier)
                .switchMode(TaskDisplayMode.list);
          }
          break;
        default:
          final view = CalendarViewType.parse(initialView);
          if (view != null) {
            ref.read(calendarViewTypeProvider.notifier).switchView(view);
            if (applyDisplayMode) {
              ref
                  .read(taskDisplayModeProvider.notifier)
                  .switchMode(TaskDisplayMode.calendar);
            }
          }
      }
    }
    if (initialDate != null) {
      final parsed = DateTime.tryParse(initialDate);
      if (parsed != null) {
        ref.read(calendarFocusDateProvider.notifier).jumpTo(parsed);
      }
    }
  }

  /// 更新模块筛选的时间范围（与红点分离：直接写入 filterResult）。
  void updateFilterDateRange(
    String moduleKey,
    DateTimeRange? range, {
    String? presetKey,
  }) {
    final current = ref.read(moduleFilterResultProvider(moduleKey));
    final updated = FilterResult(
      fieldValues: current?.fieldValues ?? {},
      dateRange: range,
      datePresetKey: presetKey,
      numberRanges: current?.numberRanges ?? {},
      sortOption: current?.sortOption,
    );
    AppLogger.instance.i(
      '[$moduleKey] updateFilterDateRange: dr=${range != null ? "${range.start.toIso8601String().substring(0, 10)}~${range.end.toIso8601String().substring(0, 10)}" : "null"}, presetKey=$presetKey, fv=${updated.fieldValues.keys.toList()}, hasUserFilter=${updated.hasUserFilter}',
      tag: LogTag.ui,
    );
    ref.read(moduleFilterResultProvider(moduleKey).notifier).update(updated);
    if (updated.hasUserFilter) {
      ref.read(saveFilterStateProvider.notifier).save(moduleKey, updated);
    } else {
      ref.read(saveFilterStateProvider.notifier).clear(moduleKey);
    }
  }

  /// 切换单个任务的完成状态，并同步提醒 / 通知。
  Future<void> toggleCompleteTask(Task task) async {
    final repo = ref.read(tasksRepositoryProvider);
    final wasCompleted = task.status == 'completed';
    final isRecurring = task.recurrence != null && task.recurrence!.isNotEmpty;

    // 循环任务完成：直接调 completeAndRecur 获取新任务 id，便于后续为新任务调度提醒/闹钟
    int? newTaskId;
    if (!wasCompleted && isRecurring) {
      newTaskId = await repo.completeAndRecur(task.id);
    } else {
      await repo.toggleComplete(task.id);
    }

    if (wasCompleted) {
      final updated = await repo.getById(task.id);
      if (updated != null && updated.startTime != null) {
        await ref
            .read(reminderSchedulerProvider)
            .scheduleSingleTaskReminder(updated);
      }
    } else {
      await ref.read(reminderSchedulerProvider).cancelTaskReminder(task.id);
      await ref
          .read(activeTaskNotificationServiceProvider)
          .onTaskCompleted(task.id, ref.read(taskDatabaseProvider));
      // 为新循环任务调度提醒/闹钟（关键修复）
      if (newTaskId != null) {
        final newTask = await repo.getById(newTaskId);
        if (newTask != null) {
          await ref
              .read(reminderSchedulerProvider)
              .scheduleSingleTaskReminder(newTask);
        }
      }
    }
    await ForegroundTaskService.refreshNotification(
      ref.read(taskDatabaseProvider),
    );
  }

  /// 软删除单个任务，并取消提醒 / 刷新通知。
  Future<void> deleteTask(Task task) async {
    await ref.read(tasksRepositoryProvider).softDelete(task.id);
    await ref.read(reminderSchedulerProvider).cancelTaskReminder(task.id);
    await ForegroundTaskService.refreshNotification(
      ref.read(taskDatabaseProvider),
    );
  }

  /// Commit what the user saw, not the inverse of a newer database state.
  Future<ChecklistBatchResult> setChecklistCompletion(Task seen) {
    final writer = _ChecklistBatchWriter(ref);
    return seen.status == 'completed'
        ? writer.reopen(seen)
        : writer.batchComplete({seen.id: seen});
  }

  Future<ChecklistBatchResult> batchComplete(Map<int, Task> expected) =>
      _ChecklistBatchWriter(ref).batchComplete(expected);

  Future<ChecklistBatchResult> batchDelete(Map<int, Task> expected) =>
      _ChecklistBatchWriter(ref).batchDelete(expected);

  /// 批量导出分享内容。抛错时由调用方（page）捕获并提示。
  Future<String> batchShareContent(List<int> ids) async {
    // **本工程没有 Markdown 导出服务**（旧工程的 `mdExportService` 未迁）。
    // 改为按任务行直接拼纯文本：用户要的是"把这些任务发出去"，
    // 内容就在行里，不需要为格式造一个不存在的服务。
    final repo = ref.read(tasksRepositoryProvider);
    final buffer = StringBuffer();
    for (final int id in ids) {
      final TaskRow? t = await repo.getById(id);
      if (t == null) continue;
      buffer.writeln(t.title);
      if (t.content.isNotEmpty) buffer.writeln(t.content);
      buffer.writeln();
    }
    return buffer.toString().trimRight();
  }

  Future<ChecklistBatchResult> batchMoveTasks(
    Map<int, Task> expected,
    DateTime newDate,
  ) => _ChecklistBatchWriter(ref).batchMoveTasks(expected, newDate);

  /// 同清单内按可见相邻行定位，父/组/顺序一起写。
  Future<bool> moveTaskTo({
    required int taskId,
    required int? parentTaskId,
    required int insertIndex,
    int? targetListId,
    int? targetGroupId,
    int? beforeSiblingId,
    int? afterSiblingId,
    bool clearTargetGroup = false,
    bool appendToEnd = false,
    Map<int, int> expectedVersions = const {},
  }) async =>
      (await moveTasksTo(
        ids: [taskId],
        parentTaskId: parentTaskId,
        insertIndex: insertIndex,
        targetListId: targetListId,
        targetGroupId: targetGroupId,
        beforeSiblingId: beforeSiblingId,
        afterSiblingId: afterSiblingId,
        clearTargetGroup: clearTargetGroup,
        appendToEnd: appendToEnd,
        expectedVersions: expectedVersions,
      )) >
      0;

  Future<int> moveTasksTo({
    required List<int> ids,
    required int? parentTaskId,
    required int insertIndex,
    int? targetListId,
    int? targetGroupId,
    int? beforeSiblingId,
    int? afterSiblingId,
    bool clearTargetGroup = false,
    bool appendToEnd = false,
    Map<int, int> expectedVersions = const {},
  }) async => (await placeTasksInChecklist(
    ids: ids,
    parentTaskId: parentTaskId,
    targetListId: targetListId,
    targetGroupId: targetGroupId,
    beforeSiblingId: beforeSiblingId,
    afterSiblingId: afterSiblingId,
    clearTargetGroup: clearTargetGroup,
    appendToEnd: appendToEnd,
    expectedVersions: expectedVersions,
  )).moved;

  Future<ChecklistPlacementResult> placeTasksInChecklist({
    required List<int> ids,
    required int? parentTaskId,
    int? targetListId,
    int? targetGroupId,
    int? beforeSiblingId,
    int? afterSiblingId,
    bool clearTargetGroup = false,
    bool appendToEnd = false,
    Map<int, Task>? layoutWitness,
    Map<int, TaskListGroup>? groupWitness,
    Map<int, int> expectedVersions = const {},
    bool Function()? canApply,
  }) {
    // A UI index is not a storage anchor under filtering or reconciliation.
    return ref
        .read(tasksRepositoryProvider)
        .placeChecklistTasks(
          ids: ids,
          parentId: parentTaskId,
          expectedListId: targetListId,
          groupId: targetGroupId,
          clearGroup: clearTargetGroup,
          beforeSiblingId: beforeSiblingId,
          afterSiblingId: afterSiblingId,
          appendToEnd: appendToEnd,
          expectedVersions: expectedVersions,
          layoutWitness: layoutWitness,
          groupWitness: groupWitness,
          canApply: canApply,
        );
  }

  // — 纯函数辅助（static，便于测试） —

  /// 汇总所有分桶中的任务 id。
  ///
  /// 去重是硬要求：清单视图里同一任务可能随根出现一次又被子树补齐一次
  /// （桶内根 + 跨桶根），全选按 id 集判定，重复 id 会让「全选/取消全选」
  /// 的 isAllSelected 比较失真。
  static List<int> getAllTaskIds(Map<String, List<Task>> bucketed) {
    final ids = <int>{};
    for (final list in bucketed.values) {
      for (final task in list) {
        ids.add(task.id);
      }
    }
    return ids.toList();
  }

  /// 清单视图：把日期桶与「未落入本桶的子任务」合成每个桶的展示任务集。
  ///
  /// 规则（补充裁决）：
  /// - 桶内以根任务为单位，根按 taskGroup 聚类；子任务按 parentTaskId 递归
  ///   挂载，同级按 siblingOrder。
  /// - 子任务自身日期不落该桶时仍随根显示一次（标出自身日期）。
  /// - 根不匹配桶时不因子项凭空出现（子项不会把根拉进桶）。
  ///
  /// [bucketTasks] 为已筛选的桶内任务；[allTasks] 为全量（用于补齐子树）。
  /// 返回「桶内根 + 其完整子树」的任务集（同一任务只出现一次）。
  static List<Task> expandBucketWithDescendants(
    List<Task> bucketTasks,
    List<Task> allTasks,
  ) {
    final byId = <int, Task>{for (final t in allTasks) t.id: t};
    final bucketIds = {for (final t in bucketTasks) t.id};
    final roots = bucketTasks.where((t) {
      // 父级不在桶内的子任务也算展示根（筛选子集的常见形态），
      // 这样它自己不会消失；父级在桶内时随父展示。
      final p = t.parentTaskId;
      return p == null || !bucketIds.contains(p);
    });
    final out = <int, Task>{};
    for (final r in roots) {
      out[r.id] = r;
      for (final id in TaskOrganization.descendantIds(allTasks, r.id)) {
        final child = byId[id];
        if (child != null) out[id] = child;
      }
    }
    // 展示根之外的桶内任务（例如父在桶内但被筛选掉的中间层）兜底保留，
    // 不让任何任务因为补齐逻辑消失。
    for (final t in bucketTasks) {
      out.putIfAbsent(t.id, () => t);
    }
    return out.values.toList();
  }

  /// 清单视图：把任务集按根分组名聚成有序的根节点列表。
  ///
  /// 返回的 map 键为分组键（'' = 未分组），值为该组的根展示节点（含子树）。
  /// 组间顺序：有名字的组按名称升序，未分组固定最后。
  static Map<String, List<TaskDisplayNode>> groupRootsForDisplay(
    List<Task> tasks,
  ) {
    final forest = TaskOrganization.buildDisplayForest(tasks);
    final byGroup = <String, List<TaskDisplayNode>>{};
    for (final node in forest) {
      byGroup
          .putIfAbsent(TaskOrganization.groupKeyOf(node.task), () => [])
          .add(node);
    }
    final keys = byGroup.keys.toList()
      ..sort((a, b) {
        if (a.isEmpty) return 1;
        if (b.isEmpty) return -1;
        return a.compareTo(b);
      });
    return {for (final k in keys) k: byGroup[k]!};
  }

  /// 清单视图：默认收起含子级的根（用户未显式展开过的根）。
  ///
  /// 显式展开过的根记在 [userExpanded] 里，因此这里只补充「有子级且未被展开」
  /// 的根；返回值是应视为收起的 id 集（不改写用户已做的选择）。
  static Set<int> defaultCollapsedRoots(
    Iterable<TaskDisplayNode> nodes, {
    required Set<int> userExpanded,
  }) {
    final out = <int>{};
    for (final node in nodes) {
      if (node.childCount == 0) continue;
      if (userExpanded.contains(node.task.id)) continue;
      out.add(node.task.id);
    }
    return out;
  }

  /// 应用属性筛选（不含 completedAt 日期范围检查，与原 page 实现一致）。
  static List<Task> applyFilter(List<Task> tasks, FilterResult? filter) {
    if (filter == null || filter.isEmpty) return tasks;
    return tasks.where((task) {
      final priorityFilter = filter.fieldValues['priority'];
      if (priorityFilter != null &&
          !priorityFilter.any(
            (value) => (value == 'high') == (task.priority == 'high'),
          )) {
        return false;
      }
      final statusFilter = filter.fieldValues['status'];
      if (statusFilter != null && !statusFilter.contains(task.status)) {
        return false;
      }
      if (filter.dateRange != null && task.dueDate != null) {
        final range = filter.dateRange!;
        if (task.dueDate!.isBefore(range.start) ||
            task.dueDate!.isAfter(range.end)) {
          return false;
        }
      }
      final timeModeFilter = filter.fieldValues['timeMode'];
      if (timeModeFilter != null &&
          !timeModeFilter.contains(task.effectiveTimeMode)) {
        return false;
      }
      final completedAtSection = filter.fieldValues['completedAt'];
      if (completedAtSection != null && completedAtSection.isNotEmpty) {
        if (task.completedAt == null) return false;
      }
      return true;
    }).toList();
  }

  /// 筛选"本周完成"分桶：默认按本周范围，有 dateRange 时按 dateRange。
  static List<Task> filterCompletedBucket(
    List<Task> allCompleted,
    FilterResult? filter,
    DateTime logicalToday,
  ) {
    List<Task> result;
    if (filter != null && filter.dateRange != null) {
      result = allCompleted
          .where(
            (task) => TaskFilter.matchesCompletedAtRange(
              task.completedAt,
              filter.dateRange!,
            ),
          )
          .toList();
    } else {
      final ws = weekStartDate(logicalToday);
      final we = ws.add(const Duration(days: 7));
      final defaultRange = DateTimeRange(
        start: ws,
        end: we.subtract(const Duration(days: 1)),
      );
      result = allCompleted
          .where(
            (task) => TaskFilter.matchesCompletedAtRange(
              task.completedAt,
              defaultRange,
            ),
          )
          .toList();
    }
    if (filter == null) return result;
    result = result.where((task) {
      final priorityFilter = filter.fieldValues['priority'];
      if (priorityFilter != null &&
          !priorityFilter.any(
            (value) => (value == 'high') == (task.priority == 'high'),
          )) {
        return false;
      }
      final statusFilter = filter.fieldValues['status'];
      if (statusFilter != null && !statusFilter.contains(task.status)) {
        return false;
      }
      return true;
    }).toList();
    final completedAtValues = filter.fieldValues['completedAt'];
    if (completedAtValues != null &&
        completedAtValues.isNotEmpty &&
        filter.dateRange != null) {
      result = result
          .where(
            (task) => TaskFilter.matchesCompletedAtRange(
              task.completedAt,
              filter.dateRange!,
            ),
          )
          .toList();
    }
    return result;
  }

  /// 排序任务列表。
  static List<Task> applySort(List<Task> tasks, SortOption? sortOption) {
    if (sortOption == null) return tasks;
    final sorted = List<Task>.from(tasks);
    switch (sortOption.field) {
      case 'priority':
        sorted.sort((a, b) {
          final aOrder = priorityOrder(a.priority);
          final bOrder = priorityOrder(b.priority);
          return sortOption.direction == SortDirection.asc
              ? aOrder.compareTo(bOrder)
              : bOrder.compareTo(aOrder);
        });
        break;
      case 'dueDate':
        sorted.sort((a, b) {
          final aDate = a.dueDate;
          final bDate = b.dueDate;
          if (aDate == null && bDate == null) return 0;
          if (aDate == null) return 1;
          if (bDate == null) return -1;
          return sortOption.direction == SortDirection.asc
              ? aDate.compareTo(bDate)
              : bDate.compareTo(aDate);
        });
        break;
      case 'completedAt':
        sorted.sort((a, b) {
          final aDate = a.completedAt;
          final bDate = b.completedAt;
          if (aDate == null && bDate == null) return 0;
          if (aDate == null) return 1;
          if (bDate == null) return -1;
          return sortOption.direction == SortDirection.asc
              ? aDate.compareTo(bDate)
              : bDate.compareTo(aDate);
        });
        break;
    }
    return sorted;
  }

  static int priorityOrder(String p) => p == 'high' ? 0 : 1;

  /// 按到期日（或完成日）分组，key 为日期字符串或"待排期"。
  static Map<String, List<Task>> groupByDueDate(
    List<Task> tasks, {
    bool completedAtActive = false,
  }) {
    final grouped = <String, List<Task>>{};
    for (final task in tasks) {
      String key;
      if (completedAtActive &&
          task.status == 'completed' &&
          task.completedAt != null) {
        final d = task.completedAt!;
        key =
            'completed_${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
      } else if (task.dueDate != null) {
        key =
            '${task.dueDate!.year}-${task.dueDate!.month.toString().padLeft(2, '0')}-${task.dueDate!.day.toString().padLeft(2, '0')}';
      } else {
        key = '未安排日期';
      }
      grouped.putIfAbsent(key, () => []).add(task);
    }
    final sortedKeys = grouped.keys.toList()..sort();
    return {for (final k in sortedKeys) k: grouped[k]!};
  }

  /// 格式化日期分组标签（今天/明天/昨天均附带日期与星期，消除凌晨跨日歧义）。
  static String formatDateLabel(
    String dateKey, {
    required DateTime logicalToday,
  }) {
    final isCompletedGroup = dateKey.startsWith('completed_');
    final actualKey = isCompletedGroup ? dateKey.substring(10) : dateKey;
    try {
      final parts = actualKey.split('-');
      final date = DateTime(
        int.parse(parts[0]),
        int.parse(parts[1]),
        int.parse(parts[2]),
      );
      final today = LogicalDay.calendarDateOf(logicalToday);
      final target = LogicalDay.calendarDateOf(date);
      final diff = target.difference(today).inDays;
      final String label = switch (diff) {
        0 => LogicalDay.formatBucketHeader('今天', target),
        1 => LogicalDay.formatBucketHeader('明天', target),
        -1 => LogicalDay.formatBucketHeader('昨天', target),
        _ =>
          '${date.month}月${date.day}日 ${LogicalDay.weekdayLabel(date.weekday)}',
      };
      return isCompletedGroup ? '已完成 $label' : label;
    } catch (_) {
      return dateKey;
    }
  }

  /// 计算日程标题文案。
  static String scheduleTitle(DateTimeRange? range, String? presetKey) {
    if (range == null) return '全部任务';
    switch (presetKey) {
      case 'thisWeek':
        return '本周任务';
      case 'nextWeek':
        return '下周任务';
      case 'thisMonth':
        final now = DateTime.now();
        return '${now.month}月任务';
      case 'custom':
        return formatScheduleRangeTitle(range);
    }
    final now = DateTime.now();
    if (isThisWeek(range, now)) return '本周任务';
    if (isNextWeek(range, now)) return '下周任务';
    if (isThisMonth(range, now)) return '${now.month}月任务';
    return formatScheduleRangeTitle(range);
  }

  /// 将日期范围格式化为日程标题文案，如 "3月15日-4月20日任务"。
  static String formatScheduleRangeTitle(DateTimeRange range) {
    final s = range.start;
    final e = range.end;
    if (s.year != e.year) {
      return '${s.year}/${s.month}/${s.day}-${e.year}/${e.month}/${e.day}任务';
    }
    if (s.month != e.month) {
      return '${s.month}月${s.day}日-${e.month}月${e.day}日任务';
    }
    return '${s.month}月${s.day}日-${e.day}日任务';
  }

  static bool isThisWeek(DateTimeRange range, DateTime now) {
    final weekStart = startOfWeek(now);
    final weekEnd = weekStart.add(const Duration(days: 6));
    return sameDay(range.start, weekStart) && sameDay(range.end, weekEnd);
  }

  static bool isNextWeek(DateTimeRange range, DateTime now) {
    final nextWeekStart = startOfWeek(now).add(const Duration(days: 7));
    final nextWeekEnd = nextWeekStart.add(const Duration(days: 6));
    return sameDay(range.start, nextWeekStart) &&
        sameDay(range.end, nextWeekEnd);
  }

  static bool isThisMonth(DateTimeRange range, DateTime now) {
    final monthStart = DateTime(now.year, now.month, 1);
    final monthEnd = DateTime(now.year, now.month + 1, 0);
    return sameDay(range.start, monthStart) && sameDay(range.end, monthEnd);
  }

  static bool sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  static DateTime startOfWeek(DateTime date) {
    final weekday = date.weekday;
    return DateTime(date.year, date.month, date.day - weekday + 1);
  }

  /// 日程标题点击后弹出的日期范围预设。
  static List<DateRangePreset> taskDatePresets({DateTime? logicalToday}) {
    final now = logicalToday ?? DateTime.now();
    return [
      DateRangePreset(label: '本周', range: thisWeekRange(now), key: 'thisWeek'),
      DateRangePreset(label: '下周', range: nextWeekRange(now), key: 'nextWeek'),
      DateRangePreset(
        label: '本月',
        range: thisMonthRange(now),
        key: 'thisMonth',
      ),
      const DateRangePreset(label: '全部', key: 'all'),
    ];
  }

  static DateTimeRange thisWeekRange(DateTime now) {
    final start = startOfWeek(now);
    return DateTimeRange(start: start, end: start.add(const Duration(days: 6)));
  }

  static DateTimeRange nextWeekRange(DateTime now) {
    final start = startOfWeek(now).add(const Duration(days: 7));
    return DateTimeRange(start: start, end: start.add(const Duration(days: 6)));
  }

  static DateTimeRange thisMonthRange(DateTime now) {
    return DateTimeRange(
      start: DateTime(now.year, now.month, 1),
      end: DateTime(now.year, now.month + 1, 0),
    );
  }

  static String priorityLabelForSemantics(String priority) {
    return priority == 'high' ? '高' : '常规';
  }
}

final taskBoardViewModelProvider =
    NotifierProvider<TaskBoardViewModel, TaskBoardState>(
      TaskBoardViewModel.new,
    );

/// 界面只统计真实写成的项；过期与无需更改不是成功写入。
class ChecklistBatchResult {
  int changed = 0;
  int unchanged = 0;
  int stale = 0;
  int reminderErrors = 0;
  final Set<int> failed = <int>{};
}
