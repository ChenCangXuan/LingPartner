/// 设置面的宿主：hub ↔ 15 个二级页。
///
/// ## 为什么不用 `Navigator.push` 而是页内状态切换
///
/// 主界面骨架是 [AppShell]：内容区一个嵌套 `Navigator`，五个导航项常驻在
/// 同一个 `IndexedStack` 里。设置面的二级页如果走 `Navigator.push`，会盖住
/// 底部导航栏——违反契约 `07` §7.17。
///
/// 所以二级页在**同一个内容区内**切换：`_page` 为 null 时显示 hub，
/// 否则显示对应二级页；`initialPage` 非空时首帧直达该页。返回仍走本文件的
/// [handleBack] 与 [SettingsPageBackScope]，回 hub，不新增路由。
///
/// `layer` / `prefs` / `portProvider` 三个依赖全可空：生产由 `HomeShell`
/// 装配，页面侧拿到 null 时自行回落全局变量，与既有范式一致。
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/model_catalog_controller.dart';
import '../../core/config/router_model_config.dart';
import '../../core/config/router_settings.dart';
import '../../data/db/token_usage_store.dart';
import '../../data/partner_data_layer.dart';
import '../../observe/observation_pipeline.dart' show MultimodalAdmission;
import '../../remote/remote_session_port.dart';
import '../back_dispatcher.dart';
import 'pages/settings_appearance_page.dart';
import 'pages/settings_cadence_page.dart';

import 'package:dshpartner/bootstrap/edition_ports.dart';

import 'pages/settings_diagnostics_page.dart';
import 'pages/settings_mail_accounts_page.dart';
import 'pages/settings_memory_page.dart';
import 'pages/settings_models_page.dart';
import 'pages/computer_models.dart';
import 'pages/settings_notifications_page.dart';
import 'pages/settings_observation_page.dart';
import 'pages/settings_permissions_page.dart';
import 'pages/settings_persona_page.dart';
import 'pages/settings_storage_page.dart';
import 'settings_hub_page.dart';
import 'pages/partner_link_page.dart';
import 'settings_index.dart';
import 'settings_rows.dart' show SettingsTintScope;
import 'settings_page_shell.dart';

/// 设置面的宿主：hub + 15 页。
class SettingsHost extends StatefulWidget {
  const SettingsHost({
    super.key,
    required this.settings,
    this.initialPage,
    this.layer,
    this.prefs,
    this.portProvider,
    this.modelCatalog,
  });

  final RouterSettings settings;

  /// 非空时首帧直达该页；null 时打开 hub（既有行为不变）。
  final SettingsPageId? initialPage;

  /// 数据层句柄（页面侧 null 时回落到 `partnerDataLayer`）。
  final PartnerDataLayer? layer;

  /// 偏好实例（页面侧 null 时自行取 `SharedPreferences.getInstance()`）。
  final SharedPreferences? prefs;

  /// 远程会话端口提供者（页面侧 null 时自行读全局 `remoteSessionPort`）。
  final RemoteSessionPort? Function()? portProvider;

  /// 全 App 共用的模型目录（后台刷新与模型页读同一份）。
  final ModelCatalogController? modelCatalog;

  @override
  State<SettingsHost> createState() => _SettingsHostState();
}

class _SettingsHostState extends State<SettingsHost> with BackHandlerMixin {
  /// 当前打开的二级页；null = 显示 hub。
  SettingsPageId? _page;

  /// 每次从二级页返回 hub 时递增，触发 hub 重读就绪快照与头像。
  int _hubRefreshToken = 0;

  bool _phoneModels = false;
  bool _modelSupportsImage = false;
  String _modelIdOrPlaceholder = '（未配置）';

  @override
  void initState() {
    super.initState();
    final initial = _destination(widget.initialPage);
    _page = SettingsPageId.values.contains(initial) ? initial : null;
    if (_page == SettingsPageId.observation) _refreshModelCapability();
  }

  @override
  bool get isBackReachable => super.isBackReachable && _page != null;

  @override
  bool handleBack() {
    if (_page == null) return false;
    _back();
    return true;
  }

  static SettingsPageId? _destination(SettingsPageId? id) {
    if (const [
      SettingsPageId.remoteAccount,
      SettingsPageId.hostKit,
      SettingsPageId.workspaces,
    ].contains(id)) {
      return SettingsPageId.remoteHosts;
    }
    return id;
  }

  void _open(SettingsPageId source) {
    final id = _destination(source);
    if (id == null || !SettingsPageId.values.contains(id)) return;
    setState(() => _page = id);
    if (id == SettingsPageId.observation) _refreshModelCapability();
  }

  Future<void> _refreshModelCapability() async {
    final RouterModelConfig? config = await widget.settings.readConfig();
    if (!mounted) return;
    setState(() {
      _modelSupportsImage = config?.multimodal ?? false;
      final String id = config?.defaultModelId ?? '';
      _modelIdOrPlaceholder = id.isEmpty ? '（未配置）' : id;
    });
  }

  void _back() => setState(() {
    if (_phoneModels) {
      _phoneModels = false;
      return;
    }
    _page = null;
    _hubRefreshToken += 1;
  });

  @override
  Widget build(BuildContext context) {
    final SettingsPageId? page = _page;
    // hub 常驻：IndexStack 保活 hub 的 State 与滚动位置。
    return IndexedStack(
      index: page == null ? 0 : 1,
      sizing: StackFit.expand,
      children: <Widget>[
        SettingsHubPage(onOpen: _open, refreshToken: _hubRefreshToken),
        if (page == null) const SizedBox.shrink() else _buildDetail(page),
      ],
    );
  }

  Widget _buildDetail(SettingsPageId page) {
    return SettingsPageBackScope(
      onBack: _back,
      storageId: page.wire,
      // 页内所有设置行的图标色相继承本页所属分组的色档，与 hub 入口同色。
      child: SettingsTintScope(
        colorSlot: page.colorSlot,
        child: _buildPage(page),
      ),
    );
  }

  Widget _buildPage(SettingsPageId id) {
    switch (id) {
      case SettingsPageId.persona:
        return const SettingsPersonaPage();
      case SettingsPageId.models:
        if (!_phoneModels) {
          return ComputerModelsPage(
            showPhone: () => setState(() => _phoneModels = true),
          );
        }
        return SettingsModelsPage(
          settings: widget.settings,
          catalogController: widget.modelCatalog,
          // 用量卡的读取入口：库来自本次装配的伙伴库；layer 为 null（无库场景）
          // 时传 null，页面就不画用量卡，不拿 0 冒充。
          usageStore: widget.layer == null
              ? null
              : TokenUsageStore(widget.layer!.partnerDatabase),
        );
      case SettingsPageId.memory:
        return SettingsMemoryPage(layer: widget.layer);
      case SettingsPageId.cadence:
        return const SettingsCadencePage();
      case SettingsPageId.remoteAccount:
      case SettingsPageId.remoteHosts:
      case SettingsPageId.hostKit:
      case SettingsPageId.workspaces:
        return const PartnerLinkPage();
      case SettingsPageId.permissions:
        return const SettingsPermissionsPage();
      case SettingsPageId.observation:
        return SettingsObservationPage(
          admission: MultimodalAdmission(
            supportsImageInput: _modelSupportsImage,
            modelId: _modelIdOrPlaceholder,
          ),
        );
      case SettingsPageId.mailAccounts:
        return const SettingsMailAccountsPage();
      case SettingsPageId.appearance:
        return const SettingsAppearancePage();
      case SettingsPageId.notifications:
        return const SettingsNotificationsPage();
      case SettingsPageId.storage:
        return const SettingsStoragePage();
      case SettingsPageId.diagnostics:
        return const SettingsDiagnosticsPage();
      case SettingsPageId.devTools:
        return EditionPorts.owner?.devTools() ?? const SizedBox.shrink();
      default:
        return const SizedBox.shrink();
    }
  }
}
