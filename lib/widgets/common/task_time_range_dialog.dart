import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import 'app_center_dialog.dart';
import 'app_dialog_actions.dart';
import 'app_input.dart';
import 'app_tap_target.dart';
import 'wheel_time_picker.dart';

/// 两个可空时刻共用确认与取消，空值保持为空，滚轮起始位置仅作提示。
class TaskTimeRangeDialog extends StatefulWidget {
  const TaskTimeRangeDialog._(this.start, this.end, this.keyboard);
  final String? start, end;
  final bool keyboard;

  static Future<(String?, String?)?> show(
    BuildContext context, {
    String? start,
    String? end,
    bool keyboard = false,
  }) => AppCenterDialog.showBuilder<(String?, String?)>(
    context,
    builder: (_) => TaskTimeRangeDialog._(start, end, keyboard),
  );

  @override
  State<TaskTimeRangeDialog> createState() => _TaskTimeRangeDialogState();
}

class _TaskTimeRangeDialogState extends State<TaskTimeRangeDialog> {
  late final fields = [
    TextEditingController(text: widget.start),
    TextEditingController(text: widget.end),
  ];
  int active = 0;
  int reset = 0;
  String? error;

  @override
  void dispose() {
    for (final field in fields) {
      field.dispose();
    }
    super.dispose();
  }

  String format(int h, int m) =>
      '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  String? normalized(int index) {
    final match = RegExp(r'^(\d{1,2})[:：]?(\d{2})$')
        .firstMatch(fields[index].text.trim());
    if (match == null) return null;
    final h = int.parse(match[1]!), m = int.parse(match[2]!);
    return h < 24 && m < 60 ? format(h, m) : null;
  }

  void save() {
    final start = normalized(0), end = normalized(1);
    if (fields.indexed.any(
      (p) => p.$2.text.trim().isNotEmpty && normalized(p.$1) == null,
    )) {
      setState(() => error = '请填写有效时刻，例如 09:30');
    } else if (start == null && end != null) {
      setState(() => error = '请填写开始时刻，或清除结束时刻');
    } else {
      Navigator.pop(context, (start, end));
    }
  }

  void update(int i, String value) {
    setState(() {
      error = null;
      fields[i].text = value;
      if (value.isEmpty) {
        active = i;
        reset++;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final sample =
        (normalized(active) ?? (active == 1 ? normalized(0) : null) ?? '09:00')
            .split(':');
    Widget field(int i) {
      final label = i == 0 ? '开始时刻' : '结束时刻';
      final selected = !widget.keyboard && i == active;
      final text = fields[i].text;
      final key = ValueKey(
        'task_sheet_pill_date_time_${i == 0 ? "start" : "end"}',
      );
      if (widget.keyboard) {
        return AppInput(
          key: key,
          label: label,
          hint: '时:分',
          controller: fields[i],
          autofocus: i == 0,
          textInputAction: i == 0 ? TextInputAction.next : TextInputAction.done,
          onChanged: (_) {
            if (error != null) setState(() => error = null);
          },
          onSubmitted: i == 1 ? (_) => save() : null,
        );
      }
      return Column(
        key: key,
        mainAxisSize: MainAxisSize.min,
        children: [
          AppTapTarget(
            onTap: () {
              setState(() {
                active = i;
                error = null;
                if (text.isEmpty) {
                  fields[i].text = (i == 1 ? normalized(0) : null) ?? '09:00';
                }
              });
            },
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              decoration: BoxDecoration(
                color: selected ? ink.primaryTint2 : Colors.transparent,
                borderRadius: BorderRadius.circular(
                  context.shape.selectionRadius,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: ink.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    text.isEmpty ? '未设置' : text,
                    style: PartnerTypography.monoNum(
                      text.isEmpty ? ink.textSecondary : ink.textPrimary,
                      size: text.isEmpty
                          ? PartnerTypography.bodyLarge
                          : PartnerTypography.titleLarge,
                      weight: text.isEmpty ? FontWeight.w400 : FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(
            height: AppSpacing.space12,
            child: text.isEmpty
                ? null
                : Semantics(
                    label: '清除$label',
                    child: AppTapTarget(
                      onTap: () => update(i, ''),
                      child: Center(
                        child: Text(
                          '清除',
                          style: TextStyle(
                            color: ink.textSecondary,
                            fontSize: PartnerTypography.bodySmall,
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      );
    }

    return AppCenterDialog(
      title: '时间',
      actions: AppDialogActions(
        confirmLabel: '确认',
        onConfirm: save,
        onCancel: () => Navigator.pop(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: field(0)),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: field(1)),
            ],
          ),
          if (!widget.keyboard)
            WheelTimePicker(
              key: ValueKey((active, reset)),
              initialHour: int.parse(sample.first),
              initialMinute: int.parse(sample.last),
              onChanged: (h, m) => update(active, format(h, m)),
            ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            error ?? '留空为全天，只填开始时刻即可定时',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: error == null ? ink.textSecondary : ink.statusError,
            ),
          ),
        ],
      ),
    );
  }
}
