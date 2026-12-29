import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import 'app_bottom_sheet.dart';
import 'app_date_time_picker.dart';
import 'app_dialog_actions.dart';
import 'app_sheet_content.dart';

/// 时间范围预设项（避免与filter_result.dart中的DatePreset枚举冲突）
class DateRangePreset {
  final String label;
  final DateTimeRange? range;

  /// 预设唯一标识，用于区分"全部"（range=null 但 key='all'）与用户取消
  final String? key;
  const DateRangePreset({required this.label, this.range, this.key});
}

/// DateRangeSelector.show() 的返回类型。
///
/// 区分两种 range=null 的场景：
/// - 用户取消 → show() 返回 null
/// - 用户选了"全部"预设 → 返回 DateRangeResult(range: null, presetKey: 'all')
class DateRangeResult {
  final DateTimeRange? range;
  final String? presetKey;
  const DateRangeResult({this.range, this.presetKey});
}

class DateRangeSelector {
  DateRangeSelector._();

  static Future<DateRangeResult?> show({
    required BuildContext context,
    required List<DateRangePreset> presets,
    DateTimeRange? currentRange,
    String? currentPresetKey,
    Future<void> Function(BuildContext)? onYearSelected,
  }) {
    final selected = presets.indexWhere((preset) {
      if (currentPresetKey != null && preset.key != null) {
        return currentPresetKey == preset.key;
      }
      final range = preset.range;
      if (range == null) return currentRange == null && preset.key != 'year';
      return currentRange != null &&
          DateUtils.isSameDay(range.start, currentRange.start) &&
          DateUtils.isSameDay(range.end, currentRange.end);
    });
    DateTime? start = selected < 0 ? currentRange?.start : null;
    DateTime? end = selected < 0 ? currentRange?.end : null;
    return AppBottomSheet.showForm<DateRangeResult>(
      context,
      title: '选择时间范围',
      builder: (sheet, update) {
        Future<void> choose(int index) async {
          final preset = presets[index];
          if (preset.key == 'year' && onYearSelected != null) {
            await onYearSelected(sheet);
            if (sheet.mounted && ModalRoute.isCurrentOf(sheet) == true) {
              Navigator.pop(sheet);
            }
            return;
          }
          Navigator.pop(
            sheet,
            DateRangeResult(range: preset.range, presetKey: preset.key),
          );
        }

        Widget dateField(
          String label,
          DateTime? date,
          ValueChanged<DateTime> setDate,
        ) {
          final first = DateTime(2020);
          final last = DateTime(2030);
          final initial = date ?? start ?? DateTime.now();
          return AppSheetRow(
            icon: AppIcons.calendar,
            title: Text(label),
            value: date == null
                ? '选择日期'
                : '${date.year}/${date.month.toString().padLeft(2, '0')}/${date.day.toString().padLeft(2, '0')}',
            onTap: () async {
              final picked = await AppDatePicker.show(
                sheet,
                initialDate: initial.isBefore(first)
                    ? first
                    : initial.isAfter(last)
                    ? last
                    : initial,
                firstDate: first,
                lastDate: last,
              );
              if (picked != null && sheet.mounted) {
                update(() => setDate(picked));
              }
            },
          );
        }

        final reversed = start != null && end != null && end!.isBefore(start!);
        final valid = start != null && end != null && !reversed;
        return (
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (presets.isNotEmpty) ...[
                AppSheetChoices<int>(
                  choices: {
                    for (final entry in presets.asMap().entries)
                      entry.key: entry.value.label,
                  },
                  selected: start == null && end == null ? selected : null,
                  onPick: choose,
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              Text('自定义范围', style: sheet.textTheme.titleSmall),
              dateField('起始日期', start, (value) => start = value),
              dateField('结束日期', end, (value) => end = value),
              if (reversed)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '结束日期不能早于起始日期',
                    style: sheet.textTheme.bodySmall?.copyWith(
                      color: sheet.tokenColors.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
          actions: AppDialogActions(
            confirmLabel: '确认',
            onConfirm: valid
                ? () => Navigator.pop(
                    sheet,
                    DateRangeResult(
                      range: DateTimeRange(start: start!, end: end!),
                    ),
                  )
                : null,
            onCancel: () => Navigator.pop(sheet),
          ),
        );
      },
    );
  }
}
