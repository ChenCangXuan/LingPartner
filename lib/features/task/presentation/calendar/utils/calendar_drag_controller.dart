import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../../data/database/task_database.dart';
import './calendar_color_utils.dart';
import './calendar_utils.dart';
import '../widgets/all_day_task_area.dart';

class CalendarDragController {
  final int dayCount;
  final ValueNotifier<DragGhostState> ghostNotifier;
  final GlobalKey? Function() taskStackKeyGetter;
  final GlobalKey? Function() allDayAreaKeyGetter;
  final GlobalKey? Function() dateBarKeyGetter;
  final double hourHeight;
  final double allDayTaskBarHeight;
  final int startHour;

  /// 拖到日期条上时的取消态 ghost 颜色（中性灰，语义 = 「不落位」）。
  final Color cancelGhostColor;

  DragSourceZone? currentZone;
  DragSourceZone? sourceZone;
  bool isAllDayDragging = false;
  int? allDayDragTargetIndex;
  bool isPageAnimating = false;

  DateTime? _lastHapticTime;

  CalendarDragController({
    required this.dayCount,
    required this.ghostNotifier,
    required this.taskStackKeyGetter,
    required this.allDayAreaKeyGetter,
    required this.dateBarKeyGetter,
    required this.hourHeight,
    required this.allDayTaskBarHeight,
    required this.startHour,
    required this.cancelGhostColor,
  });

  DragSourceZone? detectDragZone(Offset globalPosition) {
    // DateBar 区域检测（优先级最高，用于拖拽取消）
    final dateBarKey = dateBarKeyGetter();
    final dateBarRenderBox =
        dateBarKey?.currentContext?.findRenderObject() as RenderBox?;
    if (dateBarRenderBox != null) {
      final dateBarLocalPos = dateBarRenderBox.globalToLocal(globalPosition);
      final isInDateBar =
          dateBarLocalPos.dx >= 0 &&
          dateBarLocalPos.dx <= dateBarRenderBox.size.width &&
          dateBarLocalPos.dy >= 0 &&
          dateBarLocalPos.dy <= dateBarRenderBox.size.height;
      if (isInDateBar) return DragSourceZone.dateBar;
    }

    final allDayAreaKey = allDayAreaKeyGetter();
    final allDayRenderBox =
        allDayAreaKey?.currentContext?.findRenderObject() as RenderBox?;
    if (allDayRenderBox != null) {
      final allDayLocalPos = allDayRenderBox.globalToLocal(globalPosition);
      final isInAllDay =
          allDayLocalPos.dx >= 0 &&
          allDayLocalPos.dx <= allDayRenderBox.size.width &&
          allDayLocalPos.dy >= 0 &&
          allDayLocalPos.dy <= allDayRenderBox.size.height;
      if (isInAllDay) return DragSourceZone.allDay;
    }

    final taskStackKey = taskStackKeyGetter();
    final stackRenderBox =
        taskStackKey?.currentContext?.findRenderObject() as RenderBox?;
    if (stackRenderBox != null) {
      final stackLocalPos = stackRenderBox.globalToLocal(globalPosition);
      final isInTimeline =
          stackLocalPos.dx >= 0 &&
          stackLocalPos.dx <= stackRenderBox.size.width &&
          stackLocalPos.dy >= 0 &&
          stackLocalPos.dy <= stackRenderBox.size.height;
      if (isInTimeline) return DragSourceZone.timeline;
    }

    return null;
  }

  int computeDayIndex(Offset globalPosition, {required bool isTimeline}) {
    if (isTimeline) {
      final taskStackKey = taskStackKeyGetter();
      final stackRenderBox =
          taskStackKey?.currentContext?.findRenderObject() as RenderBox?;
      if (stackRenderBox == null) return 0;
      final localPos = stackRenderBox.globalToLocal(globalPosition);
      final dayWidth = stackRenderBox.size.width / dayCount;
      return (localPos.dx / dayWidth).floor().clamp(0, dayCount - 1);
    } else {
      final allDayAreaKey = allDayAreaKeyGetter();
      final renderBox =
          allDayAreaKey?.currentContext?.findRenderObject() as RenderBox?;
      if (renderBox == null) return 0;
      final localPos = renderBox.globalToLocal(globalPosition);
      final timeAxisWidth = 40.0 + 4.0;
      final contentWidth = renderBox.size.width - 4.0 - 2;
      final dayWidth = (contentWidth - timeAxisWidth) / dayCount;
      return ((localPos.dx - timeAxisWidth) / dayWidth).floor().clamp(
        0,
        dayCount - 1,
      );
    }
  }

  void handleAllDayDragUpdate(
    Task task,
    Offset globalPosition,
    Offset delta, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    final newZone = detectDragZone(globalPosition);
    if (newZone != null && newZone != currentZone) {
      currentZone = newZone;
      _throttledHaptic();
    }

    if (currentZone == DragSourceZone.dateBar) {
      ghostNotifier.value = DragGhostState(
        task: task,
        color: cancelGhostColor,
        dayIndex: 0,
        isInAllDayArea: true,
        sourceZone: sourceZone,
        draggingTaskId: task.id,
        isCancelled: true,
      );
      return;
    }

    if (currentZone == DragSourceZone.timeline) {
      _updateTimelineGhost(
        task,
        globalPosition,
        20.0,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    } else {
      _updateAllDayGhost(
        task,
        globalPosition,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    }
  }

  void handleTimelineDragUpdate(
    Task task,
    Offset globalPosition,
    Offset delta,
    double cardHeight, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    final newZone = detectDragZone(globalPosition);
    if (newZone != null && newZone != currentZone) {
      currentZone = newZone;
      _throttledHaptic();
    }

    if (currentZone == DragSourceZone.dateBar) {
      ghostNotifier.value = DragGhostState(
        task: task,
        color: cancelGhostColor,
        dayIndex: 0,
        isInAllDayArea: true,
        sourceZone: sourceZone,
        draggingTaskId: task.id,
        isCancelled: true,
      );
      return;
    }

    if (currentZone == DragSourceZone.allDay) {
      _updateAllDayGhost(
        task,
        globalPosition,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    } else {
      _updateTimelineGhost(
        task,
        globalPosition,
        cardHeight,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    }
  }

  void handleSheetDragUpdate(
    Task task,
    Offset globalPosition,
    Offset delta, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    final detectedZone = detectDragZone(globalPosition);
    final newZone = detectedZone ?? currentZone ?? DragSourceZone.timeline;
    if (newZone != currentZone) {
      currentZone = newZone;
      _throttledHaptic();
    }
    if (currentZone == DragSourceZone.dateBar) {
      ghostNotifier.value = DragGhostState(
        task: task,
        color: cancelGhostColor,
        dayIndex: 0,
        isInAllDayArea: true,
        sourceZone: sourceZone,
        draggingTaskId: task.id,
        isCancelled: true,
      );
      return;
    }
    if (currentZone == DragSourceZone.allDay) {
      _updateAllDayGhost(
        task,
        globalPosition,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    } else {
      _updateTimelineGhost(
        task,
        globalPosition,
        20.0,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    }
  }

  void _updateTimelineGhost(
    Task task,
    Offset globalPosition,
    double ghostHeight, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    final taskStackKey = taskStackKeyGetter();
    final stackRenderBox =
        taskStackKey?.currentContext?.findRenderObject() as RenderBox?;
    if (stackRenderBox == null) return;
    final localPos = stackRenderBox.globalToLocal(globalPosition);
    final snappedHour = snapToTime(localPos.dy, hourHeight, 0);
    final ghostTop = snappedHour * hourHeight;
    final dayIndex = computeDayIndex(globalPosition, isTimeline: true);
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );
    ghostNotifier.value = DragGhostState(
      top: ghostTop,
      height: ghostHeight,
      task: task,
      color: color,
      dayIndex: dayIndex,
      isInAllDayArea: false,
      sourceZone: sourceZone,
      draggingTaskId: task.id,
    );
  }

  void _updateAllDayGhost(
    Task task,
    Offset globalPosition, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    final dayIndex = computeDayIndex(globalPosition, isTimeline: false);
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );

    final allDayAreaKey = allDayAreaKeyGetter();
    final allDayRenderBox =
        allDayAreaKey?.currentContext?.findRenderObject() as RenderBox?;
    int insertIndex = 0;
    if (allDayRenderBox != null) {
      final localPos = allDayRenderBox.globalToLocal(globalPosition);
      insertIndex = computeAllDayInsertIndex(
        localPos.dy,
        allDayTaskBarHeight,
        AllDayTaskArea.rowGap,
        AllDayTaskArea.verticalPadding,
        AllDayTaskArea.maxVisibleRows,
      );
    }

    ghostNotifier.value = DragGhostState(
      task: task,
      color: color,
      dayIndex: dayIndex,
      isInAllDayArea: true,
      sourceZone: sourceZone,
      draggingTaskId: task.id,
      allDayInsertIndex: insertIndex,
    );
  }

  void startAllDayDrag(
    Task task, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    isAllDayDragging = true;
    sourceZone = DragSourceZone.allDay;
    currentZone = DragSourceZone.allDay;
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );
    ghostNotifier.value = DragGhostState(
      task: task,
      color: color,
      dayIndex: 0,
      isInAllDayArea: true,
      sourceZone: DragSourceZone.allDay,
      draggingTaskId: task.id,
      allDayInsertIndex: 0,
    );
  }

  void startSheetDrag(
    Task task,
    Offset globalPosition, {
    required bool isDark,
    Map<String, Color>? taskColorMap,
  }) {
    isAllDayDragging = true;
    sourceZone = DragSourceZone.allDay;
    currentZone = detectDragZone(globalPosition) ?? DragSourceZone.timeline;
    if (currentZone == DragSourceZone.allDay) {
      _updateAllDayGhost(
        task,
        globalPosition,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    } else {
      _updateTimelineGhost(
        task,
        globalPosition,
        20.0,
        isDark: isDark,
        taskColorMap: taskColorMap,
      );
    }
  }

  void startTimelineDrag() {
    sourceZone = DragSourceZone.timeline;
    currentZone = DragSourceZone.timeline;
  }

  void resetDragState() {
    currentZone = null;
    sourceZone = null;
    isAllDayDragging = false;
    allDayDragTargetIndex = null;
    ghostNotifier.value = DragGhostState.empty;
  }

  void _throttledHaptic() {
    final now = DateTime.now();
    if (_lastHapticTime == null ||
        now.difference(_lastHapticTime!) > const Duration(milliseconds: 150)) {
      HapticFeedback.lightImpact();
      _lastHapticTime = now;
    }
  }
}
