import '../../../../../core/domain/task/task_schedule_shift.dart';

import 'package:drift/drift.dart' as drift show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../app/runtime/app_runtime_container.dart';
import '../../../../../ui/partner/partner_context_anchor.dart';
import '../../../services/completion_guard.dart';
import '../../../../../core/providers/repository_providers.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_time_compat.dart';
import './calendar_color_utils.dart';
import './calendar_utils.dart';
import '../widgets/calendar_task_bar.dart';
import '../widgets/task_time_editor.dart';
import '../../../../../services/foreground_task_service.dart';
import '../../../../../core/logging/app_logger.dart';
import '../../../../../widgets/common/app_action_sheet.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_toast.dart';
import '../../../../../widgets/common/app_confirm_dialog.dart';
import '../../../../../widgets/common/app_date_time_picker.dart';
import '../../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../task_sheet/task_sheet.dart';
import '../../../../../services/notification/reminder_scheduler.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

class CalendarActions {
  /// 使用与日历同源的日期选择器移动清单的选中任务；不写库。
  static Future<DateTime?> pickChecklistBatchDate(BuildContext context) {
    return AppDatePicker.show(
      context,
      title: '批量改期',
      initialDate: DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime(2030),
    );
  }

  /// 把「原日期 + 新 HH:mm 时刻」合成 plannedStart/plannedEnd 的新值。
  ///
  /// 旧写侧写 dueDate/startTime/endTime 三列；新 schema 只有两列
  /// plannedStart/plannedEnd。TaskTimeEditor 的回调给 HH:mm 串，
  /// 这里保留任务原有的日期事实（无日期则用今天）再拼时刻。
  /// [hhmm] 为 null（无结束时刻）时返回 null。
  static DateTime? _composeWithTime(DateTime? original, String? hhmm) {
    if (hhmm == null) return null;
    final parts = hhmm.split(':');
    final h = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 0;
    final m = parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0;
    final base = original ?? DateTime.now();
    return DateTime(base.year, base.month, base.day, h, m);
  }

  static void showTimeEditor(
    BuildContext context,
    WidgetRef ref,
    Task task, {
    String title = '调整时间',
  }) {
    TaskTimeEditor.show(
      context,
      title: title,
      task: task,
      onConfirm: (startTime, endTime, timeMode) async {
        final baseDate = task.plannedStart ?? DateTime.now();
        final updatedTask = task.copyWith(
          plannedStart: drift.Value(_composeWithTime(baseDate, startTime)!),
          plannedEnd: endTime != null
              ? drift.Value(_composeWithTime(baseDate, endTime))
              : const drift.Value.absent(),
        );
        await ref
            .read(tasksRepositoryProvider)
            .updateWithVersion(task, updatedTask);
        await rescheduleReminder(ref, task.id);
      },
    );
  }

  static void showAllDayOverflowSheet(
    BuildContext context,
    WidgetRef ref,
    List<Task> tasks, {
    String title = '无时间任务',
    void Function(
      Task task,
      int pointerId,
      Offset globalPosition,
      VoidCallback closeSheet,
      VoidCallback hideSheet,
    )?
    onDragInitiated,
    void Function(Task task, Offset globalPosition, Offset delta)?
    onSheetDragUpdate,
    void Function(Task task, Offset globalPosition)? onSheetDragEnd,
    void Function(Task task)? onLongPressEnd,
    Map<String, Color>? taskColorMap,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    int? activePointerId;
    bool dragTransferred = false;

    // Controls BottomSheet content visibility. When the drag leaves the sheet,
    // we make content invisible (Opacity 0) instead of popping the route,
    // because Navigator.pop generates a PointerCancelEvent that kills the drag.
    final sheetOpacity = ValueNotifier<double>(1.0);

    final hasDrag = onDragInitiated != null;
    final taskList = Column(
      mainAxisSize: MainAxisSize.min,
      children: tasks.map((task) {
        final color = CalendarColorUtils.taskColorFromList(
          listGroupId: task.listGroupId,
          listId: task.listId,
          colorMap: taskColorMap ?? const <String, Color>{},
          isDark: isDark,
        );
        return Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Listener(
            onPointerDown: (event) => activePointerId = event.pointer,
            child: CalendarTaskBar(
              task: task,
              color: color,
              barHeight: CalendarTokens.of(context).allDayTaskBarHeight,
              barFontSize: CalendarTokens.of(context).taskTitleNormal,
              useFullOpacity: false,
              draggable: hasDrag,
              ghostNotifier: null,
              onDragUpdate: (task, globalPosition, delta) {
                if (dragTransferred) {
                  // After drag transfer, continue forwarding position updates to the view.
                  onSheetDragUpdate?.call(task, globalPosition, delta);
                  return;
                }
                final t = CalendarTokens.of(context);
                AppLogger.instance.d(
                  '[SHEET-DRAG] onDragUpdate: taskId=${task.id}, pointerId=$activePointerId, delta=${delta.distance.toStringAsFixed(1)}, threshold=${t.dragThreshold}, pos=$globalPosition',
                  tag: LogTag.ui,
                );
                if (delta.distance > t.dragThreshold) {
                  dragTransferred = true;
                  AppLogger.instance.i(
                    '[SHEET-DRAG] THRESHOLD EXCEEDED: transferring taskId=${task.id}, pointerId=$activePointerId, pos=$globalPosition',
                    tag: LogTag.ui,
                  );
                  // Capture closeSheet before any async gap.
                  // This uses the BottomSheet's own context to pop itself safely.
                  final sheetContext = context;
                  onDragInitiated?.call(
                    task,
                    activePointerId!,
                    globalPosition,
                    () {
                      if (sheetContext.mounted) {
                        Navigator.pop(sheetContext);
                      }
                    },
                    () {
                      // Visually hide the entire BottomSheet without popping the route.
                      // This avoids PointerCancelEvent from Navigator.pop.
                      // barrierColor is already transparent, so setting opacity to 0
                      // hides both the sheet content and the scrim effect.
                      sheetOpacity.value = 0.0;
                    },
                  );
                  AppLogger.instance.i(
                    '[SHEET-DRAG] onDragInitiated called (closeSheet callback provided)',
                    tag: LogTag.ui,
                  );
                }
              },
              onDragEnd: (task, globalPosition) {
                if (dragTransferred) {
                  // After drag transfer, forward the end event to the view.
                  onSheetDragEnd?.call(task, globalPosition);
                  return;
                }
              },
              onLongPressEnd: () {
                if (dragTransferred) return;
                Navigator.pop(context);
                onLongPressEnd?.call(task);
              },
              onTap: () {
                Navigator.pop(context);
                showTaskSheet(context, ref, task.id);
              },
            ),
          ),
        );
      }).toList(),
    );

    AppBottomSheet.show(
      context,
      title: title,
      enableDrag: !hasDrag,
      visibilityNotifier: hasDrag ? sheetOpacity : null,
      child: hasDrag ? taskList : SingleChildScrollView(child: taskList),
    );
  }

  static Future<void> onTaskDrop(
    WidgetRef ref,
    Task task,
    DateTime targetDate, {
    required int expectedVersion,
  }) async {
    final oldStart = task.plannedStart;
    if (oldStart == null || DateUtils.isSameDay(oldStart, targetDate)) return;
    final moved = shiftTaskSchedule(targetDate, oldStart, task.plannedEnd);
    final companion = TasksCompanion(
      plannedStart: drift.Value(moved.start),
      plannedEnd: moved.end == null
          ? const drift.Value.absent()
          : drift.Value(moved.end),
    );
    final repo = ref.read(tasksRepositoryProvider);
    // Compare the version captured by this drag, not the row now on screen.
    final updated = await repo.updateWithVersion(
      task,
      companion,
      expectedVersion,
    );
    if (!ref.context.mounted) return;
    if (updated) {
      await rescheduleReminder(ref, task.id);
    } else {
      AppToast.show(ref.context, message: '改期未保存，请重试', type: ToastType.warning);
    }
  }

  /// 正文卡片拖拽只提交起拖时已读的排期和版本。
  static Future<bool> onTimedCardDrop({
    required WidgetRef ref,
    required int currentTaskId,
    required Task? dragStartTask,
    required DateTime targetDate,
    required double targetHour,
  }) {
    if (dragStartTask == null || dragStartTask.id != currentTaskId) {
      return Future.value(false);
    }
    return _onCrossZoneDrop(
      ref: ref,
      task: dragStartTask,
      sourceZone: DragSourceZone.timeline,
      targetZone: DragSourceZone.timeline,
      targetDate: targetDate,
      targetHour: targetHour,
      expectedVersion: dragStartTask.version,
    );
  }

  static Future<bool> onCrossZoneDrop({
    required WidgetRef ref,
    required Task task,
    required DragSourceZone sourceZone,
    required DragSourceZone targetZone,
    required DateTime targetDate,
    double? targetHour,
  }) => _onCrossZoneDrop(
    ref: ref,
    task: task,
    sourceZone: sourceZone,
    targetZone: targetZone,
    targetDate: targetDate,
    targetHour: targetHour,
  );

  static Future<bool> _onCrossZoneDrop({
    required WidgetRef ref,
    required Task task,
    required DragSourceZone sourceZone,
    required DragSourceZone targetZone,
    required DateTime targetDate,
    double? targetHour,
    int? expectedVersion,
  }) async {
    // 拖拽到 DateBar 区域 = 取消操作，不执行任何数据更新
    if (targetZone == DragSourceZone.dateBar) {
      return false;
    }

    try {
      final repo = ref.read(tasksRepositoryProvider);
      final newDueDate = DateTime(
        targetDate.year,
        targetDate.month,
        targetDate.day,
      );

      if (sourceZone == targetZone) {
        if (targetZone == DragSourceZone.allDay) {
          final updatedTask = task.copyWith(
            plannedStart: drift.Value(newDueDate),
          );
          final ok = await repo.updateWithVersion(task, updatedTask);
          if (!ok) {
            AppLogger.instance.w(
              '[CrossZoneDrop] updateWithVersion failed: id=${task.id} v=${task.version} src=$sourceZone tgt=$targetZone',
              tag: LogTag.ui,
            );
            return await _retryWithFreshVersion(ref, task, updatedTask);
          }
        } else {
          if (targetHour == null) return false;
          final baseDate = task.plannedStart ?? newDueDate;
          var updatedTask = task.copyWith(
            plannedStart: drift.Value(
              _composeWithTime(
                newDueDate,
                hoursToTimeString(targetHour.clamp(0.0, 23.0)),
              )!,
            ),
          );
          if (task.effectiveTimeMode == 'range' &&
              task.startTime != null &&
              task.endTime != null) {
            final originalStartHours = parseTimeToHours(task.startTime);
            final originalEndHours = parseTimeToHours(task.endTime);
            if (originalStartHours != null && originalEndHours != null) {
              final offset = targetHour - originalStartHours;
              final newEndHour = (originalEndHours + offset).clamp(0.0, 24.0);
              updatedTask = updatedTask.copyWith(
                plannedEnd: drift.Value(
                  _composeWithTime(baseDate, hoursToTimeString(newEndHour)),
                ),
              );
            }
          }
          final ok = await repo.updateWithVersion(
            task,
            updatedTask,
            expectedVersion,
          );
          if (!ok) {
            AppLogger.instance.w(
              '[CrossZoneDrop] updateWithVersion failed: id=${task.id} v=${task.version} src=$sourceZone tgt=$targetZone',
              tag: LogTag.ui,
            );
            if (expectedVersion != null) return false;
            return await _retryWithFreshVersion(ref, task, updatedTask);
          }
        }
        await rescheduleReminder(ref, task.id);
        return true;
      }

      if (targetZone == DragSourceZone.allDay) {
        // 拖到全天区 = 变全天任务：plannedStart 仅日期，plannedEnd 清空。
        final updatedTask = task.copyWith(
          plannedStart: drift.Value(newDueDate),
          plannedEnd: const drift.Value(null),
        );
        final ok = await repo.updateWithVersion(task, updatedTask);
        if (!ok) {
          AppLogger.instance.w(
            '[CrossZoneDrop] updateWithVersion failed: id=${task.id} v=${task.version} src=$sourceZone tgt=$targetZone',
            tag: LogTag.ui,
          );
          return await _retryWithFreshVersion(ref, task, updatedTask);
        }
      } else {
        if (targetHour == null) return false;
        final newStartTime = hoursToTimeString(targetHour.clamp(0.0, 23.0));

        if (sourceZone == DragSourceZone.allDay) {
          final updatedTask = task.copyWith(
            plannedStart: drift.Value(
              _composeWithTime(newDueDate, newStartTime)!,
            ),
            plannedEnd: const drift.Value(null),
          );
          final ok = await repo.updateWithVersion(task, updatedTask);
          if (!ok) {
            AppLogger.instance.w(
              '[CrossZoneDrop] updateWithVersion failed: id=${task.id} v=${task.version} src=$sourceZone tgt=$targetZone',
              tag: LogTag.ui,
            );
            return await _retryWithFreshVersion(ref, task, updatedTask);
          }
        } else {
          final baseDate = task.plannedStart ?? newDueDate;
          var updatedTask = task.copyWith(
            plannedStart: drift.Value(
              _composeWithTime(newDueDate, newStartTime)!,
            ),
          );
          if (task.effectiveTimeMode == 'range' &&
              task.startTime != null &&
              task.endTime != null) {
            final originalStartHours = parseTimeToHours(task.startTime);
            final originalEndHours = parseTimeToHours(task.endTime);
            if (originalStartHours != null && originalEndHours != null) {
              final offset = targetHour - originalStartHours;
              final newEndHour = (originalEndHours + offset).clamp(0.0, 24.0);
              updatedTask = updatedTask.copyWith(
                plannedEnd: drift.Value(
                  _composeWithTime(baseDate, hoursToTimeString(newEndHour)),
                ),
              );
            }
          }
          final ok = await repo.updateWithVersion(task, updatedTask);
          if (!ok) {
            AppLogger.instance.w(
              '[CrossZoneDrop] updateWithVersion failed: id=${task.id} v=${task.version} src=$sourceZone tgt=$targetZone',
              tag: LogTag.ui,
            );
            return await _retryWithFreshVersion(ref, task, updatedTask);
          }
        }
      }
      await rescheduleReminder(ref, task.id);
      return true;
    } catch (e, st) {
      AppLogger.instance.e(
        '[CrossZoneDrop] exception: $e\n$st',
        tag: LogTag.ui,
      );
      return false;
    }
  }

  static Future<bool> _retryWithFreshVersion(
    WidgetRef ref,
    Task staleTask,
    Task updatedFields,
  ) async {
    final repo = ref.read(tasksRepositoryProvider);
    final fresh = await repo.getById(staleTask.id);
    if (fresh == null) return false;
    final retried = updatedFields.copyWith(version: fresh.version);
    final ok = await repo.updateWithVersion(fresh, retried);
    if (ok) {
      await rescheduleReminder(ref, staleTask.id);
    }
    return ok;
  }

  /// 通过日期选择器为待排期任务安排日期（非拖拽方式）。
  static Future<void> assignTaskToDate({
    required WidgetRef ref,
    required Task task,
    required DateTime date,
  }) async {
    final repo = ref.read(tasksRepositoryProvider);
    final newPlannedStart = DateTime(date.year, date.month, date.day);
    final updatedTask = task.copyWith(
      plannedStart: drift.Value(newPlannedStart),
    );
    await repo.updateWithVersion(task, updatedTask);
    await rescheduleReminder(ref, task.id);
  }

  /// 任务快捷操作菜单（与任务卡片列表完全一致）。
  ///
  /// 长按触发时必须先调用 `notifier.enterSelectionMode(task.id)`，
  /// 再调用本方法。
  static void showQuickActions(
    BuildContext context,
    WidgetRef ref,
    Task task,
    SelectionModeNotifier notifier,
  ) {
    AppActionSheet.show<void>(
      context,
      title: '已选 1 项',
      items: <AppActionSheetItem>[
        AppActionSheetItem(
          icon: AppIcons.calendarCheck,
          label: '移到今天',
          onTap: () =>
              _moveTaskToDate(ref, task, ref.read(logicalTodayProvider)),
        ),
        AppActionSheetItem(
          icon: AppIcons.calendarPlus,
          label: '移到明天',
          onTap: () => _moveTaskToDate(
            ref,
            task,
            ref.read(logicalTodayProvider).add(const Duration(days: 1)),
          ),
        ),
        AppActionSheetItem(
          icon: AppIcons.calendarRange,
          label: '移到下周',
          onTap: () => _moveTaskToDate(
            ref,
            task,
            ref.read(logicalTodayProvider).add(const Duration(days: 7)),
          ),
        ),
        AppActionSheetItem(
          icon: AppIcons.edit,
          label: '编辑',
          onTap: () => showTaskSheet(context, ref, task.id),
        ),
        AppActionSheetItem(
          icon: AppIcons.aiSpark,
          label: '问伙伴',
          onTap: () => askPartnerAboutTask(task),
        ),
        AppActionSheetItem(
          icon: AppIcons.delete,
          label: '删除',
          // 面板点选后已自行收起，这里不再重复 pop。
          onTap: () async {
            final confirmed = await AppConfirmDialog.show(
              context,
              title: '删除',
              content: '确定要删除"${task.title.isEmpty ? "未命名任务" : task.title}"吗？',
              confirmLabel: '删除',
              cancelLabel: '取消',
              destructive: true,
              irreversible: true,
            );
            if (confirmed == true) {
              await ref.read(tasksRepositoryProvider).softDelete(task.id);
              await ref
                  .read(reminderSchedulerProvider)
                  .cancelTaskReminder(task.id);
              await ForegroundTaskService.refreshNotification(
                ref.read(taskDatabaseProvider),
              );
            }
          },
        ),
      ],
    );
  }

  /// 携带当前日历日程的纯 `@[Quote]` 锚点唤起原地毛玻璃快聊。
  static void askPartnerAboutTask(Task task, {String badgeLabel = '日程'}) {
    final String title = task.title.trim().isEmpty
        ? '未命名日程'
        : task.title.trim();
    final String statusText = task.status == 'completed' ? '已完成' : '待完成';
    final StringBuffer subtitle = StringBuffer(statusText);
    if (task.plannedStart != null) {
      final DateTime local = task.plannedStart!.toLocal();
      subtitle.write(' · ${local.month}月${local.day}日');
      final String? start = task.startTime;
      if (start != null && start.isNotEmpty) {
        subtitle.write(' $start');
      }
    }
    final String body = task.content.trim();
    AppRuntimeContainer.instance.openPartnerWithContext(
      PartnerContextAnchor(
        kind: PartnerContextAnchorKind.task,
        targetId: '${task.id}',
        badgeLabel: badgeLabel,
        title: title,
        subtitle: subtitle.toString(),
        fallbackSnapshot: body.isEmpty
            ? null
            : (body.length > 200 ? '${body.substring(0, 200)}…' : body),
      ),
    );
  }

  static void _moveTaskToDate(
    WidgetRef ref,
    Task task,
    DateTime newDate,
  ) async {
    // 移动日期：保留原时刻（若有），日期换成目标日。
    final old = task.plannedStart;
    final updated = task.copyWith(
      plannedStart: drift.Value(
        old == null
            ? newDate
            : DateTime(
                newDate.year,
                newDate.month,
                newDate.day,
                old.hour,
                old.minute,
              ),
      ),
    );
    await ref.read(tasksRepositoryProvider).updateWithVersion(task, updated);
    await rescheduleReminder(ref, task.id);
  }

  /// 切换任务完成状态并同步提醒 / 通知（日历视图快捷切换用）。
  ///
  /// 行为对齐 [TaskBoardViewModel.toggleCompleteTask]：完成时取消提醒，
  /// 取消完成时重新调度提醒（仅当 startTime/reminderTime 非空）。
  /// 完成守卫版（00 篇 0.8 日历入口）：完成方向先过守卫（重复确认+前驱
  /// 确认），通过后走 completeWithSideEffects（修复日历路径重复任务不生成
  /// 下一实例、新实例提醒不排程的缺陷）；撤销方向直走原函数。
  static Future<void> toggleCompleteGuarded(
    BuildContext context,
    WidgetRef ref,
    Task task,
  ) async {
    if (task.status != 'completed') {
      if (!await confirmCompleteWithGuard(context, ref, task)) return;
      await completeWithSideEffects(ref, task);
      return;
    }
    await toggleCompleteWithReminder(ref, task);
  }

  static Future<void> toggleCompleteWithReminder(
    WidgetRef ref,
    Task task,
  ) async {
    final wasCompleted = task.status == 'completed';
    await ref.read(tasksRepositoryProvider).toggleComplete(task.id);
    if (wasCompleted) {
      final updated = await ref.read(tasksRepositoryProvider).getById(task.id);
      // 提醒不再是任务列；有计划开始时刻即视为「值得重排提醒」。
      if (updated != null && updated.plannedStart != null) {
        await ref
            .read(reminderSchedulerProvider)
            .scheduleSingleTaskReminder(updated);
      }
    } else {
      await ref.read(reminderSchedulerProvider).cancelTaskReminder(task.id);
    }
    await ForegroundTaskService.refreshNotification(
      ref.read(taskDatabaseProvider),
    );
  }

  /// 任务时间 / 日期更新后重排提醒并刷新持久通知。
  static Future<void> rescheduleReminder(WidgetRef ref, int taskId) async {
    final updated = await ref.read(tasksRepositoryProvider).getById(taskId);
    // 提醒不再是任务列（改由提醒覆盖表/伙伴域求值）；有计划开始即重排。
    if (updated != null &&
        updated.plannedStart != null &&
        updated.status != 'completed') {
      await ref
          .read(reminderSchedulerProvider)
          .scheduleSingleTaskReminder(updated);
    }
    await ForegroundTaskService.refreshNotification(
      ref.read(taskDatabaseProvider),
    );
  }
}
