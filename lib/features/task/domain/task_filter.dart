import 'package:flutter/material.dart';

import '../../../data/database/task_database.dart';
import '../../../data/models/filter_models.dart';
import '../../../data/models/filter_result.dart';
import './task_time_compat.dart';

/// Shared task filter logic used by both task board page and calendar views.
class TaskFilter {
  /// Apply [filter] to [tasks].
  ///
  /// 标签体系下线后不再有标签维度；其余五个维度（priority/status/dateRange/
  /// timeMode/completedAt）互不依赖。返回新的过滤后列表。
  static List<Task> apply(List<Task> tasks, FilterResult? filter) {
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
      // 筛选按自然日含首尾；避免结束日零点后整天漏掉。已完成、无排期的
      // 任务与日历一样落在完成日；未排期的待办不虚构一个日期。
      final range = filter.dateRange;
      if (range != null) {
        final date =
            task.dueDate ??
            (task.status == 'completed' ? task.completedAt : null);
        if (date == null || !matchesCompletedAtRange(date, range)) return false;
      }
      final timeModeFilter = filter.fieldValues['timeMode'];
      if (timeModeFilter != null &&
          !timeModeFilter.contains(task.effectiveTimeMode)) {
        return false;
      }
      final completedAtSection = filter.fieldValues['completedAt'];
      if (completedAtSection != null && completedAtSection.isNotEmpty) {
        if (task.completedAt == null) return false;
        if (!matchesCompletedAtRange(task.completedAt, range)) return false;
      }
      return true;
    }).toList();
  }

  /// Sort tasks by [sortOption].
  static List<Task> sort(List<Task> tasks, SortOption? sortOption) {
    if (sortOption == null) return tasks;
    final sorted = List<Task>.from(tasks);
    switch (sortOption.field) {
      case 'priority':
        sorted.sort((a, b) {
          final aOrder = _priorityOrder(a.priority);
          final bOrder = _priorityOrder(b.priority);
          return sortOption.direction == SortDirection.asc
              ? aOrder.compareTo(bOrder)
              : bOrder.compareTo(aOrder);
        });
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
    }
    return sorted;
  }

  /// Check if [completedAt] falls within [dateRange].
  /// Returns false if completedAt is null or outside the range.
  /// Range is inclusive of start and end dates.
  static bool matchesCompletedAtRange(
    DateTime? completedAt,
    DateTimeRange? dateRange,
  ) {
    if (completedAt == null) return false;
    if (dateRange == null) return true;
    final day = DateUtils.dateOnly(completedAt.toLocal());
    return !day.isBefore(DateUtils.dateOnly(dateRange.start.toLocal())) &&
        !day.isAfter(DateUtils.dateOnly(dateRange.end.toLocal()));
  }

  static int _priorityOrder(String p) => p == 'high' ? 0 : 1;
}
