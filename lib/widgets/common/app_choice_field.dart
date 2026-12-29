import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import 'app_overflow_menu.dart';
import 'partner_row_surface.dart';

/// 配置、归属和原件选择共用。值与显示名分开，未选择时保留提示。
class AppChoiceField<T> extends StatelessWidget {
  const AppChoiceField({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.hint = '请选择',
    this.helper,
  });
  final String label, hint;
  final String? helper;
  final T? value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final current = options[value];
    final enabled = onChanged != null && options.isNotEmpty;
    final field = Container(
      constraints: const BoxConstraints(
        minHeight: PartnerTheme.sizeTouchTarget,
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: ink.surfaceSunken,
        borderRadius: BorderRadius.circular(context.shape.input),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              current ?? hint,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: context.textTheme.bodyMedium?.copyWith(
                color: current == null || !enabled
                    ? ink.textSecondary
                    : ink.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Icon(
            AppIcons.chevronDown,
            size: AppIconSize.md,
            color: enabled ? ink.textSecondary : ink.textTertiary,
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: context.textTheme.labelMedium?.copyWith(
            color: ink.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.s1_5),
        if (enabled)
          AppOverflowMenu(
            matchField: true,
            tooltip: label,
            items: [
              for (final option in options.entries)
                AppOverflowMenuItem(
                  label: option.value,
                  selected: option.key == value,
                  onTap: () => onChanged!(option.key),
                ),
            ],
            child: field,
          )
        else
          Semantics(enabled: false, child: field),
        if (helper != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            helper!,
            style: context.textTheme.bodySmall?.copyWith(
              color: ink.textSecondary,
            ),
          ),
        ],
      ],
    );
  }
}

/// 可以整行点按的选择项，多行标题与附注在同一条基线上起笔。
class AppCheckRow extends StatelessWidget {
  const AppCheckRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
  });
  final Widget title;
  final Widget? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return MergeSemantics(
      child: Semantics(
        checked: value,
        enabled: onChanged != null,
        child: InkWell(
          borderRadius: BorderRadius.circular(context.shape.radiusMd),
          onTap: onChanged == null ? null : () => onChanged!(!value),
          child: PartnerRowSurface(
            selected: value,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          DefaultTextStyle.merge(
                            style: context.textTheme.bodyMedium,
                            child: title,
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: AppSpacing.xs),
                            DefaultTextStyle.merge(
                              style: context.textTheme.bodySmall?.copyWith(
                                color: ink.textSecondary,
                              ),
                              child: subtitle!,
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    AnimatedContainer(
                      duration: PartnerTheme.fast,
                      width: AppIconSize.lg,
                      height: AppIconSize.lg,
                      decoration: BoxDecoration(
                        color: value ? ink.primary : Colors.transparent,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: value ? ink.primary : ink.textTertiary,
                        ),
                      ),
                      child: value
                          ? Icon(
                              AppIcons.check,
                              size: AppIconSize.xs,
                              color: context.colorScheme.onPrimary,
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 横向选择人或文件。选中色与行选区相同，内容决定宽度。
class AppChoicePill extends StatelessWidget {
  const AppChoicePill({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.avatar,
  });
  final Widget label;
  final Widget? avatar;
  final bool selected;
  final ValueChanged<bool> onSelected;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final radius = BorderRadius.circular(context.shape.radius2xl);
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        borderRadius: radius,
        onTap: () => onSelected(!selected),
        child: AnimatedContainer(
          duration: PartnerTheme.fast,
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.buttonHeightMD,
          ),
          padding: EdgeInsetsDirectional.fromSTEB(
            avatar == null ? AppSpacing.md : AppSpacing.s1_5,
            AppSpacing.xs,
            AppSpacing.md,
            AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            borderRadius: radius,
            color: selected ? ink.primaryTint2 : ink.surfaceSunken,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (avatar != null) ...[
                avatar!,
                const SizedBox(width: AppSpacing.sm),
              ],
              Flexible(
                child: DefaultTextStyle.merge(
                  style: context.textTheme.labelLarge?.copyWith(
                    color: selected ? ink.primaryText : ink.textSecondary,
                  ),
                  child: label,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
