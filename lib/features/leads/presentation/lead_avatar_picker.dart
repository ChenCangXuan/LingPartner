import 'package:flutter/material.dart';

import '../../../core/accessibility/motion_helper.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_button.dart';
import '../domain/lead_models.dart';
import '../domain/lead_palette.dart';
import 'lead_avatar.dart';

class LeadAvatarPicker extends StatelessWidget {
  const LeadAvatarPicker({
    super.key,
    required this.selectedKey,
    required this.onPicked,
    required this.onReroll,
    required this.onConfirm,
    required this.onCancel,
    this.busy = false,
  });

  final String selectedKey;
  final ValueChanged<LeadAvatarChoice> onPicked;
  final VoidCallback onReroll;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final String selected = LeadPaletteCatalog.contains(selectedKey)
        ? selectedKey
        : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '选择头像颜色',
                style: context.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
            ),
            AppButton(
              key: const ValueKey<String>('leads.avatar.reroll'),
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              icon: AppIcons.appearance,
              label: '随机换色',
              onPressed: busy ? null : onReroll,
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            const double spacing = AppSpacing.sm;
            const int columns = 4;
            final double width =
                (constraints.maxWidth - spacing * (columns - 1)) / columns;
            return Wrap(
              spacing: spacing,
              runSpacing: AppSpacing.sm,
              children: <Widget>[
                for (final LeadPalette palette in LeadPaletteCatalog.all)
                  _PaletteOption(
                    width: width,
                    palette: palette,
                    selected: palette.key == selected,
                    busy: busy,
                    onTap: () => onPicked(
                      LeadAvatarChoice(
                        paletteKey: palette.key,
                        source: LeadAvatarSource.picked,
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: AppSpacing.sm),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            AppButton(
              key: const ValueKey<String>('leads.avatar.cancel'),
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              label: '取消',
              onPressed: busy ? null : onCancel,
            ),
            const SizedBox(width: AppSpacing.xs),
            AppButton(
              key: const ValueKey<String>('leads.avatar.confirm'),
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              label: '用这个颜色',
              onPressed: busy ? null : onConfirm,
            ),
          ],
        ),
      ],
    );
  }
}

class _PaletteOption extends StatelessWidget {
  const _PaletteOption({
    required this.width,
    required this.palette,
    required this.selected,
    required this.busy,
    required this.onTap,
  });

  final double width;
  final LeadPalette palette;
  final bool selected;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusSm);
    return Semantics(
      button: true,
      selected: selected,
      label: palette.name,
      excludeSemantics: true,
      onTap: busy ? null : onTap,
      child: SizedBox(
        width: width,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: ValueKey<String>('leads.avatar.${palette.key}'),
            borderRadius: radius,
            onTap: busy ? null : onTap,
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.xs),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  AnimatedContainer(
                    duration: MotionHelper.effectiveDuration(
                      context,
                      PartnerTheme.fast,
                    ),
                    padding: const EdgeInsets.all(AppSpacing.half),
                    decoration: smoothDecoration(
                      borderRadius: radius,
                      borderColor: selected
                          ? tokens.primary
                          : tokens.dividerSubtle,
                      borderWidth: selected
                          ? PartnerTheme.borderWidthThick
                          : PartnerTheme.borderWidthHairlineOf(context),
                    ),
                    child: LeadAvatar(
                      paletteKey: palette.key,
                      size: LeadAvatar.listSize,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    palette.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.textTheme.bodySmall?.copyWith(
                      fontSize: PartnerTypography.bodySmall,
                      color: selected
                          ? tokens.primaryText
                          : tokens.textSecondary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
