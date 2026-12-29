/// 远控工作台会话抽屉顶部：
/// 左四态分段控制器（全部 / 运行中 / 待处理 / 未读）+
/// 右「搜索 | 筛选」双槽圆石胶囊 + 强调色纯 `+` 新增会话圆石钮。
library;

import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_segmented_control.dart';
import 'remote_drawer_brand_workspace.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

/// 轻绘干净纯十字 `+` 图标（与 Solar 图标圆头笔触严格一致，无外圈圆环）。
class BarePlusIcon extends StatelessWidget {
  const BarePlusIcon({super.key, required this.color, this.size = 18});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _BarePlusPainter(color: color),
    );
  }
}

class _BarePlusPainter extends CustomPainter {
  const _BarePlusPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()
      ..color = color
      ..strokeWidth = 1.75
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final double cx = size.width / 2;
    final double cy = size.height / 2;
    final double arm = size.shortestSide * 0.34;
    canvas.drawLine(Offset(cx - arm, cy), Offset(cx + arm, cy), paint);
    canvas.drawLine(Offset(cx, cy - arm), Offset(cx, cy + arm), paint);
  }

  @override
  bool shouldRepaint(_BarePlusPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// 远控抽屉顶部：窄屏或大字时筛选独占一行，位置不随计数变化。
class RemoteDrawerTopBar extends StatelessWidget {
  const RemoteDrawerTopBar({
    super.key,
    required this.counts,
    required this.primaryIndex,
    required this.hasExtraFilter,
    required this.onSelectPrimary,
    required this.onOpenSearch,
    required this.onOpenExtraFilters,
    required this.onNewSession,
  });

  final List<({String label, int index, int count})> counts;
  final int primaryIndex;
  final bool hasExtraFilter;
  final ValueChanged<int> onSelectPrimary;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenExtraFilters;
  final VoidCallback onNewSession;

  @override
  Widget build(BuildContext context) {
    // 同排同阈值；大字时不能仅让短词旁边显示数字，像是其他筛选都为空。
    final int digits = counts.where((f) => f.index > 0).fold<int>(1, (n, f) {
      final length = f.count > 99 ? 3 : f.count.toString().length;
      return n > length ? n : length;
    });
    final filters = AppSegmentedControl.singleValue<int>(
      placement: SegmentedPlacement.drawerTopRow,
      segments: [
        for (final f in counts)
          SegmentItem<int>(
            value: f.index,
            label: f.label,
            count: f.count,
            statefulLabelBuilder: (context, label, count, isSelected) =>
                _DrawerFilterLabel(
                  key: ValueKey<String>('remote.drawer.filter.${f.index}'),
                  label: label,
                  count: count ?? 0,
                  showCount: f.index > 0,
                  digits: digits,
                  isSelected: isSelected,
                ),
          ),
      ],
      selectedValue: primaryIndex,
      onValueChanged: onSelectPrimary,
    );
    final actions = <Widget>[
      _RemoteDrawerToolCapsule(
        hasExtraFilter: hasExtraFilter,
        onOpenSearch: onOpenSearch,
        onOpenExtraFilters: onOpenExtraFilters,
      ),
      const SizedBox(width: AppSpacing.xs),
      _RemoteDrawerAccentPlusButton(onTap: onNewSession),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.sm,
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final scaler = MediaQuery.textScalerOf(context);
          const toolsWidth = kRemoteDrawerControlHeight * 3 + AppSpacing.xs * 2;
          final slotWidth = (box.maxWidth - toolsWidth) / counts.length;
          final compact =
              slotWidth < RemoteEditorialTokens.filterMinWidth ||
              slotWidth <
                  scaler.scale(PartnerTypography.label) * 4 + AppSpacing.sm;
          if (!compact) {
            return Row(
              children: [
                Expanded(child: filters),
                const SizedBox(width: AppSpacing.xs),
                ...actions,
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      '会话',
                      style: RemoteEditorialTokens(context.tokenColors)
                          .section(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ...actions,
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              filters,
            ],
          );
        },
      ),
    );
  }
}

/// 抽屉筛选段的标签：名称 + 计数（计数只在非「全部」段显示）。
///
/// 筛选名优先；数字显示不下时，完整计数仍可长按查阅和朗读。
class _DrawerFilterLabel extends StatelessWidget {
  const _DrawerFilterLabel({
    super.key,
    required this.label,
    required this.count,
    required this.showCount,
    required this.digits,
    required this.isSelected,
  });

  final String label;
  final int count;
  final bool showCount;
  final int digits;
  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ink = RemoteEditorialTokens(tokens);
    final caption = showCount && count > 0 ? '$label（$count）' : label;
    final shortCount = count > 99 ? '99+' : '$count';
    return Semantics(
      value: showCount && count > 0 ? '$count' : null,
      excludeSemantics: true,
      child: Tooltip(
        message: caption,
        excludeFromSemantics: true,
        child: LayoutBuilder(
          builder: (context, box) {
            final sized = MediaQuery.textScalerOf(context)
                .scale(PartnerTypography.label);
            final canFit =
                box.maxWidth >= sized * (3 + digits * 0.64) + AppSpacing.half;
            return FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    style: ink.note.copyWith(
                      fontSize: PartnerTypography.label,
                      color: isSelected
                          ? tokens.textPrimary
                          : tokens.textSecondary,
                      fontWeight: isSelected
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                  if (showCount && count > 0 && canFit) ...[
                    const SizedBox(width: AppSpacing.half),
                    Text(
                      shortCount,
                      maxLines: 1,
                      softWrap: false,
                      style: ink.smallNumber(emphasized: true),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 抽屉顶行右侧「搜索 | 筛选」双槽圆石胶囊（与全站顶栏双槽胶囊同源设计语言）。
class _RemoteDrawerToolCapsule extends StatelessWidget {
  const _RemoteDrawerToolCapsule({
    required this.hasExtraFilter,
    required this.onOpenSearch,
    required this.onOpenExtraFilters,
  });

  final bool hasExtraFilter;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenExtraFilters;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(
      context.shape.drawerIconPebble,
    );
    return Container(
      height: kRemoteDrawerControlHeight,
      decoration: buildRemoteDrawerControlDecoration(
        context,
        tokens,
        borderRadius: radius,
      ),
      child: ClipSmoothRect(
        borderRadius: radius,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _slot(
              key: const ValueKey<String>('remote.drawer.entry.search'),
              icon: AppIcons.search,
              color: tokens.textSecondary,
              tooltip: '搜索',
              onTap: onOpenSearch,
            ),
            SizedBox(
              width: AppSpacing.dividerWidth,
              height: AppIconSize.sm,
              child: ColoredBox(color: tokens.dividerLine),
            ),
            _slot(
              key: const ValueKey<String>('remote.drawer.entry.moreFilters'),
              icon: AppIcons.filter,
              color: hasExtraFilter ? tokens.primary : tokens.textSecondary,
              tooltip: '更多筛选',
              onTap: onOpenExtraFilters,
            ),
          ],
        ),
      ),
    );
  }

  Widget _slot({
    required Key key,
    required IconData icon,
    required Color color,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Semantics(
      label: tooltip,
      button: true,
      child: Tooltip(
        message: tooltip,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: key,
            onTap: onTap,
            child: SizedBox(
              width: kRemoteDrawerControlHeight - 2,
              height: kRemoteDrawerControlHeight,
              child: Center(
                child: ExcludeSemantics(
                  child: Icon(icon, size: AppIconSize.sm, color: color),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 强调色圆石纯 `+` 新增会话按钮（无外圈圆环，主色实底）。
class _RemoteDrawerAccentPlusButton extends StatelessWidget {
  const _RemoteDrawerAccentPlusButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color fg = Theme.of(context).colorScheme.onPrimary;
    final SmoothRectangleBorder shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.drawerIconPebble),
    );
    return Semantics(
      label: '新建电脑会话',
      button: true,
      child: Tooltip(
        message: '新建电脑会话',
        child: Material(
          key: const ValueKey<String>('remote.drawer.entry.newSession'),
          color: context.tokenColors.primary,
          shape: shape,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            customBorder: shape,
            onTap: onTap,
            child: SizedBox(
              width: kRemoteDrawerControlHeight,
              height: kRemoteDrawerControlHeight,
              child: Center(
                child: BarePlusIcon(color: fg, size: AppIconSize.md),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
