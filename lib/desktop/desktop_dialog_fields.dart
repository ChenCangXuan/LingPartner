import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/smooth_corner.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_overflow_menu.dart';

/// 桌面弹窗内的编辑区。常态只保留浅底，键盘焦点用局部描边标明。
class DesktopDialogInput extends StatelessWidget {
  const DesktopDialogInput({
    super.key,
    this.label,
    this.hint,
    this.controller,
    this.autofocus = false,
    this.enabled = true,
    this.minLines,
    this.maxLines = 1,
    this.maxLength,
    this.onChanged,
    this.onSubmitted,
    this.prefixIcon,
    this.suffixIcon,
    this.textInputAction,
    this.errorText,
    this.helper,
  }) : assert(label != null || hint != null);

  final String? label, hint, errorText, helper;
  final TextEditingController? controller;
  final bool autofocus, enabled;
  final int? minLines, maxLength;
  final int maxLines;
  final ValueChanged<String>? onChanged, onSubmitted;
  final IconData? prefixIcon;
  final Widget? suffixIcon;
  final TextInputAction? textInputAction;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final border = SmoothOutlineInputBorder(
      borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
      borderSide: BorderSide.none,
    );
    final field = TextFormField(
      controller: controller,
      enabled: enabled,
      autofocus: autofocus,
      minLines: minLines,
      maxLines: maxLines,
      maxLength: maxLength,
      textInputAction: textInputAction,
      onChanged: onChanged,
      onFieldSubmitted: onSubmitted,
      contextMenuBuilder: AppTextSelectionMenu.editable,
      style: context.textTheme.bodyMedium,
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        filled: true,
        fillColor: ink.surfaceSunken,
        contentPadding: const EdgeInsets.all(AppSpacing.md),
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        prefixIcon: prefixIcon == null
            ? null
            : Icon(prefixIcon, size: AppIconSize.md),
        suffixIcon: suffixIcon,
        border: border,
        enabledBorder: border,
        disabledBorder: border,
        focusedBorder: border.copyWith(
          borderSide: BorderSide(color: ink.borderStrong),
        ),
        errorBorder: border,
        focusedErrorBorder: border.copyWith(
          borderSide: BorderSide(color: ink.statusError),
        ),
        errorText: errorText,
        errorMaxLines: 3,
        helperText: helper,
        helperMaxLines: 4,
      ),
    );
    if (label == null) return field;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(
          child: Text(
            label!,
            style: context.textTheme.labelMedium?.copyWith(
              color: ink.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Semantics(label: label, textField: true, child: field),
      ],
    );
  }
}

/// 反馈紧贴提交操作，正文滚动后仍能看到当前选择或失败原因。
class DesktopDialogFooter extends StatelessWidget {
  const DesktopDialogFooter({
    super.key,
    required this.actions,
    this.message,
    this.error,
  });

  final AppDialogActions actions;
  final String? message, error;

  @override
  Widget build(BuildContext context) {
    final feedback = error ?? message;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (feedback != null) ...[
          Semantics(
            liveRegion: true,
            child: Text(
              feedback,
              style: context.textTheme.bodySmall?.copyWith(
                color: error == null
                    ? context.tokenColors.textSecondary
                    : context.tokenColors.statusError,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        actions,
      ],
    );
  }
}

/// 属性按行展示，选项仍由共用菜单负责键盘导航和已选标记。
class DesktopDialogChoice<T> extends StatelessWidget {
  const DesktopDialogChoice({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String label;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final enabled = onChanged != null && options.isNotEmpty;
    final current = options[value];
    final row = ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: PartnerTheme.sizeTouchTarget,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Row(
          children: [
            Text(
              label,
              style: context.textTheme.bodySmall?.copyWith(
                color: ink.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                current ?? '请选择',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: enabled && current != null
                      ? ink.textPrimary
                      : ink.textSecondary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Icon(
              AppIcons.chevronDown,
              size: AppIconSize.sm,
              color: ink.textSecondary,
            ),
          ],
        ),
      ),
    );
    if (!enabled) return Semantics(enabled: false, child: row);
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(context.shape.radiusMd),
      clipBehavior: Clip.antiAlias,
      child: AppOverflowMenu(
        matchField: true,
        tooltip: label,
        items: [
          for (final entry in options.entries)
            AppOverflowMenuItem(
              label: entry.value,
              selected: entry.key == value,
              onTap: () => onChanged!(entry.key),
            ),
        ],
        child: row,
      ),
    );
  }
}
