import 'package:flutter/material.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/partner_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';
import 'min_touch_target.dart';
import '../../core/theme/app_spacing.dart';

class AppToggle extends StatelessWidget {
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? label;
  final String? subtitle;
  final IconData? leadingIcon;
  final bool showAsListTile;

  const AppToggle({
    super.key,
    required this.value,
    this.onChanged,
    this.label,
    this.subtitle,
    this.leadingIcon,
    this.showAsListTile = false,
  });

  @override
  Widget build(BuildContext context) {
    if (showAsListTile) {
      return _buildListTile(context);
    }
    return _buildCompact(context);
  }

  Widget _buildCompact(BuildContext context) {
    final isDisabled = onChanged == null;

    return MinTouchTarget(
      child: Semantics(
        label: label,
        toggled: value,
        hint: '开关',
        child: GestureDetector(
          onTap: isDisabled ? null : () => onChanged!(!value),
          child: Opacity(
            opacity: isDisabled ? 0.38 : 1.0,
            child: _buildTrackAndThumb(context),
          ),
        ),
      ),
    );
  }

  Widget _buildListTile(BuildContext context) {
    final colorScheme = context.colorScheme;
    final isDisabled = onChanged == null;
    final Color effectiveIconColor = colorScheme.onSurfaceVariant;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: isDisabled ? null : () => onChanged!(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        ),
        child: Row(
          children: [
            if (leadingIcon != null)
              Padding(
                padding: const EdgeInsets.only(right: AppSpacing.md),
                child: Container(
                  width: PartnerTheme.sizeIconContainerSM,
                  height: PartnerTheme.sizeIconContainerSM,
                  decoration: smoothDecoration(
                    color: effectiveIconColor.withValues(alpha: PartnerTheme.opacityTint),
                    radius: context.shape.radiusMd,
                  ),
                  child: Icon(
                    leadingIcon,
                    size: AppIconSize.sm,
                    color: effectiveIconColor,
                  ),
                ),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (label != null)
                    Text(
                      label!,
                      style: context.textTheme.titleSmall,
                    ),
                  if (subtitle != null) ...[
                    const SizedBox(height: AppSpacing.half),
                    Text(
                      subtitle!,
                      style: context.textTheme.bodySmall?.copyWith(
                        color: PartnerColors.textTertiaryOf(context),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            Opacity(
              opacity: isDisabled ? 0.38 : 1.0,
              child: _buildTrackAndThumb(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrackAndThumb(BuildContext context) {
    final colorScheme = context.colorScheme;
    final tokens = context.tokenColors;
    final trackWidth = PartnerTheme.sizeSwitchWidth;
    final trackHeight = PartnerTheme.sizeSwitchHeight;
    const thumbSize = 20.0;
    final thumbPadding = (trackHeight - thumbSize) / 2;

    // 颜色走令牌；轨道几何保持胶囊（trackHeight/2），**不改成 radiusSm**
    // （方案 §3.6：app_toggle 只改颜色，轨道仍是开关语义的胶囊）。
    final Color trackColor = value ? colorScheme.primary : tokens.surfaceSunken;

    final thumbColor = value
        ? colorScheme.onPrimary
        : tokens.textTertiary;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: PartnerTheme.curveStandard,
      width: trackWidth,
      height: trackHeight,
      decoration: BoxDecoration(
        color: trackColor,
        border: Border.all(
          color: value ? Colors.transparent : tokens.dividerLine,
        ),
        borderRadius: BorderRadius.circular(trackHeight / 2),
      ),
      child: Align(
        alignment: value ? Alignment.centerRight : Alignment.centerLeft,
        child: Padding(
          padding: EdgeInsets.all(thumbPadding),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: PartnerTheme.curveStandard,
            width: thumbSize,
            height: thumbSize,
            decoration: BoxDecoration(
              // 关：面底 + 极淡描边；开：onPrimary 实心（当前已满足，不改）。
              color: thumbColor,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}
