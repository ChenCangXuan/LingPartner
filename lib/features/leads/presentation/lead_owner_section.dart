import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../worker/work_query.dart';
import '../../../widgets/common/app_button.dart';
import '../domain/lead_models.dart';
import 'lead_avatar.dart';

/// Authorized summary of the current work owner, resolved from the roster.
///
/// The work stores only the lead id. Name, status, palette and its source
/// always come from the same private roster rather than a copied label.
class LeadOwnerSection extends StatelessWidget {
  const LeadOwnerSection({
    super.key,
    required this.detail,
    required this.leads,
    required this.leadsLoaded,
    required this.leadsFailed,
    required this.canPick,
    required this.onPick,
  });

  final WorkDetailSnapshot detail;
  final List<Lead> leads;
  final bool leadsLoaded;
  final bool leadsFailed;
  final bool canPick;
  final VoidCallback? onPick;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    Lead? current;
    Lead? pending;
    for (final Lead lead in leads) {
      if (lead.id == detail.leadId) current = lead;
      if (lead.id == detail.pendingTransfer?.toLeadId) pending = lead;
    }
    final pendingTransfer = detail.pendingTransfer;
    final String ownerLabel;
    if (detail.leadId == null) {
      ownerLabel = '尚未指定负责人';
    } else if (current != null) {
      ownerLabel = '';
    } else if (leadsFailed) {
      ownerLabel = '负责人资料暂时没有读到';
    } else if (!leadsLoaded) {
      ownerLabel = '正在读取负责人资料';
    } else {
      ownerLabel = '当前负责人不在这个名册中';
    }
    return Column(
      key: const ValueKey<String>('work.owner.section'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '主办负责人',
          style: Theme.of(context).textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: tokens.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (current != null)
          Row(
            key: ValueKey<String>('work.owner.current.${current.id}'),
            children: <Widget>[
              LeadAvatar(
                key: ValueKey<String>('work.owner.avatar.${current.id}'),
                paletteKey: current.avatarKey,
                size: LeadAvatar.listSize,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      current.name,
                      key: const ValueKey<String>('work.owner.name'),
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: tokens.textPrimary,
                      ),
                    ),
                    Text(
                      '${current.status.label} · ${current.mandate}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: tokens.textSecondary),
                    ),
                  ],
                ),
              ),
            ],
          )
        else
          Text(
            ownerLabel,
            key: const ValueKey<String>('work.owner.empty'),
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: tokens.textSecondary),
          ),
        if (pendingTransfer != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            '已登记交给 ${pending?.name ?? '另一位在任负责人'}，旧任在途动作或材料核对完成后再移交。',
            key: const ValueKey<String>('work.owner.pending'),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: tokens.textSecondary),
          ),
        ],
        if (canPick) ...[
          const SizedBox(height: AppSpacing.sm),
          AppButton(
            key: const ValueKey<String>('work.owner.pick'),
            variant: AppButtonVariant.neutral,
            size: AppButtonSize.small,
            label: detail.leadId == null
                ? '选择在任负责人'
                : pendingTransfer != null
                ? '继续核对并移交'
                : '更换负责人',
            // A roster that failed to load or is still loading is not an empty
            // roster. Offering the picker there would tell the user nobody can
            // take over, which is a claim nobody verified.
            onPressed: leadsLoaded ? onPick : null,
          ),
          if (!leadsLoaded) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              leadsFailed
                  ? '负责人名册暂时读不到，读取成功后再选择接收人。'
                  : '正在读取负责人名册。',
              key: const ValueKey<String>('work.owner.pickUnavailable'),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: tokens.textSecondary),
            ),
          ],
        ],
      ],
    );
  }
}
