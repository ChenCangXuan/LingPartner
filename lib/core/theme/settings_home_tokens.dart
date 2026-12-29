import 'app_spacing.dart';
import 'hub_entry_tokens.dart';

/// Geometry shared by the settings landing page only. Colors and outlines are
/// resolved from the current palette by the widgets which paint them.
abstract final class SettingsHomeTokens {
  static const double pageInset = AppSpacing.pageMargin;
  static const double sectionGap = AppSpacing.xl;
  static const double labelGap = AppSpacing.sm;
  static const double tileGap = AppSpacing.sm;
  static const double touchTarget = AppSpacing.space12;
  static const double rowInset = AppSpacing.xs;
  static const double compactInset = AppSpacing.s2_5;
  /// 首页行左侧图标与头像共用的槽宽，保证同列文字起点一致。
  static const double leadingSlot = AppSpacing.xxl;
  /// 首页统一行高下限：标题、一行现况与上下留白刚好落在同一节奏。
  static const double rowExtent = AppSpacing.space12;
  static const double rowRuleInset =
      HubEntryTokens.iconContainerSize + AppSpacing.md + rowInset;

  /// Available content width, already excluding both page margins.
  static const double dualColumnMinWidth = 320;
  static const double maxCompactWidth = 540;
}
