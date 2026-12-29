import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/app_icons.dart';
import '../../../../../core/theme/app_icon_size.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/partner_theme.dart';
import '../../../../../core/theme/partner_typography.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../domain/task_time_compat.dart';
import '../../task_sheet/task_sheet.dart';
import '../utils/calendar_overlap_layout.dart';
import '../utils/calendar_utils.dart';

/// 拥挤时显示时段入口，详情仍落至清单原任务；不造新任务，不改时间。
class CalendarOverlapSummary extends ConsumerWidget {
  const CalendarOverlapSummary({
    super.key,
    required this.tasks,
    required this.date,
    required this.start,
    required this.top,
    required this.height,
    required this.slot,
  });

  final List<Task> tasks;
  final DateTime date;
  final double start;
  final double top;
  final double height;
  final CalendarOverlapSlot slot;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.tokenColors;
    final t = CalendarTokens.of(context);
    final count = '${tasks.length} 项';
    final anchor = '${date.month}月${date.day}日 ${hoursToTimeString(start)}';
    Future<void> open() async {
      final chosen = await AppBottomSheet.show<int>(
        context,
        title: '$count安排',
        subtitle: anchor,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final task in tasks)
              Builder(
                builder: (dialog) {
                  final done = task.status == 'completed';
                  final status = done ? '已完成' : '待办';
                  final when = task.endTime == null
                      ? task.startTime
                      : '${task.startTime}–${task.endTime}';
                  void choose() => Navigator.of(dialog).pop(task.id);
                  return Semantics(
                    key: ValueKey('stack-task-${task.id}'),
                    label: '$status，$when，${task.title}',
                    button: true,
                    onTap: choose,
                    excludeSemantics: true,
                    child: InkWell(
                      onTap: choose,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: PartnerTheme.sizeTouchTarget,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            vertical: AppSpacing.sm,
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      task.title,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium
                                          ?.copyWith(
                                            color: done
                                                ? c.textSecondary
                                                : c.textPrimary,
                                            decoration: done
                                                ? TextDecoration.lineThrough
                                                : null,
                                          ),
                                    ),
                                    Text(
                                      '$when · $status',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: done
                                                ? c.statusSuccess
                                                : c.textSecondary,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              Icon(
                                AppIcons.chevronRight,
                                size: AppIconSize.sm,
                                color: c.textTertiary,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      );
      if (chosen != null && context.mounted) {
        await showTaskSheet(context, ref, chosen);
      }
    }

    return Positioned(
      top: top,
      height: height,
      left: 0,
      right: 0,
      child: FractionallySizedBox(
        widthFactor: 1 / slot.columnCount,
        alignment: slot.isFull
            ? Alignment.center
            : Alignment(2 * slot.columnIndex / (slot.columnCount - 1) - 1, 0),
        child: Semantics(
          key: ValueKey('stack-${date.day}-${hoursToTimeString(start)}'),
          label: '$anchor，$count安排，展开查看',
          button: true,
          onTap: open,
          excludeSemantics: true,
          child: Material(
            color: c.primaryTint1,
            shape: context.shape.smoothShape(t.barCornerRadius),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: open,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Text(
                      count,
                      maxLines: 1,
                      softWrap: false,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: c.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: t.taskTitleNormal,
                        height: PartnerTypography.pill.height,
                      ),
                    ),
                  ),
                  if (slot.isFull)
                    Icon(
                      AppIcons.chevronRight,
                      size: AppIconSize.xxs,
                      color: c.textSecondary,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
