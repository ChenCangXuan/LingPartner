import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_elevation.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';
import 'desktop_brand.dart';
import '../widgets/common/partner_navigation.dart';
import '../widgets/common/partner_brand_mark.dart';
import '../widgets/common/partner_surface.dart';

enum DesktopSection {
  partner(PartnerNavigation.partner),
  work(PartnerNavigation.tasks),
  calendar(PartnerNavigation.calendar),
  notes(PartnerNavigation.records),
  settings(PartnerNavigation.settings),
  leads(null, '负责人'),
  workspaces(null, '工作区'),
  execution(null, '执行来源');

  const DesktopSection(this.item, [this._label]);
  final AppNavItem? item;
  final String? _label;
  String get label => item?.label ?? _label!;
  bool get nested => item == null;
  static const roots = [partner, work, calendar, notes, settings];
}

/// Leaf routes are reached from their own context and keep that root selected.
class DesktopNavigation extends StatelessWidget {
  const DesktopNavigation({
    super.key,
    required this.section,
    required this.onSelect,
    required this.wide,
  });
  final DesktopSection section;
  final ValueChanged<DesktopSection> onSelect;
  final bool wide;
  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final items = [
      for (final dest in DesktopSection.roots)
        Tooltip(
          message: dest == DesktopSection.notes ? '记录 · 个人笔记' : dest.label,
          child: _Destination(
            key: ValueKey<String>('desktop.${dest.name}.open'),
            item: dest.item!,
            selected: section == dest,
            showLabel: wide,
            onTap: () => onSelect(dest),
          ),
        ),
    ];
    return Material(
      color: colors.surfaceBase,
      child: wide
          ? SizedBox(
              width: PartnerLayout.rail,
              child: SafeArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const DesktopBrand(),
                    const SizedBox(height: AppSpacing.xs),
                    ...items.take(4),
                    const Spacer(),
                    items.last,
                    const SizedBox(height: AppSpacing.md),
                  ],
                ),
              ),
            )
          : SafeArea(
              top: false,
              child: Row(
                children: [for (final item in items) Expanded(child: item)],
              ),
            ),
    );
  }
}

/// 整行是一个操作目标，标题与图标共用选中、悬停和键盘反馈。
class _Destination extends StatelessWidget {
  const _Destination({
    super.key,
    required this.item,
    required this.selected,
    required this.showLabel,
    required this.onTap,
  });
  final AppNavItem item;
  final bool selected, showLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final ink = selected
        ? AppElevation.navSelectedIcon(context, colors)
        : colors.textSecondary;
    final shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.radius2xl),
    );
    return Semantics(
      selected: selected,
      label: showLabel ? null : item.label,
      button: true,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: showLabel ? AppSpacing.md : AppSpacing.sm,
          vertical: AppSpacing.half,
        ),
        child: Material(
          color: selected
              ? AppElevation.navSelectedFill(context, colors)
              : Colors.transparent,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            customBorder: shape,
            splashFactory: NoSplash.splashFactory,
            child: SizedBox(
              height: AppSpacing.section + AppSpacing.xs,
              child: Row(
                mainAxisAlignment: showLabel
                    ? MainAxisAlignment.start
                    : MainAxisAlignment.center,
                children: [
                  if (showLabel) const SizedBox(width: AppSpacing.md),
                  if (item == PartnerNavigation.partner)
                    PartnerBrandMark(
                      key: const ValueKey('desktop.mark'),
                      filled: selected,
                      color: ink,
                    )
                  else
                    Icon(
                      selected ? item.selectedIcon : item.icon,
                      size: AppIconSize.lg,
                      color: ink,
                    ),
                  if (showLabel) const SizedBox(width: AppSpacing.md),
                  if (showLabel)
                    Text(
                      item.label,
                      style: context.textTheme.bodyMedium?.copyWith(
                        fontSize: PartnerTypography.button,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: ink,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
