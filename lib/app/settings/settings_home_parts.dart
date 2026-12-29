import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/settings_home_tokens.dart';
import 'settings_layout.dart';

TextStyle? _label(BuildContext context, {bool enabled = true}) =>
    Theme.of(context).textTheme.bodyMedium?.copyWith(
      fontSize: PartnerTypography.titleMedium,
      fontWeight: FontWeight.w500,
      color: enabled
          ? context.tokenColors.textPrimary
          : context.tokenColors.textTertiary,
    );

TextStyle? _note(BuildContext context) => Theme.of(context).textTheme.bodySmall
    ?.copyWith(
      fontSize: PartnerTypography.caption,
      color: context.tokenColors.textSecondary,
    );

/// 首页入口统一成同一种行：左侧同宽图标槽，标题下接一行现况，可进入时才画箭头。
class SettingsHomeTile extends StatelessWidget {
  const SettingsHomeTile({
    super.key,
    required this.rowKey,
    required this.title,
    required this.note,
    required this.leading,
    required this.onTap,
    this.counter,
  });

  final Key rowKey;
  final String title;
  final String note;
  final Widget leading;
  final VoidCallback? onTap;

  /// 当前读数，例如权限已开项数；为空时不占位。
  final String? counter;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final bool enabled = onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      child: SettingsTap(
        rowKey: rowKey,
        minimumExtent: SettingsHomeTokens.rowExtent,
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: SettingsHomeTokens.rowInset,
          vertical: AppSpacing.sm,
        ),
        onTap: onTap,
        child: Row(
          children: <Widget>[
            SizedBox.square(
              dimension: SettingsHomeTokens.leadingSlot,
              child: Center(
                child: IconTheme.merge(
                  data: IconThemeData(
                    color: enabled
                        ? context.tokenColors.textSecondary
                        : context.tokenColors.textTertiary,
                  ),
                  child: leading,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _label(context, enabled: enabled),
                  ),
                  const SizedBox(height: AppSpacing.half),
                  Text(
                    note,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _note(context),
                  ),
                ],
              ),
            ),
            if (counter != null) ...<Widget>[
              const SizedBox(width: AppSpacing.sm),
              Text(
                counter!,
                style: _note(context)?.copyWith(
                  color: tokens.textSecondary,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ],
            if (enabled) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.sm,
                color: tokens.textTertiary,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
