import 'package:flutter/material.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_time_compat.dart';
import '../utils/calendar_color_utils.dart';
import '../utils/calendar_utils.dart';
import './calendar_task_bar.dart';
import '../../../../../core/logging/app_logger.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';

class AllDayTaskArea extends StatelessWidget {
  final List<List<Task>> tasksPerDay;
  final ValueChanged<Task>? onTaskTap;
  final void Function(Task task, Offset globalPosition, Offset delta)?
  onDragUpdate;
  final void Function(Task task, Offset globalPosition)? onDragEnd;
  final void Function(Task task)? onLongPressEnd;
  final void Function(Task task, Offset globalPosition)? onLongPressStart;
  final ValueChanged<List<Task>>? onOverflowTap;
  final int? highlightedDayIndex;
  final int? todayDayIndex;
  final int dayCount;
  final ValueNotifier<DragGhostState>? ghostNotifier;
  final bool isDragTarget;
  final Map<String, Color>? taskColorMap;

  static const int maxVisibleRows = 3;
  static const double rowGap = 1.0;
  static const double verticalPadding = 2.0;

  /// 「无时间 / 全天」条与下方时间轴之间的呼吸间隙。
  ///
  /// 原来是 0：全天条最后一行事件与时间轴第一条事件贴在一起，视觉上
  /// 连成一条，分不清哪条是全天任务、哪条是限时任务（2026-10-30 日视图
  /// 与三日视图截图）。8dp 足够拉开层次又不吃掉时间轴的可视高度。
  static const double breathGap = 8.0;

  const AllDayTaskArea({
    super.key,
    required this.tasksPerDay,
    this.onTaskTap,
    this.onDragUpdate,
    this.onDragEnd,
    this.onLongPressEnd,
    this.onLongPressStart,
    this.onOverflowTap,
    this.highlightedDayIndex,
    this.todayDayIndex,
    this.dayCount = 3,
    this.ghostNotifier,
    this.isDragTarget = false,
    this.taskColorMap,
  });

  @override
  Widget build(BuildContext context) {
    final t = CalendarTokens.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final multiDay = _multiDayTasks;
    final visibleDayTasks = tasksPerDay.fold<int>(
      0,
      (sum, list) => sum + list.where((task) => !_isMultiDay(task)).length,
    );
    final ghostActive = ghostNotifier?.value.isActive ?? false;
    if (multiDay.isEmpty &&
        visibleDayTasks == 0 &&
        !isDragTarget &&
        !ghostActive) {
      // 无「无时间 / 全天」任务时整块留白：原来不管有没有任务都画一个空圆角框，
      // 每天首屏都多一条无意义的边框。高度保持不变，拖拽分区判定不受影响。
      return SizedBox(
        height: verticalPadding * 2 + t.allDayTaskBarHeight + breathGap,
      );
    }
    final totalTasks = tasksPerDay.fold<int>(
      0,
      (sum, list) => sum + list.length,
    );
    AppLogger.instance.i(
      '[AllDayTaskArea] BUILD: dayCount=$dayCount, totalTasks=$totalTasks, tasksPerDayCounts=${tasksPerDay.map((v) => v.length).toList()}',
      tag: LogTag.ui,
    );

    final stripe = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (multiDay.isNotEmpty)
          _buildMultiDayRows(context, multiDay, t, isDark),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: _areaHeight(t,ghostActive)),
          child: Padding(
            padding: EdgeInsets.only(right: t.bodyRightMargin),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: t.timeAxisWidth + t.timeAxisGap,
                  child: Align(
                    alignment: Alignment.topRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 2.0, right: 1.0),
                      child: Text(
                        '全天',
                        style: TextStyle(
                          fontFamily: SymNexTypography.fontFamilySans,
                          fontFamilyFallback:
                              SymNexTypography.fontFamilyFallback,
                          // 「无时间」是**列标签**，与时间轴刻度同档。
                          // 改造前用 t.timeLabel（11）：三字在 40px 轴宽里
                          // 约 33px，再减右侧 1px 内边距，贴边处被裁掉
                          // （2026-10-30 日/三日视图截图：「无时间」右侧缺字）。
                          fontSize: t.taskTitleCompact,
                          color: SymNexColors.textTertiaryOf(context),
                          height: 1.0,
                        ),
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.visible,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: ClipSmoothRect(
                      borderRadius: BorderRadius.circular(
                        context.shape.radiusMd,
                      ),
                      child: Container(
                        color: isDragTarget
                            ? t.dragTargetHighlightColor
                            : null,
                        constraints: BoxConstraints(
                          minHeight:
                              verticalPadding * 2 + t.allDayTaskBarHeight,
                        ),
                        padding: const EdgeInsets.symmetric(
                          vertical: verticalPadding,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            ...List.generate(dayCount, (colIndex) {
                              final dayTasks = colIndex < tasksPerDay.length
                                  ? tasksPerDay[colIndex]
                                  : <Task>[];
                              final isToday = colIndex == todayDayIndex;
                              final isHighlighted =
                                  colIndex == highlightedDayIndex;

                              return Expanded(
                                child: DecoratedBox(
                                  decoration: smoothDecoration(
                                    color: isHighlighted
                                        ? t.dragTargetHighlightColor
                                        : (isToday
                                              ? t.todayColumnBgColor
                                              : null),
                                    borderRadius: isHighlighted
                                        ? BorderRadius.circular(
                                            context.shape.radiusXs,
                                          )
                                        : BorderRadius.zero,
                                  ),
                                  child: _buildDayColumn(
                                    context: context,
                                    dayTasks: dayTasks,
                                    isDark: isDark,
                                    t: t,
                                    colIndex: colIndex,
                                  ),
                                ),
                              );
                            }),
                          ],
                        ),
                      ),
                    ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    // 全天条与下方时间轴之间留一条呼吸缝（见 [breathGap]）：原来 0 间距时
    // 全天条最后一行与时间轴第一条事件贴成一片，分不清谁是谁。
    return Padding(
      padding: const EdgeInsets.only(bottom: breathGap),
      child: stripe,
    );
  }

  Widget _buildDayColumn({
    required BuildContext context,
    required List<Task> dayTasks,
    required bool isDark,
    required CalendarTokens t,
    required int colIndex,
  }) {
    // 跨日任务在顶部跨日行区渲染，不占单日格（C-8/C-2）。
    // 跨日判定：plannedEnd 仅日期语义且晚于 plannedStart 所在日。
    dayTasks = dayTasks.where((task) => !_isMultiDay(task)).toList();
    final hasOverflow = dayTasks.length > maxVisibleRows;
    final visibleCount = hasOverflow ? maxVisibleRows - 1 : dayTasks.length;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (int i = 0; i < visibleCount; i++)
              Padding(
                padding: EdgeInsets.only(
                  bottom: i < visibleCount - 1 ? rowGap : 0,
                ),
                child: _buildTaskBar(dayTasks[i], isDark, t),
              ),
            if (hasOverflow)
              Padding(
                padding: const EdgeInsets.only(top: rowGap),
                child: _buildOverflowIndicator(
                  context: context,
                  overflowCount: dayTasks.length - (maxVisibleRows - 1),
                  dayTasks: dayTasks,
                  t: t,
                ),
              ),
          ],
        ),
        if (ghostNotifier != null)
          ValueListenableBuilder<DragGhostState>(
            valueListenable: ghostNotifier!,
            builder: (context, ghost, _) {
              if (!ghost.isInAllDayArea ||
                  ghost.dayIndex != colIndex ||
                  !ghost.isActive) {
                return const SizedBox.shrink();
              }
              final insertIndex = ghost.allDayInsertIndex ?? 0;
              final insertTop =
                  verticalPadding +
                  insertIndex * (t.allDayTaskBarHeight + rowGap);

              return Positioned(
                top: insertTop,
                left: 0,
                right: 0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CustomPaint(
                      painter: DashedLinePainter(
                        ghost.color ?? context.tokenColors.textTertiary,
                      ),
                      child: const SizedBox(
                        height: 1.5,
                        width: double.infinity,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Container(
                      height: t.allDayTaskBarHeight,
                      decoration: smoothDecoration(
                        color:
                            ghost.color?.withValues(alpha: 0.3) ??
                            context.tokenColors.textTertiary.withValues(
                              alpha: 0.3,
                            ),
                        borderRadius: BorderRadius.circular(
                          context.shape.radiusXs,
                        ),
                        borderColor:
                            ghost.color?.withValues(alpha: 0.5) ??
                            context.tokenColors.textTertiary.withValues(
                              alpha: 0.5,
                            ),
                        borderWidth: 1.0,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      alignment: Alignment.centerLeft,
                      child: Text(
                        ghost.task?.title ?? '',
                        style: TextStyle(
                          fontFamily: SymNexTypography.fontFamilySans,
                          fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                          fontSize: t.taskTitleNormal,
                          color:
                              ghost.color?.withValues(alpha: 0.7) ??
                              context.tokenColors.textTertiary.withValues(
                                alpha: 0.7,
                              ),
                          height: 1.2,
                        ),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildTaskBar(Task task, bool isDark, CalendarTokens t) {
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );
    // 已完成待排期任务不可拖拽
    final canDrag =
        (onDragUpdate != null || onDragEnd != null) &&
        !(task.dueDate == null && task.status == 'completed');
    return CalendarTaskBar(
      task: task,
      color: color,
      barHeight: t.allDayTaskBarHeight,
      barFontSize: t.taskTitleNormal,
      useFullOpacity: true,
      ghostNotifier: ghostNotifier,
      onTap: onTaskTap != null ? () => onTaskTap!(task) : null,
      draggable: canDrag,
      onDragUpdate: canDrag ? onDragUpdate : null,
      onDragEnd: canDrag ? onDragEnd : null,
      onLongPressEnd: onLongPressEnd != null
          ? () => onLongPressEnd!(task)
          : null,
      onLongPressStart: canDrag && onLongPressStart != null
          ? (task, globalPosition) => onLongPressStart!(task, globalPosition)
          : null,
    );
  }

  Widget _buildOverflowIndicator({
    required BuildContext context,
    required int overflowCount,
    required List<Task> dayTasks,
    required CalendarTokens t,
  }) {
    return GestureDetector(
      onTap: onOverflowTap != null ? () => onOverflowTap!(dayTasks) : null,
      child: Container(
        height: t.allDayTaskBarHeight,
        decoration: smoothDecoration(
          color: Theme.of(
            context,
          ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
          borderRadius: BorderRadius.circular(context.shape.radiusXs),
        ),
        alignment: Alignment.center,
        child: Text(
          '+$overflowCount',
          style: TextStyle(
            fontFamily: SymNexTypography.fontFamilySans,
            fontFamilyFallback: SymNexTypography.fontFamilyFallback,
            fontSize: t.taskTitleCompact,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            height: 1.2,
          ),
        ),
      ),
    );
  }

  double _areaHeight(CalendarTokens t, bool dragging) {
    final rows = dragging ? maxVisibleRows : tasksPerDay.fold<int>(1, (current, day) {
      final count = day.where((task) => !_isMultiDay(task)).length;
      return count > current ? count.clamp(1, maxVisibleRows) : current;
    });
    return verticalPadding * 2 + t.allDayTaskBarHeight * rows + rowGap * (rows - 1) + 2;
  }

  /// 跨日任务：plannedEnd 只到日期且晚于 dueDate 所在日。
  static bool _isMultiDay(Task task) {
    final end = task.plannedEnd;
    final start = task.dueDate;
    if (end == null || start == null) return false;
    return DateTime(
      end.year,
      end.month,
      end.day,
    ).isAfter(DateTime(start.year, start.month, start.day));
  }

  List<Task> get _multiDayTasks {
    final seen = <int>{};
    final out = <Task>[];
    for (final dayList in tasksPerDay) {
      for (final t in dayList) {
        if (_isMultiDay(t) && seen.add(t.id)) {
          out.add(t);
        }
      }
    }
    return out;
  }

  /// 跨日行区（C-8）：宽度=持续天数、分行堆叠（每条一行互不覆盖）。
  /// 起始列 = 任务在窗口内首次出现的天索引（tasksPerDay 按 dueDate 分桶），
  /// 结束列按持续天数推算，超出窗口截断并加 → 延续标记。
  Widget _buildMultiDayRows(
    BuildContext context,
    List<Task> multiDay,
    CalendarTokens t,
    bool isDark,
  ) {
    final sorted = [...multiDay]
      ..sort((a, b) => a.dueDate!.compareTo(b.dueDate!));

    final firstCol = <int, int>{};
    for (var i = 0; i < tasksPerDay.length; i++) {
      for (final task in tasksPerDay[i]) {
        firstCol.putIfAbsent(task.id, () => i);
      }
    }

    (int, int) spanOf(Task task) {
      final startCol = firstCol[task.id] ?? 0;
      final end = task.plannedEnd!;
      final start = task.dueDate!;
      final spanDays = DateTime(end.year, end.month, end.day)
          .difference(DateTime(start.year, start.month, start.day))
          .inDays;
      var endCol = startCol + spanDays;
      if (endCol >= dayCount) endCol = dayCount - 1;
      return (startCol, endCol);
    }

    final rows = <List<Task>>[];
    for (final task in sorted) {
      final (s, e) = spanOf(task);
      var placed = false;
      for (final row in rows) {
        final ok = row.every((other) {
          final (os, oe) = spanOf(other);
          return e < os || s > oe;
        });
        if (ok) {
          row.add(task);
          placed = true;
          break;
        }
      }
      if (!placed) rows.add([task]);
    }

    final maxRows = maxVisibleRows;
    final visibleRows = rows.length > maxRows
        ? rows.sublist(0, maxRows - 1)
        : rows;
    final hidden = rows.length - visibleRows.length;

    return Padding(
      padding: EdgeInsets.only(right: t.bodyRightMargin),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: t.timeAxisWidth + t.timeAxisGap),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final colWidth = constraints.maxWidth / dayCount;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final row in visibleRows)
                      Padding(
                        padding: const EdgeInsets.only(bottom: rowGap),
                        child: SizedBox(
                          height: t.allDayTaskBarHeight,
                          child: Stack(
                            children: [
                              for (final task in row)
                                _multiDayBar(
                                  context,
                                  task,
                                  spanOf,
                                  colWidth,
                                  t,
                                  isDark,
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (hidden > 0)
                      SizedBox(
                        height: t.allDayTaskBarHeight,
                        child: Text(
                          '+$hidden 跨日',
                          style: TextStyle(
                            fontSize: t.taskTitleCompact,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _multiDayBar(
    BuildContext context,
    Task task,
    (int, int) Function(Task) spanOf,
    double colWidth,
    CalendarTokens t,
    bool isDark,
  ) {
    final (s, e) = spanOf(task);
    final end = task.plannedEnd!;
    final start = task.dueDate!;
    final spanDays = DateTime(end.year, end.month, end.day)
        .difference(DateTime(start.year, start.month, start.day))
        .inDays;
    final beyond = s + spanDays >= dayCount;
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );
    return Positioned(
      left: s * colWidth,
      width: (e - s + 1) * colWidth - 2,
      top: 0,
      bottom: 0,
      child: GestureDetector(
        onTap: onTaskTap != null ? () => onTaskTap!(task) : null,
        child: Container(
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: smoothDecoration(
            color: color.withValues(alpha: isDark ? 0.45 : 0.30),
            borderRadius: BorderRadius.circular(context.shape.radiusXs),
            borderColor: color.withValues(alpha: 0.8),
            borderWidth: 1.0,
          ),
          child: Text(
            beyond ? '${task.title} →' : task.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: SymNexTypography.fontFamilySans,
              fontFamilyFallback: SymNexTypography.fontFamilyFallback,
              fontSize: t.taskTitleNormal,
              color: Theme.of(context).colorScheme.onSurface,
              height: 1.2,
            ),
          ),
        ),
      ),
    );
  }
}
