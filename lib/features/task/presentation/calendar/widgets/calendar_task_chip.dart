import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/theme/app_elevation.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_time_compat.dart';
import '../../task_sheet/task_sheet.dart';
import '../utils/calendar_actions.dart';

/// 同一份任务用于周格和月历下方的日程；只有按住项目才可改期。
class CalendarTaskChip extends ConsumerStatefulWidget {
  const CalendarTaskChip({super.key, required this.task, this.compact = false});

  final Task task;
  final bool compact;

  @override
  ConsumerState<CalendarTaskChip> createState() => _CalendarTaskChipState();
}

class _CalendarTaskChipState extends ConsumerState<CalendarTaskChip> {
  double _movement = 0;

  @override
  Widget build(BuildContext context) {
    final task = widget.task;
    final done = task.status == 'completed';
    final c = context.tokenColors;
    final compact = widget.compact;
    final time = task.startTime ?? (task.plannedStart == null ? '未排期' : '全天');

    void open() => showTaskSheet(context, ref, task.id);
    final row = Semantics(
      label: "${done ? '已完成' : '待办'}，$time，${task.title}",
      button: true,
      onTap: open,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: open,
        child: Container(
          constraints: BoxConstraints(
            minHeight: compact ? AppSpacing.xxl : AppSpacing.space12,
          ),
          child: Row(
            children: [
              SizedBox(
                width: compact
                    ? AppSpacing.xxl + AppSpacing.xs
                    : AppSpacing.xxl + AppSpacing.sm,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      time,
                      style: PartnerTypography.monoNum(
                        c.textSecondary,
                        size: compact
                            ? PartnerTypography.label
                            : PartnerTypography.bodySmall,
                        weight: FontWeight.w400,
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(width: compact ? AppSpacing.xs : AppSpacing.sm),
              Expanded(
                child: Text(
                  task.title,
                  maxLines: compact ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style:
                      PartnerTypography.cardTitle(
                        c,
                        size: compact
                            ? PartnerTypography.bodySmall
                            : PartnerTypography.button,
                        weight: !done && task.priority == 'high'
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: done ? c.textSecondary : c.textPrimary,
                      ).copyWith(
                        decoration: done ? TextDecoration.lineThrough : null,
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (task.plannedStart == null) return row;
    return LongPressDraggable<Task>(
      data: task,
      maxSimultaneousDrags: 1,
      onDragStarted: () => _movement = 0,
      onDragUpdate: (details) => _movement += details.delta.distance,
      onDragEnd: (details) {
        if (!details.wasAccepted && _movement < 8 && mounted) {
          CalendarActions.showTimeEditor(context, ref, task);
        }
      },
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          decoration: ShapeDecoration(
            color: c.surfaceRaised,
            shape: context.shape.smoothShape(context.shape.radiusMd),
            shadows: AppElevation.shadowSm(context),
          ),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width / 2,
          ),
          padding: const EdgeInsets.all(AppSpacing.s2_5),
          child: Text(task.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
      childWhenDragging: Opacity(opacity: .4, child: row),
      child: row,
    );
  }
}
