part of 'desktop_partner_link_sheet.dart';

class _NearbyActions extends StatelessWidget {
  const _NearbyActions({required this.onChange, required this.onCancel});
  final VoidCallback onChange;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) => Wrap(
    alignment: WrapAlignment.end,
    spacing: AppSpacing.sm,
    children: [
      AppButton(
        key: const ValueKey('desktop.partnerLink.stop'),
        label: '取消本次配对',
        variant: AppButtonVariant.neutralText,
        onPressed: onCancel,
      ),
      AppButton(
        label: '配对选项',
        variant: AppButtonVariant.neutral,
        onPressed: onChange,
      ),
    ],
  );
}

/// 在手机无法扫码时才展开完整配对串。复制结果只留在这次邀请中。
class _PairInvitation extends StatefulWidget {
  const _PairInvitation({
    required this.code,
    required this.scopes,
    required this.nearby,
    required this.hasTravel,
    this.network,
  });
  final bool nearby;
  final bool hasTravel;
  final String? network;

  final Set<PartnerLinkScope> scopes;

  final String code;

  @override
  State<_PairInvitation> createState() => _PairInvitationState();
}

class _PairInvitationState extends State<_PairInvitation> {
  bool _expanded = false;
  bool? _copied;

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.code));
      if (mounted) setState(() => _copied = true);
    } on Object {
      if (!mounted) return;
      setState(() {
        _copied = false;
        _expanded = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final qr = Center(
      child: PartnerQrCodeView(
        key: const ValueKey<String>('desktop.partnerLink.qr'),
        data: widget.code,
      ),
    );
    final guidance = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('用手机灵伙伴扫码', style: context.textTheme.titleMedium),
        const SizedBox(height: AppSpacing.sm),
        const Text('手机和电脑连到同一网络。在手机「设置」中打开「电脑与配对」，扫码后核对两边的六位数字。'),
        if (widget.network case final network?) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            network,
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.textSecondary,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.lg),
        Text(
          '本次授权范围',
          style: context.textTheme.labelMedium?.copyWith(
            color: colors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          widget.scopes.containsAll(PartnerLinkScopes.all)
              ? widget.nearby && !widget.hasTravel
                    ? '仅限本人设备。两端都能查看和修改对话、工作、文件和设置。当前仅能在同一网络连接。外出使用请在「配对选项」登录自建服务。'
                    : '仅限本人设备。两端都能查看和修改对话、工作、文件和设置。手机会在配对时接收外出连接设置。'
              : PartnerLinkService.scopeSummary(widget.scopes),
        ),
        const PartnerConnectionGuide(),
        if (widget.nearby && widget.scopes.length == 1)
          Text(
            '需要在手机上和伙伴聊天？在配对选项里添加对话权限。',
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.textSecondary,
            ),
          ),
      ],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, bounds) => bounds.maxWidth >= 480
              ? Row(
                  children: [
                    qr,
                    const SizedBox(width: AppSpacing.xl),
                    Expanded(child: guidance),
                  ],
                )
              : Column(
                  children: [
                    qr,
                    const SizedBox(height: AppSpacing.md),
                    guidance,
                  ],
                ),
        ),
        const SizedBox(height: AppSpacing.md),
        Wrap(
          alignment: WrapAlignment.start,
          spacing: AppSpacing.xs,
          children: [
            AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              icon: _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
              label: _expanded ? '收起配对串' : '查看配对串',
              onPressed: () => setState(() => _expanded = !_expanded),
            ),
            AppButton(
              key: const ValueKey<String>('desktop.partnerLink.copyCode'),
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              icon: AppIcons.copy,
              label: '复制配对串',
              onPressed: _copy,
            ),
          ],
        ),
        if (_copied case final copied?) ...[
          const SizedBox(height: AppSpacing.sm),
          DesktopPreferenceNotice(
            copied ? '配对串已复制，可在手机上粘贴。' : '无法复制，请手动选择配对串。',
            error: !copied,
          ),
        ],
        if (_expanded) ...[
          const SizedBox(height: AppSpacing.sm),
          SelectableText(
            widget.code,
            key: const ValueKey<String>('desktop.partnerLink.code'),
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.textSecondary,
              fontFamily: PartnerTypography.fontFamilyMono,
            ),
          ),
        ],
      ],
    );
  }
}

extension _LinkedDevice on _DesktopPairingDialogState {
  Widget _linkedPhone(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      PartnerActionRow(
        icon: AppIcons.smartphone,
        title: '这台电脑已保存手机配对。',
        subtitle: _workExcluded
            ? '未授权「工作与交付」。如需使用，请在两端撤销旧配对后重新扫码并选择该项。'
            : _workAvailable
            ? _hasTravel
                  ? '电脑已配置外出服务。可在手机「电脑与配对」中测试连接。'
                  : '电脑正在等待手机连接。请在同一网络下用手机打开工作区，确认能否连通。'
            : '电脑未能恢复工作连接。请检查局域网后重试。若工作地址已变或未保存，请在两端撤销旧配对后重新扫码。',
      ),
      if (_nearby && !_hasTravel && widget.allowAccountChanges)
        PartnerActionRow(
          icon: AppIcons.remoteHost,
          title: '配置外出连接',
          subtitle: '登录自建服务后，手机在同网下点「仅同网可用」即可取得设置。',
          onTap: _revoking ? null : _switchAccount,
        ),
      const PartnerConnectionGuide(),
      if (_shownScopes.isNotEmpty)
        PartnerSection(
          title: '已授权给手机',
          child: Text(PartnerLinkService.scopeSummary(_shownScopes)),
        ),
      if (!_workAvailable && !_workExcluded)
        AppButton(
          key: const ValueKey('desktop.partnerLink.retryWork'),
          variant: AppButtonVariant.neutralText,
          label: '重试工作连接',
          onPressed: _revoking ? null : _refreshStatus,
        ),
      if (_workAvailable && widget.connection is DesktopNotesConnection)
        DesktopShareReceipt(
          request: (widget.connection as DesktopNotesConnection).request,
        ),
      if (_linkedFingerprint case final fingerprint?)
        PartnerSection(
          title: '手机标识',
          child: SelectableText(
            fingerprint,
            key: const ValueKey<String>('desktop.partnerLink.fingerprint'),
            style: PartnerTypography.monoNum(
              context.tokenColors.textPrimary,
              size: PartnerTypography.bodyMedium,
            ),
          ),
        ),
      const SizedBox(height: AppSpacing.lg),
      const DesktopPreferenceNotice('如要更换手机，请先撤销当前连接。'),
      if (_error case final error?) ...[
        const SizedBox(height: AppSpacing.sm),
        DesktopPreferenceNotice(error, error: true),
      ],
    ],
  );
}
