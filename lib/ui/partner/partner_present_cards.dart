import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/present_result.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import 'partner_card_parts.dart';
import 'partner_delivery_stack.dart';

/// 同一条消息的结果按对象保持位置，较早的待办稍后写入时也不跳到别的卡片。
class PartnerPresentCards extends StatelessWidget {
  const PartnerPresentCards({
    super.key,
    required this.results,
    required this.onOpen,
    this.failed = 0,
    this.receiptInHeading = false,
  }) : assert(results.length > 0);

  final List<PresentResult> results;
  final ValueChanged<PresentResult> onOpen;
  final int failed;
  final bool receiptInHeading;

  @override
  Widget build(BuildContext context) => PartnerDeliveryStack(
    identities: [for (final item in results) item.identity],
    failed: failed,
    itemBuilder: _entry,
  );

  Widget _entry(
    BuildContext context,
    int index,
    bool selected,
    VoidCallback focus,
  ) {
    final expanded = PartnerDeliveryStack.expandedOf(context);
    final item = results[index];
    final group =
        !expanded &&
        results.length > 1 &&
        results.every((r) => r.kind == PresentKind.task && r.available);
    final status = group ? '${item.label} · ${results.length} 项' : item.label;
    return resultEntry(
      context,
      item,
      selected,
      focus,
      onOpen,
      status: status,
      receiptInHeading: receiptInHeading,
    );
  }

  static Widget resultEntry(
    BuildContext context,
    PresentResult item,
    bool selected,
    VoidCallback focus,
    ValueChanged<PresentResult>? onOpen, {
    String? status,
    bool receiptInHeading = false,
  }) {
    final expanded = PartnerDeliveryStack.expandedOf(context);
    final description = item.description;
    final tokens = context.tokenColors;
    final secondary = PartnerTypography.monoNum(
      tokens.textSecondary,
      size: PartnerTypography.bodySmall,
    );
    return Semantics(
      key: ValueKey(item.identity),
      button: onOpen != null,
      selected: expanded ? selected : null,
      onTapHint: onOpen == null
          ? null
          : item.kind == PresentKind.note
          ? '打开笔记'
          : '打开待办',
      child: InkWell(
        onTap: onOpen == null
            ? null
            : () {
                focus();
                onOpen(item);
              },
        child: Ink(
          color: selected ? tokens.primaryTint1 : null,
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!receiptInHeading) ...[
                Row(
                  children: [
                    Expanded(
                      child: PartnerCardLabel(
                        icon: AppIcons.checkCircleBold,
                        color: tokens.statusSuccess,
                        child: Text(
                          status ?? item.label,
                          style: secondary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (onOpen != null) const SizedBox(width: AppSpacing.sm),
                    if (onOpen != null)
                      Icon(
                        AppIcons.chevronRight,
                        color: tokens.textSecondary,
                        size: AppIconSize.sm,
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s1_5),
              ],
              PartnerCardEntry(
                title: item.title,
                detail: receiptInHeading
                    ? Row(
                        children: [
                          Expanded(child: Text(description, style: secondary)),
                          const SizedBox(width: AppSpacing.sm),
                          Icon(
                            AppIcons.chevronRight,
                            size: AppIconSize.sm,
                            color: tokens.textSecondary,
                          ),
                        ],
                      )
                    : description.isEmpty
                    ? null
                    : Text(
                        description,
                        style: secondary,
                        maxLines: item.kind == PresentKind.note ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
