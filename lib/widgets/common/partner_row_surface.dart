import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import 'selection_segment.dart';

/// 行的底纹、文字和右侧操作在同一个坐标系内。切换状态不会推动内容。
/// 末端已有完整触摸区时，靠其内边距留白，避免挤占标题。
class PartnerRowSurface extends StatelessWidget {
  const PartnerRowSurface({
    super.key,
    required this.child,
    this.selected = false,
    this.highlighted = false,
    this.slot = SelectionSegmentSlot.only,
    this.padding = const EdgeInsets.symmetric(horizontal: inset),
  });

  static const double inset = AppSpacing.md;
  static SelectionSegmentSlot group({
    required bool previous,
    required bool next,
  }) => switch ((previous, next)) {
    (true, true) => SelectionSegmentSlot.middle,
    (true, false) => SelectionSegmentSlot.last,
    (false, true) => SelectionSegmentSlot.first,
    (false, false) => SelectionSegmentSlot.only,
  };

  final bool selected;
  final bool highlighted;
  final SelectionSegmentSlot slot;
  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final top =
        !selected ||
        (slot != SelectionSegmentSlot.middle &&
            slot != SelectionSegmentSlot.last);
    final bottom =
        !selected ||
        (slot != SelectionSegmentSlot.middle &&
            slot != SelectionSegmentSlot.first);
    final corner = Radius.circular(context.shape.selectionRadius);
    return AnimatedContainer(
      duration: PartnerTheme.fast,
      curve: Curves.easeOut,
      padding: padding,
      decoration: BoxDecoration(
        color: selected
            ? Color.alphaBlend(
                ink.primary.withValues(alpha: dark ? .19 : .10),
                ink.surfaceBase,
              )
            : highlighted
            ? ink.primaryTint2
            : Colors.transparent,
        borderRadius: BorderRadius.vertical(
          top: top ? corner : Radius.zero,
          bottom: bottom ? corner : Radius.zero,
        ),
      ),
      child: child,
    );
  }
}
