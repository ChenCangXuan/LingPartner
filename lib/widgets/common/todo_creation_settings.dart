import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import 'app_center_dialog.dart';
import 'app_dialog_actions.dart';
import 'app_input.dart';
import 'app_segmented_control.dart';
import 'app_sheet_content.dart';

/// 这里只编辑偏好。关闭、返回和查看预告都不能批准或执行待办。
class TodoCreationSettings extends StatefulWidget {
  const TodoCreationSettings({
    super.key,
    required this.mode,
    required this.seconds,
  });
  final String mode;
  final int seconds;
  static Future<Map<String, Object?>?> open(
    BuildContext context, {
    required String mode,
    required int seconds,
  }) => AppCenterDialog.showBuilder<Map<String, Object?>>(
    context,
    builder: (_) => TodoCreationSettings(mode: mode, seconds: seconds),
  );
  @override
  State<TodoCreationSettings> createState() => _TodoSettingsState();
}

class _TodoSettingsState extends State<TodoCreationSettings> {
  late String _mode = widget.mode;
  late final _time = TextEditingController(text: widget.seconds.toString());
  bool _custom = false;
  static const _options = {
    'manual': '每次确认',
    'quick': '仅快聊倒计时',
    'all': '所有对话倒计时',
  };
  static const _durations = [3, 5, 10];
  @override
  void initState() {
    super.initState();
    _custom = !_durations.contains(widget.seconds);
  }

  @override
  void dispose() {
    _time.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final timed = _mode != 'manual';
    final seconds = int.tryParse(_time.text);
    final valid =
        seconds != null &&
        seconds > 0 &&
        seconds <= 0x7fffffffffffffff ~/ Duration.microsecondsPerSecond;
    final ink = context.tokenColors;
    final type = context.textTheme;
    return AppCenterDialog(
      title: '伙伴代建待办',
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: AppDialogActions(
        confirmLabel: '保存',
        onConfirm: !timed || valid
            ? () => Navigator.of(context).pop(<String, Object?>{
                'mode': _mode,
                'seconds': timed ? seconds : widget.seconds,
              })
            : null,
        onCancel: () => Navigator.of(context).pop(),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final entry in _options.entries)
            AppSheetRow(
              title: Text(entry.value),
              selected: _mode == entry.key,
              onTap: () => setState(() => _mode = entry.key),
            ),
          if (timed) ...[
            const SizedBox(height: AppSpacing.md),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
              child: Text('等待时间', style: type.titleSmall),
            ),
            AppSegmentedControl.singleValue<int>(
              placement: SegmentedPlacement.formField,
              segments: [
                for (final n in _durations)
                  SegmentItem(value: n, label: '$n 秒'),
                const SegmentItem(value: 0, label: '自定义'),
              ],
              selectedValue: _custom ? 0 : seconds,
              onValueChanged: (value) => setState(() {
                _custom = value == 0;
                if (!_custom) _time.text = value.toString();
              }),
            ),
            if (_custom)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: AppInput(
                  label: '等待秒数',
                  controller: _time,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  onChanged: (_) => setState(() {}),
                  errorText: valid ? null : '请输入正整数秒数',
                ),
              ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.sm,
              AppSpacing.md,
              AppSpacing.sm,
              AppSpacing.sm,
            ),
            child: Text(
              !timed
                  ? '先看清单，点「现在记下」后才会加入我的待办。'
                  : !valid
                  ? '同一句话里的待办共用一次倒计时。'
                  : '完整显示清单后，整批待办会在 $seconds 秒后记下。'
                        '可以随时暂缓。时间不明确时，仍会请你确认。',
              style: type.bodySmall?.copyWith(color: ink.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
