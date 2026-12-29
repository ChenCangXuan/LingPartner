import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../../core/logging/app_logger.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../data/database/task_database.dart';
import '../utils/calendar_actions.dart';
import '../utils/calendar_color_utils.dart';
import './calendar_task_bar.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_date_time_picker.dart';
import '../../../../../widgets/common/task_card.dart';
import '../../organization/checklist_providers.dart'
    show taskColorMapForCalendarProvider;
import '../../task_sheet/task_sheet.dart';

/// 待排期任务 BottomSheet。
///
/// 时间轴视图使用 CalendarTaskBar 列表（支持拖拽），
/// 非时间轴视图使用 TaskCard 卡片列表（长按选日期）。
class UnscheduledTaskSheet {
  UnscheduledTaskSheet._();

  /// 显示待排期任务 Sheet。
  ///
  /// [isTimelineView] 为 true 时使用 CalendarTaskBar 展示，支持拖拽到日历；
  /// 为 false 时使用 TaskCard 展示，长按弹出日期选择器。
  ///
  /// 拖拽回调仅时间轴视图需要，由视图层的 SheetDragMixin 提供。
  static void show(
    BuildContext context,
    WidgetRef ref, {
    required List<Task> tasks,
    required bool isTimelineView,
    Map<String, Color>? taskColorMap,
    // 拖拽回调（时间轴视图专用）
    void Function(Task task, int pointerId, Offset globalPosition,
        VoidCallback closeSheet, VoidCallback hideSheet)? onDragInitiated,
    void Function(Task task, Offset globalPosition, Offset delta)?
        onDragUpdate,
    void Function(Task task, Offset globalPosition)? onDragEnd,
  }) {
    if (tasks.isEmpty) return;

    AppLogger.instance.i('[UnscheduledSheet] show: ${tasks.length} tasks, isTimelineView=$isTimelineView', tag: LogTag.ui);

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final effectiveTagSortOrderMap =
        taskColorMap ?? ref.read(taskColorMapForCalendarProvider) ?? <String, Color>{};

    if (isTimelineView) {
      _showTimelineSheet(
        context,
        ref,
        tasks: tasks,
        isDark: isDark,
        taskColorMap: effectiveTagSortOrderMap,
        onDragInitiated: onDragInitiated,
        onDragUpdate: onDragUpdate,
        onDragEnd: onDragEnd,
      );
    } else {
      _showCardSheet(
        context,
        ref,
        tasks: tasks,
        taskColorMap: effectiveTagSortOrderMap,
      );
    }
  }

  /// 时间轴视图：CalendarTaskBar 列表 + 拖拽支持。
  static void _showTimelineSheet(
    BuildContext context,
    WidgetRef ref, {
    required List<Task> tasks,
    required bool isDark,
    required Map<String, Color> taskColorMap,
    void Function(Task task, int pointerId, Offset globalPosition,
        VoidCallback closeSheet, VoidCallback hideSheet)? onDragInitiated,
    void Function(Task task, Offset globalPosition, Offset delta)?
        onDragUpdate,
    void Function(Task task, Offset globalPosition)? onDragEnd,
  }) {
    final hasDrag = onDragInitiated != null;
    int? activePointerId;
    bool dragTransferred = false;
    final sheetOpacity = ValueNotifier<double>(1.0);

    final taskList = Column(
      mainAxisSize: MainAxisSize.min,
      children: tasks.map((task) {
        final color = CalendarColorUtils.taskColorFromList(
          listGroupId: task.listGroupId,
          listId: task.listId,
          colorMap: taskColorMap,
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
                  onDragUpdate?.call(task, globalPosition, delta);
                  return;
                }
                final t = CalendarTokens.of(context);
                if (delta.distance > t.dragThreshold) {
                  dragTransferred = true;
                  final sheetContext = context;
                  onDragInitiated?.call(task, activePointerId!, globalPosition,
                      () {
                    if (sheetContext.mounted) {
                      Navigator.pop(sheetContext);
                    }
                  }, () {
                    sheetOpacity.value = 0.0;
                  });
                }
              },
              onDragEnd: (task, globalPosition) {
                if (dragTransferred) {
                  onDragEnd?.call(task, globalPosition);
                  return;
                }
              },
              onLongPressEnd: () {
                if (dragTransferred) return;
                Navigator.pop(context);
                _pickDateAndAssign(context, ref, task);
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
      title: '未安排日期的任务',
      enableDrag: !hasDrag,
      visibilityNotifier: hasDrag ? sheetOpacity : null,
      child: hasDrag ? taskList : SingleChildScrollView(child: taskList),
    );
  }

  /// 非时间轴视图：TaskCard 卡片列表 + 长按快捷操作。
  static void _showCardSheet(
    BuildContext context,
    WidgetRef ref, {
    required List<Task> tasks,
    required Map<String, Color> taskColorMap,
  }) {
    AppBottomSheet.show(
      context,
      title: '未安排日期的任务',
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int i = 0; i < tasks.length; i++) ...[
              TaskCard(
                task: tasks[i],
                compact: true,
                taskColorMap: taskColorMap,
                onToggle: () =>
                    CalendarActions.toggleCompleteGuarded(context, ref, tasks[i]),
                onTap: () {
                  Navigator.pop(context);
                  showTaskSheet(context, ref, tasks[i].id);
                },
                onLongPress: () {
                  HapticFeedback.mediumImpact();
                  // Sheet 内不支持多选（避免覆盖底部导航栏）。
                  // 调日期仍可走日历视图内 TaskCard 的常规交互。
                },
              ),
              if (i < tasks.length - 1) const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    );
  }

  /// 弹出日期选择器，选择后为任务安排日期。
  static Future<void> _pickDateAndAssign(
    BuildContext context,
    WidgetRef ref,
    Task task,
  ) async {
    final picked = await AppDatePicker.show(
      context,
      title: '安排日期',
      initialDate: DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (picked != null && ref.context.mounted) {
      await CalendarActions.assignTaskToDate(
        ref: ref,
        task: task,
        date: picked,
      );
    }
  }
}
