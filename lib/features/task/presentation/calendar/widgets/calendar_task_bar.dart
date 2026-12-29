import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../../core/theme/app_elevation.dart';

import 'package:flutter/services.dart';

import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../widgets/common/task_status_badge.dart';
import '../../../domain/status_aggregation.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../data/database/task_database.dart';
import '../utils/calendar_utils.dart';
import '../../../../../core/logging/app_logger.dart';
import '../../../../../compat/symnex_names.dart';

class CalendarTaskBar extends StatefulWidget {
  final Task task;
  final Color color;
  final VoidCallback? onTap;
  final bool draggable;
  final void Function(Task task, Offset globalPosition, Offset delta)?
  onDragUpdate;
  final void Function(Task task, Offset globalPosition)? onDragEnd;
  final VoidCallback? onLongPressEnd;
  final void Function(Task task, Offset globalPosition)? onLongPressStart;
  final double? barHeight;
  final double? barFontSize;
  final bool useFullOpacity;

  /// 是否在条内排标题。
  ///
  /// 月视图格子宽约 56dp，标题只能露出两三个字加省略号（实测），
  /// 读不出是什么任务；月视图改为色条模式（只表达数量与类型），
  /// 标题交给点开格子后的日清单。
  final bool showLabel;
  final ValueNotifier<DragGhostState>? ghostNotifier;

  /// 事件条标题字号下限。
  ///
  /// 月历条高只有 14dp，令牌里的 `taskTitleCompact`（9）压到条高的六成，
  /// 暗色下几乎读不出字；10.5 是能在一行里保持可读的最小的值。
  static const double minBarFontSize = 10.5;

  const CalendarTaskBar({
    super.key,
    required this.task,
    required this.color,
    this.onTap,
    this.draggable = false,
    this.onDragUpdate,
    this.onDragEnd,
    this.onLongPressEnd,
    this.onLongPressStart,
    this.barHeight,
    this.barFontSize,
    this.useFullOpacity = false,
    this.showLabel = true,
    this.ghostNotifier,
  });

  @override
  State<CalendarTaskBar> createState() => _CalendarTaskBarState();
}

class _CalendarTaskBarState extends State<CalendarTaskBar> {
  bool _isDragging = false;
  Offset? _dragStartPosition;
  bool _hasMoved = false;

  @override
  Widget build(BuildContext context) {
    return _buildBarContent();
  }

  /// 高优先级描边：用**任务条自身的前景色**，不用 error 红。
  ///
  /// 改造前用 `SemanticColors.errorOf(context)`（红）：任务条底色已经是
  /// 清单色（棕/绿/蓝…），红框压上去变成「红配彩」，整屏都是刺眼的描边
  /// （2026-10-30 周宫格截图：12 个条里 6 个红框，读不出哪条真要紧）。
  /// 高优先级是**强度**，不是**错误**；用前景色描边（同色系加深）表达
  /// 「这一条更实」，与任务卡上「高」胶囊的语义一致，且不与清单色冲突。
  BorderSide _prioritySide(CalendarTokens t, Color fgColor) {
    if (widget.task.priority != 'high') return BorderSide.none;
    return BorderSide(
      color: fgColor.withValues(alpha: 0.55),
      width: t.barHighPriorityBorderWidth,
    );
  }

  /// 事件条标题。
  ///
  /// 已完成态**不用删除线**：14dp 高的条上，删除线是一条压在字腰上的粗横线，
  /// 与「字被切了一半」视觉上无法区分（2026-10-30 月历截图）。改为在标题前
  /// 挂一颗 10px 勾选标，保留原有降透明，状态照样一眼可辨。
  /// 条内横向内边距：色条模式不排标题，不留字距。
  ///
  /// 已完成态统一为「勾选标 + 降透明」这一种表达（契约 §8.12c.3）：月视图
  /// 事件条是日历域的基准画法，任务卡片与年视图不得另起画法。
  EdgeInsets _barPadding(CalendarTokens t) => widget.showLabel
      ? EdgeInsets.symmetric(horizontal: t.barHorizontalPad)
      : EdgeInsets.zero;

  Widget _buildLabel(Color fgColor, double fontSize, bool isCompleted) {
    if (!widget.showLabel) return const SizedBox.shrink();
    final text = Text(
      widget.task.title,
      style: TextStyle(
        fontFamily: SymNexTypography.fontFamilySans,
        fontFamilyFallback: SymNexTypography.fontFamilyFallback,
        fontSize: fontSize,
        color: fgColor,
        decoration: isCompleted ? TextDecoration.lineThrough : null,
        height: 1.2,
      ),
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
    );
    return text;
  }

  Widget _buildBarContent() {
    final t = CalendarTokens.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fgColor = SemanticColors.moduleForegroundFromColor(
      widget.color,
      isDark: isDark,
    );

    // 三态状态签名（D8 状态降维）：dropped 同样降透+删除线；
    // blocked/waiting 属性由胶囊行表达。
    final progress = StatusAggregation.progressStatusOf(widget.task.status);
    final isCompleted = progress == TaskProgressStatus.completed;

    if (!widget.draggable) {
      final effectiveHeight = widget.barHeight ?? t.taskBarHeight;
      final effectiveFontSize = math.max(
        widget.barFontSize ?? t.taskTitleCompact,
        CalendarTaskBar.minBarFontSize,
      );
      // 事件条底色与图例色点同明度（契约 §8.12c.1）：图例是事件条的解码表，
      // 两边明度差一档时用户会以为图例色和格子里的条不是一回事。归属色是
      // 内容语义，透明度不是表达状态的手段。
      final bgColor = widget.color;

      return Semantics(
        label: widget.showLabel ? 'task_bar' : 'task_bar ${widget.task.title}',
        button: true,
        child: Opacity(
          opacity: TaskStatusTextStyle.opacityOf(progress) >= 1.0 ? 1.0 : 0.84,
          child: GestureDetector(
            onTap: widget.onTap,
            child: Container(
              height: effectiveHeight,
              decoration: smoothDecoration(
                color: bgColor,
                radius: t.barCornerRadius,
                side: _prioritySide(t, fgColor),
              ),
              padding: _barPadding(t),
              alignment: Alignment.centerLeft,
              child: _buildLabel(fgColor, effectiveFontSize, isCompleted),
            ),
          ),
        ),
      );
    }

    return Semantics(
      label: widget.showLabel ? 'task_bar' : 'task_bar ${widget.task.title}',
      button: true,
      child: Opacity(
        opacity: isCompleted ? 0.84 : 1.0,
        child: GestureDetector(
          onTap: widget.onTap,
          onLongPressStart: (details) {
            AppLogger.instance.i(
              '[TASKBAR-DRAG] onLongPressStart: taskId=${widget.task.id}, draggable=${widget.draggable}, pos=${details.globalPosition}',
              tag: LogTag.ui,
            );
            HapticFeedback.mediumImpact();
            widget.onLongPressStart?.call(widget.task, details.globalPosition);
            setState(() {
              _isDragging = true;
              _dragStartPosition = details.globalPosition;
              _hasMoved = false;
            });
          },
          onLongPressMoveUpdate: (details) {
            if (_dragStartPosition != null) {
              final distance =
                  (details.globalPosition - _dragStartPosition!).distance;
              if (distance > t.dragThreshold && !_hasMoved) {
                _hasMoved = true;
              }
            }
            AppLogger.instance.d(
              '[TASKBAR-DRAG] onLongPressMoveUpdate: taskId=${widget.task.id}, offsetFromOrigin=${details.offsetFromOrigin}, distance=${_dragStartPosition != null ? (details.globalPosition - _dragStartPosition!).distance.toStringAsFixed(1) : "null"}, hasMoved=$_hasMoved',
              tag: LogTag.ui,
            );
            widget.onDragUpdate?.call(
              widget.task,
              details.globalPosition,
              details.offsetFromOrigin,
            );
          },
          onLongPressEnd: (details) {
            AppLogger.instance.i(
              '[TASKBAR-DRAG] onLongPressEnd: taskId=${widget.task.id}, hasMoved=$_hasMoved, pos=${details.globalPosition}',
              tag: LogTag.ui,
            );
            setState(() => _isDragging = false);
            if (_hasMoved) {
              HapticFeedback.lightImpact();
              widget.onDragEnd?.call(widget.task, details.globalPosition);
            } else {
              widget.onLongPressEnd?.call();
            }
            _dragStartPosition = null;
          },
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            decoration: smoothDecoration(
              radius: t.barCornerRadius,
              shadows: _isDragging
                  ? AppElevation.shadowMd(context)
                  : const <BoxShadow>[],
            ),
            child: AnimatedOpacity(
              opacity: _isDragging
                  ? t.barDragOpacity
                  : (widget.ghostNotifier?.value.draggingTaskId ==
                            widget.task.id
                        ? t.barGhostOpacity
                        : 1.0),
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              child: Container(
                height: widget.barHeight ?? t.taskBarHeight,
                decoration: smoothDecoration(
                  // 与非拖拽分支同一口径：底色不降透明，与图例同明度（§8.12c.1）。
                  color: widget.color,
                  radius: t.barCornerRadius,
                  side: _prioritySide(t, fgColor),
                ),
                padding: _barPadding(t),
                alignment: Alignment.centerLeft,
                child: _buildLabel(
                  fgColor,
                  math.max(
                    widget.barFontSize ?? t.taskTitleCompact,
                    CalendarTaskBar.minBarFontSize,
                  ),
                  isCompleted,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
