import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../domain/lead_models.dart';

Future<bool?> showDirectRetireConfirmation(BuildContext context) {
  return AppConfirmDialog.show(
    context,
    title: '直接退休这位负责人？',
    content: '当前没有未结工作或问询。退休后会保留姓名、职责和历史往来，不再接新工作。',
    confirmLabel: '退休',
    destructive: true,
    irreversible: true,
    confirmKey: const ValueKey<String>('leads.editor.retireConfirm'),
    cancelKey: const ValueKey<String>('leads.editor.retireCancel'),
  );
}

class LeadStatusSection extends StatelessWidget {
  const LeadStatusSection({
    super.key,
    required this.current,
    required this.busy,
    required this.onPause,
    required this.onResume,
    required this.onRetire,
  });

  final Lead current;
  final bool busy;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onRetire;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Column(
      key: const ValueKey<String>('leads.editor.statusSection'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '状态与去留',
          style: context.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: tokens.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '当前状态：${current.status.label}',
          key: const ValueKey<String>('leads.editor.statusLabel'),
          style: context.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
            color: tokens.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (current.status == LeadStatus.transferPending)
          _pendingHandover(context)
        else
          Text(
            switch (current.status) {
              LeadStatus.active => '在任时会承接新委托。暂停只停止新分配，已有的未结事项仍会继续。',
              LeadStatus.paused => '已暂停接新委托，已有责任不会自动消失。恢复后继续承接新事项。',
              LeadStatus.retired => '已退休，名册保留资料和历史，不再承接新事项，也不能恢复。',
              LeadStatus.transferPending => '',
            },
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        if (!current.isRetired) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: <Widget>[
              if (current.status == LeadStatus.active)
                AppButton(
                  key: const ValueKey<String>('leads.editor.pause'),
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  icon: AppIcons.pause,
                  label: '暂停',
                  onPressed: busy ? null : onPause,
                ),
              if (current.status == LeadStatus.paused)
                AppButton(
                  key: const ValueKey<String>('leads.editor.resume'),
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  icon: AppIcons.play,
                  label: '恢复',
                  onPressed: busy ? null : onResume,
                ),
              if (current.status == LeadStatus.transferPending)
                AppButton(
                  key: const ValueKey<String>('leads.editor.resume'),
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  icon: AppIcons.play,
                  label: '继续在任',
                  onPressed: busy ? null : onResume,
                ),
              if (current.status != LeadStatus.transferPending)
                AppButton(
                  key: const ValueKey<String>('leads.editor.retire'),
                  variant: AppButtonVariant.neutral,
                  size: AppButtonSize.small,
                  icon: AppIcons.archive,
                  label: '退休',
                  onPressed: busy ? null : onRetire,
                )
              else
                AppButton(
                  key: const ValueKey<String>('leads.editor.retire'),
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  icon: AppIcons.refresh,
                  label: '重新检查退休',
                  onPressed: busy ? null : onRetire,
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _pendingHandover(BuildContext context) {
    final tokens = context.tokenColors;
    final int works = current.handoverItems
        .where((LeadHandoverItem item) => item.kind == LeadHandoverKind.work)
        .length;
    final int inquiries = current.handoverItems.length - works;
    final List<String> counts = <String>[
      if (works > 0) '$works 件未结工作',
      if (inquiries > 0) '$inquiries 个待处理问询',
    ];
    return Container(
      key: const ValueKey<String>('leads.editor.handoverNotice'),
      width: double.infinity,
      margin: const EdgeInsets.only(top: AppSpacing.xs),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.statusWarningTint,
        borderRadius: BorderRadius.circular(context.shape.radiusSm),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '还有 ${counts.join('、')} 未移交',
            style: context.textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '这些事项还没有接收人确认。完成逐项交接前不会退休，也不会自动转交。',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
