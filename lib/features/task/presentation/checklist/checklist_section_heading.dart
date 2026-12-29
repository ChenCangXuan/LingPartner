import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/folio_tokens.dart';
import '../../../../core/theme/checklist_metrics.dart';

/// 以题名、数量和留白划分日期段，日期本身优先占用可用行宽。
class ChecklistSectionHeading extends StatelessWidget {
  const ChecklistSectionHeading({
    super.key,
    required this.title,
    required this.count,
    this.accent,
    this.trailing,
  });
  final String title;
  final int count;
  final Color? accent;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final overdue = title == '逾期' || title.startsWith('逾期（');
    final today = title == '今日' || title == '今天' || title.startsWith('今天（');
    final titleColor =
        accent ??
        (overdue
            ? Color.lerp(ink.textPrimary, context.colorScheme.error, .72)!
            : today
            ? ink.primaryText
            : ink.textPrimary);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ChecklistMetrics.textMargin,
        AppSpacing.lg,
        FolioTokens.gutter,
        AppSpacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Semantics(
                    header: true,
                    child: Text(
                      title,
                      style: context.textTheme.labelLarge?.copyWith(
                        color: titleColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  '$count',
                  semanticsLabel: '显示 $count 条',
                  style: FolioTokens.caption(ink).copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: AppSpacing.sm),
            trailing!,
          ],
        ],
      ),
    );
  }
}
