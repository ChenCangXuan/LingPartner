import 'package:drift/drift.dart' as drift;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/domain/task/task_schedule_shift.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../data/database/task_database.dart';
import '../../../../ui/partner/partner_context_anchor.dart';
import '../../domain/task_organization.dart';
import '../../domain/task_time_of_day.dart';
import '../../services/completion_guard.dart';
import '../../task_undo_provider.dart';

/// 任务表单纯格式化、锚点构造与独立业务动作（新建子任务/复制/分享/删库）。
class TaskSheetActions {
  const TaskSheetActions._();

  /// 草稿「日期 + HH:mm」合成 DateTime；HH:mm 空/非法时取当日零点（= 全天）。
  static DateTime? combineDraft(DateTime? date, String? hhmm) {
    if (date == null) return null;
    final parsed = TaskTimeOfDay.parse(hhmm);
    if (parsed == null) return DateTime(date.year, date.month, date.day);
    return DateTime(date.year, date.month, date.day, parsed.$1, parsed.$2);
  }

  /// 草稿计划结束：结束时刻为空 → 不设结束（null）。
  static DateTime? combineDraftEnd(DateTime? date, String? hhmm) {
    if (date == null) return null;
    final parsed = TaskTimeOfDay.parse(hhmm);
    if (parsed == null) return null;
    return DateTime(date.year, date.month, date.day, parsed.$1, parsed.$2);
  }

  /// 手动选择的截止不晚于开始时，沿用一小时的默认时长，保留跨日日期。
  static DateTime? editedEnd(DateTime? start, DateTime? end) =>
      start != null && end != null && !end.isAfter(start)
      ? start.add(const Duration(hours: 1))
      : end;

  static String endClock(DateTime end) =>
      '${end.hour.toString().padLeft(2, '0')}:'
      '${end.minute.toString().padLeft(2, '0')}';

  static String? endLabel(DateTime start, DateTime? end) {
    if (end == null) return null;
    final time = endClock(end);
    if (DateUtils.isSameDay(start, end)) return time;
    final tomorrow = DateTime(start.year, start.month, start.day + 1);
    final day = DateUtils.isSameDay(tomorrow, end) ? '次日' : formatMonthDay(end);
    return '$day $time';
  }

  /// 按原任务跨越的日历天数调整日期。
  static ({DateTime? start, DateTime? end})? manualSchedule(
    Task task,
    DateTime? date,
    String? start,
    String? end, {
    required bool startEdited,
    required bool endEdited,
  }) {
    if (date == null) return (start: null, end: null);
    final oldStart = task.plannedStart;
    final oldEnd = task.plannedEnd;
    final sameDate = DateUtils.isSameDay(date, oldStart?.toLocal());
    final moved = shiftTaskSchedule(date, oldStart?.toLocal(), oldEnd?.toLocal());

    final plannedStart = startEdited
        ? combineDraft(date, start)
        : sameDate
        ? oldStart
        : moved.start;
    // 调整截止时刻时保留原任务的跨日天数。
    final plannedEnd = endEdited
        ? combineDraftEnd(moved.end ?? date, end)
        : sameDate
        ? oldEnd
        : moved.end;
    if (startEdited || endEdited) {
      return (start: plannedStart, end: editedEnd(plannedStart, plannedEnd));
    }
    if (plannedStart != null &&
        plannedEnd != null &&
        !plannedEnd.isAfter(plannedStart)) {
      return null;
    }
    return (start: plannedStart, end: plannedEnd);
  }

  static String scheduleLabel(DateTime? start, String? clock, DateTime? end) {
    if (start == null) return '未设置时间';
    final first = '${formatMonthDay(start)}${clock == null ? '' : ' $clock'}';
    final last = endLabel(start, end);
    if (last == null || last == clock) return first;
    return DateUtils.isSameDay(start, end) ? '$first–$last' : '$first · $last';
  }

  /// 月-日（`10-27`）：行动条与字段行共用的日期短格式。
  static String formatMonthDay(DateTime d) =>
      '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  /// 星期标签：`周一`…`周日`。
  static String weekdayLabel(DateTime d) {
    const names = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
    return names[(d.weekday - 1).clamp(0, 6)];
  }

  static String listNameOf(int? listId, Map<int, String> names) =>
      listId == null ? '' : (names[listId] ?? '');

  static String groupNameOf(int? groupId, Map<int, String> names) =>
      groupId == null ? '' : (names[groupId] ?? '');

  /// 归属父任务（末行）：单行截断，无父级返回 null。
  static String? parentSummaryOf(int? parentId, List<Task> activeTasks) {
    if (parentId == null) return null;
    for (final row in activeTasks) {
      if (row.id == parentId) {
        return row.title.isEmpty ? '未命名任务' : row.title;
      }
    }
    return '父任务已删除';
  }

  /// 构造「问伙伴」纯 `@[Quote]` 引用锚点。
  static PartnerContextAnchor buildPartnerAnchor(
    Task current, {
    required String editedTitle,
    required String editedBody,
  }) {
    final String titleText = editedTitle.trim().isNotEmpty
        ? editedTitle.trim()
        : (current.title.trim().isEmpty ? '未命名任务' : current.title.trim());
    final String statusText = current.status == 'completed' ? '已完成' : '待完成';
    final priorityText = current.priority == 'high' ? '高优先级' : '常规';
    final StringBuffer subtitle = StringBuffer('$statusText · $priorityText');
    if (current.plannedStart != null) {
      final DateTime local = current.plannedStart!.toLocal();
      subtitle.write(' · ${local.month}月${local.day}日');
    }
    final String bodyText = editedBody.trim().isNotEmpty
        ? editedBody.trim()
        : current.content.trim();
    return PartnerContextAnchor(
      kind: PartnerContextAnchorKind.task,
      targetId: '${current.id}',
      badgeLabel: '任务',
      title: titleText,
      subtitle: subtitle.toString(),
      fallbackSnapshot: bodyText.isEmpty
          ? null
          : (bodyText.length > 200
                ? '${bodyText.substring(0, 200)}…'
                : bodyText),
    );
  }

  /// 新建独立子任务，返回新建的任务 id。
  static Future<int> createChildTask(WidgetRef ref, Task parent) async {
    final repo = ref.read(tasksRepositoryProvider);
    final all = await repo.activeTasks();
    final siblings = all.where((row) => row.parentTaskId == parent.id);
    final siblingOrder = TaskOrganization.appendOrder(siblings);
    return repo.insert(
      TasksCompanion.insert(
        title: '新的子任务',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        status: const drift.Value('pending'),
        priority: const drift.Value('medium'),
        parentTaskId: drift.Value(parent.id),
        siblingOrder: drift.Value(siblingOrder),
        listId: drift.Value(parent.listId),
      ),
    );
  }

  static Future<void> shareTask(Task task) async {
    final String content = [
      task.title,
      if (task.content.isNotEmpty) '',
      if (task.content.isNotEmpty) task.content,
    ].join('\n');
    await SharePlus.instance.share(ShareParams(text: content));
  }

  static Future<void> copyTask(WidgetRef ref, Task task) async {
    await ref.read(taskUndoProvider.notifier).capture('复制任务');
    final repo = ref.read(tasksRepositoryProvider);
    await repo.insert(
      TasksCompanion.insert(
        title: '${task.title}（副本）',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        content: drift.Value(task.content),
        status: drift.Value(task.status),
        priority: drift.Value(task.priority),
        plannedStart: drift.Value(task.plannedStart),
        plannedEnd: drift.Value(task.plannedEnd),
        parentTaskId: drift.Value(task.parentTaskId),
        siblingOrder: drift.Value(task.siblingOrder + 0.5),
        listId: drift.Value(task.listId),
        listGroupId: drift.Value(task.listGroupId),
      ),
    );
  }

  static Future<void> toggleDone({
    required BuildContext context,
    required WidgetRef ref,
    required Task task,
    required Future<void> Function(TasksCompanion patch, {String label})
    onPatch,
  }) async {
    if (task.status == 'completed') {
      await onPatch(
        const TasksCompanion(
          status: drift.Value('pending'),
          completedAt: drift.Value(null),
        ),
      );
      return;
    }
    if (!await confirmCompleteWithGuard(context, ref, task)) return;
    if (task.recurrence != null && task.recurrence!.isNotEmpty) {
      await completeWithSideEffects(ref, task);
      return;
    }
    await onPatch(
      TasksCompanion(
        status: const drift.Value('completed'),
        completedAt: drift.Value(DateTime.now()),
      ),
    );
  }

  /// 状态直改：完成态走完成守卫链，其余直接落库。
  static Future<void> applyStatus({
    required BuildContext context,
    required WidgetRef ref,
    required Task task,
    required String status,
    required Future<void> Function(TasksCompanion patch, {String label})
    onPatch,
  }) async {
    // Abandonment is an explicitly confirmed soft deletion, not a status.
    if (status != 'pending' && status != 'completed') return;
    if (status == task.status) return;
    if (status == 'completed') {
      await toggleDone(
        context: context,
        ref: ref,
        task: task,
        onPatch: onPatch,
      );
      return;
    }
    await onPatch(
      TasksCompanion(
        status: drift.Value(status),
        completedAt: drift.Value(status == 'completed' ? DateTime.now() : null),
      ),
    );
  }
}
