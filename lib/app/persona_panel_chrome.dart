part of 'persona_panel_page.dart';

/// 分段状态徽标与顶部提示条。
///
/// 与分段内容解耦：只吃 status 与一段文案，不碰存储。

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status});

  final NarrativeStatus status;

  @override
  Widget build(BuildContext context) {
    final String label = switch (status) {
      NarrativeStatus.active => '确定',
      NarrativeStatus.stale => '不确定',
      NarrativeStatus.retracted => '已撤回',
      NarrativeStatus.candidate => '候选',
    };
    final AppInfoPillTone tone = switch (status) {
      NarrativeStatus.active => AppInfoPillTone.primary,
      NarrativeStatus.stale => AppInfoPillTone.warning,
      NarrativeStatus.retracted => AppInfoPillTone.tertiary,
      NarrativeStatus.candidate => AppInfoPillTone.secondary,
    };
    return AppInfoPill(label: label, tone: tone, compact: true);
  }
}

class _Banner extends StatelessWidget {
  const _Banner({
    required this.icon,
    required this.text,
    this.isWarning = false,
  });

  final IconData icon;
  final String text;
  final bool isWarning;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color accent = isWarning
        ? SemanticColors.warningOf(context)
        : tokens.primaryText;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: isWarning ? accent.withValues(alpha: 0.10) : tokens.primaryTint1,
        radius: context.shape.listItemRadius,
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.dividerWidth,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.half),
            child: Icon(icon, size: AppIconSize.sm, color: accent),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: PartnerTypography.uiSmall,
                height: AppSpacing.textLineHeightCompact,
                color: tokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
