part of 'partner_link_page.dart';

/// The first visit and older remote-host links use the same pairing screen.
class _UnpairedComputerPage extends StatelessWidget {
  const _UnpairedComputerPage({
    required this.message,
    required this.busy,
    required this.scan,
  });
  final String message;
  final bool busy;
  final VoidCallback scan;
  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return SettingsPageShell(
      title: '电脑与配对',
      child: SettingsPageBody(
        children: [
          const SizedBox(height: AppSpacing.xxl),
          Center(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.primaryTint1,
                shape: BoxShape.circle,
              ),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: Icon(
                  AppIcons.partnerComputer,
                  color: colors.primaryText,
                  size: AppIconSize.title,
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          Text(
            '连接你的电脑',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            '让手机和电脑连上同一个网络',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: AppSpacing.xxl),
          _ComputerSetupCard(busy: busy, scan: scan),
          const PartnerConnectionGuide(),
          if (message.isNotEmpty)
            Semantics(liveRegion: true, child: Text(message)),
        ],
      ),
    );
  }
}
