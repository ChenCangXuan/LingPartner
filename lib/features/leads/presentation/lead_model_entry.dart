import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/partner_model_picker.dart';
import '../../../widgets/common/partner_model_usage_row.dart';
import '../domain/lead_models.dart';
import 'lead_avatar.dart';

/// 只接受这份资料对应的负责人目标。未创建和退休的负责人都没有新工作可配置。
PartnerModelTarget? leadModelTarget(Lead? lead, PartnerModelTarget? target) {
  if (lead == null ||
      lead.isRetired ||
      target == null ||
      !target.isLead ||
      target.id.trim().isEmpty ||
      target.id != lead.id ||
      target.name != lead.name) {
    return null;
  }
  return target;
}

/// 已打开的资料路由也要接收外层替换或移除的目标。保留表单原有的编辑状态。
mixin LeadModelBindings<T extends StatefulWidget> on State<T> {
  Map<String, PartnerModelTarget> get modelTargets;

  late final _targets = ValueNotifier(modelTargets);

  @override
  void didUpdateWidget(T oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_targets.value == modelTargets) return;
    // 手机资料页与名册位于不同的路由，等当前构建完成后再通知。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _targets.value = modelTargets;
    });
  }

  Widget bindLeadModel(
    Lead? lead,
    Widget Function(PartnerModelTarget?) builder,
  ) => ValueListenableBuilder(
    valueListenable: _targets,
    builder: (_, targets, _) => builder(lead == null ? null : targets[lead.id]),
  );

  @override
  void dispose() {
    _targets.dispose();
    super.dispose();
  }
}

/// 名册只读摘要。沿用整行进资料的手势，跟随和单独选择都留在资料中。
class LeadModelEntry extends StatelessWidget {
  const LeadModelEntry({
    super.key,
    required this.lead,
    required this.target,
    required this.onTap,
    this.desktop = false,
    this.selected = false,
  });

  final Lead lead;
  final PartnerModelTarget? target;
  final VoidCallback onTap;
  final bool desktop, selected;

  @override
  Widget build(BuildContext context) {
    final bound = leadModelTarget(lead, target);
    if (bound == null) return _row(context, null);
    return PartnerModelUsageRow.summary(
      target: bound,
      builder: (label) => _row(context, label),
    );
  }

  Widget _row(BuildContext context, String? model) {
    final tokens = context.tokenColors;
    final workspace = lead.workspaceRefs.isEmpty
        ? '未指定工作区'
        : lead.workspaceRefs.join('、');
    final note = context.textTheme.bodySmall?.copyWith(
      color: tokens.textSecondary,
    );
    final radius = desktop ? BorderRadius.circular(context.shape.button) : null;
    final prefix = desktop ? 'leads.desktop' : 'leads.roster';
    return Semantics(
      container: true,
      button: true,
      selected: desktop ? selected : null,
      excludeSemantics: true,
      label: [
        lead.name,
        lead.status.label,
        lead.mandate,
        if (model != null) ...[workspace, model],
      ].join('，'),
      onTap: onTap,
      child: Material(
        color: selected ? tokens.primaryTint2 : Colors.transparent,
        borderRadius: radius,
        child: InkWell(
          key: ValueKey('$prefix.row.${lead.id}'),
          onTap: onTap,
          borderRadius: radius,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: desktop ? AppSpacing.sm : AppSpacing.pageMargin,
                vertical: AppSpacing.s2_5,
              ),
              child: Row(
                children: [
                  LeadAvatar(paletteKey: lead.avatarKey),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                lead.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: desktop
                                    ? context.textTheme.bodyMedium?.copyWith(
                                        fontWeight: selected
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                        color: tokens.textPrimary,
                                      )
                                    : context.textTheme.titleMedium?.copyWith(
                                        fontSize: PartnerTypography.titleMedium,
                                        fontWeight: FontWeight.w600,
                                        color: tokens.textPrimary,
                                      ),
                              ),
                            ),
                            if (desktop) ...[
                              const SizedBox(width: AppSpacing.sm),
                              Text(lead.status.label, style: note),
                            ],
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          model == null
                              ? lead.mandate
                              : '$workspace · ${lead.mandate}',
                          maxLines: desktop ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: note,
                        ),
                        if (model != null) ...[
                          const SizedBox(height: AppSpacing.xs),
                          Text(
                            model,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: note,
                          ),
                        ],
                      ],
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
