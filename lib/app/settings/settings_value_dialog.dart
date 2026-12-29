import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';

/// 拖动可快速跨档，左右按钮可逐档微调。只在保存时返回草稿。
Future<double?> showSettingsValueDialog(
  BuildContext context, {
  required String title,
  required String subtitle,
  required String description,
  required double initialValue,
  required double min,
  required double max,
  required int divisions,
  required String Function(double) label,
  String Function(double)? reading,
  Key? confirmKey,
}) {
  var draft = initialValue;
  return AppCenterDialog.showBuilder<double>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDraft) {
        final tokens = context.tokenColors;
        final step = (max - min) / divisions;
        final index = ((draft - min) / step).round();
        void change(double value) => setDraft(() => draft = value);
        void move(int delta) {
          final next = (index + delta).clamp(0, divisions);
          change(next == divisions ? max : min + next * step);
        }

        return AppCenterDialog(
          title: title,
          subtitle: subtitle,
          actions: AppDialogActions(
            confirmLabel: '保存',
            confirmKey: confirmKey,
            onConfirm: () => Navigator.of(context).pop(draft),
            onCancel: () => Navigator.of(context).pop(),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                (reading ?? label)(draft),
                textAlign: TextAlign.center,
                style: context.textTheme.titleMedium?.copyWith(
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Row(
                children: [
                  AppButton.iconButton(
                    iconData: AppIcons.minus,
                    semanticLabel: '调低$title',
                    onPressed: index == 0 ? null : () => move(-1),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        activeTrackColor: tokens.primary,
                        inactiveTrackColor: tokens.dividerLine,
                        thumbColor: tokens.primary,
                        tickMarkShape: SliderTickMarkShape.noTickMark,
                        showValueIndicator: ShowValueIndicator.never,
                      ),
                      child: Slider(
                        min: min,
                        max: max,
                        divisions: divisions,
                        value: draft,
                        semanticFormatterCallback: label,
                        onChanged: change,
                      ),
                    ),
                  ),
                  AppButton.iconButton(
                    iconData: AppIcons.add,
                    semanticLabel: '调高$title',
                    onPressed: index == divisions ? null : () => move(1),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                description,
                style: context.textTheme.bodySmall?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
