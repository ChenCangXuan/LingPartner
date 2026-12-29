import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_choice_field.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/partner_surface.dart';
import '../domain/lead_models.dart';
import 'lead_avatar.dart';

typedef LeadAssignmentSelection = ({String leadId, List<String> itemRefs});

/// Returns an explicit recipient and transfer scope. It performs no write.
Future<LeadAssignmentSelection?> showLeadAssignmentSheet({
  required BuildContext context,
  required String workId,
  required List<String> questions,
  required List<Lead> leads,
  required String? currentLeadId,
  PendingLeadTransferView? pendingTransfer,
}) {
  return AppCenterDialog.showBuilder<LeadAssignmentSelection>(
    context,
    builder: (_) => _LeadAssignmentSheet(
      workId: workId,
      questions: questions,
      leads: leads,
      currentLeadId: currentLeadId,
      pendingTransfer: pendingTransfer,
    ),
  );
}

final class PendingLeadTransferView {
  const PendingLeadTransferView({
    required this.toLeadId,
    required this.itemRefs,
  });

  final String toLeadId;
  final List<String> itemRefs;
}

class _LeadAssignmentSheet extends StatefulWidget {
  const _LeadAssignmentSheet({
    required this.workId,
    required this.questions,
    required this.leads,
    required this.currentLeadId,
    required this.pendingTransfer,
  });

  final String workId;
  final List<String> questions;
  final List<Lead> leads;
  final String? currentLeadId;
  final PendingLeadTransferView? pendingTransfer;

  @override
  State<_LeadAssignmentSheet> createState() => _LeadAssignmentSheetState();
}

class _LeadAssignmentSheetState extends State<_LeadAssignmentSheet> {
  String? _selectedLead;
  late final Set<String> _selectedItems;

  List<String> get _allRefs => <String>[
    widget.workId,
    for (final question in widget.questions) '${widget.workId}:$question',
  ];

  List<Lead> get _activeLeads => widget.leads
      .where(
        (Lead lead) =>
            lead.status == LeadStatus.active && lead.id != widget.currentLeadId,
      )
      .toList(growable: false);

  @override
  void initState() {
    super.initState();
    final allRefs = _allRefs;
    final pending = widget.pendingTransfer;
    final List<Lead> active = _activeLeads;
    if (pending != null &&
        active.any((Lead lead) => lead.id == pending.toLeadId)) {
      _selectedLead = pending.toLeadId;
    }
    final initial = pending == null
        ? allRefs
        : pending.itemRefs.where(allRefs.contains).toList(growable: false);
    _selectedItems = (initial.isEmpty ? allRefs : initial).toSet();
  }

  void _toggleItem(String ref, bool selected) {
    if (selected) {
      _selectedItems.add(ref);
    } else {
      _selectedItems.remove(ref);
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final leads = _activeLeads;
    return AppCenterDialog(
      key: const ValueKey<String>('leadAssignment.sheet'),
      title: '选择主办负责人',
      maxHeightFraction: AppCenterDialog.heightTall,
      enableDrag: true,
      actions: AppDialogActions(
        cancelKey: const ValueKey<String>('leadAssignment.close'),
        confirmKey: const ValueKey<String>('leadAssignment.confirm'),
        confirmLabel: '确认交给这位负责人',
        onCancel: () => Navigator.of(context).maybePop(),
        onConfirm: _selectedLead != null && _selectedItems.isNotEmpty
            ? () {
                if (ModalRoute.isCurrentOf(context) != true) return;
                Navigator.of(context).pop((
                  leadId: _selectedLead!,
                  itemRefs: _allRefs
                      .where(_selectedItems.contains)
                      .toList(growable: false),
                ));
              }
            : null,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (leads.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
              child: Text(
                '还没有可接手的在任负责人。请先在负责人名册中新建或恢复一位。',
                key: const ValueKey<String>('leadAssignment.noActiveLead'),
                style: context.textTheme.bodyMedium?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            )
          else ...<Widget>[
            Text(
              '交给哪位在任负责人',
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            for (final Lead lead in leads) _leadTile(context, lead),
          ],
          const SizedBox(height: AppSpacing.lg),
          Text(
            '转移范围',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          _scopeTile(
            context,
            key: const ValueKey<String>('leadAssignment.scope.work'),
            ref: widget.workId,
            label: '整件工作',
          ),
          for (final (index, question) in widget.questions.indexed)
            _scopeTile(
              context,
              key: ValueKey<String>('leadAssignment.scope.question.$index'),
              ref: '${widget.workId}:$question',
              label: '待答问题 ${index + 1}',
            ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '未勾选的事项仍由原负责人保留。',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
          if (widget.pendingTransfer != null) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Text(
              '上次移交仍在等待旧任在途动作和材料核对，核对完成后可再次确认。',
              style: context.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _leadTile(BuildContext context, Lead lead) {
    final tokens = context.tokenColors;
    final bool selected = _selectedLead == lead.id;
    return PartnerActionRow(
      key: ValueKey<String>('leadAssignment.lead.${lead.id}'),
      title: lead.name,
      subtitle: lead.mandate,
      leading: LeadAvatar(
        key: ValueKey<String>('leadAssignment.avatar.${lead.id}'),
        paletteKey: lead.avatarKey,
        size: LeadAvatar.listSize,
      ),
      trailing: Icon(
        selected ? AppIcons.checkCircle : AppIcons.uncheckedCircle,
        size: AppIconSize.lg,
        color: selected ? tokens.primaryText : tokens.textTertiary,
      ),
      selected: selected,
      onTap: () => setState(() => _selectedLead = lead.id),
    );
  }

  Widget _scopeTile(
    BuildContext context, {
    required Key key,
    required String ref,
    required String label,
  }) {
    return AppCheckRow(
      key: key,
      value: _selectedItems.contains(ref),
      title: Text(label),
      onChanged: (value) => _toggleItem(ref, value),
    );
  }
}
