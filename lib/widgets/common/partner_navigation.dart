import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'partner_brand_mark.dart';

/// Shared destination identity. The form factor chooses the order.
abstract final class PartnerNavigation {
  static const tasks = AppNavItem(
    wire: 'checklist',
    icon: AppIcons.navChecklist,
    selectedIcon: AppIcons.navChecklistBold,
    label: '事项',
  );
  static const calendar = AppNavItem(
    wire: 'calendar',
    icon: AppIcons.navCalendar,
    selectedIcon: AppIcons.navCalendarBold,
    label: '日历',
  );
  static const partner = AppNavItem(
    wire: 'conversation',
    icon: AppIcons.navConversation,
    selectedIcon: AppIcons.navConversationBold,
    label: '会话',
  );
  static const records = AppNavItem(
    wire: 'records',
    icon: AppIcons.navRecords,
    selectedIcon: AppIcons.navRecordsBold,
    label: '记录',
  );
  static const settings = AppNavItem(
    wire: 'settings',
    icon: AppIcons.navSettings,
    selectedIcon: AppIcons.navSettingsBold,
    label: '设置',
  );
  static const mobile = [tasks, calendar, partner, records, settings];
  static const desktop = [partner, tasks, calendar, records, settings];
}

/// 一个导航项的画法（图标 + 无障碍标签 + wire）。
///
/// 与 `PartnerRouteTable` 的分工：那边定义**语义与顺序**（wire / label /
/// 是否常驻），这里定义**怎么画**（图标）。两者的 wire 顺序由单测钉死。
class AppNavItem {
  const AppNavItem({
    required this.wire,
    required this.icon,
    required this.selectedIcon,
    required this.label,
  });

  final String wire;

  /// 未选中态线性图标（Solar Icons Outline）。
  final IconData icon;

  /// 选中态实心图标（Solar Icons Bold）。
  final IconData selectedIcon;

  /// 只用于无障碍语义标签，**不渲染**。
  final String label;
}

class PartnerNavButton extends StatelessWidget {
  const PartnerNavButton({
    super.key,
    required this.item,
    required this.selected,
    required this.onTap,
    this.showLabel = false,
  });

  final AppNavItem item;
  final bool selected;
  final VoidCallback onTap;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    // 批 UI-FIX2 F3：选中块 36x36 与容器圆角随 PaletteShape.listItemRadius
    // （v1=4 / v2 soft=16 近圆 / v3 target=8）保持令牌真源；亮色保留
    // 2026-11-10 实心深色块 + 亮图标，暗色改为抬起主色淡染块 + 亮前景，
    // 保证六组下选中图标均亮于未选中 textTertiary 且对块底 >= 3.5:1。
    final Color iconColor = selected
        ? AppElevation.navSelectedIcon(context, tokens)
        : tokens.textTertiary;
    final BorderRadius pebbleRadius = BorderRadius.circular(
      context.shape.navPebble,
    );
    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      child: InkWell(
        onTap: onTap,
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        customBorder: SmoothRectangleBorder(borderRadius: pebbleRadius),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                curve: Curves.easeOutCubic,
                width: PartnerTheme.sizeIconContainerLG,
                height: PartnerTheme.sizeIconContainerLG,
                decoration: smoothDecoration(
                  color: selected
                      ? AppElevation.navSelectedFill(context, tokens)
                      : Colors.transparent,
                  borderRadius: pebbleRadius,
                ),
                child: item == PartnerNavigation.partner
                    ? Center(
                        child: PartnerBrandMark(
                          filled: selected,
                          color: iconColor,
                          size: AppIconSize.nav,
                        ),
                      )
                    : Icon(
                        selected ? item.selectedIcon : item.icon,
                        size: AppIconSize.nav,
                        color: iconColor,
                      ),
              ),
              if (showLabel)
                ExcludeSemantics(
                  child: Text(
                    item.label,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontSize: PartnerTypography.caption,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      color: selected
                          ? tokens.textPrimary
                          : tokens.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
