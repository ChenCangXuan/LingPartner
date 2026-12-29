part of 'partner_link_sheet.dart';

/// The offer decides which operations are available. The sheet keeps the
/// selection and confirmation state when the presentation changes.
class _PairingCapabilities extends StatelessWidget {
  const _PairingCapabilities({
    required this.offer,
    required this.hostLabel,
    required this.ownerPairing,
    required this.picked,
    required this.change,
  });
  final PartnerLinkOffer offer;
  final String hostLabel;
  final bool ownerPairing;
  final Set<PartnerLinkScope> picked;
  final void Function(PartnerLinkScope scope, bool enabled) change;
  @override
  Widget build(BuildContext context) {
    if (ownerPairing) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Info(label: '电脑', value: hostLabel),
          const SizedBox(height: AppSpacing.md),
          const Text('核对两端数字后，手机和电脑都能查看和修改你的对话、文件、工作和设置。'),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _Info(label: '电脑', value: hostLabel),
        const SizedBox(height: AppSpacing.md),
        Text(
          offer.scopes.contains(PartnerLinkScope.work) &&
                  offer.scopes.length > 1 &&
                  PartnerLinkScopes.workOptions.containsAll(offer.scopes)
              ? '先勾选工作与交付，再按需选择其他功能'
              : '选择手机可用的功能',
        ),
        const SizedBox(height: AppSpacing.sm),
        for (final scope in PartnerLinkScopes.choices(offer.scopes))
          _option(scope),
        const SizedBox(height: AppSpacing.sm),
        if (offer.scopes.contains(PartnerLinkScope.work))
          Text(
            offer.scopes.length == 1
                ? '本次只能查看工作、交办和申请调整。如需其他功能，请在电脑上勾选后重新生成配对码。'
                : '工作与交付包括查看工作、交办和申请调整。其他功能需单独勾选。',
          )
        else
          const Text('只有双方都同意的范围才会生效。'),
      ],
    );
  }

  Widget _option(PartnerLinkScope scope) {
    final offered = offer.scopes;
    final hint = PartnerLinkService.choiceHint(scope, picked);
    return AppCheckRow(
      key: ValueKey<String>('settings.partnerLink.scope.${scope.name}'),
      title: Text(PartnerLinkService.choiceLabel(scope, offered)),
      subtitle: hint == null ? null : Text(hint),
      value: picked.contains(scope),
      onChanged: PartnerLinkScopes.canPick(scope, picked, offered)
          ? (value) => change(scope, value)
          : null,
    );
  }
}
