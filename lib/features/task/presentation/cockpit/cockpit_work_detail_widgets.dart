part of 'cockpit_work_detail_page.dart';

class _StaleNotice extends StatelessWidget {
  const _StaleNotice({required this.asOf});

  final DateTime asOf;

  @override
  Widget build(BuildContext context) {
    final date = asOf.toLocal();
    final hour = date.hour.toString().padLeft(2, '0');
    final minute = date.minute.toString().padLeft(2, '0');
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Text(
        '这次没有读到新变化，正在显示上次内容 · 更新于 '
        '${date.month}月${date.day}日 $hour:$minute',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: context.tokenColors.textSecondary),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: PartnerTypography.sectionTitleOf(context.tokenColors),
    );
  }
}

class _MaterialRow extends StatelessWidget {
  const _MaterialRow({required this.item, this.onOpen});
  final VoidCallback? onOpen;
  final WorkRequirementDetail item;

  @override
  Widget build(BuildContext context) {
    final explanation = switch (item.state) {
      WorkRequirementState.missing => '这份材料还没有交来',
      WorkRequirementState.checking => '材料已交，尚未完成独立核对',
      WorkRequirementState.verified => '材料与独立核对依据都已取得',
      WorkRequirementState.rejected => '核对结果不能支持这项要求',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                item.state == WorkRequirementState.verified
                    ? AppIcons.fileCheck
                    : AppIcons.fileDoc,
                color: context.tokenColors.textSecondary,
                size: PartnerTypography.h3,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  item.label,
                  style: PartnerTypography.cardTitle(
                    context.tokenColors,
                    size: PartnerTypography.bodyMedium,
                  ),
                ),
              ),
              Text(
                item.stateLabel,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.tokenColors.textSecondary),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            explanation,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: context.tokenColors.textSecondary),
          ),
          if (onOpen != null)
            AppButton(
              label: '打开原件',
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: onOpen,
            ),
        ],
      ),
    );
  }
}

class _OldVersionRow extends StatelessWidget {
  const _OldVersionRow({required this.version});
  final WorkVersionDetail version;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '第 ${version.rev} 版',
                  style: PartnerTypography.cardTitle(
                    context.tokenColors,
                    size: PartnerTypography.bodyMedium,
                  ),
                ),
              ),
              Text(
                version.statusLabel,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.tokenColors.textSecondary),
              ),
            ],
          ),
          if (version.reuseWarning != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              version.reuseWarning!,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: context.tokenColors.textSecondary),
            ),
          ],
          const SizedBox(height: AppSpacing.xs),
          for (final requirement in version.requirements)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Row(
                children: [
                  Expanded(child: Text(requirement.label)),
                  Text(
                    requirement.stateLabel,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: context.tokenColors.textSecondary),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
