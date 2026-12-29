/// 远控的纸页层级；只作现有语义令牌映射，不创建平行色板。
library;

import 'package:flutter/material.dart';

import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';

class RemoteEditorialTokens {
  const RemoteEditorialTokens(this.colors);
  final PartnerTokenColors colors;

  TextStyle get heading => PartnerTypography.cardTitle(
    colors,
    size: PartnerTypography.bodyMedium,
    weight: FontWeight.w600,
  ).copyWith(height: PartnerTypography.pill.height);

  TextStyle section({bool compact = false}) => PartnerTypography.sectionTitleOf(
    colors,
    size: compact
        ? PartnerTypography.bodyMedium
        : PartnerTypography.titleMedium,
    color: colors.textPrimary,
  ).copyWith(fontWeight: FontWeight.w600);

  TextStyle get note => PartnerTypography.emptyDescription(colors.textSecondary)
      .copyWith(
        fontSize: PartnerTypography.caption,
        height: PartnerTypography.pill.height,
      );
  TextStyle smallNumber({bool emphasized = false}) => PartnerTypography.monoNum(
    emphasized ? colors.textPrimary : colors.textSecondary,
    size: PartnerTypography.label,
    weight: emphasized ? FontWeight.w600 : FontWeight.w400,
  );
  Color get hairline => colors.dividerSubtle;
  Color get selectedWash => colors.primaryTint1;

  /// 一行最小尺度按四个相等的分段保留，不以实时计数或选中项作断点。
  static const double filterMinWidth = AppSpacing.space12;
  static const double headingInset = AppSpacing.sm;
  static const double sectionInset = AppSpacing.pageMargin;
  static const double noteGap = AppSpacing.s1_5;
  static const double emptyMarkerWidth = AppSpacing.xl;
  static const double emptyMarkerHeight = AppSpacing.half;
}
