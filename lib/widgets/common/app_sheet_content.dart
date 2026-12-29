import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import 'folio_tab.dart';

/// 手机面板上的命令、单选项和带值字段。即点即用的命令不带箭头；
/// 单选只标当前项，行尾独立操作（如清除）保留自己的触区。
class AppSheetRow extends StatelessWidget {
  const AppSheetRow({
    super.key,
    required this.title,
    this.icon,
    this.leading,
    this.subtitle,
    this.value,
    this.trailing,
    this.selected,
    this.onTap,
  }) : assert(icon == null || leading == null);

  final Widget title;
  final IconData? icon;
  final Widget? leading;
  final Widget? subtitle;
  final String? value;
  final Widget? trailing;
  final bool? selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final type = context.textTheme;
    final before =
        leading ??
        (icon == null
            ? null
            : Icon(icon, size: AppIconSize.md, color: ink.textSecondary));
    final row = ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: PartnerTheme.sizeTouchTarget,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          children: [
            if (before != null) ...[
              before,
              const SizedBox(width: AppSpacing.md),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  DefaultTextStyle.merge(
                    style: type.bodyMedium?.copyWith(
                      color: selected == true
                          ? ink.primaryText
                          : ink.textPrimary,
                      fontWeight: selected == true
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                    child: title,
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: AppSpacing.xs),
                    DefaultTextStyle.merge(
                      style: type.bodySmall?.copyWith(color: ink.textSecondary),
                      child: subtitle!,
                    ),
                  ],
                ],
              ),
            ),
            if (value != null) ...[
              const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(
                    value!,
                    textAlign: TextAlign.end,
                    style: type.bodyMedium?.copyWith(color: ink.textSecondary),
                  ),
                ),
              ),
            ],
            if (selected == true) ...[
              const SizedBox(width: AppSpacing.sm),
              Icon(
                AppIcons.check,
                size: AppIconSize.md,
                color: ink.primaryText,
              ),
            ],
            if (trailing != null) ...[
              const SizedBox(width: AppSpacing.sm),
              trailing!,
            ],
          ],
        ),
      ),
    );
    if (onTap == null) return row;
    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: selected == null ? null : true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        hoverColor: ink.iconHoverBg,
        focusColor: ink.primaryTint2,
        highlightColor: ink.iconPressedBg,
        child: row,
      ),
    );
  }
}

/// 复用清单筛选的文字选项。空间不足时整项换行，选中短线仅跟随文字。
class AppSheetChoices<T> extends StatelessWidget {
  const AppSheetChoices({
    super.key,
    this.label,
    required this.choices,
    required this.selected,
    required this.onPick,
  });

  final String? label;
  final Map<T, String> choices;
  final T? selected;
  final ValueChanged<T> onPick;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (label != null)
        Semantics(
          header: true,
          child: Text(label!, style: context.textTheme.titleSmall),
        ),
      Wrap(
        alignment: label == null ? WrapAlignment.center : WrapAlignment.start,
        spacing: choices.length >= 5 ? 0 : AppSpacing.sm,
        children: [
          for (final choice in choices.entries)
            IntrinsicWidth(
              child: MergeSemantics(
                child: Semantics(
                  inMutuallyExclusiveGroup: true,
                  child: FolioTab(
                    label: choice.value,
                    selected: choice.key == selected,
                    onTap: () => onPick(choice.key),
                  ),
                ),
              ),
            ),
        ],
      ),
    ],
  );
}
