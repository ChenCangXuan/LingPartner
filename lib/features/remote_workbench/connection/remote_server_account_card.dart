/// 连接页服务器地址配置、账号登录与登出卡片。
part of '../remote_connection_page.dart';

extension _RemoteConnectionServerAccount on _RemoteConnectionPageState {
  Future<void> _editServer() async {
    if (_busy) return;
    final TextEditingController ctrl = TextEditingController(
      text: _serverUrl.isEmpty ? kDefaultRelayServer : _serverUrl,
    );
    final String? raw = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '服务器地址',
      subtitle: '填写与电脑端相同的服务器地址。留空保存可断开连接。',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppInput(
            label: '服务器地址',
            hint: kDefaultRelayServer.isEmpty
                ? 'https://relay.example.invalid'
                : kDefaultRelayServer,
            controller: ctrl,
            autofocus: true,
            onSubmitted: (String v) => Navigator.of(context).pop(v.trim()),
          ),
          const SizedBox(height: AppSpacing.sm),
          if (kDefaultRelayServer.isNotEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                label: '恢复默认服务器',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                corner: AppButtonCorner.dialog,
                onPressed: () => ctrl.text = kDefaultRelayServer,
              ),
            ),
          const SizedBox(height: AppSpacing.md),
          AppDialogActions(
            confirmLabel: '保存',
            onConfirm: () => Navigator.of(context).pop(ctrl.text.trim()),
            onCancel: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (raw == null || !mounted || _busy) return;

    final String origin;
    try {
      origin = raw.isEmpty ? '' : RemoteRelayBackend.normalizeServer(raw);
    } on RelayLinkError catch (e) {
      if (mounted) _updateState(() => _statusMessage = e.message);
      return;
    }

    final SharedPreferences? prefs = _prefs;
    if (prefs == null) {
      if (mounted) _updateState(() => _statusMessage = '本地存储尚未就绪，请稍后再试');
      return;
    }
    _updateState(() {
      _loadRevision++;
      _busy = true;
      _backend = null;
      _user = null;
      _hosts = const [];
      _lastFailure = null;
      _statusMessage = '正在切换服务器';
    });
    try {
      await writeRemoteHostSettings(
        prefs,
        serverUrl: origin,
        hostId: origin != _serverUrl || _defaultHostId.isEmpty
            ? null
            : _defaultHostId,
        deviceName: _deviceName,
      );
      await rebuildRemoteSessionPort();
      if (!mounted) return;
      _updateState(
        () => _statusMessage = origin.isEmpty ? '已断开服务器' : '已更新服务器地址',
      );
    } on Object {
      if (mounted) _updateState(() => _statusMessage = '未能完成切换，请检查服务器设置');
    } finally {
      if (mounted) {
        _updateState(() => _busy = false);
        await _loadAll(preserveMessage: true);
      }
    }
  }

  Future<void> _loginWithPassword() async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) {
      _updateState(() => _statusMessage = '请先配置服务器地址');
      return;
    }
    final TextEditingController emailCtrl = TextEditingController();
    final TextEditingController passCtrl = TextEditingController();
    final List<String>? creds =
        await AppCenterDialog.showWithTitle<List<String>>(
          context,
          title: '账号密码登录',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              AppInput(
                label: '邮箱',
                controller: emailCtrl,
                keyboardType: TextInputType.emailAddress,
                autofocus: true,
              ),
              const SizedBox(height: AppSpacing.sm),
              AppInput(
                label: '密码',
                controller: passCtrl,
                obscureText: true,
                onSubmitted: (_) =>
                    Navigator.of(context)
                        .pop(<String>[emailCtrl.text.trim(), passCtrl.text]),
              ),
              const SizedBox(height: AppSpacing.lg),
              AppDialogActions(
                confirmLabel: '登录',
                onConfirm: () =>
                    Navigator.of(context)
                        .pop(<String>[emailCtrl.text.trim(), passCtrl.text]),
                onCancel: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        );
    emailCtrl.dispose();
    passCtrl.dispose();
    if (!mounted ||
        !identical(_backend, backend) ||
        creds == null ||
        creds[0].isEmpty ||
        creds[1].isEmpty) {
      return;
    }

    _updateState(() {
      _busy = true;
      _statusMessage = '正在登录…';
    });
    try {
      final RelayUser user = await backend.loginWithPassword(
        creds[0],
        creds[1],
      );
      if (backend is _LiveConnectionBackend) await rebuildRemoteSessionPort();
      if (!mounted || !identical(_backend, backend)) return;
      _updateState(() {
        _user = user;
        _busy = false;
        _statusMessage = '登录成功';
      });
      await _loadAll(preserveMessage: true);
    } on RelayLinkError catch (e) {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = e.message;
        });
      }
    } on Object {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '登录失败，请稍后再试';
        });
      }
    }
  }

  Future<void> _loginWithBrowser() async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) {
      _updateState(() => _statusMessage = '请先配置服务器地址');
      return;
    }
    _updateState(() {
      _busy = true;
      _statusMessage = '正在打开登录页…';
    });
    try {
      final RelayLoginSession session = await backend.login();
      final bool opened = await launchUrl(
        session.loginUrl,
        mode: LaunchMode.inAppBrowserView,
      );
      if (!opened) {
        session.cancel();
        if (mounted) {
          _updateState(() {
            _busy = false;
            _statusMessage = '无法打开系统浏览器';
          });
        }
        return;
      }
      final RelayUser user = await session.completed;
      if (backend is _LiveConnectionBackend) await rebuildRemoteSessionPort();
      if (!mounted || !identical(_backend, backend)) return;
      _updateState(() {
        _user = user;
        _busy = false;
        _statusMessage = '登录成功';
      });
      await _loadAll(preserveMessage: true);
    } on Object {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '浏览器登录未完成';
        });
      }
    }
  }

  Future<void> _logout() async {
    final RemoteConnectionBackend? backend = _backend;
    if (backend == null) return;
    _updateState(() => _busy = true);
    try {
      await backend.logout();
      if (backend is _LiveConnectionBackend) await rebuildRemoteSessionPort();
      if (!mounted || !identical(_backend, backend)) return;
      _updateState(() {
        _user = null;
        _hosts = const <RelayHost>[];
        _busy = false;
        _bindPort();
        _statusMessage = '已退出当前账号';
      });
    } on Object {
      if (mounted) {
        _updateState(() {
          _busy = false;
          _statusMessage = '退出登录失败，请稍后再试';
        });
      }
    }
  }

  Widget _buildServerAccountCard(PartnerTokenColors tokens) {
    return RemotePaperItem(
      divided: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '服务器与账号',
            style: TextStyle(
              fontSize: PartnerTypography.bodyLarge,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '服务器地址',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textSecondary,
                      ),
                    ),
                    Text(
                      _serverUrl.isEmpty ? '未配置' : _serverUrl,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        fontWeight: FontWeight.w500,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              AppButton(
                label: '修改',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: _busy ? null : () => unawaited(_editServer()),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '当前账号',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textSecondary,
                      ),
                    ),
                    Text(
                      _user?.displayName ?? '未登录',
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        fontWeight: FontWeight.w500,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
              if (_user != null)
                AppButton(
                  label: '退出登录',
                  variant: AppButtonVariant.neutral,
                  size: AppButtonSize.small,
                  onPressed: _busy ? null : () => unawaited(_logout()),
                ),
            ],
          ),
          if (_user == null) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Row(
              children: <Widget>[
                Expanded(
                  child: AppButton(
                    label: '密码登录',
                    icon: AppIcons.logIn,
                    variant: AppButtonVariant.primary,
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    onPressed: _busy
                        ? null
                        : () => unawaited(_loginWithPassword()),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: AppButton(
                    label: '浏览器登录',
                    icon: AppIcons.externalLink,
                    variant: AppButtonVariant.secondary,
                    size: AppButtonSize.small,
                    width: AppButtonWidth.fill,
                    onPressed: _busy
                        ? null
                        : () => unawaited(_loginWithBrowser()),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
