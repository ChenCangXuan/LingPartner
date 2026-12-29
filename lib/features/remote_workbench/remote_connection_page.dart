/// 统一视觉的多电脑连接与配对中心（V1.6-W4）：
/// - 彻底取代旧 `RemoteScreenPage`（vendor 壳）；
/// - 唯一服务器地址真源：`RemoteHostSettings`；
/// - 按 `supportsPairing()` 实事求是分支渲染：支持扫码配对时提供相机扫码、相册识码与粘贴配对码；
/// - 支持多电脑切换、首次/密钥变更指纹确认、真实传输路径标签与网络详情面板。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../app/runtime/remote_session_bootstrap.dart'
    show rebuildRemoteSessionPort;
import '../../core/config/app_version.dart';
import '../../core/config/keystore_secret_store.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../devtest/automation_keys.dart';
import '../../remote/host_link.dart';
import '../../remote/host_ref.dart';
import '../../remote/relay_backend_adapter.dart';
import '../../remote/remote_diagnostics.dart';
import '../../remote/remote_host_settings.dart';
import '../../remote/remote_host_settings_prefs.dart';
import '../../remote/remote_session_port.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_pill.dart';
import '../../widgets/common/app_tap_target.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/min_touch_target.dart';
import '../../widgets/common/partner_surface.dart';
import 'remote_detail_widgets.dart';
import 'remote_network_details_sheet.dart';
import 'remote_pairing_sheet.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
part 'connection/remote_connection_backend.dart';
part 'connection/remote_host_list_widgets.dart';
part 'connection/remote_pairing_flow.dart';
part 'connection/remote_server_account_card.dart';

/// 多电脑连接与配对管理页。
class RemoteConnectionPage extends StatefulWidget {
  const RemoteConnectionPage({
    super.key,
    this.portProvider,
    this.prefs,
    this.backendFactory,
    this.onOpenWorkbench,
    @visibleForTesting this.debugEmptyState,
    @visibleForTesting this.debugPairingStep,
  });

  final RemoteSessionPort? Function()? portProvider;
  final SharedPreferences? prefs;
  final RemoteConnectionBackend Function(String serverUrl)? backendFactory;
  final VoidCallback? onOpenWorkbench;

  /// 仅用于模拟器视觉取证的四空态快照，release 构建不产生行为差异。
  ///
  /// 取值为 `notConfigured` / `failed` / `addedNotConnected` /
  /// `connectedNoSessions`；不认识的名字按正常判定走。
  /// 真机上这四态各自需要不同的连接现场，靠调试入口才能逐页取证。
  final String? debugEmptyState;

  /// 仅用于模拟器视觉取证的配对向导起始步，取值同 [PairingStep.name]。
  final String? debugPairingStep;

  /// 仅供测试与 UI Atlas 调试态注入后端，生产保持 null。
  @visibleForTesting
  static RemoteConnectionBackend Function(String serverUrl)? backendOverride;

  /// 仅供测试与 UI Atlas 调试态直接进入相机扫码页，跳过系统相册选择器。
  @visibleForTesting
  static bool debugForceCameraPaneOnly = false;

  @override
  State<RemoteConnectionPage> createState() => _RemoteConnectionPageState();
}

class _RemoteConnectionPageState extends State<RemoteConnectionPage> {
  final ImagePicker _imagePicker = ImagePicker();

  RemoteConnectionBackend? _backend;
  _LiveConnectionBackend? _ownedLive;
  StreamSubscription<HostLinkState>? _stateSub;

  int _loadRevision = 0;
  RemoteSessionPort? _subscribedPort;
  String _serverUrl = '';
  String _deviceName = 'DSHPartner';
  String _defaultHostId = '';
  RelayUser? _user;
  List<RelayHost> _hosts = const <RelayHost>[];
  bool _supportsPairing = false;
  bool _loading = true;
  bool _busy = false;
  String? _statusMessage;
  HostLinkState _linkState = HostLinkState.idle;

  /// 最近一次连接或配对失败的原因分类；成功连接后清空。
  _ConnectFailure? _lastFailure;

  /// 已连接电脑下的会话数；null 表示还没读到。
  int? _sessionCount;

  /// 本机记录的「最近连接时间」，只读自 SharedPreferences。
  Map<String, int> _lastConnectedAt = const <String, int>{};

  RelayPairingOffer? _pairingOffer;
  RelayPairingSession? _pairingSession;
  RelayHost? _pairedHost;

  SharedPreferences? get _prefs =>
      widget.prefs ?? SharedPreferencesCache.instance;

  RemoteSessionPort? get _port => widget.portProvider == null
      ? AppRuntimeContainer.instance.remoteSessionPort
      : widget.portProvider!();

  @override
  void initState() {
    super.initState();
    _bindPort();
    unawaited(_loadAll());
  }

  void _bindPort() {
    _syncPortSnapshot();
    final port = _port;
    if (identical(port, _subscribedPort)) return;
    _subscribedPort = port;
    _stateSub?.cancel();
    _sessionCount = null;
    _lastFailure = null;
    _stateSub = port?.stateChanges.listen((_) {
      if (!mounted || !identical(port, _port)) return;
      setState(_syncPortSnapshot);
      unawaited(_refreshSessionCount());
    });
  }

  @override
  void dispose() {
    _stateSub?.cancel();
    unawaited(_ownedLive?.close());
    super.dispose();
  }

  void _updateState(VoidCallback fn) => setState(fn);

  void _syncPortSnapshot() {
    _linkState = _port?.state ?? HostLinkState.idle;
  }

  RemoteSessionPort? get _matchingConnectionPort {
    final port = _port;
    if (port == null ||
        (_serverUrl.isNotEmpty &&
            _serverUrl != port.settings.serverUrl.origin)) {
      return null;
    }
    return port;
  }

  RemoteNetworkDetailsLink? get _currentConnectionLink {
    final port = _matchingConnectionPort;
    return port == null ? null : RemoteNetworkDetailsLink.fromPort(port);
  }

  String get _linkPath => _currentConnectionLink?.currentPath ?? '';

  String _confirmedHostLabel(RemoteNetworkDetailsLink? link) {
    final port = _matchingConnectionPort;
    if (link == null ||
        !link.live ||
        port == null ||
        !identical(port, link.owner)) {
      return '';
    }
    final name = port.activeHostLabel?.trim();
    return name == null || name.isEmpty ? link.hostId! : name;
  }

  Future<void> _disposeOwnedBackend() async {
    final _LiveConnectionBackend? owned = _ownedLive;
    _ownedLive = null;
    if (owned != null) await owned.close();
  }

  Future<void> _loadAll({bool preserveMessage = false}) async {
    if (!mounted || _busy) return;
    final revision = ++_loadRevision;
    bool current() => mounted && revision == _loadRevision;
    setState(() {
      _backend = null;
      _loading = true;
      _bindPort();
    });
    final SharedPreferences? prefs = _prefs;
    String server = '';
    String device = 'DSHPartner';
    String defaultHostId = '';
    if (prefs != null) {
      try {
        final RemoteHostSettings? s = readRemoteHostSettings(
          prefs,
          secrets: KeystoreSecretStore(),
        );
        if (s != null) {
          server = s.serverUrl.origin;
          device = s.deviceName;
          defaultHostId = s.hostId ?? '';
        }
      } on Object {
        server = '';
      }
    }
    if (server.isEmpty &&
        !(prefs?.containsKey(RemoteHostSettings.kServerUrlKey) ?? false)) {
      final RemoteSessionPort? port = _port;
      if (port != null) {
        server = port.settings.serverUrl.origin;
        defaultHostId = port.settings.hostId ?? port.autoHostId ?? '';
      }
    }

    await _disposeOwnedBackend();
    if (!current()) return;
    RemoteConnectionBackend? backend;
    if (server.isNotEmpty) {
      final RemoteConnectionBackend Function(String serverUrl)? factory =
          widget.backendFactory ?? RemoteConnectionPage.backendOverride;
      if (factory != null) {
        backend = factory(server);
      } else {
        final _LiveConnectionBackend live = _LiveConnectionBackend(
          RemoteRelayBackend(serverUrl: server),
          () => _port,
        );
        _ownedLive = live;
        backend = live;
      }
    }

    RelayUser? user;
    bool supportsPairing = false;
    List<RelayHost> hosts = const <RelayHost>[];
    if (backend != null) {
      try {
        user = await backend.currentUser();
      } on Object {
        user = null;
      }
      try {
        if (!current()) return;
        supportsPairing = await backend.supportsPairing();
      } on Object {
        supportsPairing = false;
      }
      if (!current()) return;
      if (user != null) {
        try {
          hosts = await backend.listHosts(refresh: true);
        } on Object {
          hosts = const <RelayHost>[];
        }
      }
    }

    if (!current()) return;
    setState(() {
      _backend = backend;
      _serverUrl = server;
      _deviceName = device;
      _defaultHostId = defaultHostId;
      _user = user;
      _supportsPairing = supportsPairing;
      _hosts = hosts;
      _loading = false;
      _bindPort();
      _lastConnectedAt = _HostConnectionLog.read(prefs);
      if (_linkState == HostLinkState.connected) _lastFailure = null;
      if (!preserveMessage) _statusMessage = null;
    });
    unawaited(_refreshSessionCount());
  }

  // ------------------------------------------------------------ 空态

  bool get _isConnected => _linkState == HostLinkState.connected;

  /// 四个空态按优先级只取第一个命中的，都不命中就不显示。
  _EmptyStateKind _emptyStateKind() {
    final String? forced = widget.debugEmptyState;
    if (forced != null && forced.isNotEmpty) {
      for (final _EmptyStateKind kind in _EmptyStateKind.values) {
        if (kind.name == forced) return kind;
      }
    }
    if (_serverUrl.trim().isEmpty && _user == null) {
      return _EmptyStateKind.notConfigured;
    }
    if (!_isConnected && _lastFailure != null) return _EmptyStateKind.failed;
    if (!_isConnected && _hosts.isNotEmpty) {
      return _EmptyStateKind.addedNotConnected;
    }
    if (_isConnected && _sessionCount == 0) {
      return _EmptyStateKind.connectedNoSessions;
    }
    return _EmptyStateKind.none;
  }

  Widget? _buildEmptyState(PartnerTokenColors tokens) {
    final _EmptyStateKind kind = _emptyStateKind();
    if (kind == _EmptyStateKind.none) return null;
    final Widget content = switch (kind) {
      _EmptyStateKind.notConfigured => AppEmptyState(
        icon: AppIcons.remoteHost,
        title: '还没有配置电脑',
        description: '先把服务器地址填好，电脑才找得到这台手机。',
        actionLabel: '设置服务器地址',
        onAction: () => unawaited(_editServer()),
      ),
      _EmptyStateKind.failed => _buildFailureEmptyState(tokens),
      _EmptyStateKind.addedNotConnected => AppEmptyState(
        icon: AppIcons.remoteHost,
        title: '电脑还没连上',
        description: '列表里的电脑现在都没连上，先确认电脑端开着，再试一次。',
        actionLabel: '重试连接',
        onAction: _retryConnect,
      ),
      _EmptyStateKind.connectedNoSessions => AppEmptyState(
        icon: AppIcons.workspaceTerminal,
        title: '电脑已连上，还没有会话',
        description: '在电脑端开一个会话，这里就会显示出来。',
        actionLabel: '进入电脑工作台',
        onAction: widget.onOpenWorkbench,
      ),
      _EmptyStateKind.none => const SizedBox.shrink(),
    };
    return content;
  }

  /// 重试连接：默认电脑在线就它，否则第一台在线电脑；全离线就重读列表。
  void _retryConnect() {
    RelayHost? target;
    for (final RelayHost host in _hosts) {
      if (host.online && host.id == _defaultHostId) {
        target = host;
        break;
      }
    }
    if (target == null) {
      for (final RelayHost host in _hosts) {
        if (host.online) {
          target = host;
          break;
        }
      }
    }
    if (target == null) {
      unawaited(_loadAll());
      return;
    }
    unawaited(_connectHost(target));
  }

  Future<void> _refreshSessionCount() async {
    final RemoteSessionPort? port = _port;
    if (port == null || !port.isHostConnected) {
      if (!mounted || !identical(port, _port)) return;
      if (_sessionCount != null) setState(() => _sessionCount = null);
      return;
    }
    try {
      final int count = (await port.listSessions()).length;
      if (!mounted || !identical(port, _port)) return;
      setState(() => _sessionCount = count);
    } on Object {
      if (!mounted || !identical(port, _port)) return;
      if (_sessionCount != null) setState(() => _sessionCount = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Widget? emptyState = _buildEmptyState(tokens);
    return Scaffold(
      key: const ValueKey<String>('remote.connection.page'),
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '多电脑连接与配对',
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.refresh,
                label: '刷新状态与电脑列表',
                onTap: () => unawaited(_loadAll()),
              ),
              AppOverflowMenuItem(
                icon: AppIcons.activity,
                label: '查看链路详情',
                onTap: _openNetworkDetails,
              ),
              // 改服务器地址在已配好之后退到菜单里（契约 §8.12g.9）：
              // 同一动作不再以第二种样子与主按钮并排。
              AppOverflowMenuItem(
                icon: AppIcons.remoteHost,
                label: '修改服务器地址',
                onTap: () => unawaited(_editServer()),
              ),
              if (kDebugMode)
                AppOverflowMenuItem(
                  icon: AppIcons.camera,
                  label: '四空态与配对六步取证',
                  onTap: _openDebugEvidence,
                ),
            ],
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => _loadAll(),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.pageMargin,
                  AppSpacing.md,
                  AppSpacing.pageMargin,
                  AppSpacing.xxl,
                ),
                children: <Widget>[
                  ?emptyState,
                  _buildLinkStatusCard(tokens),
                  _buildPairingCard(tokens),
                  _buildHostsCard(tokens),
                  _buildServerAccountCard(tokens),
                  if (_statusMessage != null &&
                      _statusMessage!.isNotEmpty) ...<Widget>[
                    Semantics(
                      liveRegion: true,
                      child: Row(
                        children: <Widget>[
                          ExcludeSemantics(
                            child: Icon(
                              AppIcons.info,
                              size: AppIconSize.sm,
                              color: tokens.primaryText,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: Text(
                              _statusMessage!,
                              style: TextStyle(
                                fontSize: PartnerTypography.bodySmall,
                                color: tokens.textPrimary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: AppSpacing.lg),
                  Center(
                    child: Text(
                      '${AppVersion.appName} ${AppVersion.displayVersion}',
                      style: TextStyle(
                        fontSize: PartnerTypography.label,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
