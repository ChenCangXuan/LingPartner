import 'package:flutter/material.dart';

import 'app_spacing.dart';
import 'partner_token_colors.dart';
import 'partner_typography.dart';

/// 周历、掌控与记录共用的纸面排印：细线分栏、数字对齐、低声量注脚。
abstract final class FolioTokens {
  static const double rule = AppSpacing.dividerWidth;
  static const double gutter = AppSpacing.lg;
  static const double folioWidth = AppSpacing.space12;
  static const double entrySpace = AppSpacing.md;
  static const double mark = AppSpacing.hairline;
  // 每列至少容纳七个正文汉字及标题两侧留白。
  static int libraryColumns(BuildContext context, double width) {
    final available = width - 2 * AppSpacing.pageMargin - gutter;
    final minWidth =
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodyLarge) *
            7 +
        2 * AppSpacing.xs;
    return available >= 2 * minWidth ? 2 : 1;
  }

  static const double noteSkeleton = AppSpacing.space12 + AppSpacing.sm;
  static const double thumbSkeleton = AppSpacing.space16 + noteSkeleton;

  static TextStyle number(Color color) => PartnerTypography.monoNum(
    color,
    size: PartnerTypography.metricValueSize,
    weight: FontWeight.w600,
  );
  static TextStyle heading(PartnerTokenColors ink) =>
      PartnerTypography.cardTitle(ink, size: PartnerTypography.titleMedium);
  static TextStyle caption(PartnerTokenColors ink) => PartnerTypography.monoNum(
    ink.textSecondary,
    size: PartnerTypography.caption,
  );
}
