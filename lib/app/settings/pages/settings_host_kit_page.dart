part of 'partner_link_page.dart';

/// The computer setup guide is embedded in the pairing page. No plug-in
/// installation or third-party host settings are required.
class _ComputerSetupCard extends StatelessWidget {
  const _ComputerSetupCard({required this.busy, required this.scan});
  final bool busy;
  final VoidCallback scan;

  @override
  Widget build(BuildContext context) => SettingsCard(
    title: '在电脑版灵伙伴中',
    rows: [
      const SettingsInfoRowStacked(
        label: '打开「设置」里的「配对手机」',
        value: '手机扫码后，核对两边显示的六位数字。',
      ),
      AppButton(
        key: const ValueKey<String>('settings.partnerLink.scan'),
        label: '扫描电脑上的配对码',
        icon: AppIcons.scan,
        width: AppButtonWidth.fill,
        onPressed: busy ? null : scan,
        loading: busy,
      ),
    ],
    footnote: '同网连接无需服务器。电脑已配置外出连接时，手机会自动取得设置。',
  );
}
