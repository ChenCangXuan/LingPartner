import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/partner_colors.dart';
import 'common_copy.dart';
import '../../core/theme/app_spacing.dart';

class AppLoadingState extends StatelessWidget {
  final String? message;
  final bool showPersonaVariation;

  const AppLoadingState({
    super.key,
    this.message,
    this.showPersonaVariation = false,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveMessage = message ??
        (showPersonaVariation
            ? CommonCopy.randomLoadingPersona()
            : CommonCopy.loadingText);

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xxl,
          vertical: AppSpacing.xl,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              strokeWidth: 3,
              color: context.colorScheme.primary,
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(
              effectiveMessage,
              style: context.textTheme.bodyMedium?.copyWith(
                // 跟随令牌（三级文字），不再用不区分暗色的硬编码常量。
                color: PartnerColors.textTertiaryOf(context),
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
