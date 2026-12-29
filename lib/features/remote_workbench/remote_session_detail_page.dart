/// 电脑会话详情页（V1.1-W4 会话详情整体重做）：
/// - 基础五标签：轨迹、改动、文件、进度、上下文；
/// - 条件标签：子代理（会话出现派发记录或子智能体后出现）、插件（会话出现插件计划事件后出现）；
/// - 标签集合由 `RemoteDetailTabController` 编排，能力变化时增删并保持当前标签不丢；
/// - 轨迹按轮次展开，含比例时间条，可下钻到单步详情；
/// - 改动按文件翻页，含文件数与增删行汇总与最后改动轮次；
/// - 文件页置顶本会话产物，宿主支持时可上传图片，支持下拉刷新；
/// - 进度页并入长程目标管理动作；上下文页展示最近十二轮用量与缓存命中率。
///
/// 契约依据：docs/spec/08-界面与在场.md §8.17。
/// 实施依据：AgentTasks/2026/1128_2311_远控工作台对标重构/计划_W4_详情与工具箱.md §2、§5、§6、§7、§8。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/platform/document_picker_channel.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_pill.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import '../../widgets/common/min_touch_target.dart';
import '../../widgets/common/rich_markdown/code_block.dart';
import 'composer/remote_composer_cas_helper.dart';
import 'detail/detail_materials_panel.dart';
import 'drawer/remote_drawer_source.dart';
import 'preview/remote_file_preview_wiring.dart';
import 'remote_detail_tab_controller.dart';
import 'remote_detail_widgets.dart';
import 'remote_long_text_page.dart';
import 'remote_step_detail_page.dart';
import 'remote_subagent_list_page.dart';
import 'remote_workbench_models.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_loading_state.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
part 'detail/detail_diff_context_tabs.dart';
part 'detail/detail_files_tab.dart';
part 'detail/detail_goal_tab.dart';
part 'detail/detail_subagents_tab.dart';
part 'detail/detail_trace_tab.dart';

typedef _MaterialLink = RemoteDrawerSource;

// The read sequence is not the presentation lease held by the row callbacks.
final class _MaterialRead {
  _MaterialRead(this.link, this.number, this.refresh);
  final _MaterialLink link;
  final int number;
  final bool refresh;
}

final class _RenderedMaterials {
  _RenderedMaterials(this.link, this.result);
  final _MaterialLink link;
  final SessionAttachmentsResult result;
}

final class _FileMaterialsAccess {
  _FileMaterialsAccess(RemoteSessionDetailPage page)
    : gateway = page.gateway,
      sessionId = page.sessionId,
      _routeHost = _knownRouteHost(page.gateway);

  static String? _knownRouteHost(RemoteWorkbenchGateway gateway) {
    final host = gateway.activeHostId;
    return host != null && host.isNotEmpty ? host : null;
  }

  final RemoteWorkbenchGateway gateway;
  final String sessionId;
  String? _routeHost;
  int _issued = 0;
  int? _deniedThrough;
  _MaterialRead? _pending;
  _RenderedMaterials? _shown;

  bool get denied => _deniedThrough != null;
  bool get needsInitialRead => !denied && visible == null;

  String? _routeAccount;

  _MaterialLink? get _link {
    final current = remoteDrawerSource(gateway);
    if (current == null ||
        gateway.activeHostId != current.hostId ||
        _routeHost != null && _routeHost != current.hostId ||
        _routeAccount != null && _routeAccount != current.accountScope) {
      return null;
    }
    _routeHost ??= current.hostId;
    _routeAccount ??= current.accountScope;
    return current;
  }

  bool _matches(_MaterialLink requested) => _link == requested;

  _MaterialRead? start({required bool manual}) {
    final link = _link;
    if (link == null ||
        !gateway.supportsAttachmentsList ||
        !manual && (denied || _pending != null && _matches(_pending!.link))) {
      return null;
    }
    return _pending = _MaterialRead(link, ++_issued, manual);
  }

  bool accept(_MaterialRead read, SessionAttachmentsResult result) {
    if (!_matches(read.link) ||
        read.number != _issued ||
        result.sessionId != sessionId ||
        denied && (!read.refresh || read.number <= _deniedThrough!)) {
      return false;
    }
    final items = filterMountedSessionAttachments(result);
    if (items.any(
      (item) => item.sessionId != sessionId || item.path.trim().isEmpty,
    )) {
      // A mismatched payload is not evidence of an authorized empty list.
      return false;
    }
    _deniedThrough = null;
    _shown = _RenderedMaterials(
      read.link,
      SessionAttachmentsResult(
        sessionId: result.sessionId,
        workspaceRoot: result.workspaceRoot,
        items: items,
      ),
    );
    return true;
  }

  bool forbid(_MaterialRead read, Object error) {
    if (!remoteDrawerAuthorizationLost(error) || !_matches(read.link)) {
      return false;
    }
    // All requests already issued, even younger concurrent ones, are stale.
    _deniedThrough = _issued;
    _shown = null;
    return true;
  }

  void finish(_MaterialRead read) {
    if (identical(_pending, read)) _pending = null;
  }

  _RenderedMaterials? get visible {
    final shown = _shown;
    return !denied && shown != null && _matches(shown.link) ? shown : null;
  }

  bool allows(_RenderedMaterials? lease, SessionAttachmentItem item) =>
      gateway.supportsAttachmentsList &&
      lease != null &&
      identical(visible, lease) &&
      lease.result.items.any((current) => identical(current, item));
}

/// 电脑会话详情页。
class RemoteSessionDetailPage extends StatefulWidget {
  const RemoteSessionDetailPage({
    super.key,
    required this.sessionId,
    required this.sessionTitle,
    required this.transcript,
    required this.gateway,
    this.initialTab = RemoteDetailTabKind.trace,
    this.controller,
    this.transcriptNotifier,
    this.onOpenFilePreview,
    this.onQuote,
    this.onInsertReference,
    this.workbenchRoute,
  });

  /// 电脑端会话 id。
  final String sessionId;

  /// 会话标题。
  final String sessionTitle;

  /// 会话记录（非通知型，页面在重建时读取最新数据）。
  final ChatTranscript transcript;

  /// 远控网关。
  final RemoteWorkbenchGateway gateway;

  /// 初始标签。
  final RemoteDetailTabKind initialTab;

  /// 标签控制器；缺省自建。页面与抽屉两种形态共用同一实例时不丢当前标签。
  final RemoteDetailTabController? controller;

  /// 会话事件通知源；宿主在会话事件落地后通知，页面据此刷新轨迹与改动。
  final Listenable? transcriptNotifier;

  /// 共享文件直览回调（注入后「文件」与「改动」标签页均通过同一预览引擎直开）。
  final RemoteOpenFilePreview? onOpenFilePreview;

  /// 从单步详情或全文子页触发「引用」后回传工作台输入框并 `popUntil` 回跳。
  final ValueChanged<String>? onQuote;

  /// 从只读素材抽屉触发「插入引用」后回传 `@path` 到工作台输入框。
  final ValueChanged<String>? onInsertReference;
  final Route<dynamic>? workbenchRoute;

  @override
  State<RemoteSessionDetailPage> createState() =>
      _RemoteSessionDetailPageState();
}

class _RemoteSessionDetailPageState extends State<RemoteSessionDetailPage> {
  late final RemoteDetailTabController _tabController =
      widget.controller ??
      RemoteDetailTabController(initial: widget.initialTab);

  final PageController _changesPageController = PageController();
  int _changesPage = 0;

  List<RemoteDetailTabKind> _visibleTabs = const <RemoteDetailTabKind>[
    RemoteDetailTabKind.trace,
    RemoteDetailTabKind.changes,
    RemoteDetailTabKind.files,
    RemoteDetailTabKind.progress,
    RemoteDetailTabKind.context,
  ];

  // 条件标签能力
  bool _hasDispatch = false;
  bool _hasPluginPlan = false;
  bool _hasSubagents = false;

  // 文件浏览状态
  String _currentPath = '.';
  List<String> _pathStack = const <String>['.'];
  DshWorkspaceListing? _listing;
  bool _loadingFiles = false;
  String? _filesError;
  String? _uploadReceipt;
  bool _uploadReceiptIsError = false;
  bool _uploading = false;
  late _FileMaterialsAccess _materialAccess;
  StreamSubscription<Object?>? _materialLinkChanges;

  // 目标状态
  GoalProjection? _goal;
  bool _loadingGoal = false;
  bool _mutatingGoal = false;

  // 子智能体状态
  List<SubagentCatalogEntry> _subagents = const <SubagentCatalogEntry>[];
  TeamSnapshot? _team;
  bool _loadingSubagents = false;
  String? _subagentsError;

  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _goal = widget.transcript.goal;
    _subagents =
        widget.transcript.projections.subagentCatalog ??
        const <SubagentCatalogEntry>[];
    _team = widget.transcript.projections.agentTeam;
    _tabController.addListener(_onTabControllerChanged);
    widget.transcriptNotifier?.addListener(_onTranscriptChanged);
    _bindFileMaterials();
    _syncCapabilities();
    unawaited(_refreshSubagents());
    _loadForTab(_tabController.current);
    _ready = true;
  }

  @override
  void didUpdateWidget(covariant RemoteSessionDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.gateway, widget.gateway) ||
        oldWidget.sessionId != widget.sessionId) {
      _bindFileMaterials();
      if (_tabController.current == RemoteDetailTabKind.files) {
        unawaited(_loadDirectory(_currentPath));
        unawaited(_loadMaterials());
      }
    }
    if (oldWidget.transcriptNotifier != widget.transcriptNotifier) {
      oldWidget.transcriptNotifier?.removeListener(_onTranscriptChanged);
      widget.transcriptNotifier?.addListener(_onTranscriptChanged);
    }
  }

  @override
  void dispose() {
    unawaited(_materialLinkChanges?.cancel());
    _tabController.removeListener(_onTabControllerChanged);
    widget.transcriptNotifier?.removeListener(_onTranscriptChanged);
    _changesPageController.dispose();
    super.dispose();
  }

  void _updateState(VoidCallback fn) => setState(fn);

  int _directoryRequest = 0;
  _MaterialLink? _filesSource;

  void _forgetDirectory() {
    _directoryRequest++;
    _currentPath = '.';
    _pathStack = const ['.'];
    _listing = null;
    _loadingFiles = false;
    _uploadReceipt = null;
    _uploading = false;
    _filesSource = _materialAccess._link;
    _filesError = _filesSource == null ? '电脑连接已变化，请重新打开会话' : null;
  }

  bool Function() _fileSourceCheck() {
    final access = _materialAccess;
    final source = access._link;
    return () =>
        mounted &&
        source != null &&
        identical(_materialAccess, access) &&
        access._matches(source);
  }

  void _bindFileMaterials() {
    unawaited(_materialLinkChanges?.cancel());
    final access = _materialAccess = _FileMaterialsAccess(widget);
    _forgetDirectory();
    _materialLinkChanges = widget.gateway.linkStates.listen((_) {
      if (!mounted || !identical(_materialAccess, access)) return;
      if (access._link != _filesSource) {
        _updateState(_forgetDirectory);
      }
    });
  }

  Future<void> _loadDirectory(String path) async {
    if (_filesSource != _materialAccess._link) _forgetDirectory();
    final valid = _fileSourceCheck();
    if (!valid()) {
      _updateState(_forgetDirectory);
      return;
    }
    final request = ++_directoryRequest;
    _updateState(() {
      _loadingFiles = true;
      _filesError = null;
    });
    try {
      final DshWorkspaceListing result = await widget.gateway
          .listWorkspaceFiles(widget.sessionId, path);
      if (!valid() || request != _directoryRequest) return;
      final List<DshWorkspaceEntry> sorted =
          <DshWorkspaceEntry>[...result.entries]
            ..sort((DshWorkspaceEntry a, DshWorkspaceEntry b) {
              if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
              return a.name.toLowerCase().compareTo(b.name.toLowerCase());
            });
      _updateState(() {
        _currentPath = path;
        _listing = DshWorkspaceListing(
          path: result.path,
          entries: sorted,
          truncated: result.truncated,
        );
        _loadingFiles = false;
      });
    } on Object {
      if (!valid() || request != _directoryRequest) return;
      _updateState(() {
        _loadingFiles = false;
        _listing = null;
        _filesError = '读取电脑工作区目录失败，请确认当前连接正常';
      });
    }
  }

  ValueChanged<SessionAttachmentItem> _materialAction(
    _RenderedMaterials? lease,
    ValueChanged<SessionAttachmentItem> act,
  ) => (SessionAttachmentItem item) {
    if (!mounted ||
        _tabController.current != RemoteDetailTabKind.files ||
        ModalRoute.of(context)?.isCurrent == false ||
        !_materialAccess.allows(lease, item)) {
      return;
    }
    act(item);
  };

  void _onTabControllerChanged() {
    if (!_ready || !mounted) return;
    setState(() {});
  }

  void _onTranscriptChanged() {
    if (!mounted) return;
    _syncCapabilities();
    setState(() {});
  }

  /// 依据会话与投影刷新条件标签能力。
  void _syncCapabilities() {
    final bool dispatch = _detectDispatch();
    final bool pluginPlan = _detectPluginPlan();
    final bool subagents = _detectSubagents();
    if (dispatch == _hasDispatch &&
        pluginPlan == _hasPluginPlan &&
        subagents == _hasSubagents) {
      return;
    }
    _hasDispatch = dispatch;
    _hasPluginPlan = pluginPlan;
    _hasSubagents = subagents;
    _visibleTabs = _tabController.visibleTabs(
      hasDispatch: dispatch,
      hasPluginPlan: pluginPlan,
      hasSubagents: subagents,
    );
  }

  /// 会话内出现派发记录即认为具备子代理能力。
  ///
  /// 派发记录指真正派生子智能体或子会话的证据：subagent、team 与
  /// tool-workflow 前缀的事件、[_dispatchToolNames] 里的工具调用、工具结果
  /// 元数据里的 dispatched 字段。普通工具调用的 TraceSpan.dispatched 只是
  /// 「这次调用已发出」的时间戳，不能当作派发记录。
  bool _detectDispatch() {
    for (final SessionLogEvent event in widget.transcript.events) {
      final String type = event.type;
      if (_dispatchEventPrefixes.any(type.startsWith)) return true;
    }
    for (final ChatItem item in widget.transcript.items) {
      if (item is! ToolChatItem) continue;
      if (_dispatchToolNames.contains(item.name)) return true;
      final Object? meta = item.meta;
      if (meta is Map && meta.containsKey('dispatched')) return true;
    }
    return false;
  }

  /// 会话内出现插件计划事件即认为具备插件能力。
  ///
  /// 两类证据：插件钩子事件（hook/invoked、hook/result）且载荷提到插件；
  /// 插件自身写入的会话事件（plugin:<插件名>/<事件>）。
  bool _detectPluginPlan() {
    for (final SessionLogEvent event in widget.transcript.events) {
      if (_pluginEventPrefixes.any(event.type.startsWith)) return true;
      if (!_pluginEventTypes.contains(event.type)) continue;
      if (_payloadMentionsPlugin(event.data)) return true;
    }
    return false;
  }

  bool _payloadMentionsPlugin(Map<Object?, Object?> data) {
    for (final Object? value in data.values) {
      if (value == null) continue;
      if (value.toString().toLowerCase().contains('plugin')) return true;
    }
    return false;
  }

  /// 子智能体目录或协作任务板非空即认为具备子代理能力。
  bool _detectSubagents() {
    if (_subagents.isNotEmpty) return true;
    if (_team != null &&
        (_team!.members.isNotEmpty || _team!.tasks.isNotEmpty)) {
      return true;
    }
    final List<SubagentCatalogEntry>? catalog =
        widget.transcript.projections.subagentCatalog;
    if (catalog != null && catalog.isNotEmpty) return true;
    return false;
  }

  void _loadForTab(RemoteDetailTabKind tab) {
    switch (tab) {
      case RemoteDetailTabKind.files:
        if (_listing == null && !_loadingFiles) {
          unawaited(_loadDirectory(_currentPath));
        }
        if (_materialAccess.needsInitialRead) {
          unawaited(_loadMaterials());
        }
      case RemoteDetailTabKind.progress:
        if (!_loadingGoal) {
          unawaited(_refreshGoalProjection());
        }
      case RemoteDetailTabKind.subagents:
        if (!_loadingSubagents) {
          unawaited(_refreshSubagents());
        }
      case RemoteDetailTabKind.trace:
      case RemoteDetailTabKind.changes:
      case RemoteDetailTabKind.context:
      case RemoteDetailTabKind.plugins:
        break;
    }
  }

  static String _tabLabel(RemoteDetailTabKind tab) {
    return switch (tab) {
      RemoteDetailTabKind.trace => '轨迹',
      RemoteDetailTabKind.changes => '改动',
      RemoteDetailTabKind.files => '文件',
      RemoteDetailTabKind.progress => '进度',
      RemoteDetailTabKind.context => '上下文',
      RemoteDetailTabKind.subagents => '子代理',
      RemoteDetailTabKind.plugins => '插件',
    };
  }

  late final RemoteOpenFilePreview _defaultPreviewOpener =
      buildDefaultRemoteFilePreviewOpener();

  RemoteOpenFilePreview? get _effectivePreviewOpener =>
      widget.onOpenFilePreview ??
      RemoteFilePreviewBridge.defaultOpener ??
      (AppRuntimeContainer.instance.remoteSessionPort != null
          ? _defaultPreviewOpener
          : null);

  void _openSpan(TraceSpan span) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => RemoteStepDetailPage(
          span: span,
          modelSegment: span.kind == TraceKind.model
              ? ModelSegment.fromSpan(span)
              : null,
          sessionId: widget.sessionId,
          hostId: widget.gateway.activeHostId ?? '',
          cwd: widget.transcript.header?.cwd,
          onOpenFilePreview: _effectivePreviewOpener,
          onQuote: widget.onQuote,
          workbenchRoute: widget.workbenchRoute,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final RemoteDetailTabKind current = _tabController.current;
    final Set<RemoteDetailTabKind> selected = _visibleTabs.contains(current)
        ? <RemoteDetailTabKind>{current}
        : <RemoteDetailTabKind>{};
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '会话详情',
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: <AppOverflowMenuItem>[
              AppOverflowMenuItem(
                icon: AppIcons.gitBranch,
                label: '子代理',
                onTap: () => unawaited(_openSubagents()),
              ),
            ],
          ),
          AppSegmentedControl<RemoteDetailTabKind>(
            segments: <SegmentItem<RemoteDetailTabKind>>[
              for (final RemoteDetailTabKind tab in _visibleTabs)
                SegmentItem<RemoteDetailTabKind>(
                  value: tab,
                  label: _tabLabel(tab),
                ),
            ],
            selected: selected,
            onSelectionChanged: (Set<RemoteDetailTabKind> next) {
              if (next.isEmpty) return;
              final RemoteDetailTabKind tab = next.first;
              if (_tabController.select(tab)) {
                _loadForTab(tab);
              }
            },
            placement: SegmentedPlacement.subToolbar,
          ),
          Expanded(child: _buildTabBody(current)),
        ],
      ),
    );
  }

  /// 打开当前详情会话的子代理列表页。
  Future<void> _openSubagents() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteSubagentListPage(
          sessionId: widget.sessionId,
          gateway: widget.gateway,
          parentSessionTitle: widget.sessionTitle,
        ),
      ),
    );
  }

  Widget _buildTabBody(RemoteDetailTabKind tab) {
    switch (tab) {
      case RemoteDetailTabKind.trace:
        return _buildTraceTab(onOpenSpan: (span) => _openSpan(span));
      case RemoteDetailTabKind.changes:
        return _buildChangesTab();
      case RemoteDetailTabKind.files:
        return _buildFilesTab();
      case RemoteDetailTabKind.progress:
        return _buildProgressTab();
      case RemoteDetailTabKind.context:
        return _buildContextTab();
      case RemoteDetailTabKind.subagents:
        return _buildSubagentsTab();
      case RemoteDetailTabKind.plugins:
        return _buildPluginsTab();
    }
  }
}

/// 插件计划相关事件类型：插件钩子与插件自身的会话事件。
const Set<String> _pluginEventTypes = <String>{'hook/invoked', 'hook/result'};

/// 插件事件的类型前缀（宿主与插件约定：plugin:<插件名>/<事件>）。
const List<String> _pluginEventPrefixes = <String>['plugin:'];

/// 派发记录的事件前缀：真正派生过子智能体或子会话的会话事件。
const List<String> _dispatchEventPrefixes = <String>[
  'subagent/',
  'team/',
  'tool-workflow/',
];

/// 派发记录的工具名：这些工具调用本身即派生子智能体或子会话。
const Set<String> _dispatchToolNames = <String>{
  'subagent',
  'subagent_fork',
  'session_dispatch',
  'session_message',
};
