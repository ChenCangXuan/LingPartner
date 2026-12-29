import 'package:flutter/material.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/identity_tint.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/app_spacing.dart';

enum AppSectionTitleVariant { subtle, accent, colored }

/// 区块标题三变体（v3 重构 §3.1，统一 14 w500、行高 32）：
/// - [subtle]：无指示条，14 w500@60%（textSecondary）
/// - [accent]：左侧 3dp 主色条 + 14 w500
/// - [colored]：分类色点 + 14 w500
///
/// [colored] 的色是**业务身份色**（这一组是哪个分桶/哪个分类），由调用点按
/// 数据传入，所以走 [IdentityTint] 而不是裸 `Color`（契约 08 §8.12）。
class AppSectionTitle extends StatelessWidget {
  final String title;
  final AppSectionTitleVariant variant;

  /// [colored] 变体的分类身份色；null 取分类色板默认档。
  final IdentityTint? accent;
  final Widget? trailing;

  const AppSectionTitle(
    this.title, {
    super.key,
    this.variant = AppSectionTitleVariant.subtle,
    this.accent,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textSecondary = context.tokenColors.textSecondary;
    final Color? accentColor = accent?.color;

    // 标题字色：三变体统一 14 w500，色按变体取。
    Color textColor;
    switch (variant) {
      case AppSectionTitleVariant.subtle:
        textColor = textSecondary;
      case AppSectionTitleVariant.accent:
        textColor = textSecondary;
      case AppSectionTitleVariant.colored:
        textColor = accentColor ?? textSecondary;
    }
    final textStyle = PartnerTypography.sectionTitle.copyWith(
      fontSize: PartnerTypography.bodyMedium, // 14（原 15，§2.3 归并）
      fontWeight: FontWeight.w500,
      color: textColor,
    );

    // 指示条：subtle 无条；accent 主色条；colored 分类色点。
    Widget? indicator;
    switch (variant) {
      case AppSectionTitleVariant.subtle:
        indicator = null;
      case AppSectionTitleVariant.accent:
        indicator = Container(
          width: PartnerTheme.indicatorBarWidth,
          height: PartnerTheme.indicatorBarHeight,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primary,
            borderRadius: BorderRadius.circular(PartnerTheme.indicatorBarRadius),
          ),
        );
      case AppSectionTitleVariant.colored:
        // 分类色点 8（方案 §3.1「分类色点 + 14 w500」）。原先取
        // indicatorBarHeight=16 当直径，在分组头里是一个 16px 实心大圆，
        // 比标题本身还抢眼；色点是「分组身份的提示」，不是状态徽标。
        indicator = Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: accentColor ??
                SemanticColors.categoryColor(8, isDark),
          ),
        );
    }

    return SizedBox(
      height: 32,
      child: Row(
        children: [
          if (indicator != null) ...[
            indicator,
            const SizedBox(width: AppSpacing.sm),
          ],
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textStyle,
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
