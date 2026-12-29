part of 'app_top_bar.dart';

/// 两个同级的直接操作。带更多菜单时也使用相同的 AppTopBarActionGroup。
class AppTopBarPair extends StatelessWidget {
  const AppTopBarPair({super.key, required this.left, required this.right});
  final AppTopBarButton left;
  final AppTopBarButton right;

  @override
  Widget build(BuildContext context) => _TopBarPairScope(
    child: AppTopBarActionGroup(left: left, right: right),
  );
}

class _TopBarPairScope extends InheritedWidget {
  const _TopBarPairScope({required super.child});
  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_TopBarPairScope>() != null;
  @override
  bool updateShouldNotify(_TopBarPairScope oldWidget) => false;
}

class AppTopBarViewSelector extends StatelessWidget {
  const AppTopBarViewSelector({
    super.key,
    required this.label,
    required this.items,
  });
  final String label;
  final List<AppOverflowMenuItem> items;
  @override
  Widget build(BuildContext context) {
    final color = context.tokenColors.textSecondary;
    return AppOverflowMenu(
      tooltip: '切换视图',
      items: items,
      child: SizedBox(
        width: AppSpacing.space16 * 2,
        height: AppTopBarGeometry.buttonDiameter,
        child: Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: context.textTheme.titleMedium?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w500,
                  fontSize: PartnerTypography.bodyLarge,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Icon(
                AppIcons.chevronDown,
                size: AppIconSize.sm,
                color: context.tokenColors.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
