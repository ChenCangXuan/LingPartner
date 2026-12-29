import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/partner_colors.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_button.dart';
import 'common_copy.dart';
import '../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
class AppErrorState extends StatelessWidget {
  /// 图标容器底色透明度（与 [AppEmptyState] 同口径：§3.7 0.10 → 0.20）。
  static const double iconContainerAlpha = 0.20;

  final IconData icon;
  final String title;
  final String description;
  final String retryLabel;
  final VoidCallback? onRetry;

  /// 退路动作：只给一个出口的错误态会把用户困在这一屏。
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  const AppErrorState({
    super.key,
    this.icon = AppIcons.error,
    required this.title,
    required this.description,
    this.retryLabel = CommonCopy.retry,
    this.onRetry,
    this.secondaryLabel,
    this.onSecondary,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final errorColor = colorScheme.error;
    final shape = PaletteShape.of(context);

    return Semantics(
      label: '$title. $description',
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xxl,
            // 上下留白 48（§3.7，与空态同口径）。
            vertical: AppSpacing.space12,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: PartnerTheme.sizeEmptyIcon,
                height: PartnerTheme.sizeEmptyIcon,
                decoration: smoothDecoration(
                  color: errorColor.withValues(alpha: iconContainerAlpha),
                  radius: shape.radiusXl,
                ),
                child: Icon(icon, size: AppIconSize.huge, color: errorColor),
              ),
              const SizedBox(height: AppSpacing.lg),
              Text(
                title,
                style: context.textTheme.titleMedium?.copyWith(
                  fontSize: PartnerTypography.h3, // 20 = uiTitle
                  height: 1.4, // 行高 28
                  fontWeight: FontWeight.w600,
                  color: errorColor,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                description,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: PartnerColors.textTertiaryOf(context),
                ),
                textAlign: TextAlign.center,
              ),
              if (onRetry != null) ...[
                const SizedBox(height: AppSpacing.lg),
                AppButton(
                  label: retryLabel,
                  onPressed: onRetry,
                  variant: AppButtonVariant.secondary,
                  icon: AppIcons.refresh,
                ),
              ],
              if (onSecondary != null && secondaryLabel != null) ...[
                const SizedBox(height: AppSpacing.xs),
                AppButton(
                  label: secondaryLabel!,
                  onPressed: onSecondary,
                  variant: AppButtonVariant.neutralText,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
