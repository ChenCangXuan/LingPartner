import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_sheet_content.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_date_time_picker.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/common_copy.dart';
import '../../../../core/domain/task/recurrence.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

abstract final class RecurrenceEditor {
  static void show(
    BuildContext context, {
    Recurrence? value,
    required ValueChanged<Recurrence?> onChanged,
  }) {
    var frequency = value?.frequency ?? RecurrenceFrequency.daily;
    var interval = value?.interval ?? 1;
    var endType = value?.endType ?? RecurrenceEndType.never;
    var endDate = value?.endDate;
    var count = value?.maxOccurrences ?? 1;

    AppBottomSheet.showForm<void>(
      context,
      title: '循环规则',
      builder: (sheet, update) {
        void finish(Recurrence? rule) {
          if (ModalRoute.isCurrentOf(sheet) != true) return;
          onChanged(rule);
          Navigator.pop(sheet);
        }

        Future<void> pickEnd() async {
          final today = DateUtils.dateOnly(DateTime.now());
          final initial = endDate ?? DateUtils.addDaysToDate(today, 30);
          final picked = await AppDatePicker.show(
            sheet,
            title: '重复结束日期',
            initialDate: initial.isBefore(today) ? today : initial,
            firstDate: today,
            lastDate: DateTime(2100),
          );
          if (picked != null && sheet.mounted) update(() => endDate = picked);
        }

        final date = endDate;
        final needsDate = endType == RecurrenceEndType.endDate;
        return (
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AppSheetChoices<RecurrenceFrequency>(
                choices: const {
                  RecurrenceFrequency.daily: '每天',
                  RecurrenceFrequency.weekly: '每周',
                  RecurrenceFrequency.monthly: '每月',
                  RecurrenceFrequency.yearly: '每年',
                },
                selected: frequency,
                onPick: (next) => update(() => frequency = next),
              ),
              if (frequency != RecurrenceFrequency.daily || interval != 1)
                _CounterRow(
                  label: '重复间隔',
                  value: interval,
                  onChanged: (next) => update(() => interval = next),
                ),
              const SizedBox(height: AppSpacing.md),
              Text('结束方式', style: sheet.textTheme.titleSmall),
              for (final (type, label) in const [
                (RecurrenceEndType.never, '永不结束'),
                (RecurrenceEndType.endDate, '指定结束日期'),
                (RecurrenceEndType.maxOccurrences, '指定重复次数'),
              ])
                AppSheetRow(
                  title: Text(label),
                  selected: endType == type,
                  onTap: () => update(() => endType = type),
                ),
              if (needsDate)
                AppSheetRow(
                  icon: AppIcons.calendar,
                  title: const Text('结束日期'),
                  value: date == null
                      ? '选择日期'
                      : '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}',
                  onTap: pickEnd,
                ),
              if (endType == RecurrenceEndType.maxOccurrences)
                _CounterRow(
                  label: '次数',
                  value: count,
                  onChanged: (next) => update(() => count = next),
                ),
            ],
          ),
          actions: AppDialogActions(
            confirmLabel: CommonCopy.confirm,
            onConfirm: needsDate && date == null
                ? null
                : () => finish(
                    Recurrence(
                      frequency: frequency,
                      interval: interval,
                      endType: endType,
                      endDate: needsDate ? date : null,
                      maxOccurrences:
                          endType == RecurrenceEndType.maxOccurrences
                          ? count
                          : null,
                    ),
                  ),
            onCancel: () => Navigator.pop(sheet),
            clearLabel: '清除循环',
            onClear: value == null ? null : () => finish(null),
          ),
        );
      },
    );
  }
}

class _CounterRow extends StatelessWidget {
  const _CounterRow({
    required this.label,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final int value;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: Text(label, style: context.textTheme.bodyMedium)),
      AppButton.iconButton(
        onPressed: value > 1 ? () => onChanged(value - 1) : null,
        iconData: AppIcons.minus,
        semanticLabel: '减少$label',
      ),
      SizedBox(
        width: PartnerTheme.sizeTouchTarget,
        child: Text(
          '$value',
          textAlign: TextAlign.center,
          style: context.textTheme.titleMedium,
        ),
      ),
      AppButton.iconButton(
        onPressed: () => onChanged(value + 1),
        iconData: AppIcons.add,
        semanticLabel: '增加$label',
      ),
    ],
  );
}
