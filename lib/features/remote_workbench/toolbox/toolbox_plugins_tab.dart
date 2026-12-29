/// 电脑工具箱：插件套件与单个插件启停管理标签。
part of '../remote_toolbox_page.dart';

extension _RemoteToolboxPluginsTab on _RemoteToolboxPageState {
  Future<void> _loadPlugins() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    _updateState(() {
      _loadingPlugins = true;
      _error = null;
    });
    try {
      final List<PluginBundle> bundles = await gw.listBundles().catchError(
        (Object _) => const <PluginBundle>[],
      );
      final List<PluginEntry> plugins = await gw.listPlugins().catchError(
        (Object _) => const <PluginEntry>[],
      );
      final PluginInventory inventory = await gw.pluginInventory().catchError(
        (Object _) => const PluginInventory(entries: <PluginInventoryEntry>[]),
      );
      if (!mounted) return;
      _updateState(() {
        _bundles = bundles;
        _plugins = plugins;
        _pluginManagementAvailable = inventory.managementAvailable;
        _loadingPlugins = false;
      });
    } on Object {
      if (!mounted) return;
      _updateState(() {
        _loadingPlugins = false;
        _error = '读取电脑插件状态失败';
      });
    }
  }

  Future<void> _toggleBundle(PluginBundle bundle, bool enabled) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || _busyPluginId != null) return;
    _updateState(() => _busyPluginId = 'bundle:${bundle.name}');
    try {
      final PluginOperationResult res = await gw.setBundleEnabled(
        bundle.name,
        enabled,
      );
      if (!mounted) return;
      _updateState(() => _busyPluginId = null);
      AppToast.show(
        context,
        message: res.needsRestart ? '已保存变更，重启电脑端后生效' : '已更新插件包状态',
        type: ToastType.success,
      );
      unawaited(_loadPlugins());
    } on Object {
      if (!mounted) return;
      _updateState(() => _busyPluginId = null);
      AppToast.show(context, message: '切换插件包状态失败', type: ToastType.error);
    }
  }

  Future<void> _togglePlugin(PluginEntry entry, bool enabled) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || _busyPluginId != null) return;
    _updateState(() => _busyPluginId = 'entry:${entry.entryId}');
    try {
      final PluginOperationResult res = await gw.setPluginEnabled(
        entry.entryId,
        enabled,
      );
      if (!mounted) return;
      _updateState(() => _busyPluginId = null);
      AppToast.show(
        context,
        message: res.needsRestart ? '已保存变更，重启电脑端后生效' : '已更新插件状态',
        type: ToastType.success,
      );
      unawaited(_loadPlugins());
    } on Object {
      if (!mounted) return;
      _updateState(() => _busyPluginId = null);
      AppToast.show(context, message: '切换插件状态失败', type: ToastType.error);
    }
  }

  /// 套件来源与版本一行：只写电脑端真给到的字段，缺就写「未知」不猜。
  String _bundleOriginLine(PluginBundle bundle) {
    final String source = bundle.source ?? bundle.installTargetSpec ?? '来源未上报';
    final String version =
        bundle.version ?? bundle.installTargetVersion ?? '版本未知';
    return '来源：$source · 版本 $version';
  }

  /// 套件依赖一行：已装载行给出模块名；版本不兼容时把未满足条件逐条写明。
  String? _bundleDependencyLine(PluginBundle bundle) {
    final List<PluginIncompatibility> unmet =
        bundle.error?.incompatible ?? const <PluginIncompatibility>[];
    if (unmet.isNotEmpty) {
      final PluginIncompatibility first = unmet.first;
      final String requires = first.requirements.entries
          .map((MapEntry<String, String> e) => '${e.key} ${e.value}')
          .join('、');
      return requires.isEmpty
          ? '依赖不满足：${first.name} ${first.version}'
          : '依赖不满足：${first.name} ${first.version} 需要 $requires（当前 ${first.runtimeVersion}）';
    }
    final List<String> modules = bundle.rows
        .map((PluginBundleRow row) => row.moduleName)
        .where((String name) => name.isNotEmpty)
        .toList(growable: false);
    if (modules.isEmpty) return null;
    return '包含 ${modules.length} 个模块：${modules.join('、')}';
  }

  Widget _buildPluginsTab(PartnerTokenColors tokens) {
    if (_loadingPlugins && _bundles.isEmpty && _plugins.isEmpty) {
      return const AppLoadingState(message: '正在读取插件');
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        Text(
          _pluginManagementAvailable
              ? '可查看电脑已装插件并切换启停；安装新插件请在电脑端操作。'
              : '展示电脑已装插件；如需增删或调整启停请在电脑端管理。',
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        if (_bundles.isNotEmpty) ...<Widget>[
          Text(
            '功能套件',
            style: TextStyle(
              fontSize: PartnerTypography.titleMedium,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          for (final (i, b) in _bundles.indexed)
            RemotePaperItem(
              divided: i > 0,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          b.title('zh'),
                          style: TextStyle(
                            fontSize: PartnerTypography.bodyMedium,
                            fontWeight: FontWeight.w600,
                            color: tokens.textPrimary,
                          ),
                        ),
                        if (b.summary('zh') != null)
                          Text(
                            b.summary('zh')!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: PartnerTypography.caption,
                              color: tokens.textSecondary,
                            ),
                          ),
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          _bundleOriginLine(b),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textSecondary,
                          ),
                        ),
                        if (_bundleDependencyLine(b) != null)
                          Text(
                            _bundleDependencyLine(b)!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: PartnerTypography.caption,
                              color: tokens.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  AppToggle(
                    value: b.enabled,
                    label: b.title('zh'),
                    onChanged:
                        (!_pluginManagementAvailable ||
                            b.readOnlyReason != null ||
                            _busyPluginId == 'bundle:${b.name}')
                        ? null
                        : (bool v) => unawaited(_toggleBundle(b, v)),
                  ),
                ],
              ),
            ),
          const SizedBox(height: AppSpacing.md),
        ],
        if (_plugins.isNotEmpty) ...<Widget>[
          Text(
            '已装载插件',
            style: TextStyle(
              fontSize: PartnerTypography.titleMedium,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          for (final (i, p) in _plugins.indexed)
            RemotePaperItem(
              divided: i > 0,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          p.meta?.title?.resolve('zh') ?? p.moduleName,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: PartnerTypography.bodyMedium,
                            fontWeight: FontWeight.w600,
                            color: tokens.textPrimary,
                          ),
                        ),
                        Text(
                          p.entryId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  AppToggle(
                    value: p.enabled,
                    label: p.entryId,
                    onChanged:
                        (!_pluginManagementAvailable ||
                            p.readOnlyReason != null ||
                            _busyPluginId == 'entry:${p.entryId}')
                        ? null
                        : (bool v) => unawaited(_togglePlugin(p, v)),
                  ),
                ],
              ),
            ),
        ],
        if (_bundles.isEmpty && _plugins.isEmpty)
          AppEmptyState(
            size: EmptyStateSize.section,
            icon: _error == null ? AppIcons.plug : AppIcons.error,
            title: _error ?? '暂无可展示的插件条目',
          ),
      ],
    );
  }
}
