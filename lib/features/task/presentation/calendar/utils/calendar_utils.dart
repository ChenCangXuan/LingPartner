import 'dart:math' show min, max;
import 'package:flutter/material.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_time_compat.dart';

enum DragSourceZone { timeline, allDay, dateBar }

/// 获取任务在日历视图中的展示日期。
/// 优先使用 dueDate（=plannedStart）；对已完成的待排期任务使用 completedAt；
/// 其余回退到 updatedAt（新 schema 无通用 date 列，展示兜底不再读库列）。
DateTime taskDisplayDate(Task task) {
  if (task.dueDate != null) return task.dueDate!;
  if (task.status == 'completed' && task.completedAt != null) return task.completedAt!;
  return task.updatedAt;
}

/// 判断任务是否为已完成的待排期任务（无 dueDate 且已完成）。
bool isCompletedUndated(Task task) =>
    task.dueDate == null && task.status == 'completed';

Set<DateTime> buildTaskDateSet(List<Task> tasks) {
  return tasks.map((t) {
    final d = taskDisplayDate(t);
    return DateTime(d.year, d.month, d.day);
  }).toSet();
}

/// 每个日期的任务数。
///
/// 日期头条用它把「这一天有任务」升级成「这一天有几个任务」：
/// 周视图高并发日的时间块会退化成无字色条，数量只能在头条读。
Map<DateTime, int> buildTaskDateCounts(List<Task> tasks) {
  final counts = <DateTime, int>{};
  for (final task in tasks) {
    final d = taskDisplayDate(task);
    final key = DateTime(d.year, d.month, d.day);
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return counts;
}

DateTime weekStartDate(DateTime date, {int firstDayOfWeek = 1}) {
  final weekday = date.weekday;
  final dayOffset = (weekday - firstDayOfWeek + 7) % 7;
  return DateTime(date.year, date.month, date.day - dayOffset);
}

double snapToTime(double pixelOffset, double hourHeight, int startHour, {int snapMinutes = 15}) {
  final snapInterval = snapMinutes / 60.0;
  final rawHours = pixelOffset / hourHeight;
  final snappedHours = (rawHours / snapInterval).round() * snapInterval;
  return startHour + snappedHours;
}

String hoursToTimeString(double hours) {
  final hourInt = hours.floor();
  final minute = ((hours - hourInt) * 60).round();
  return '${hourInt.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
}

double? parseTimeToHours(String? timeStr) {
  if (timeStr == null) return null;
  final parts = timeStr.split(':');
  if (parts.length != 2) return null;
  final hours = int.tryParse(parts[0]);
  final minutes = int.tryParse(parts[1]);
  if (hours == null || minutes == null) return null;
  return hours + minutes / 60.0;
}

List<List<Task>> groupAllDayTasksByDate(List<Task> allDayTasks, List<DateTime> dates) {
  final result = List.generate(dates.length, (_) => <Task>[]);
  for (final task in allDayTasks) {
    final taskDate = taskDisplayDate(task);
    final key = DateTime(taskDate.year, taskDate.month, taskDate.day);
    for (int i = 0; i < dates.length; i++) {
      final dayKey = DateTime(dates[i].year, dates[i].month, dates[i].day);
      if (key == dayKey) {
        result[i].add(task);
        break;
      }
    }
  }
  return result;
}

class DragGhostState {
  final double? top;
  final double? height;
  final Task? task;
  final Color? color;
  final int? dayIndex;
  final bool isInAllDayArea;
  final DragSourceZone? sourceZone;
  final int? draggingTaskId;
  final int? allDayInsertIndex;
  final bool isCancelled;
  bool get isActive => draggingTaskId != null;
  const DragGhostState({
    this.top,
    this.height,
    this.task,
    this.color,
    this.dayIndex,
    this.isInAllDayArea = false,
    this.sourceZone,
    this.draggingTaskId,
    this.allDayInsertIndex,
    this.isCancelled = false,
  });
  static const empty = DragGhostState();
}

/// 虚线边框画笔，用于日历拖拽 ghost 预览等场景。
class DashedBorderPainter extends CustomPainter {
  final Color color;
  final double borderRadius;
  final double dashWidth;
  final double dashGap;
  final double strokeWidth;

  /// 默认圆角按「小按钮/列表行」档取 8，调用点可显式覆盖。
  DashedBorderPainter({
    required this.color,
    this.borderRadius = 8,
    this.dashWidth = 4.0,
    this.dashGap = 3.0,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;

    final path = buildSmoothRectPath(
      Rect.fromLTWH(0, 0, size.width, size.height),
      BorderRadius.circular(borderRadius),
    );
    final metrics = path.computeMetrics();

    for (final metric in metrics) {
      double distance = 0;
      while (distance < metric.length) {
        final end = (distance + dashWidth).clamp(0.0, metric.length);
        canvas.drawPath(
          metric.extractPath(distance, end),
          paint,
        );
        distance += dashWidth + dashGap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant DashedBorderPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.borderRadius != borderRadius;
  }
}

int computeAllDayInsertIndex(double localY, double barHeight, double rowGap, double verticalPadding, int maxRows) {
  final adjustedY = localY - verticalPadding;
  if (adjustedY < 0) return 0;
  final rowStride = barHeight + rowGap;
  final index = (adjustedY / rowStride).floor();
  return index.clamp(0, maxRows);
}

class DashedLinePainter extends CustomPainter {
  final Color color;
  final double dashWidth;
  final double dashGap;
  final double strokeWidth;

  DashedLinePainter(
    this.color, {
    this.dashWidth = 4,
    this.dashGap = 3,
    this.strokeWidth = 1.5,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;
    double startX = 0;
    while (startX < size.width) {
      canvas.drawLine(
        Offset(startX, 0),
        Offset(startX + dashWidth, 0),
        paint,
      );
      startX += dashWidth + dashGap;
    }
  }

  @override
  bool shouldRepaint(covariant DashedLinePainter oldDelegate) =>
      color != oldDelegate.color;
}

/// 根据被顶部裁剪的任务 topOffsets，计算扩档目标 startHour。
/// 档位 [0, 6, 7, 8, 9]，返回 <= 最早任务时间 的最大档位。
int expandStartHour(List<double> topOffsets, int startHour, double hourHeight) {
  final clipped = topOffsets.where((t) => t < 0).toList();
  if (clipped.isEmpty) return startHour;
  final earliestHours = clipped.reduce(min) / hourHeight + startHour;
  const candidates = [0, 6, 7, 8, 9];
  return candidates.lastWhere((h) => h <= earliestHours, orElse: () => 0);
}

/// 根据被底部裁剪的任务 topOffsets，计算扩档目标 endHour。
/// 档位 [18, 20, 22, 24]，返回 > 最晚任务时间 的最小档位。
int expandEndHour(List<double> topOffsets, int startHour, int endHour, double hourHeight) {
  final clipTopBound = (endHour - startHour) * hourHeight;
  final clipped = topOffsets.where((t) => t > clipTopBound).toList();
  if (clipped.isEmpty) return endHour;
  final latestHours = clipped.reduce(max) / hourHeight + startHour;
  const candidates = [18, 20, 22, 24];
  return candidates.firstWhere((h) => h > latestHours, orElse: () => 24);
}
