part of 'checklist_toolbar.dart';

class _KanbanOptionsButton extends StatelessWidget {
  const _KanbanOptionsButton({
    super.key,
    required this.icon,
    required this.semanticLabel,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String semanticLabel;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final color = selected ? ink.primaryText : ink.textSecondary;
    return Semantics(
      label: semanticLabel,
      button: true,
      selected: selected ? true : null,
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: semanticLabel,
        excludeFromSemantics: true,
        child: AppTapTarget(
          onTap: onTap,
          borderRadius: BorderRadius.circular(context.shape.radiusSm),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: PartnerTheme.sizeTouchTarget,
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: AppIconSize.sm, color: color),
                    const SizedBox(width: AppSpacing.xs),
                    Flexible(
                      child: Text(
                        '视图与筛选',
                        style: context.textTheme.bodyMedium?.copyWith(
                          color: color,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
