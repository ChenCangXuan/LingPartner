import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_bottom_sheet.dart';

/// 操作项数据模型。
///
/// 用于 [AppActionSheet] 的网格操作项。
class AppActionSheetItem {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? iconColor;
  final Color? iconBackgroundColor;

  const AppActionSheetItem({
    required this.icon,
    required this.label,
    required this.onTap,
    this.iconColor,
    this.iconBackgroundColor,
  });
}

/// 快捷动作面板。列数是上限，窄窗自动换行，较长的操作名可以完整阅读。
class AppActionSheet extends StatelessWidget {
  final String title;
  final List<AppActionSheetItem> items;
  final int crossAxisCount;

  const AppActionSheet({
    super.key,
    required this.title,
    required this.items,
    this.crossAxisCount = 4,
  }) : assert(crossAxisCount > 0);

  /// 显示操作面板。
  ///
  /// 封装 [AppBottomSheet.show]，提供统一的操作面板入口。
  static Future<T?> show<T>(
    BuildContext context, {
    required String title,
    required List<AppActionSheetItem> items,
    int crossAxisCount = 4,
  }) {
    return AppBottomSheet.show<T>(
      context,
      title: title,
      child: AppActionSheet(
        title: title,
        items: items,
        crossAxisCount: crossAxisCount,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = AppSpacing.sm;
        const minWidth = PartnerTheme.sizeTouchTarget + AppSpacing.xl;
        final width = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : PartnerTheme.formMaxWidth;
        final fit = ((width + gap) / (minWidth + gap)).floor();
        final columns = math.max(
          1,
          math.min(math.min(items.length, crossAxisCount), fit),
        );
        final cellWidth = (width - (columns - 1) * gap) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final item in items)
              SizedBox(
                width: cellWidth,
                child: _QuickAction(item: item),
              ),
          ],
        );
      },
    );
  }
}

class _QuickAction extends StatelessWidget {
  const _QuickAction({required this.item});

  final AppActionSheetItem item;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final shape = PaletteShape.of(context);
    final fill =
        item.iconBackgroundColor ??
        item.iconColor?.withValues(alpha: 0.1) ??
        tokens.surfaceSunken;
    return InkWell(
      customBorder: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(shape.dialogInnerBlock),
      ),
      hoverColor: tokens.iconHoverBg,
      focusColor: tokens.primaryTint2,
      highlightColor: tokens.iconPressedBg,
      onTap: () {
        if (ModalRoute.isCurrentOf(context) == false) return;
        final callback = item.onTap;
        Navigator.pop(context);
        // 下一帧再打开编辑或确认窗，避免同一次点击穿过两层。
        WidgetsBinding.instance.addPostFrameCallback((_) => callback());
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(
          vertical: AppSpacing.sm,
          horizontal: AppSpacing.xs,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Ink(
              width: PartnerTheme.sizeTouchTarget,
              height: PartnerTheme.sizeTouchTarget,
              decoration: BoxDecoration(color: fill, shape: BoxShape.circle),
              child: Icon(
                item.icon,
                size: AppIconSize.lg,
                color: item.iconColor ?? tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              item.label,
              textAlign: TextAlign.center,
              style: context.textTheme.bodyMedium?.copyWith(
                color: tokens.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
