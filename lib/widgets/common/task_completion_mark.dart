import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/partner_theme.dart';

/// All task surfaces use the same rounded square. The parent owns input and semantics.
class TaskCompletionMark extends StatelessWidget {
  const TaskCompletionMark({
    super.key,
    required this.checked,
    this.size = AppIconSize.md,
    this.outline,
    this.fill,
    this.foreground,
  });
  final bool checked;
  final double size;
  final Color? outline, fill, foreground;

  @override
  Widget build(BuildContext context) {
    final selected = fill ?? context.colorScheme.primary;
    return AnimatedContainer(
      duration: PartnerTheme.fast,
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: AppRadius.borderSMPlus,
        color: checked ? selected : Colors.transparent,
        border: Border.all(
          color: checked
              ? selected
              : outline ?? context.tokenColors.textTertiary,
          width: PartnerTheme.borderWidthThin,
        ),
      ),
      child: checked
          ? Icon(
              AppIcons.check,
              size: size * 0.74,
              color: foreground ?? context.colorScheme.onPrimary,
            )
          : null,
    );
  }
}
