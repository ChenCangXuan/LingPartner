import 'app_spacing.dart';

/// 桌面待办和日历的分栏宽度按应用导航内的可用空间计算。
abstract final class DesktopPersonalMetrics {
  static const double directoryWidth = 208;
  static const double detailWidth = 336;
  static const double splitMinWidth = 800;

  /// 展开目录与窗口缩放使用同一条件，窄窗改用弹窗选清单。
  static bool fitsDirectory(double width, {required bool withDetail}) =>
      width >= (withDetail ? 1050 : 680);

  static const double compactToolbarWidth = 470;
  // 仅供日历日程使用。待办的日期、缩进及节点全部由 ChecklistTreeRow 绘制。
  static const double dateLane = 52;
  static const double titleGap = AppSpacing.s2_5;
}
