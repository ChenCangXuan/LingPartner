import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import 'app_spacing.dart';
import 'partner_theme.dart';
import 'partner_token_colors.dart';

class CalendarTokens extends ThemeExtension<CalendarTokens> {
  const CalendarTokens({
    required this.cellGap,
    required this.cellPaddingH,
    required this.cellPaddingV,
    required this.timeAxisWidth,
    required this.timeAxisGap,
    required this.hourHeight,
    required this.taskCardGap,
    required this.dateBarHeight,
    required this.cellDate,
    required this.cellDateToday,
    required this.timeLabel,
    required this.taskTitleCompact,
    required this.taskTitleNormal,
    required this.monthName,
    required this.weekdayLabel,
    required this.todayIndicatorSize,
    required this.taskDotSize,
    required this.taskBarHeight,
    required this.allDayTaskBarHeight,
    required this.miniCalCellSize,
    required this.yearMonthCardPadding,
    required this.cellBackgroundColor,
    required this.cellNonMonthColor,
    required this.cellTodayBgColor,
    required this.cellTodayTextColor,
    required this.cellNonMonthTextColor,
    required this.cellTodayWeekdayTextColor,
    required this.cellSelectedBgColor,
    required this.gridLineColor,
    required this.taskCardBgColor,
    required this.heatmapZeroColor,
    required this.heatmapLowColor,
    required this.heatmapHighColor,
    required this.holidayAnnotationColor,
    required this.cellTodayInvertedBgColor,
    required this.cellTodayInvertedTextColor,
    required this.taskCardBorderColor,
    required this.bodyRightMargin,
    required this.dragTargetBorderColor,
    required this.dragTargetHighlightColor,
    required this.todayColumnBgColor,
    required this.dragThreshold,
    required this.insertIndicatorHeight,
    required this.edgeGlowWidth,
    required this.viewSwitchDuration,
    required this.viewSwitchCurve,
    required this.yearCardAspectRatio,
    required this.yearGridSpacing,
    required this.yearMonthNameGap,
    required this.yearMonthNameBottomPad,
    required this.monthBarGap,
    required this.monthBarMaxVisible,
    required this.monthStripHeight,
    required this.barCornerRadius,
    required this.barHorizontalPad,
    required this.barHighPriorityBorderWidth,
    required this.barInactiveOpacity,
    required this.barDragOpacity,
    required this.barGhostOpacity,
  });

  /// 浅色日历令牌。
  ///
  /// [tokens] 为当前调色板；为 null 时回落 v1 常量（单测裸 MaterialApp 场景）。
  /// 主色系槽位（今日底色、热力、拖拽提示、选中底）必须跟随调色板——
  /// 改造前写死 `PartnerColors.primary` 等 v1 常量，换预设后日历仍是印章青蓝。
  CalendarTokens.light({PartnerTokenColors? tokens})
      : cellGap = 1.0,
        cellPaddingH = 2.0,
        cellPaddingV = 1.0,
        timeAxisWidth = 40.0,
        timeAxisGap = 4.0,
        hourHeight = 48.0,
        taskCardGap = 1.0,
        dateBarHeight = 44.0,
        cellDate = 10.0,
        cellDateToday = 11.0,
        timeLabel = 11.0,
        taskTitleCompact = 9.0,
        taskTitleNormal = 11.0,
        monthName = 12.0,
        weekdayLabel = 9.0,
        todayIndicatorSize = 20.0,
        taskDotSize = 6.0,
        taskBarHeight = 14.0,
        allDayTaskBarHeight = 20.0,
        miniCalCellSize = 28.0,
        yearMonthCardPadding = 6.0,
        yearCardAspectRatio = 1.3,
        yearGridSpacing = 4.0,
        yearMonthNameGap = 6.0,
        yearMonthNameBottomPad = 4.0,
        monthBarGap = 2.0,
        monthBarMaxVisible = 5,
        monthStripHeight = 6.0,
        barCornerRadius = 2.0,
        barHorizontalPad = 4.0,
        barHighPriorityBorderWidth = 1.5,
        barInactiveOpacity = 0.55,
        barDragOpacity = 0.7,
        barGhostOpacity = 0.3,
        cellBackgroundColor = (tokens ?? PartnerTokenColors.light).surfaceCard,
        cellNonMonthColor = Colors.transparent,
        cellTodayBgColor = (tokens ?? PartnerTokenColors.light).primary,
        cellTodayTextColor = Colors.white,
        cellNonMonthTextColor = (tokens ?? PartnerTokenColors.light).disabledWarmFg.withValues(alpha: 0.60),
        cellTodayWeekdayTextColor = (tokens ?? PartnerTokenColors.light).primary,
        cellSelectedBgColor = (tokens ?? PartnerTokenColors.light).primary200,
        gridLineColor = (tokens ?? PartnerTokenColors.light).dividerLine,
        taskCardBgColor = (tokens ?? PartnerTokenColors.light).surfaceCard,
        heatmapZeroColor = (tokens ?? PartnerTokenColors.light).dividerSubtle,
        heatmapLowColor =
            (tokens ?? PartnerTokenColors.light).primaryMuted,
        heatmapHighColor = (tokens ?? PartnerTokenColors.light).primary,
        // 节假日是日期事实，不是任务归属，也不是状态：取中性墨色，不与任何
        // 清单/分组色系撞色（契约 §8.12c.2）。原用 statusSuccess 绿，与「生活」
        // 分类绿同系，月视图里分不清是节假日还是有生活类任务。
        holidayAnnotationColor =
            (tokens ?? PartnerTokenColors.light).textSecondary,
        cellTodayInvertedBgColor = (tokens ?? PartnerTokenColors.light).surfaceCard,
        cellTodayInvertedTextColor = (tokens ?? PartnerTokenColors.light).primary,
        taskCardBorderColor = (tokens ?? PartnerTokenColors.light).dividerLine,
        bodyRightMargin = 4.0,
        dragTargetBorderColor =
            (tokens ?? PartnerTokenColors.light).primary.withValues(alpha: 0.5),
        dragTargetHighlightColor =
            (tokens ?? PartnerTokenColors.light).primary.withValues(alpha: 0.15),
        todayColumnBgColor = Colors.transparent,
        dragThreshold = 8.0,
        insertIndicatorHeight = 1.5,
        edgeGlowWidth = 40.0,
        viewSwitchDuration = const Duration(milliseconds: 200),
        viewSwitchCurve = Curves.easeOutCubic;

  /// 暗色日历令牌。语义同 [CalendarTokens.light]。
  CalendarTokens.dark({PartnerTokenColors? tokens})
      : cellGap = 1.0,
        cellPaddingH = 2.0,
        cellPaddingV = 1.0,
        timeAxisWidth = 40.0,
        timeAxisGap = 4.0,
        hourHeight = 48.0,
        taskCardGap = 1.0,
        dateBarHeight = 44.0,
        cellDate = 10.0,
        cellDateToday = 11.0,
        timeLabel = 11.0,
        taskTitleCompact = 9.0,
        taskTitleNormal = 11.0,
        monthName = 12.0,
        weekdayLabel = 9.0,
        todayIndicatorSize = 20.0,
        taskDotSize = 6.0,
        taskBarHeight = 14.0,
        allDayTaskBarHeight = 20.0,
        miniCalCellSize = 28.0,
        yearMonthCardPadding = 6.0,
        yearCardAspectRatio = 1.3,
        yearGridSpacing = 4.0,
        yearMonthNameGap = 6.0,
        yearMonthNameBottomPad = 4.0,
        monthBarGap = 2.0,
        monthBarMaxVisible = 5,
        monthStripHeight = 6.0,
        barCornerRadius = 2.0,
        barHorizontalPad = 4.0,
        barHighPriorityBorderWidth = 1.5,
        barInactiveOpacity = 0.55,
        barDragOpacity = 0.7,
        barGhostOpacity = 0.3,
        cellBackgroundColor = (tokens ?? PartnerTokenColors.dark).surfaceCard,
        cellNonMonthColor = Colors.transparent,
        cellTodayBgColor = (tokens ?? PartnerTokenColors.dark).primary,
        cellTodayTextColor = const Color(0xFF1A1A1A),
        cellNonMonthTextColor = (tokens ?? PartnerTokenColors.dark).disabledWarmFg.withValues(alpha: 0.68),
        cellTodayWeekdayTextColor = (tokens ?? PartnerTokenColors.dark).primary,
        cellSelectedBgColor = (tokens ?? PartnerTokenColors.dark).surfaceRaised,
        gridLineColor = (tokens ?? PartnerTokenColors.dark).dividerLine,
        taskCardBgColor = (tokens ?? PartnerTokenColors.dark).surfaceRaised,
        heatmapZeroColor = (tokens ?? PartnerTokenColors.dark).dividerSubtle,
        heatmapLowColor =
            (tokens ?? PartnerTokenColors.dark).primaryMuted,
        heatmapHighColor = (tokens ?? PartnerTokenColors.dark).primary,
        // 与浅色同一口径：节假日取中性墨色，不占任何状态色（§8.12c.2）。
        holidayAnnotationColor =
            (tokens ?? PartnerTokenColors.dark).textSecondary,
        cellTodayInvertedBgColor =
            (tokens ?? PartnerTokenColors.dark).surfaceRaised,
        cellTodayInvertedTextColor = (tokens ?? PartnerTokenColors.dark).primary,
        taskCardBorderColor = (tokens ?? PartnerTokenColors.dark).dividerLine,
        bodyRightMargin = 4.0,
        dragTargetBorderColor =
            (tokens ?? PartnerTokenColors.dark).primary.withValues(alpha: 0.5),
        dragTargetHighlightColor =
            (tokens ?? PartnerTokenColors.dark).primary.withValues(alpha: 0.30),
        todayColumnBgColor = Colors.transparent,
        dragThreshold = 8.0,
        insertIndicatorHeight = 1.5,
        edgeGlowWidth = 40.0,
        viewSwitchDuration = const Duration(milliseconds: 200),
        viewSwitchCurve = Curves.easeOutCubic;

  final double cellGap;
  final double cellPaddingH;
  final double cellPaddingV;
  final double timeAxisWidth;
  final double timeAxisGap;
  final double hourHeight;
  final double taskCardGap;
  final double dateBarHeight;

  final double cellDate;
  final double cellDateToday;
  final double timeLabel;
  final double taskTitleCompact;
  final double taskTitleNormal;
  final double monthName;
  final double weekdayLabel;

  final double todayIndicatorSize;
  final double taskDotSize;
  final double taskBarHeight;
  final double allDayTaskBarHeight;
  final double miniCalCellSize;
  final double yearMonthCardPadding;

  final Color cellBackgroundColor;
  final Color cellNonMonthColor;
  final Color cellTodayBgColor;
  final Color cellTodayTextColor;
  final Color cellNonMonthTextColor;
  final Color cellTodayWeekdayTextColor;
  final Color cellSelectedBgColor;
  final Color gridLineColor;
  final Color taskCardBgColor;
  final Color heatmapZeroColor;
  final Color heatmapLowColor;
  final Color heatmapHighColor;

  /// 年历图例和日期必须走同一强度阶梯。过渡色由当前主题解析，不另设调色板。
  Color heatmapFill(int count) => switch (count) {
    <= 0 => heatmapZeroColor,
    1 => Color.lerp(heatmapLowColor, heatmapHighColor, .20)!,
    <= 3 => Color.lerp(heatmapLowColor, heatmapHighColor, .45)!,
    _ => heatmapHighColor,
  };
  final Color holidayAnnotationColor;
  final Color cellTodayInvertedBgColor;
  final Color cellTodayInvertedTextColor;
  final Color taskCardBorderColor;
  final double bodyRightMargin;
  final Color dragTargetBorderColor;
  final Color dragTargetHighlightColor;
  final Color todayColumnBgColor;
  final double dragThreshold;
  final double insertIndicatorHeight;
  final double edgeGlowWidth;

  final Duration viewSwitchDuration;
  final Curve viewSwitchCurve;

  // ============================================================
  // 年视图布局（2026-10-30 令牌化）
  // ============================================================
  //
  // 改造前这些值硬编码在 year_view 里，且**估算与实际渲染不一致**：卡片内
  // 实际是「月份名 12 + 间距 6 + 表格 7 行 + 底部 4」，但可用高按
  // `cardHeight - 20 - (padding*2+4)` 算，把 `+4` 当成了内边距的一部分，
  // 同时月份名按 20 估（实际 18）——两个误差叠加，3/8/11 月实测
  // `BOTTOM OVERFLOWED BY 1.00 PIXELS`（2026-10-30 模拟器截图）。

  /// 年视图月卡高宽比。
  final double yearCardAspectRatio;

  /// 年视图月卡网格间距。
  final double yearGridSpacing;

  /// 月份名与下方网格的间距。
  final double yearMonthNameGap;

  /// 网格底部内边距（预留「+N」溢出提示的位置）。
  final double yearMonthNameBottomPad;

  // ============================================================
  // 任务条视觉规格（2026-10-30 令牌化）
  // ============================================================

  /// 月视图格子内相邻任务条的间距。
  final double monthBarGap;

  /// 月视图格子内最多显示的任务条数（超出折叠为「+N」）。
  final int monthBarMaxVisible;

  /// 月视图任务色条高度。
  ///
  /// 月视图只表达「数量与类型」（信息预算），条内不排标题，
  /// 所以条高从 14dp 压到 6dp：同格能放下的条数从 3 条升到 5 条。
  final double monthStripHeight;

  /// 任务条圆角。
  final double barCornerRadius;

  /// 任务条水平内边距。
  final double barHorizontalPad;

  /// 高优先级任务条的描边宽度。
  final double barHighPriorityBorderWidth;

  /// 已完成/已放弃任务条的透明度。
  final double barInactiveOpacity;

  /// 拖拽中任务条的透明度。
  final double barDragOpacity;

  /// 拖拽幽灵占位的透明度。
  final double barGhostOpacity;

  /// 月视图底部为全局悬浮 FAB 预留的纵向高度（dp）。
  ///
  /// `GlobalBreathingFAB` 是全局悬浮层，默认 `bottom: 180`、尺寸 56，其
  /// **顶边**距屏幕底 236。月视图 6 行铺满可用高时末行正好落进它的纵向带
  /// ——2026-10-30 模拟器实测：末行底部 y=679.3，FAB 顶边 y=575.3，重叠
  /// 104dp，31 日格子的任务条被盖住，读不出来也点不到。
  ///
  /// 让位量 = FAB 顶边距底整值（`fabDefaultBottom + fabSize` = 236）：
  /// 月历从顶部一直铺到 FAB 顶边，既不被压、也不留大片空白。
  /// 行高由 MonthGrid 按 6 行向下取整到 0.1 计算，避免亚像素累积溢出。
  ///
  /// **容器高与 availableHeight 必须用同一个让位量**，否则 Table 只铺到
  /// availableHeight、容器剩余部分变成底部空白（见 month_view 注释）。
  static const double monthBottomClearance =
      PartnerTheme.fabDefaultBottom + PartnerTheme.fabSize;

  /// 月视图的周行高（dp）。
  ///
  /// 月视图的周网格与它的骨架共用这一个值：骨架必须和实物同高，
  /// 否则首屏占位换成真实内容时会跳一下。
  static const double monthWeekRowHeight = 56.0;

  /// Compact months retain six touch rows and a readable heading. Below this
  /// floor the year grid scrolls; we never crop off the last quarter.
  static const double yearComfortableMonthHeight =
      AppSpacing.space16 + AppSpacing.lg;
  static const double yearCompactMonthHeight = AppSpacing.space16;
  static const double yearCompactInset = AppSpacing.half;

  static CalendarTokens of(BuildContext context) =>
      Theme.of(context).extension<CalendarTokens>() ??
      CalendarTokens.light();

  @override
  CalendarTokens copyWith({
    double? cellGap,
    double? cellPaddingH,
    double? cellPaddingV,
    double? timeAxisWidth,
    double? timeAxisGap,
    double? hourHeight,
    double? taskCardGap,
    double? dateBarHeight,
    double? cellDate,
    double? cellDateToday,
    double? timeLabel,
    double? taskTitleCompact,
    double? taskTitleNormal,
    double? monthName,
    double? weekdayLabel,
    double? todayIndicatorSize,
    double? taskDotSize,
    double? taskBarHeight,
    double? allDayTaskBarHeight,
    double? miniCalCellSize,
    double? yearMonthCardPadding,
    Color? cellBackgroundColor,
    Color? cellNonMonthColor,
    Color? cellTodayBgColor,
    Color? cellTodayTextColor,
    Color? cellNonMonthTextColor,
    Color? cellTodayWeekdayTextColor,
    Color? cellSelectedBgColor,
    Color? gridLineColor,
    Color? taskCardBgColor,
    Color? heatmapZeroColor,
    Color? heatmapLowColor,
    Color? heatmapHighColor,
    Color? holidayAnnotationColor,
    Color? cellTodayInvertedBgColor,
    Color? cellTodayInvertedTextColor,
    Color? taskCardBorderColor,
    double? bodyRightMargin,
    Color? dragTargetBorderColor,
    Color? dragTargetHighlightColor,
    Color? todayColumnBgColor,
    double? dragThreshold,
    double? insertIndicatorHeight,
    double? edgeGlowWidth,
    Duration? viewSwitchDuration,
    Curve? viewSwitchCurve,
    double? yearCardAspectRatio,
    double? yearGridSpacing,
    double? yearMonthNameGap,
    double? yearMonthNameBottomPad,
    double? monthBarGap,
    int? monthBarMaxVisible,
    double? monthStripHeight,
    double? barCornerRadius,
    double? barHorizontalPad,
    double? barHighPriorityBorderWidth,
    double? barInactiveOpacity,
    double? barDragOpacity,
    double? barGhostOpacity,
  }) {
    return CalendarTokens(
      cellGap: cellGap ?? this.cellGap,
      cellPaddingH: cellPaddingH ?? this.cellPaddingH,
      cellPaddingV: cellPaddingV ?? this.cellPaddingV,
      timeAxisWidth: timeAxisWidth ?? this.timeAxisWidth,
      timeAxisGap: timeAxisGap ?? this.timeAxisGap,
      hourHeight: hourHeight ?? this.hourHeight,
      taskCardGap: taskCardGap ?? this.taskCardGap,
      dateBarHeight: dateBarHeight ?? this.dateBarHeight,
      cellDate: cellDate ?? this.cellDate,
      cellDateToday: cellDateToday ?? this.cellDateToday,
      timeLabel: timeLabel ?? this.timeLabel,
      taskTitleCompact: taskTitleCompact ?? this.taskTitleCompact,
      taskTitleNormal: taskTitleNormal ?? this.taskTitleNormal,
      monthName: monthName ?? this.monthName,
      weekdayLabel: weekdayLabel ?? this.weekdayLabel,
      todayIndicatorSize: todayIndicatorSize ?? this.todayIndicatorSize,
      taskDotSize: taskDotSize ?? this.taskDotSize,
      taskBarHeight: taskBarHeight ?? this.taskBarHeight,
      allDayTaskBarHeight: allDayTaskBarHeight ?? this.allDayTaskBarHeight,
      miniCalCellSize: miniCalCellSize ?? this.miniCalCellSize,
      yearMonthCardPadding: yearMonthCardPadding ?? this.yearMonthCardPadding,
      cellBackgroundColor: cellBackgroundColor ?? this.cellBackgroundColor,
      cellNonMonthColor: cellNonMonthColor ?? this.cellNonMonthColor,
      cellTodayBgColor: cellTodayBgColor ?? this.cellTodayBgColor,
      cellTodayTextColor: cellTodayTextColor ?? this.cellTodayTextColor,
      cellNonMonthTextColor: cellNonMonthTextColor ?? this.cellNonMonthTextColor,
      cellTodayWeekdayTextColor: cellTodayWeekdayTextColor ?? this.cellTodayWeekdayTextColor,
      cellSelectedBgColor: cellSelectedBgColor ?? this.cellSelectedBgColor,
      gridLineColor: gridLineColor ?? this.gridLineColor,
      taskCardBgColor: taskCardBgColor ?? this.taskCardBgColor,
      heatmapZeroColor: heatmapZeroColor ?? this.heatmapZeroColor,
      heatmapLowColor: heatmapLowColor ?? this.heatmapLowColor,
      heatmapHighColor: heatmapHighColor ?? this.heatmapHighColor,
      holidayAnnotationColor:
          holidayAnnotationColor ?? this.holidayAnnotationColor,
      cellTodayInvertedBgColor: cellTodayInvertedBgColor ?? this.cellTodayInvertedBgColor,
      cellTodayInvertedTextColor: cellTodayInvertedTextColor ?? this.cellTodayInvertedTextColor,
      taskCardBorderColor: taskCardBorderColor ?? this.taskCardBorderColor,
      bodyRightMargin: bodyRightMargin ?? this.bodyRightMargin,
      dragTargetBorderColor: dragTargetBorderColor ?? this.dragTargetBorderColor,
      dragTargetHighlightColor: dragTargetHighlightColor ?? this.dragTargetHighlightColor,
      todayColumnBgColor: todayColumnBgColor ?? this.todayColumnBgColor,
      dragThreshold: dragThreshold ?? this.dragThreshold,
      insertIndicatorHeight: insertIndicatorHeight ?? this.insertIndicatorHeight,
      edgeGlowWidth: edgeGlowWidth ?? this.edgeGlowWidth,
      viewSwitchDuration: viewSwitchDuration ?? this.viewSwitchDuration,
      viewSwitchCurve: viewSwitchCurve ?? this.viewSwitchCurve,
      yearCardAspectRatio: yearCardAspectRatio ?? this.yearCardAspectRatio,
      yearGridSpacing: yearGridSpacing ?? this.yearGridSpacing,
      yearMonthNameGap: yearMonthNameGap ?? this.yearMonthNameGap,
      yearMonthNameBottomPad:
          yearMonthNameBottomPad ?? this.yearMonthNameBottomPad,
      monthBarGap: monthBarGap ?? this.monthBarGap,
      monthBarMaxVisible: monthBarMaxVisible ?? this.monthBarMaxVisible,
      monthStripHeight: monthStripHeight ?? this.monthStripHeight,
      barCornerRadius: barCornerRadius ?? this.barCornerRadius,
      barHorizontalPad: barHorizontalPad ?? this.barHorizontalPad,
      barHighPriorityBorderWidth:
          barHighPriorityBorderWidth ?? this.barHighPriorityBorderWidth,
      barInactiveOpacity: barInactiveOpacity ?? this.barInactiveOpacity,
      barDragOpacity: barDragOpacity ?? this.barDragOpacity,
      barGhostOpacity: barGhostOpacity ?? this.barGhostOpacity,
    );
  }

  @override
  CalendarTokens lerp(covariant CalendarTokens? other, double t) {
    if (other is! CalendarTokens) return this;
    return CalendarTokens(
      cellGap: lerpDouble(cellGap, other.cellGap, t)!,
      cellPaddingH: lerpDouble(cellPaddingH, other.cellPaddingH, t)!,
      cellPaddingV: lerpDouble(cellPaddingV, other.cellPaddingV, t)!,
      timeAxisWidth: lerpDouble(timeAxisWidth, other.timeAxisWidth, t)!,
      timeAxisGap: lerpDouble(timeAxisGap, other.timeAxisGap, t)!,
      hourHeight: lerpDouble(hourHeight, other.hourHeight, t)!,
      taskCardGap: lerpDouble(taskCardGap, other.taskCardGap, t)!,
      dateBarHeight: lerpDouble(dateBarHeight, other.dateBarHeight, t)!,
      cellDate: lerpDouble(cellDate, other.cellDate, t)!,
      cellDateToday: lerpDouble(cellDateToday, other.cellDateToday, t)!,
      timeLabel: lerpDouble(timeLabel, other.timeLabel, t)!,
      taskTitleCompact: lerpDouble(taskTitleCompact, other.taskTitleCompact, t)!,
      taskTitleNormal: lerpDouble(taskTitleNormal, other.taskTitleNormal, t)!,
      monthName: lerpDouble(monthName, other.monthName, t)!,
      weekdayLabel: lerpDouble(weekdayLabel, other.weekdayLabel, t)!,
      todayIndicatorSize:
          lerpDouble(todayIndicatorSize, other.todayIndicatorSize, t)!,
      taskDotSize: lerpDouble(taskDotSize, other.taskDotSize, t)!,
      taskBarHeight: lerpDouble(taskBarHeight, other.taskBarHeight, t)!,
      allDayTaskBarHeight: lerpDouble(allDayTaskBarHeight, other.allDayTaskBarHeight, t)!,
      miniCalCellSize: lerpDouble(miniCalCellSize, other.miniCalCellSize, t)!,
      yearMonthCardPadding:
          lerpDouble(yearMonthCardPadding, other.yearMonthCardPadding, t)!,
      cellBackgroundColor:
          Color.lerp(cellBackgroundColor, other.cellBackgroundColor, t)!,
      cellNonMonthColor:
          Color.lerp(cellNonMonthColor, other.cellNonMonthColor, t)!,
      cellTodayBgColor:
          Color.lerp(cellTodayBgColor, other.cellTodayBgColor, t)!,
      cellTodayTextColor:
          Color.lerp(cellTodayTextColor, other.cellTodayTextColor, t)!,
      cellNonMonthTextColor:
          Color.lerp(cellNonMonthTextColor, other.cellNonMonthTextColor, t)!,
      cellTodayWeekdayTextColor:
          Color.lerp(cellTodayWeekdayTextColor, other.cellTodayWeekdayTextColor, t)!,
      cellSelectedBgColor:
          Color.lerp(cellSelectedBgColor, other.cellSelectedBgColor, t)!,
      gridLineColor: Color.lerp(gridLineColor, other.gridLineColor, t)!,
      taskCardBgColor:
          Color.lerp(taskCardBgColor, other.taskCardBgColor, t)!,
      heatmapZeroColor:
          Color.lerp(heatmapZeroColor, other.heatmapZeroColor, t)!,
      heatmapLowColor: Color.lerp(heatmapLowColor, other.heatmapLowColor, t)!,
      heatmapHighColor:
          Color.lerp(heatmapHighColor, other.heatmapHighColor, t)!,
      holidayAnnotationColor:
          Color.lerp(holidayAnnotationColor, other.holidayAnnotationColor, t)!,
      cellTodayInvertedBgColor: Color.lerp(cellTodayInvertedBgColor, other.cellTodayInvertedBgColor, t)!,
      cellTodayInvertedTextColor: Color.lerp(cellTodayInvertedTextColor, other.cellTodayInvertedTextColor, t)!,
      taskCardBorderColor: Color.lerp(taskCardBorderColor, other.taskCardBorderColor, t)!,
      bodyRightMargin: lerpDouble(bodyRightMargin, other.bodyRightMargin, t)!,
      dragTargetBorderColor: Color.lerp(dragTargetBorderColor, other.dragTargetBorderColor, t)!,
      dragTargetHighlightColor: Color.lerp(dragTargetHighlightColor, other.dragTargetHighlightColor, t)!,
      todayColumnBgColor: Color.lerp(todayColumnBgColor, other.todayColumnBgColor, t)!,
      dragThreshold: lerpDouble(dragThreshold, other.dragThreshold, t)!,
      insertIndicatorHeight: lerpDouble(insertIndicatorHeight, other.insertIndicatorHeight, t)!,
      edgeGlowWidth: lerpDouble(edgeGlowWidth, other.edgeGlowWidth, t)!,
      viewSwitchDuration:
          _lerpDuration(viewSwitchDuration, other.viewSwitchDuration, t),
      viewSwitchCurve: t < 0.5 ? viewSwitchCurve : other.viewSwitchCurve,
      yearCardAspectRatio:
          lerpDouble(yearCardAspectRatio, other.yearCardAspectRatio, t)!,
      yearGridSpacing: lerpDouble(yearGridSpacing, other.yearGridSpacing, t)!,
      yearMonthNameGap:
          lerpDouble(yearMonthNameGap, other.yearMonthNameGap, t)!,
      yearMonthNameBottomPad: lerpDouble(
        yearMonthNameBottomPad,
        other.yearMonthNameBottomPad,
        t,
      )!,
      monthBarGap: lerpDouble(monthBarGap, other.monthBarGap, t)!,
      // 条数/透明度不插值：它们没有「中间态」，取 t<0.5 的近端值。
      monthStripHeight:
          lerpDouble(monthStripHeight, other.monthStripHeight, t)!,
      monthBarMaxVisible:
          t < 0.5 ? monthBarMaxVisible : other.monthBarMaxVisible,
      barCornerRadius: lerpDouble(barCornerRadius, other.barCornerRadius, t)!,
      barHorizontalPad:
          lerpDouble(barHorizontalPad, other.barHorizontalPad, t)!,
      barHighPriorityBorderWidth: lerpDouble(
        barHighPriorityBorderWidth,
        other.barHighPriorityBorderWidth,
        t,
      )!,
      barInactiveOpacity:
          lerpDouble(barInactiveOpacity, other.barInactiveOpacity, t)!,
      barDragOpacity: lerpDouble(barDragOpacity, other.barDragOpacity, t)!,
      barGhostOpacity: lerpDouble(barGhostOpacity, other.barGhostOpacity, t)!,
    );
  }

  static Duration _lerpDuration(Duration a, Duration b, double t) {
    return Duration(
      microseconds: (a.inMicroseconds + (b.inMicroseconds - a.inMicroseconds) * t).round(),
    );
  }
}
