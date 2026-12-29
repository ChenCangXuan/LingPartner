import 'app_spacing.dart';

/// 任务详情和新建共用排版。图标和时间底色不必撑满触控区域。
class TaskSheetTokens {
  TaskSheetTokens._();

  static const double gutter = AppSpacing.space5;
  static const double touch = AppSpacing.space12;
  static const double railHeight = touch + AppSpacing.sm;
  static const double titleSize = 22;
  static const double titleHeight = 1.35;
  static const double bodyHeight = 1.6;

  static const double actionBarChipHeight = AppSpacing.xxl;
  static const double actionBarPadH = AppSpacing.s2_5;
  static const double actionBarGap = AppSpacing.s1_5;
  static const double actionBarIconSize = 16;
  static const double toolIconSize = 20;
}
