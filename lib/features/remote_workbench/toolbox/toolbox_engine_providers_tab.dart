/// 电脑工具箱：引擎分区框架、模型供应商与凭据管理及凭据编辑弹层。
part of '../remote_toolbox_page.dart';

extension _RemoteToolboxEngineProvidersTab on _RemoteToolboxPageState {
  Future<void> _loadEngine() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    _updateState(() {
      _loadingEngine = true;
      _error = null;
    });
    try {
      final List<({String id, String name})> providers = await gw
          .listProviders()
          .catchError((Object _) => const <({String id, String name})>[]);
      final List<ConfigurableProvider> configurable = await gw
          .listConfigurableProviders()
          .catchError((Object _) => const <ConfigurableProvider>[]);
      final Map<String, CredentialStatus> creds = await gw
          .describeCredentials(const <String>[
            'DEEPSEEK_API_KEY',
            'OPENAI_API_KEY',
            'ANTHROPIC_API_KEY',
          ])
          .catchError((Object _) => const <String, CredentialStatus>{});
      final RemotePermissionCatalog? perms = await gw
          .permissionPresets()
          .then<RemotePermissionCatalog?>((RemotePermissionCatalog v) => v)
          .catchError((Object _) => null);
      final SettingsDescription? desc = await gw
          .describeSettings()
          .then<SettingsDescription?>((SettingsDescription v) => v)
          .catchError((Object _) => null);
      if (!mounted) return;
      _updateState(() {
        _providers = providers;
        _configurableProviders = configurable;
        _credentials = creds;
        _permissionCatalog = perms;
        _settings = desc;
        _loadingEngine = false;
      });
    } on Object {
      if (!mounted) return;
      _updateState(() {
        _loadingEngine = false;
        _error = '读取电脑引擎与模型配置失败';
      });
    }
  }

  Future<void> _editCredentialSheet(String ref) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    await AppBottomSheet.show<void>(
      context,
      title: '设置密钥 $ref',
      subtitle: '仅写入电脑端本地凭据文件，不回显明文',
      child: _CredentialEditorSheetBody(
        onSave: (String value) {
          Navigator.of(context).pop();
          unawaited(_saveCredential(gw, ref, value));
        },
        onClear: () {
          Navigator.of(context).pop();
          unawaited(_clearCredential(gw, ref));
        },
      ),
    );
  }

  Future<void> _saveCredential(
    RemoteWorkbenchGateway gw,
    String ref,
    String value,
  ) async {
    try {
      await gw.setProviderKey(value, ref: ref);
      if (!mounted) return;
      AppToast.show(context, message: '已更新电脑端密钥', type: ToastType.success);
      unawaited(_loadEngine());
    } on Object {
      if (mounted) {
        AppToast.show(
          context,
          message: '保存密钥失败，可能由电脑启动环境变量锁定',
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _mutateSetting(
    String ns,
    List<String> path,
    Object? value,
    int revision,
  ) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    try {
      await gw.mutateSettings(ns, <SettingsOp>[
        SettingsOp.set(path, value),
      ], expectedRevision: revision);
      if (!mounted) return;
      AppToast.show(context, message: '已保存引擎参数', type: ToastType.success);
      unawaited(_loadEngine());
    } on Object {
      if (mounted) {
        AppToast.show(context, message: '保存引擎参数失败', type: ToastType.error);
      }
    }
  }

  Future<void> _clearCredential(RemoteWorkbenchGateway gw, String ref) async {
    try {
      await gw.clearProviderKey(ref: ref);
      if (!mounted) return;
      AppToast.show(context, message: '已清除密钥');
      unawaited(_loadEngine());
    } on Object {
      if (mounted) {
        AppToast.show(context, message: '清除密钥失败', type: ToastType.error);
      }
    }
  }

  Widget _buildEngineTab(PartnerTokenColors tokens) {
    if (_loadingEngine && _providers.isEmpty && _settings == null) {
      return const AppLoadingState(message: '正在读取引擎设置');
    }
    return Column(
      children: <Widget>[
        AppSegmentedControl<RemoteToolboxEngineSubpage>(
          segments: const <SegmentItem<RemoteToolboxEngineSubpage>>[
            SegmentItem<RemoteToolboxEngineSubpage>(
              value: RemoteToolboxEngineSubpage.providers,
              label: '供应商与凭据',
            ),
            SegmentItem<RemoteToolboxEngineSubpage>(
              value: RemoteToolboxEngineSubpage.permissions,
              label: '权限档位',
            ),
            SegmentItem<RemoteToolboxEngineSubpage>(
              value: RemoteToolboxEngineSubpage.settings,
              label: '引擎参数',
            ),
            SegmentItem<RemoteToolboxEngineSubpage>(
              value: RemoteToolboxEngineSubpage.capabilities,
              label: '能力与端点',
            ),
          ],
          selected: <RemoteToolboxEngineSubpage>{_engineSubpage},
          onSelectionChanged: (Set<RemoteToolboxEngineSubpage> next) {
            if (next.isNotEmpty) {
              _updateState(() => _engineSubpage = next.first);
            }
          },
          placement: SegmentedPlacement.subToolbar,
        ),
        Expanded(
          child: switch (_engineSubpage) {
            RemoteToolboxEngineSubpage.providers => _buildEngineProvidersPage(
              tokens,
            ),
            RemoteToolboxEngineSubpage.permissions =>
              _buildEnginePermissionsPage(tokens),
            RemoteToolboxEngineSubpage.settings => _buildEngineSettingsPage(
              tokens,
            ),
            RemoteToolboxEngineSubpage.capabilities =>
              _buildEngineCapabilitiesPage(tokens),
          },
        ),
      ],
    );
  }

  Widget _buildEngineProvidersPage(PartnerTokenColors tokens) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        RemotePaperItem(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '模型供应商与凭据',
                style: TextStyle(
                  fontSize: PartnerTypography.titleMedium,
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              if (_providers.isEmpty && _configurableProviders.isEmpty)
                const AppEmptyState(
                  size: EmptyStateSize.section,
                  icon: AppIcons.remoteHost,
                  title: '暂无已注册的模型供应商',
                )
              else
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: <Widget>[
                    for (final ({String id, String name}) p in _providers)
                      AppPill(label: p.name.isNotEmpty ? p.name : p.id),
                  ],
                ),
              if (_credentials.isNotEmpty) ...<Widget>[
                const SizedBox(height: AppSpacing.md),
                for (final entry in _credentials.entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(
                                entry.key,
                                style: TextStyle(
                                  fontSize: PartnerTypography.bodySmall,
                                  fontWeight: FontWeight.w500,
                                  color: tokens.textPrimary,
                                ),
                              ),
                              Text(
                                entry.value.configured ? '已配置' : '未配置',
                                style: TextStyle(
                                  fontSize: PartnerTypography.caption,
                                  color: tokens.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        AppButton(
                          label: '配置',
                          variant: AppButtonVariant.text,
                          size: AppButtonSize.small,
                          onPressed: entry.value.writable
                              ? () => unawaited(_editCredentialSheet(entry.key))
                              : null,
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        if (_permissionCatalog != null)
          RemotePaperItem(divided: true, child: _permissionSummary(tokens)),
        if (_settings != null)
          RemotePaperItem(
            divided: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '引擎参数概览',
                  style: TextStyle(
                    fontSize: PartnerTypography.titleMedium,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '共 ${_settings!.namespaces.length} 个配置命名空间（${_settings!.writable ? '可写入' : '只读配置'}）',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                for (final SettingsNamespaceView view
                    in _settings!.namespaces.values.take(12))
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            view.ns,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodySmall,
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                        Text(
                          '${view.value.length} 项',
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _CredentialEditorSheetBody extends StatefulWidget {
  const _CredentialEditorSheetBody({
    required this.onSave,
    required this.onClear,
  });

  final void Function(String value) onSave;
  final VoidCallback onClear;

  @override
  State<_CredentialEditorSheetBody> createState() =>
      _CredentialEditorSheetBodyState();
}

class _CredentialEditorSheetBodyState
    extends State<_CredentialEditorSheetBody> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          controller: _ctrl,
          label: '新的 API Key',
          hint: '输入密钥后点保存',
          obscureText: true,
        ),
        const SizedBox(height: AppSpacing.md),
        RemoteTextSubmit(
          controller: _ctrl,
          label: '保存到电脑',
          onSubmit: widget.onSave,
        ),
        const SizedBox(height: AppSpacing.xs),
        AppButton(
          label: '清除已存密钥',
          variant: AppButtonVariant.neutralText,
          size: AppButtonSize.small,
          corner: AppButtonCorner.dialog,
          onPressed: widget.onClear,
        ),
      ],
    );
  }
}
