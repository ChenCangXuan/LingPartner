import 'package:flutter/material.dart';

import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../widgets/common/app_dialog_actions.dart';
import '../../../../../widgets/common/app_sheet_content.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/wheel_time_picker.dart';
import '../../../domain/task_time_compat.dart';

abstract final class TaskTimeEditor {
  static Future<void> show(
    BuildContext context, {
    required String title,
    required Task task,
    required void Function(String? startTime, String? endTime, String timeMode)
    onConfirm,
  }) {
    var range = task.effectiveTimeMode == 'range';
    var start = task.plannedStart == null
        ? const TimeOfDay(hour: 0, minute: 0)
        : TimeOfDay.fromDateTime(task.plannedStart!);
    var end = task.endTime == null
        ? start
        : TimeOfDay.fromDateTime(task.plannedEnd!);

    String format(TimeOfDay time) =>
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

    return AppBottomSheet.showForm<void>(
      context,
      title: title,
      builder: (sheet, update) {
        Widget clock(
          String label,
          TimeOfDay time,
          ValueChanged<TimeOfDay> onChanged,
        ) => Column(
          children: [
            if (range)
              Text(
                label,
                style: sheet.textTheme.bodySmall?.copyWith(
                  color: sheet.tokenColors.textSecondary,
                ),
              ),
            WheelTimePicker(
              initialHour: time.hour,
              initialMinute: time.minute,
              fiveMinuteSteps: true,
              onChanged: (hour, minute) =>
                  onChanged(TimeOfDay(hour: hour, minute: minute)),
            ),
          ],
        );

        return (
          body: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppSheetChoices<bool>(
                choices: const {false: '时间点', true: '时间段'},
                selected: range,
                onPick: (next) {
                  if (range == next) return;
                  update(() {
                    range = next;
                    if (range) end = start;
                  });
                },
              ),
              const SizedBox(height: AppSpacing.md),
              clock('开始时刻', start, (time) => start = time),
              if (range) ...[
                const SizedBox(height: AppSpacing.sm),
                clock('结束时刻', end, (time) => end = time),
              ],
            ],
          ),
          actions: AppDialogActions(
            confirmLabel: '确认',
            onConfirm: () {
              onConfirm(
                format(start),
                range ? format(end) : null,
                range ? 'range' : 'point',
              );
              Navigator.pop(sheet);
            },
            onCancel: () => Navigator.pop(sheet),
          ),
        );
      },
    );
  }
}
