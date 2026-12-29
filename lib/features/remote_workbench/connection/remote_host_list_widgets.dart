/// 连接页链路状态卡、主机列表区块、主机连接操作与单行主机组件。
part of '../remote_connection_page.dart';

extension _RemoteConnectionHostList on _RemoteConnectionPageState {
  /// 自动连接可能没有本机时间记录，只有当前已确认的电脑能显示已连接。
  String _lastConnectedLabel(String hostId) {
    final int? stamp = _lastConnectedAt[hostId];
    if (stamp == null) {
      final link = _currentConnectionLink;
      return link != null && link.live && link.hostId == hostId
          ? '当前已连接'
          : '暂无连接记录';
    }
    final DateTime at = DateTime.fromMillisecondsSinceEpoch(stamp);
    final DateTime now = DateTime.now();
    final int days = DateTime(
      now.year,
      now.month,
      now.day,
    ).difference(DateTime(at.year, at.month, at.day)).inDays;
    if (days <= 0) return '最近连接 今天 ${_clock(at)}';
    if (days == 1) return '最近连接 昨天';
    return '最近连接 ${at.month}月${at.day}日';
  }

  /// 链路标签只对当前已连接的那台电脑显示真实路径，其余一律「未测量」。
  String _hostLinkLabel(RelayHost host) {
    final link = _currentConnectionLink;
    final String rawPath = link != null && host.id == link.hostId
        ? link.currentPath
        : '';
    final String badge = formatRemotePathBadge(rawPath);
    final String description = formatRemotePathDescription(rawPath);
    if (badge == description) return '链路 $badge';
    return '链路 $badge，$description';
  }

  Future<void> _persistDefaultHost(String hostId) async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null || _serverUrl.isEmpty) return;
    try {
      await writeRemoteHostSettings(
        prefs,
        serverUrl: _serverUrl,
        hostId: hostId.isEmpty ? null : hostId,
        deviceName: _deviceName,
      );
    } on Object {
      // 写失败不挡当前界面：下一次连接成功会再写一遍。
    }
  }

  Future<void> _setDefaultHost(RelayHost host) async {
    final bool wasDefault = host.id == _defaultHostId;
    final String nextId = wasDefault ? '' : host.id;
    _updateState(() => _defaultHostId = nextId);
    await _persistDefaultHost(nextId);
    if (!mounted) return;
    AppToast.show(context, message: wasDefault ? '已取消默认电脑' : '已设为默认电脑');
  }

  Future<void> _deleteHost(RelayHost host) async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '删除这台电脑？',
      content: '删除后它从列表里移除，电脑上的会话与文件不会受影响，随时可以重新配对。',
      confirmLabel: '删除',
    );
    if (confirmed != true) return;
    try {
      await backend.forgetHost(host);
    } on Object {
      if (!mounted) return;
      AppToast.show(context, message: '没删掉，稍后再试', type: ToastType.error);
      return;
    }
    await _loadAll(preserveMessage: false);
    if (!mounted) return;
    AppToast.show(context, message: '已删除');
  }

  Future<void> _connectHost(RelayHost host) async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null || _busy) return;

    if (host.trust == RelayTrust.unpinned ||
        host.trust == RelayTrust.keyChanged) {
      final bool? approved = await AppCenterDialog.showWithTitle<bool>(
        context,
        title: host.trust == RelayTrust.keyChanged ? '电脑身份密钥已变更' : '首次连接身份确认',
        subtitle: host.name,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              host.trust == RelayTrust.keyChanged
                  ? '这台电脑的身份指纹与上次记录不同。请确认是否是本人重装或更换了电脑端。'
                  : '首次连接这台电脑前，请核对它的身份指纹：',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: context.tokenColors.textSecondary,
              ),
            ),
            if (host.fingerprint != null) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Text(
                host.fingerprint!,
                style: TextStyle(
                  fontFamily: PartnerTypography.fontFamilyMono,
                  fontFamilyFallback: PartnerTypography.fontFamilyFallbackMono,
                  fontSize: PartnerTypography.caption,
                  color: context.tokenColors.textPrimary,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            AppDialogActions(
              confirmLabel: '信任并连接',
              onConfirm: () => Navigator.of(context).pop(true),
              onCancel: () => Navigator.of(context).pop(false),
            ),
          ],
        ),
      );
      if (approved != true) return;
      if (host.trust == RelayTrust.keyChanged) {
        await backend.forgetHost(host);
      } else {
        backend.approveHost(host);
      }
    }

    _updateState(() {
      _busy = true;
      _statusMessage = '正在连接「${host.name}」…';
    });
    try {
      await backend.connectHost(host);
      final SharedPreferences? prefs = _prefs;
      if (prefs != null && _serverUrl.isNotEmpty) {
        await writeRemoteHostSettings(
          prefs,
          serverUrl: _serverUrl,
          hostId: host.id,
          deviceName: _deviceName,
        );
      }
      final DateTime connectedAt = DateTime.now();
      await _HostConnectionLog.record(_prefs, host.id, connectedAt);
      if (!mounted) return;
      _updateState(() {
        _defaultHostId = host.id;
        _busy = false;
        _statusMessage = '已连接到「${host.name}」';
        _lastFailure = null;
        _lastConnectedAt = <String, int>{
          ..._lastConnectedAt,
          host.id: connectedAt.millisecondsSinceEpoch,
        };
        _syncPortSnapshot();
      });
      unawaited(_refreshSessionCount());
    } on RelayLinkError catch (e) {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '连接没成功，电脑可能没开机，或者网络不通';
        });
        _markLinkFailure(host, e);
      }
    } on HostLinkError catch (e) {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '连接没成功，电脑可能没开机，或者网络不通';
        });
        _markLinkFailure(host, e);
      }
    } on Object catch (e) {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '连接没成功，电脑可能没开机，或者网络不通';
        });
        _markLinkFailure(host, e);
      }
    }
  }

  Widget _buildLinkStatusCard(PartnerTokenColors tokens) {
    final link = _currentConnectionLink;
    final String ownerLabel = _confirmedHostLabel(link);
    final bool connected = ownerLabel.isNotEmpty;
    final String path = link?.currentPath ?? '';
    return RemotePaperItem(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: AppSpacing.sm,
                height: AppSpacing.sm,
                decoration: BoxDecoration(
                  color: connected ? tokens.primary : tokens.textTertiary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  connected ? '已连接：$ownerLabel' : '当前未连接电脑',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyLarge,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Focus(
                skipTraversal: true,
                child: Builder(
                  builder: (pathContext) => AppPill(
                    key: AutomationKeys.remotePathLabel,
                    label: formatRemotePathBadge(path),
                    icon: AppIcons.activity,
                    tone: path.isEmpty
                        ? AppPillTone.filterIdle
                        : AppPillTone.primary,
                    onTap: () {
                      final slot = Focus.of(pathContext);
                      final primary = FocusManager.instance.primaryFocus;
                      final target =
                          primary != null && primary.ancestors.contains(slot)
                          ? primary
                          : slot;
                      target.requestFocus();
                      _openNetworkDetails(
                        restoreFocus: () {
                          if (target.context?.mounted == true &&
                              target.canRequestFocus) {
                            target.requestFocus();
                          }
                        },
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '传输方式：${formatRemotePathDescription(path)}，点右侧标签可看连接详情',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textSecondary,
            ),
          ),
          if (widget.onOpenWorkbench != null) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            AppButton(
              label: '进入电脑对话工作台',
              icon: AppIcons.workspaceTerminal,
              variant: AppButtonVariant.primary,
              width: AppButtonWidth.fill,
              onPressed: widget.onOpenWorkbench,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHostsCard(PartnerTokenColors tokens) {
    final List<RelayHost> onlineHosts = <RelayHost>[
      for (final RelayHost host in _hosts)
        if (host.online) host,
    ];
    final List<RelayHost> offlineHosts = <RelayHost>[
      for (final RelayHost host in _hosts)
        if (!host.online) host,
    ];
    return RemotePaperItem(
      divided: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                '我的电脑（${_hosts.length}）',
                style: TextStyle(
                  fontSize: PartnerTypography.bodyLarge,
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const Spacer(),
              AppButton(
                label: '刷新',
                icon: AppIcons.refresh,
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: _loading ? null : () => unawaited(_loadAll()),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_loading)
            Text(
              '正在读取电脑列表…',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            )
          else if (_hosts.isEmpty)
            Text(
              _user == null ? '登录后会显示账号下已绑定的电脑。' : '账号下还没有可用电脑，请先在电脑端登录或扫码配对。',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            )
          else ...<Widget>[
            if (onlineHosts.isNotEmpty) ...<Widget>[
              _buildHostGroupHeader('在线', onlineHosts.length, tokens),
              _buildHostRows(onlineHosts),
            ],
            if (onlineHosts.isNotEmpty && offlineHosts.isNotEmpty)
              const SizedBox(height: AppSpacing.md),
            if (offlineHosts.isNotEmpty) ...<Widget>[
              _buildHostGroupHeader('离线', offlineHosts.length, tokens),
              _buildHostRows(offlineHosts),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildHostGroupHeader(
    String label,
    int count,
    PartnerTokenColors tokens,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              fontWeight: FontWeight.w600,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Text(
            '$count 台',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHostRows(List<RelayHost> hosts) {
    return Column(
      children: <Widget>[
        for (int i = 0; i < hosts.length; i++) ...<Widget>[
          if (i > 0) const RemoteDivider(height: AppSpacing.md),
          _HostRow(
            host: hosts[i],
            isDefault: hosts[i].id == _defaultHostId,
            busy: _busy,
            lastConnectedLabel: _lastConnectedLabel(hosts[i].id),
            linkLabel: _hostLinkLabel(hosts[i]),
            onConnect: () => unawaited(_connectHost(hosts[i])),
            onToggleDefault: () => unawaited(_setDefaultHost(hosts[i])),
            onDelete: () => unawaited(_deleteHost(hosts[i])),
          ),
        ],
      ],
    );
  }
}

class _HostRow extends StatelessWidget {
  const _HostRow({
    required this.host,
    required this.isDefault,
    required this.busy,
    required this.lastConnectedLabel,
    required this.linkLabel,
    required this.onConnect,
    required this.onToggleDefault,
    required this.onDelete,
  });

  final RelayHost host;
  final bool isDefault;
  final bool busy;
  final String lastConnectedLabel;
  final String linkLabel;
  final VoidCallback onConnect;
  final VoidCallback onToggleDefault;
  final VoidCallback onDelete;

  String _trustLabel(RelayTrust trust) => switch (trust) {
    RelayTrust.pinned => '已信任',
    RelayTrust.unpinned => '待确认指纹',
    RelayTrust.keyChanged => '密钥已变',
    RelayTrust.unknown => '未知状态',
  };

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String meta = <String>[
      host.online ? '在线' : '离线',
      if (host.platform != null && host.platform!.isNotEmpty) host.platform!,
      _trustLabel(host.trust),
      if (isDefault) '默认',
    ].join(' · ');
    final hintStyle = context.textTheme.bodySmall?.copyWith(
      color: tokens.textSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              AppIcons.monitor,
              size: AppIconSize.md,
              color: host.online ? tokens.textSecondary : tokens.textTertiary,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                host.name,
                style: context.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            AppButton(
              label: isDefault ? '重连' : '切换连接',
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              onPressed: (busy || !host.online) ? null : onConnect,
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsetsDirectional.only(
            start: AppIconSize.md + AppSpacing.sm,
          ),
          child: Text(
            meta,
            style: host.trust == RelayTrust.keyChanged
                ? hintStyle?.copyWith(color: context.colorScheme.error)
                : hintStyle,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: AppIconSize.md + AppSpacing.sm,
                    ),
                    child: Text(lastConnectedLabel, style: hintStyle),
                  ),
                  const SizedBox(height: AppSpacing.half),
                  Row(
                    children: [
                      Icon(
                        AppIcons.activity,
                        size: AppIconSize.md,
                        color: tokens.textTertiary,
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(child: Text(linkLabel, style: hintStyle)),
                    ],
                  ),
                ],
              ),
            ),
            RemoteIconAction(
              label: isDefault ? '取消默认电脑' : '设为默认电脑',
              icon: isDefault ? AppIcons.starOff : AppIcons.star,
              onPressed: busy ? null : onToggleDefault,
            ),
            RemoteIconAction(
              label: '删除这台电脑',
              icon: AppIcons.delete,
              onPressed: busy ? null : onDelete,
            ),
          ],
        ),
      ],
    );
  }
}
