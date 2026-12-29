import 'package:flutter/material.dart';

import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../devtest/legacy_task_keys.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_sheet_content.dart';
import '../../../../../widgets/common/task_time_range_dialog.dart';
import '../../../../../widgets/common/app_tap_target.dart';
import '../../../../../widgets/common/wheel_time_picker_dialog.dart';
import '../../../domain/task_time_of_day.dart';

/// 提醒覆盖选择结果。
typedef ReminderOverrideSelection = ({String mode, int? lead, String? fixed});

/// 提醒方式选择弹层。
Future<ReminderOverrideSelection?> showTaskReminderOverrideSheet(
  BuildContext sheetCtx, {
  required String currentMode,
  required int? currentLeadMinutes,
  required String? currentFixedTime,
  required String? fallbackTime,
}) {
  final List<({String label, String mode, int? lead})> options =
      <({String label, String mode, int? lead})>[
        (label: '跟随默认', mode: 'default', lead: null),
        (label: '不提醒', mode: 'off', lead: null),
        (label: '准点提醒', mode: 'lead', lead: 0),
        (label: '提前 5 分钟', mode: 'lead', lead: 5),
        (label: '提前 15 分钟', mode: 'lead', lead: 15),
        (label: '提前 30 分钟', mode: 'lead', lead: 30),
        (label: '提前 1 小时', mode: 'lead', lead: 60),
        (label: '指定时刻提醒', mode: 'fixed', lead: null),
      ];

  return AppBottomSheet.show<ReminderOverrideSelection>(
    sheetCtx,
    title: '提醒方式',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final opt in options)
          AppSheetRow(
            title: Text(opt.label),
            selected:
                currentMode == opt.mode &&
                (opt.mode != 'lead' || currentLeadMinutes == opt.lead),
            onTap: () async {
              if (opt.mode == 'fixed') {
                final String? chosenTime = await showTaskSingleTimePicker(
                  sheetCtx,
                  currentFixedTime ?? fallbackTime ?? '09:00',
                );
                if (chosenTime == null || !sheetCtx.mounted) return;
                Navigator.of(sheetCtx)
                    .pop((mode: 'fixed', lead: null, fixed: chosenTime));
              } else {
                Navigator.of(sheetCtx)
                    .pop((mode: opt.mode, lead: opt.lead, fixed: null));
              }
            },
          ),
      ],
    ),
  );
}

/// 选单个时刻（「时间段」模式的开始/结束行用），返回 `HH:mm`。
Future<String?> showTaskSingleTimePicker(
  BuildContext ctx,
  String? current,
) async {
  final picked = await WheelTimePickerDialog.show(
    ctx,
    initialTime: _timeOfDayOf(current) ?? const TimeOfDay(hour: 9, minute: 0),
  );
  if (picked == null) return null;
  return _hhmm(picked);
}

Future<(String?, String?)?> showTaskTimeRangePicker(
  BuildContext ctx,
  String? start,
  String? end,
) => TaskTimeRangeDialog.show(ctx, start: start, end: end);

class TaskDateFieldRow extends StatelessWidget {
  const TaskDateFieldRow({
    super.key,
    required this.keySuffix,
    required this.icon,
    required this.label,
    required this.value,
    required this.onTap,
    this.onClear,
  });

  final String keySuffix;
  final IconData icon;
  final String label;
  final String value;
  final VoidCallback onTap;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    return AppSheetRow(
      key: ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}date_$keySuffix'),
      icon: icon,
      title: Text(label),
      value: value,
      onTap: onTap,
      trailing: onClear == null
          ? null
          : Semantics(
              label: '清除$label',
              child: AppTapTarget(
                onTap: onClear,
                borderRadius: BorderRadius.circular(
                  context.shape.listItemRadius,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xs,
                    vertical: AppSpacing.sm,
                  ),
                  child: Text(
                    '清除',
                    style: context.textTheme.labelMedium?.copyWith(
                      color: context.tokenColors.primaryText,
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

TimeOfDay? _timeOfDayOf(String? hhmm) {
  final parsed = TaskTimeOfDay.parse(hhmm);
  if (parsed == null) return null;
  return TimeOfDay(hour: parsed.$1, minute: parsed.$2);
}

String _hhmm(TimeOfDay t) =>
    '${t.hour.toString().padLeft(2, '0')}:'
    '${t.minute.toString().padLeft(2, '0')}';
