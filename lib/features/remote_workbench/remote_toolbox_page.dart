/// 电脑工具箱与设置总汇页（V1.6-W5）：
/// - 顶部「在浏览器中打开电脑端界面」直通车（`RemoteDshWeb` 外部浏览器打开，严禁嵌入交互终端）；
/// - 五个分区标签：`定时`、`预设`、`技能`、`插件`、`引擎`；
/// - 严守 `harnessRemoteAllowlist`：无 `schedule/run` 按钮、无远程安装/卸载插件、无第三方插件自定义网页。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteDshClient, RemoteHost, RemoteHostSession;
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../remote/host_link.dart';
import '../../remote/remote_session_port.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_pill.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/app_tap_target.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_toggle.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/rich_markdown/code_block.dart';
import 'remote_detail_widgets.dart';
import 'remote_network_details_source.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
part 'toolbox/toolbox_engine_providers_tab.dart';
part 'toolbox/toolbox_engine_settings_widgets.dart';
part 'toolbox/toolbox_plugins_tab.dart';
part 'toolbox/toolbox_presets_and_skills_tabs.dart';
part 'toolbox/toolbox_schedules_tab.dart';

/// 电脑工具箱五分区。
enum RemoteToolboxTab { schedules, presets, skills, plugins, engine }

/// 引擎分区的四张子页。
enum RemoteToolboxEngineSubpage {
  providers,
  permissions,
  settings,
  capabilities,
}

/// 定时任务分段：全部 / 仍有计划 / 已结束（任务书 §4.4.1）。
enum _ScheduleFilter { all, running, finished }

typedef _ToolboxSource = ({
  RemoteWorkbenchGateway gateway,
  String? hostId,
  int? generation,
  int linkEpoch,
});

typedef _ToolboxPresetSource = ({
  _ToolboxSource link,
  DshClient? client,
  MuxGeneration? muxGeneration,
  RemoteHostSession? session,
  String? scope,
});

/// 电脑工具箱与设置总汇页。
class RemoteToolboxPage extends StatefulWidget {
  const RemoteToolboxPage({
    super.key,
    this.sessionId,
    this.gateway,
    this.portProvider,
    this.initialTab = RemoteToolboxTab.schedules,
    this.onInsertSkill,
    this.urlLauncher,
  });

  /// 可选活跃会话 ID（用于读取项目级技能目录）。
  final String? sessionId;

  /// 测试注入用网关；为空时基于 `AppRuntimeContainer.instance.remoteSessionPort` 构建。
  final RemoteWorkbenchGateway? gateway;

  /// 可选端口提供方。
  final RemoteSessionPort? Function()? portProvider;

  final RemoteToolboxTab initialTab;

  /// 工作台上层注入：把技能斜杠文本写回当前会话草稿。
  final void Function(String text)? onInsertSkill;

  /// 测试可注入外部浏览器打开回调。
  final Future<bool> Function(Uri uri)? urlLauncher;

  @override
  State<RemoteToolboxPage> createState() => _RemoteToolboxPageState();
}

class _RemoteToolboxPageState extends State<RemoteToolboxPage> {
  RemoteWorkbenchGateway? _gateway;
  late RemoteToolboxTab _tab = widget.initialTab;
  bool _openingWeb = false;
  StreamSubscription<HostLinkState>? _linkSub;
  HostLinkState _linkState = HostLinkState.idle;
  int _linkEpoch = 0;
  _ToolboxSource? _source;
  String? _verifiedHostName;
  String? _otherTabsHostId;
  bool _otherTabsNeedReopen = false;

  // 定时任务
  List<ScheduleTask> _schedules = const <ScheduleTask>[];
  bool _loadingSchedules = false;
  String? _schedulesError;
  int _scheduleRead = 0;
  _ToolboxSource? _schedulesSource;
  _ScheduleFilter _scheduleFilter = _ScheduleFilter.all;
  bool _scheduleSearchOpen = false;
  final _scheduleConnectionRevision = ValueNotifier<int>(0);
  final _scheduleDeletePending = <(_ToolboxSource, ScheduleTask)>{};
  final TextEditingController _scheduleSearchCtrl = TextEditingController();
  final _scheduleSearchFocus = FocusNode();

  // 智能体预设
  List<AgentPresetInfo> _presets = const <AgentPresetInfo>[];
  bool _loadingPresets = false;
  _ToolboxPresetSource? _presetsSource;
  int _presetCatalogRead = 0;
  int _presetPreviewRead = 0;
  bool _presetPortRetired = false;
  late final RemoteSessionPort? Function()? _presetExplicitPort;

  // 技能目录
  List<SkillInfo> _skills = const <SkillInfo>[];
  bool _loadingSkills = false;
  final TextEditingController _skillSearchCtrl = TextEditingController();

  // 插件启停
  List<PluginBundle> _bundles = const <PluginBundle>[];
  List<PluginEntry> _plugins = const <PluginEntry>[];
  bool _loadingPlugins = false;
  bool _pluginManagementAvailable = false;
  String? _busyPluginId;

  // 模型与引擎设置
  List<({String id, String name})> _providers =
      const <({String id, String name})>[];
  List<ConfigurableProvider> _configurableProviders =
      const <ConfigurableProvider>[];
  Map<String, CredentialStatus> _credentials =
      const <String, CredentialStatus>{};
  RemotePermissionCatalog? _permissionCatalog;
  SettingsDescription? _settings;
  RemoteToolboxEngineSubpage _engineSubpage =
      RemoteToolboxEngineSubpage.providers;
  bool _loadingEngine = false;

  String? _error;

  @override
  void initState() {
    super.initState();
    final RemoteSessionPort? Function()? provider = widget.portProvider;
    if (widget.gateway != null) {
      _gateway = widget.gateway;
      _presetExplicitPort = provider;
    } else {
      final RemoteSessionPort? explicitPort = provider?.call();
      // 只在初装发生回落。后续的预设校验始终跟随这次实际选中的来源。
      _presetExplicitPort = explicitPort == null ? null : provider;
      final RemoteSessionPort? port =
          explicitPort ?? AppRuntimeContainer.instance.remoteSessionPort;
      _gateway = port == null ? null : DshRemoteWorkbenchGateway(port);
    }
    final RemoteWorkbenchGateway? gw = _gateway;
    _linkState = gw?.linkState ?? HostLinkState.idle;
    _source = _readSource();
    _linkSub = gw?.linkStates.listen(
      _onLinkState,
      onError: (Object _) => _onLinkState(HostLinkState.failed),
    );
    if (gw is DshRemoteWorkbenchGateway && _presetExplicitPort == null) {
      AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(
        _retirePresetPort,
      );
    }
    _loadTab(_tab);
  }

  @override
  void dispose() {
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(
      _retirePresetPort,
    );
    unawaited(_linkSub?.cancel());
    _skillSearchCtrl.dispose();
    _scheduleSearchCtrl.dispose();
    _scheduleSearchFocus.dispose();
    _scheduleConnectionRevision.dispose();
    super.dispose();
  }

  void _updateState(VoidCallback fn) => setState(fn);

  _ToolboxSource? _readSource() {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null ||
        !gw.isConnected ||
        gw.linkState != HostLinkState.connected ||
        _linkState != HostLinkState.connected) {
      return null;
    }
    final String? id = gw.connectedHostId?.trim();
    return (
      gateway: gw,
      hostId: id?.isNotEmpty == true ? id : null,
      generation: switch (gw) {
        final RemoteStreamBudgetGateway scoped => scoped.streamGeneration,
        _ => null,
      },
      linkEpoch: _linkEpoch,
    );
  }

  _ToolboxSource? get _currentSource {
    final _ToolboxSource? live = _readSource();
    return live == _source ? live : null;
  }

  bool _isCurrentSource(_ToolboxSource expected) =>
      mounted && _currentSource == expected;

  void _onLinkState(HostLinkState state) {
    if (!mounted) return;
    bool changed = false;
    setState(() {
      _linkState = state;
      if (_readSource() == _source) return;
      changed = true;
      _linkEpoch++;
      _source = _readSource();
      _scheduleRead++;
      _schedulesSource = null;
      _schedules = const <ScheduleTask>[];
      _loadingSchedules = false;
      _schedulesError = null;
      _verifiedHostName = null;
      _openingWeb = false;
      final String? id = _source?.hostId;
      // 其它四区仍走原逻辑；已知换机后不能在原页重用其旧数据。
      if (id != null && _otherTabsHostId != null && id != _otherTabsHostId) {
        _otherTabsNeedReopen = true;
      }
    });
    if (!changed) return;
    _scheduleConnectionRevision.value = _linkEpoch;
    if (_tab == RemoteToolboxTab.schedules && _source != null) {
      unawaited(_loadSchedules());
    }
  }

  Future<void> _resolveHostName(_ToolboxSource source) async {
    final String? id = source.hostId;
    if (id == null || source.generation == null) return;
    final RemoteWorkbenchGateway gw = source.gateway;
    String? name;
    if (gw is DshRemoteWorkbenchGateway) {
      // Port 仅在成功连接时写入显示名；它回退的裸 ID 不当作名字。
      name = gw.port.activeHostLabel?.trim();
    } else {
      try {
        final List<RemoteHost> matches = (await gw.listHosts())
            .where((RemoteHost host) => host.id == id)
            .toList(growable: false);
        if (matches.length == 1) name = matches.single.name.trim();
      } on Object {
        // 未读到可信名称不影响目录，也不猜当前电脑。
      }
    }
    if (!_isCurrentSource(source) || _schedulesSource != source) return;
    setState(() {
      _verifiedHostName = name == id || name?.isEmpty == true ? null : name;
    });
  }

  void _toggleScheduleSearch() {
    setState(() {
      _scheduleSearchOpen = !_scheduleSearchOpen;
      if (!_scheduleSearchOpen) _scheduleSearchCtrl.clear();
    });
    if (_scheduleSearchOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _scheduleSearchOpen &&
            _tab == RemoteToolboxTab.schedules) {
          _scheduleSearchFocus.requestFocus();
        }
      });
    }
  }

  RemoteSessionPort? get _activePresetPort {
    final RemoteSessionPort? Function()? provider = _presetExplicitPort;
    if (provider == null) return AppRuntimeContainer.instance.remoteSessionPort;
    return identical(provider, widget.portProvider) ? provider() : null;
  }

  void _retirePresetPort() {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (!mounted ||
        _presetPortRetired ||
        gw is! DshRemoteWorkbenchGateway ||
        identical(gw.port, AppRuntimeContainer.instance.remoteSessionPort)) {
      return;
    }
    // 本路由拿的是打开时的网关。换掉端口后不能让旧路由认领新一代，
    // 即使容器后来又装回原实例。
    _updateState(() => _presetPortRetired = true);
  }

  void _selectTab(RemoteToolboxTab next) {
    if (_tab == next) return;
    if (_tab == RemoteToolboxTab.schedules) _scheduleSearchFocus.unfocus();
    if (_tab == RemoteToolboxTab.presets) _presetPreviewRead++;
    setState(() {
      _tab = next;
      _error = null;
    });
    _loadTab(next);
  }

  void _loadTab(RemoteToolboxTab tab) {
    final _ToolboxSource? source = _currentSource;
    if (source == null) {
      final RemoteWorkbenchGateway? gw = _gateway;
      if (gw != null && _readSource() != _source) _onLinkState(gw.linkState);
      return;
    }
    if (tab != RemoteToolboxTab.schedules) {
      if (_otherTabsNeedReopen) return;
      _otherTabsHostId ??= source.hostId;
    }
    switch (tab) {
      case RemoteToolboxTab.schedules:
        unawaited(_loadSchedules());
      case RemoteToolboxTab.presets:
        unawaited(_loadPresets());
      case RemoteToolboxTab.skills:
        unawaited(_loadSkills());
      case RemoteToolboxTab.plugins:
        unawaited(_loadPlugins());
      case RemoteToolboxTab.engine:
        unawaited(_loadEngine());
    }
  }

  bool _webUsesRelay(RemoteWorkbenchGateway gw) =>
      gw.transportPath == 'turn' || gw.transportPath == 'relay';

  Future<void> _openDshWeb(_ToolboxSource source) async {
    final RemoteWorkbenchGateway gw = source.gateway;
    if (!_isCurrentSource(source) ||
        !gw.canOpenDshWeb ||
        _webUsesRelay(gw) ||
        _openingWeb) {
      return;
    }
    setState(() => _openingWeb = true);
    try {
      final Uri uri = await gw.openDshWebUrl();
      if (!_isCurrentSource(source) || _webUsesRelay(gw) || !gw.canOpenDshWeb) {
        return;
      }
      final bool launched = widget.urlLauncher != null
          ? await widget.urlLauncher!(uri)
          : await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!mounted || !_isCurrentSource(source)) return;
      if (!launched) {
        AppToast.show(context, message: '未能拉起系统浏览器', type: ToastType.error);
      }
    } on Object {
      if (mounted && _isCurrentSource(source)) {
        AppToast.show(
          context,
          message: '当前电脑暂未开放浏览器直达通道',
          type: ToastType.error,
        );
      }
    } finally {
      if (_isCurrentSource(source)) setState(() => _openingWeb = false);
    }
  }

  String _computerIdentity(_ToolboxSource? source) {
    final String? name =
        source != null &&
            _schedulesSource == source &&
            (_tab == RemoteToolboxTab.schedules || !_otherTabsNeedReopen)
        ? _verifiedHostName
        : null;
    return name ?? (source == null ? '未连接电脑' : '已连接的电脑');
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final _ToolboxSource? source = _currentSource;
    final gateway = source?.gateway;
    final showWeb = gateway?.canOpenDshWeb ?? false;
    final relay = gateway != null && showWeb && _webUsesRelay(gateway);
    final bool otherTabBlocked =
        _tab != RemoteToolboxTab.schedules &&
        (_otherTabsNeedReopen ||
            (_otherTabsHostId != null && source?.hostId != _otherTabsHostId));

    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            titleWidget: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '电脑工具箱',
                          style: PartnerTypography.cardTitle(
                            tokens,
                            size: PartnerTypography.titleLarge,
                          ),
                        ),
                        Text(
                          _computerIdentity(source),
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
                ],
              ),
            ),
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.refresh,
                label: '刷新当前页面',
                onTap: () => _loadTab(_tab),
              ),
              if (showWeb && !relay && source != null && !_openingWeb)
                AppOverflowMenuItem(
                  icon: AppIcons.externalLink,
                  label: '打开电脑端界面',
                  onTap: () => unawaited(_openDshWeb(source)),
                ),
            ],
          ),
          if (relay)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.pageMargin,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '当前为中继链路，暂不支持外部浏览器直达',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
            ),
          AppSegmentedControl<RemoteToolboxTab>(
            segments: const <SegmentItem<RemoteToolboxTab>>[
              SegmentItem<RemoteToolboxTab>(
                value: RemoteToolboxTab.schedules,
                label: '定时',
              ),
              SegmentItem<RemoteToolboxTab>(
                value: RemoteToolboxTab.presets,
                label: '预设',
              ),
              SegmentItem<RemoteToolboxTab>(
                value: RemoteToolboxTab.skills,
                label: '技能',
              ),
              SegmentItem<RemoteToolboxTab>(
                value: RemoteToolboxTab.plugins,
                label: '插件',
              ),
              SegmentItem<RemoteToolboxTab>(
                value: RemoteToolboxTab.engine,
                label: '引擎',
              ),
            ],
            selected: <RemoteToolboxTab>{_tab},
            onSelectionChanged: (Set<RemoteToolboxTab> next) {
              if (next.isNotEmpty) _selectTab(next.first);
            },
            placement: SegmentedPlacement.subToolbar,
          ),
          Expanded(
            child: source == null || otherTabBlocked
                ? AppEmptyState(
                    icon: AppIcons.monitor,
                    title: source == null
                        ? '请先在电脑工作台或连接管理中连上在线电脑'
                        : '电脑已切换，请返回上一页后重新打开电脑工具箱',
                  )
                : switch (_tab) {
                    RemoteToolboxTab.schedules => _buildSchedulesTab(
                      tokens,
                      source,
                    ),
                    RemoteToolboxTab.presets => _buildPresetsTab(tokens),
                    RemoteToolboxTab.skills => _buildSkillsTab(tokens),
                    RemoteToolboxTab.plugins => _buildPluginsTab(tokens),
                    RemoteToolboxTab.engine => _buildEngineTab(tokens),
                  },
          ),
        ],
      ),
    );
  }
}

/// 本页历史入口：以轻图文阅读，触达仍走通用的按键和触屏目标。
class _ScheduleHistoryLink extends StatelessWidget {
  const _ScheduleHistoryLink({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = context.tokenColors.textSecondary;
    return MergeSemantics(
      child: AppTapTarget(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: PartnerTheme.sizeTouchTarget,
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.history, size: AppIconSize.sm, color: color),
              const SizedBox(width: AppSpacing.sm),
              Text(
                '执行历史',
                style: TextStyle(
                  color: color,
                  fontSize: PartnerTypography.bodySmall,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ScheduleClockLabel extends StatelessWidget {
  const _ScheduleClockLabel(this.time, {this.unit, required this.caption});

  final String time;
  final String? unit;
  final TextStyle caption;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpacing.xs,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(
        time,
        style: PartnerTypography.monoNum(
          context.tokenColors.textPrimary,
          size: PartnerTypography.titleMedium,
        ),
      ),
      if (unit != null) Text(unit!, softWrap: false, style: caption),
    ],
  );
}
