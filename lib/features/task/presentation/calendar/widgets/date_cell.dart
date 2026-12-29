import 'package:flutter/material.dart';

import '../../../../../core/theme/calendar_tokens.dart';

import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/app_icons.dart';
import '../../../../../data/database/task_database.dart';
import '../utils/holiday_utils.dart';

/// 日期下依次显示节名和任务数。没有节日时，任务数紧接日期。
class DateCell extends StatelessWidget {
  const DateCell({
    super.key,
    required this.date,
    required this.inMonth,
    required this.today,
    required this.selected,
    required this.tasks,
    required this.onSelect,
    required this.onCreate,
    required this.onDrop,
  });
  final DateTime date;
  final bool inMonth;
  final bool today;
  final bool selected;
  final List<Task> tasks;
  final VoidCallback onSelect;
  final VoidCallback onCreate;
  final ValueChanged<Task> onDrop;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final pending = tasks.where((t) => t.status != 'completed').length;
    final completed = tasks.length - pending;
    final festivals = inMonth ? HolidayUtils.names(date) : const <String>[];
    final annotation = festivals.firstOrNull;
    final label =
        '${date.month}月${date.day}日${today ? '，今天' : ''}'
        '${inMonth ? '，$pending 件待办，已完成 $completed 件' : ''}'
        '${annotation == null ? '' : '，${festivals.join('、')}'}';
    final fg = !inMonth
        ? CalendarTokens.of(context).cellNonMonthTextColor
        : today
        ? c.statusInfo
        : c.textPrimary;
    return DragTarget<Task>(
      onWillAcceptWithDetails: (details) =>
          !DateUtils.isSameDay(details.data.plannedStart, date),
      onAcceptWithDetails: (details) => onDrop(details.data),
      builder: (context, targets, _) => Semantics(
        button: true,
        selected: selected,
        label: label,
        excludeSemantics: true,
        onTap: onSelect,
        onLongPress: onCreate,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onSelect,
          onLongPress: onCreate,
          child: Container(
            margin: const EdgeInsets.all(AppSpacing.half),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.hairline,
            ),
            decoration: !selected && targets.isEmpty
                ? null
                : ShapeDecoration(
                    color: targets.isNotEmpty ? c.primaryTint1 : c.primaryTint2,
                    shape: context.shape.smoothShape(context.shape.radiusMd),
                  ),
            child: LayoutBuilder(
              builder: (context, box) {
                // 同一周的数字对齐。节日和任务按需依次占用下面两行。
                final dayHeight = (box.maxHeight * .45).clamp(
                  0.0,
                  AppSpacing.xl,
                );
                final lineHeight = (box.maxHeight - dayHeight) / 2;
                final detail = TextStyle(
                  color: c.textSecondary,
                  fontSize: PartnerTypography.label,
                  height: PartnerTypography.pill.height,
                );
                Widget line(double height, Widget child) => SizedBox(
                  height: height,
                  child: FittedBox(fit: BoxFit.scaleDown, child: child),
                );

                return Column(
                  children: [
                    line(
                      dayHeight,
                      Stack(
                        alignment: Alignment.bottomCenter,
                        children: [
                          Text(
                            '${date.day}',
                            style: PartnerTypography.monoNum(
                              fg,
                              size: PartnerTypography.titleLarge,
                              weight: !inMonth
                                  ? FontWeight.w500
                                  : today || selected
                                  ? FontWeight.w700
                                  : FontWeight.w600,
                            ).copyWith(height: PartnerTypography.pill.height),
                          ),
                          if (inMonth && today)
                            Positioned(
                              bottom: 0,
                              child: Container(
                                key: const ValueKey('calendar-today-underline'),
                                width: AppSpacing.md,
                                height: AppSpacing.half,
                                decoration: BoxDecoration(
                                  color: c.statusInfo,
                                  borderRadius: BorderRadius.circular(
                                    AppSpacing.half,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (annotation != null)
                      line(lineHeight, Text(annotation, style: detail)),
                    if (tasks.isNotEmpty)
                      line(
                        lineHeight,
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (pending > 0)
                              Text(
                                completed == 0 ? '$pending 待办' : '$pending',
                                style: detail.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            if (completed > 0) ...[
                              if (pending > 0)
                                const SizedBox(width: AppSpacing.xs),
                              Icon(
                                AppIcons.check,
                                size: AppIconSize.xxs,
                                color: c.statusSuccess,
                              ),
                              Text(
                                '$completed',
                                style: detail.copyWith(
                                  color: c.statusSuccess,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
