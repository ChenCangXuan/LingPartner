import 'package:flutter/material.dart';

import '../../../../../core/theme/app_elevation.dart';

import 'package:flutter/services.dart';

import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../domain/status_aggregation.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_time_compat.dart';
import '../utils/calendar_utils.dart';
import '../utils/calendar_overlap_layout.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';

class CalendarTaskCard extends StatefulWidget {
  final Task task;
  final Color color;
  final double top;
  final double height;
  final VoidCallback? onTap;
  final void Function(Task task, Offset globalPosition, Offset delta)?
  onDragUpdate;
  final void Function(Task task, Offset globalPosition, Task? dragStartTask)?
  onDragEnd;
  final void Function(Task task, double newStartHour)? onStartTimeDragEnd;
  final void Function(Task task, double newEndHour)? onEndTimeDragEnd;
  final void Function(Task task, bool isTop, double deltaY)? onEdgeDragUpdate;
  final ValueNotifier<DragGhostState>? ghostNotifier;

  /// 并发分列槽位：同列里时间重叠的块按槽位收窄并排，不再整块互相压字。
  ///
  /// 由 CalendarOverlapLayout.assign 给出；不传时按独占整列渲染。
  final CalendarOverlapSlot? overlapSlot;

  /// 最小卡片高度（point 模式下限）
  static const double minPointHeight = 20.0;

  /// point 模式上下内边距各 4px
  static const double pointVerticalPadding = 4.0;

  /// 边缘拖拽手柄高度
  static const double edgeHandleHeight = 12.0;

  /// 支持边缘拖拽的最小卡片高度
  static const double minEdgeDragHeight = 36.0;

  /// 紧凑档上界：低于此高度改走「左色条 + 单行微标签」。
  ///
  /// 并发事件被排进同一列时，父层给的高度可能只有十几 dp。旧实现会把
  /// point 模式**撑高**到能放下一行字（[adaptivePointHeight] 最少 20dp），
  /// 撑出去的部分被父层的 ClipRect 横腰切掉，标题就只剩上半截笔画
  /// （2026-10-30 周时间轴截图里的「拖拽测 试树 B: 今日 觉子树」）。
  /// 紧凑档不再撑高：块有多高就画多高，字放不下就只留色条。
  static const double compactCardMaxHeight = 22.0;

  /// 紧凑档里允许出现微标签的最小高度（放不下一行 10.5sp 字就只留色条）。
  static const double microLabelMinHeight = 14.0;

  /// 紧凑档微标签字号下限（与 [CalendarTaskBar.minBarFontSize] 同口径）。
  static const double compactLabelFontSize = 10.5;

  /// 紧凑档底色透明度：时间占用用一层淡染，不另画前导装饰。
  static const double compactFillAlphaDark = 0.22;
  static const double compactFillAlphaLight = 0.14;

  /// 标题可读列宽下限：块宽低于此值时标题只排一行、不排时间行。
  ///
  /// 并发分列后列宽会被压到几十 dp，再按高度排多行会把汉字挤成竖排。
  static const double minTextColumnWidth = 72.0;

  /// 计算 point 模式卡片的自适应高度
  static double adaptivePointHeight(String title, TextStyle style) {
    final textPainter = TextPainter(
      text: TextSpan(text: title, style: style),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout(minWidth: 0, maxWidth: double.infinity);
    final textHeight = textPainter.height;
    textPainter.dispose();
    return (textHeight + pointVerticalPadding * 2).clamp(
      minPointHeight,
      double.infinity,
    );
  }

  /// 是否支持边缘拖拽：range 模式且高度 >= 36px
  bool get supportsEdgeDrag =>
      task.effectiveTimeMode == 'range' && height >= minEdgeDragHeight;

  const CalendarTaskCard({
    super.key,
    required this.task,
    required this.color,
    required this.top,
    required this.height,
    this.onTap,
    this.onDragUpdate,
    this.onDragEnd,
    this.onStartTimeDragEnd,
    this.onEndTimeDragEnd,
    this.onEdgeDragUpdate,
    this.ghostNotifier,
    this.overlapSlot,
  });

  @override
  State<CalendarTaskCard> createState() => _CalendarTaskCardState();
}

class _CalendarTaskCardState extends State<CalendarTaskCard> {
  bool _isDragging = false;
  bool _hasMoved = false;
  Offset? _dragStartPosition;
  Offset? _lastDragPosition;
  Task? _dragStartTask;

  bool _isTopHandleDragging = false;
  bool _isBottomHandleDragging = false;
  double? _edgeDragStartY;

  double? _cachedPointHeight;
  String? _cachedTitle;
  double? _cachedFontSize;

  @override
  void didUpdateWidget(CalendarTaskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.id != widget.task.id) _dragStartTask = null;
    if (oldWidget.task.title != widget.task.title) {
      _cachedPointHeight = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = CalendarTokens.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // 短任务的底色是半透明浅色，不能用实心清单色的白字。
    final isCompact = widget.height < CalendarTaskCard.compactCardMaxHeight;
    final fgColor = isCompact
        ? context.tokenColors.textPrimary
        : SemanticColors.moduleForegroundFromColor(
            widget.color,
            isDark: isDark,
          );
    // 三态状态签名（D8 状态降维）：dropped 同样降透+删除线；
    // blocked/waiting 属性由胶囊行表达。
    final progress = StatusAggregation.progressStatusOf(widget.task.status);
    final isCompleted = progress == TaskProgressStatus.completed;

    final isPointMode =
        !isCompact && widget.height <= CalendarTaskCard.minPointHeight;
    double effectiveHeight;
    if (isCompact) {
      // 紧凑档按父层给的真实高度画，绝不撑高（撑出去的部分会被父层裁掉）。
      effectiveHeight = widget.height;
    } else if (isPointMode) {
      if (_cachedPointHeight == null ||
          _cachedTitle != widget.task.title ||
          _cachedFontSize != t.taskTitleNormal) {
        _cachedTitle = widget.task.title;
        _cachedFontSize = t.taskTitleNormal;
        _cachedPointHeight = CalendarTaskCard.adaptivePointHeight(
          widget.task.title,
          TextStyle(
            fontFamily: SymNexTypography.fontFamilySans,
            fontFamilyFallback: SymNexTypography.fontFamilyFallback,
            fontSize: t.taskTitleNormal,
            height: 1.2,
          ),
        );
      }
      effectiveHeight = _cachedPointHeight!;
    } else {
      effectiveHeight = widget.height;
    }

    final canEdgeDrag = widget.supportsEdgeDrag;
    final semanticsLabel =
        'task_card ${widget.task.startTime ?? ''}${widget.task.endTime != null ? '-${widget.task.endTime}' : ''} ${widget.task.title}${widget.task.recurrence != null ? '，循环任务' : ''}';

    return Positioned(
      top: widget.top,
      left: 0,
      right: 0,
      child: _withColumnInset(
        Opacity(
          opacity: isCompleted ? 0.82 : 1.0,
          child: Semantics(
            button: true,
            label: semanticsLabel,
            child: GestureDetector(
              onTap: widget.onTap,
              onLongPressStart: (details) {
                _dragStartTask = widget.task;
                _hasMoved = false;
                _dragStartPosition = details.globalPosition;
                _lastDragPosition = details.globalPosition;
                HapticFeedback.mediumImpact();
              },
              onLongPressMoveUpdate: (details) {
                if (!_hasMoved) {
                  final distance =
                      (details.globalPosition -
                              (_dragStartPosition ?? details.globalPosition))
                          .distance;
                  if (distance > CalendarTokens.of(context).dragThreshold) {
                    _hasMoved = true;
                    setState(() {
                      _isDragging = true;
                    });
                  }
                }
                if (_hasMoved) {
                  final delta = _lastDragPosition != null
                      ? details.globalPosition - _lastDragPosition!
                      : Offset.zero;
                  _lastDragPosition = details.globalPosition;
                  widget.onDragUpdate?.call(
                    widget.task,
                    details.globalPosition,
                    delta,
                  );
                }
              },
              onLongPressCancel: () {
                _dragStartTask = null;
              },
              onLongPressEnd: (details) {
                final dragStartTask = _dragStartTask;
                _dragStartTask = null;
                setState(() => _isDragging = false);
                _dragStartPosition = null;
                _lastDragPosition = null;
                if (_hasMoved) {
                  widget.onDragEnd?.call(
                    widget.task,
                    details.globalPosition,
                    dragStartTask,
                  );
                } else {
                  widget.onTap?.call();
                }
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
                child: AnimatedScale(
                  scale: _isDragging ? 1.05 : 1.0,
                  duration: const Duration(milliseconds: 150),
                  child: AnimatedOpacity(
                    opacity: _isDragging
                        ? 0.7
                        : (widget.ghostNotifier?.value.draggingTaskId ==
                                  widget.task.id
                              ? 0.3
                              : 1.0),
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    child: Container(
                      height: effectiveHeight,
                      clipBehavior: Clip.hardEdge,
                      decoration: smoothDecoration(
                        color: isCompact
                            ? widget.color.withValues(
                                alpha: isDark
                                    ? CalendarTaskCard.compactFillAlphaDark
                                    : CalendarTaskCard.compactFillAlphaLight,
                              )
                            : widget.color,
                        radius: context.shape.radiusSm,
                        // 高优先级用前景色描边，不用 error 红：底色是清单色时
                        // 红框会变成「红配彩」，与优先级「强度」语义不符。
                        // 详见 CalendarTaskBar._prioritySide 的注释。
                        side: widget.task.priority == 'high'
                            ? BorderSide(
                                color: fgColor.withValues(alpha: 0.55),
                                width: t.barHighPriorityBorderWidth,
                              )
                            : BorderSide.none,
                      ),
                      child: Stack(
                        children: [
                          if (isCompact)
                            Positioned.fill(
                              child: _buildCompactContent(
                                t,
                                fgColor,
                                isCompleted,
                              ),
                            )
                          else
                            // 卡片内容
                            Positioned.fill(
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  final narrow =
                                      constraints.maxWidth <
                                      CalendarTaskCard.minTextColumnWidth;
                                  return Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: t.barHorizontalPad,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        () {
                                          final titleLineHeight =
                                              t.taskTitleNormal * 1.2;
                                          const contentPadding = 8.0;
                                          final timeLineHeight =
                                              t.taskTitleCompact * 1.2 + 2;

                                          int maxLines = 1;
                                          if (widget.task.effectiveTimeMode ==
                                                  'range' &&
                                              effectiveHeight >=
                                                  CalendarTaskCard
                                                      .minEdgeDragHeight) {
                                            final hasTimeLine =
                                                widget.task.startTime != null &&
                                                widget.task.endTime != null;
                                            final titleAvailable =
                                                effectiveHeight -
                                                contentPadding -
                                                (hasTimeLine
                                                    ? timeLineHeight
                                                    : 0);
                                            maxLines =
                                                (titleAvailable /
                                                        titleLineHeight)
                                                    .floor()
                                                    .clamp(1, 5);
                                          }
                                          if (narrow) maxLines = 1;
                                          // 已完成态不用删除线（14dp 高的块上，删除线
                                          // 像"字被切了一半"），改左侧勾选标 + 外层降透明。
                                          final titleText = Text(
                                            widget.task.title,
                                            style: TextStyle(
                                              fontFamily: SymNexTypography
                                                  .fontFamilySans,
                                              fontFamilyFallback:
                                                  SymNexTypography
                                                      .fontFamilyFallback,
                                              fontSize: t.taskTitleNormal,
                                              color: fgColor,
                                              decoration: isCompleted
                                                  ? TextDecoration.lineThrough
                                                  : null,
                                              height: 1.2,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                            maxLines: maxLines,
                                          );
                                          return titleText;
                                        }(),
                                        if (!narrow &&
                                            effectiveHeight >= 36 &&
                                            widget.task.startTime != null &&
                                            widget.task.endTime != null)
                                          Text(
                                            '${widget.task.startTime} - ${widget.task.endTime}',
                                            style: TextStyle(
                                              fontFamily: SymNexTypography
                                                  .fontFamilySans,
                                              fontFamilyFallback:
                                                  SymNexTypography
                                                      .fontFamilyFallback,
                                              fontSize: t.taskTitleCompact,
                                              color: fgColor.withValues(
                                                alpha: 0.8,
                                              ),
                                              height: 1.2,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                            maxLines: 1,
                                          ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),
                          if (canEdgeDrag)
                            Positioned(
                              top: 0,
                              left: 0,
                              right: 0,
                              height: 48.0,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragStart: (details) {
                                  setState(() {
                                    _isTopHandleDragging = true;
                                    _edgeDragStartY = details.globalPosition.dy;
                                  });
                                },
                                onVerticalDragUpdate: (details) {
                                  final dy = details.delta.dy;
                                  widget.onEdgeDragUpdate?.call(
                                    widget.task,
                                    true,
                                    dy,
                                  );
                                },
                                onVerticalDragEnd: (details) {
                                  setState(() => _isTopHandleDragging = false);
                                  final dy =
                                      details.globalPosition.dy -
                                      (_edgeDragStartY ??
                                          details.globalPosition.dy);
                                  final hourDelta = dy / t.hourHeight;
                                  if (hourDelta.abs() >= 0.1 &&
                                      widget.onStartTimeDragEnd != null) {
                                    final startHours = parseTimeToHours(
                                      widget.task.startTime,
                                    );
                                    if (startHours != null) {
                                      final newStartHour = snapToTime(
                                        (startHours + hourDelta - 0) *
                                            t.hourHeight,
                                        t.hourHeight,
                                        0,
                                      ).clamp(0.0, 23.0);
                                      widget.onStartTimeDragEnd!(
                                        widget.task,
                                        newStartHour,
                                      );
                                    }
                                  }
                                  _edgeDragStartY = null;
                                },
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: SizedBox(
                                    height: 24.0,
                                    child: Container(
                                      height: CalendarTaskCard.edgeHandleHeight,
                                      decoration: smoothDecoration(
                                        color: _isTopHandleDragging
                                            ? fgColor.withValues(alpha: 0.25)
                                            : fgColor.withValues(alpha: 0.08),
                                        borderRadius: BorderRadius.only(
                                          topLeft: Radius.circular(
                                            context.shape.radiusXs,
                                          ),
                                          topRight: Radius.circular(
                                            context.shape.radiusXs,
                                          ),
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: Container(
                                        width: _isTopHandleDragging ? 24 : 16,
                                        height: _isTopHandleDragging ? 2 : 1.5,
                                        decoration: BoxDecoration(
                                          color: fgColor.withValues(
                                            alpha: _isTopHandleDragging
                                                ? 0.7
                                                : 0.25,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            context.shape.micro,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          if (canEdgeDrag)
                            Positioned(
                              bottom: 0,
                              left: 0,
                              right: 0,
                              height: 48.0,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onVerticalDragStart: (details) {
                                  setState(() {
                                    _isBottomHandleDragging = true;
                                    _edgeDragStartY = details.globalPosition.dy;
                                  });
                                },
                                onVerticalDragUpdate: (details) {
                                  final dy = details.delta.dy;
                                  widget.onEdgeDragUpdate?.call(
                                    widget.task,
                                    false,
                                    dy,
                                  );
                                },
                                onVerticalDragEnd: (details) {
                                  setState(
                                    () => _isBottomHandleDragging = false,
                                  );
                                  final dy =
                                      details.globalPosition.dy -
                                      (_edgeDragStartY ??
                                          details.globalPosition.dy);
                                  final hourDelta = dy / t.hourHeight;
                                  if (hourDelta.abs() >= 0.1 &&
                                      widget.onEndTimeDragEnd != null) {
                                    final endHours = parseTimeToHours(
                                      widget.task.endTime,
                                    );
                                    if (endHours != null) {
                                      final newEndHour = snapToTime(
                                        (endHours + hourDelta - 0) *
                                            t.hourHeight,
                                        t.hourHeight,
                                        0,
                                      ).clamp(0.0, 24.0);
                                      widget.onEndTimeDragEnd!(
                                        widget.task,
                                        newEndHour,
                                      );
                                    }
                                  }
                                  _edgeDragStartY = null;
                                },
                                child: Align(
                                  alignment: Alignment.bottomCenter,
                                  child: SizedBox(
                                    height: 24.0,
                                    child: Container(
                                      height: CalendarTaskCard.edgeHandleHeight,
                                      decoration: smoothDecoration(
                                        color: _isBottomHandleDragging
                                            ? fgColor.withValues(alpha: 0.25)
                                            : fgColor.withValues(alpha: 0.08),
                                        borderRadius: BorderRadius.only(
                                          bottomLeft: Radius.circular(
                                            context.shape.radiusXs,
                                          ),
                                          bottomRight: Radius.circular(
                                            context.shape.radiusXs,
                                          ),
                                        ),
                                      ),
                                      alignment: Alignment.center,
                                      child: Container(
                                        width: _isBottomHandleDragging
                                            ? 24
                                            : 16,
                                        height: _isBottomHandleDragging
                                            ? 2
                                            : 1.5,
                                        decoration: BoxDecoration(
                                          color: fgColor.withValues(
                                            alpha: _isBottomHandleDragging
                                                ? 0.7
                                                : 0.25,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            context.shape.micro,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 并发分列内缩：把整块收进自己的列宽，避免同列重叠块互相压字。
  Widget _withColumnInset(Widget child) {
    final slot = widget.overlapSlot;
    if (slot == null || slot.columnCount <= 1) return child;
    return LayoutBuilder(
      builder: (context, constraints) {
        final columnWidth = constraints.maxWidth / slot.columnCount;
        return Padding(
          padding: EdgeInsets.only(
            left: columnWidth * slot.columnIndex,
            right: columnWidth * (slot.columnCount - slot.columnIndex - 1),
          ),
          child: child,
        );
      },
    );
  }

  /// 短事件只有连续的时间色块。高度足够时显示名称，不抢占左侧文字空间。
  ///
  /// 这块不撑高事件，宁可不画文字也不裁掉半截。
  Widget _buildCompactContent(
    CalendarTokens t,
    Color fgColor,
    bool isCompleted,
  ) {
    final showLabel = widget.height >= CalendarTaskCard.microLabelMinHeight;
    final label = Text(
      widget.task.title,
      style: TextStyle(
        fontFamily: SymNexTypography.fontFamilySans,
        fontFamilyFallback: SymNexTypography.fontFamilyFallback,
        fontSize: CalendarTaskCard.compactLabelFontSize,
        color: fgColor,
        decoration: isCompleted ? TextDecoration.lineThrough : null,
        height: 1.2,
      ),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
    );
    if (!showLabel) return const SizedBox.shrink();
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: t.barHorizontalPad),
      child: label,
    );
  }
}
