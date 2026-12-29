import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/folio_tokens.dart';
import '../../core/theme/partner_typography.dart';
import 'app_tap_target.dart';

enum FolioTabSelectionVisual { indexMark, warmFill }

/// 纸面分类选择：视觉可选，选中语义、文字及真实触区始终一致。

class FolioTab extends StatelessWidget {
  const FolioTab({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.selectionVisual = FolioTabSelectionVisual.indexMark,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final FolioTabSelectionVisual selectionVisual;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final warmFill = selectionVisual == FolioTabSelectionVisual.warmFill;
    final Decoration selectionDecoration = switch ((selected, warmFill)) {
      (false, _) => const BoxDecoration(),
      (true, true) => BoxDecoration(
        color: ink.primaryTint1,
        borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      ),
      (true, false) => BoxDecoration(
        border: Border(
          bottom: BorderSide(color: ink.primaryText, width: FolioTokens.mark),
        ),
      ),
    };
    final tab = Semantics(
      selected: selected,
      button: true,
      child: AppTapTarget(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: PartnerTheme.sizeTouchTarget,
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: DecoratedBox(
                decoration: selectionDecoration,
                child: Padding(
                  padding: warmFill
                      ? const EdgeInsets.symmetric(
                          horizontal: AppSpacing.sm,
                          vertical: AppSpacing.xs,
                        )
                      : const EdgeInsets.symmetric(
                          vertical: AppSpacing.s1_5,
                        ),
                  child: Text(
                    label,
                    style: PartnerTypography.cardTitle(
                      ink,
                      color: selected ? ink.primaryText : ink.textSecondary,
                      weight: selected
                          ? (warmFill ? FontWeight.w600 : FontWeight.w700)
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // Keep the selected flag on the same accessible node as the label and tap.
    return warmFill ? MergeSemantics(child: tab) : tab;
  }
}
