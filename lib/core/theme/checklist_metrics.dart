import 'app_spacing.dart';

/// 日期列和任务文字共用一条首行基线。行高包含成对的留白。
abstract final class ChecklistMetrics {
  // 选区外侧和内侧各留一份空间。右端控件的触摸范围自带留白。
  static const double gutter = AppSpacing.md;
  static const double inset = AppSpacing.md;
  static const double textMargin = gutter + inset;
  static const double dateLane = AppSpacing.xl + AppSpacing.md;
  static const double outerPad = AppSpacing.s2_5;
  static const double childPad = AppSpacing.sm;
  static const double childTitle = 15;
}
