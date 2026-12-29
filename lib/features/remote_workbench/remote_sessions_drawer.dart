/// 远控工作台会话抽屉（v1.7-W2 六段结构）。
///
/// 契约依据：docs/spec/08-界面与在场.md §8.17.2（会话抽屉表）、§8.17.7（状态与
/// 文案）、§8.17.8（视觉与无障碍）与任务书 §4.1。
///
/// 六段自上而下：品牌区（主机胶囊 + 唯一新建按钮）、工作区入口（一行，点开竖向
/// 列表去选）、筛选行、固定入口段、会话列表（今天/昨天/本周/更早）、底部
/// （主机管理、连接详情）。
///
/// 抽屉自己持有数据：入参只有 RemoteWorkbenchGateway，打开期间每 15 秒做一次
/// 增量刷新，失败静默保留原列表（不弹错、不清空）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../remote/host_link.dart';
import '../../remote/relay_models.dart';
import '../../remote/remote_drawer_layout_store.dart';
import '../../remote/unread_watermark_store.dart';
import 'remote_shell_drawer.dart';
import 'drawer/remote_drawer_footer.dart';
import 'drawer/remote_drawer_recovery.dart';
import 'drawer/remote_drawer_source.dart';
import 'drawer/remote_drawer_family_logic.dart';
import 'drawer/remote_drawer_pickers.dart';
import 'drawer/remote_drawer_row_actions.dart';
import 'drawer/remote_drawer_session_list.dart';
import 'drawer/remote_drawer_session_rows.dart' show RemoteDrawerRetainedRead;
import 'drawer/remote_drawer_top_bar.dart';
import 'drawer/remote_drawer_workspace_drag.dart';
import 'drawer/remote_drawer_workspace_layout.dart';
import 'remote_detail_widgets.dart';
import 'remote_workbench_models.dart';

export 'drawer/remote_drawer_family_logic.dart'
    show
        RemoteFamilyChildSlice,
        RemoteSessionFamilyGroup,
        buildRemoteSessionFamilies,
        extractActiveRemoteHandoffChain,
        formatRemoteSessionMark,
        formatRemoteSessionRowTime,
        kRemoteDrawerChildLimitAll,
        kRemoteDrawerDefaultVisibleChildCount,
        kRemoteDrawerRefreshInterval,
        kRemoteDrawerRowHeightSingleLine,
        kRemoteDrawerRowHeightTwoLine,
        nextRemoteFamilyChildLimit,
        requiredRemoteChildWatermark,
        sliceRemoteFamilyChildren;
export 'drawer/remote_drawer_session_rows.dart'
    show RemoteDrawerChildFoldToggle;
export 'drawer/remote_handoff_arc_overlay.dart' show RemoteSessionBranchGuide;

part 'drawer/remote_drawer_reads.dart';

/// 远控工作台会话抽屉。
class RemoteSessionsDrawer extends StatefulWidget {
  const RemoteSessionsDrawer({
    super.key,
    required this.gateway,
    required this.activeSessionId,
    required this.onSelectSession,
    required this.onNewSession,
    this.onNewSessionInWorkspace,
    required this.onOpenSearch,
    required this.onOpenWorkspaceManage,
    required this.onOpenToolbox,
    required this.onOpenJobs,
    required this.onOpenHosts,
    this.onOpenConnectionDetails,
    this.onOpenTransfer,
    this.onStopAll,
    this.openListenable,
    this.liveJobCount,
    this.onSnapshotLoaded,
    this.layoutStore,
    this.watermarks,
    this.onOpenFilePreview,
    this.onInsertReference,
  });

  /// 数据与动作都走这个网关（抽屉自己拉列表、自己做置顶/分叉/归档）。
  final RemoteWorkbenchGateway gateway;

  /// 当前选中的会话 id（用于行高亮）。
  final String? activeSessionId;

  /// 点会话行：切到该会话（就地切换，不压栈）。
  final ValueChanged<String> onSelectSession;

  /// 品牌区唯一新建按钮：点一次即建默认工作区会话。
  final VoidCallback onNewSession;

  /// 新建时把抽屉当前筛选的工作区一并带进草稿；为空时退回 [onNewSession]。
  final ValueChanged<String?>? onNewSessionInWorkspace;

  /// 固定入口：搜索。
  final VoidCallback onOpenSearch;

  /// 固定入口与工作区切换器的「管理」：工作区管理页。
  final VoidCallback onOpenWorkspaceManage;

  /// 电脑工具箱入口。
  ///
  /// 契约 §8.17.2 的品牌行只留「主机胶囊 + 搜索钮 + 新会话主钮」，工具箱不再占
  /// 抽屉顶部位置；入口仍在顶栏右槽「更多」菜单里（页面装配时一并传入，保留该
  /// 参数是为了不打断既有调用方与页面接线）。
  final VoidCallback onOpenToolbox;

  /// 固定入口：后台任务。
  final VoidCallback onOpenJobs;

  /// 后台任务入口的「运行中」数量徽标；null 表示尚未读到列表，不显示徽标。
  ///
  /// 只报电脑端真给到的数量，读不到就留空，不按 0 冒充「没有任务在跑」。
  final int? liveJobCount;

  /// 品牌区主机胶囊与底部「主机管理」：主机清单。
  final VoidCallback onOpenHosts;

  /// 底部「连接详情」：链路与测速。为空时与 onOpenHosts 合并为一项。
  final VoidCallback? onOpenConnectionDetails;

  /// 导出与跨电脑转移（长按会话行的动作之一；为空时不显示该行）。
  final VoidCallback? onOpenTransfer;

  /// 停掉全部在途任务。
  ///
  /// 底栏只放「电脑名 + 后台任务 + 主机管理 + 连接详情 + 连通胶囊」，这条全局
  /// 破坏性动作留在顶栏右槽「更多」菜单垫底；参数保留以免打断页面接线。
  final VoidCallback? onStopAll;

  /// 抽屉是否处于打开状态（由外壳手势宿主驱动）。
  ///
  /// 为空时按「一直打开」处理（单测直接挂抽屉时用）。打开期间才跑 15 秒增量
  /// 刷新，关闭后立刻停表，避免后台空转。
  final ValueListenable<bool>? openListenable;

  /// 抽屉拉到最新快照后回传页面，保证顶栏切换弹窗与左侧列表标题始终同源同步。
  final ValueChanged<RemoteDrawerSnapshot>? onSnapshotLoaded;

  /// 布局存储注入点（折叠记忆与拖拽顺序）。
  ///
  /// 单测要断言「拖拽路径一次都没写」时 injected 一个计数桩；缺省按真实偏好读写。
  final RemoteDrawerLayoutStore? layoutStore;

  @visibleForTesting
  final UnreadWatermarkStore? watermarks;

  /// 只读传入素材的预览回调。
  final RemoteOpenFilePreview? onOpenFilePreview;

  /// 只读传入素材的「插入引用」回调（按目标会话与 `@path` 回填）。
  final void Function(String sessionId, String mention)? onInsertReference;

  @override
  State<RemoteSessionsDrawer> createState() => _RemoteSessionsDrawerState();
}

class _RemoteSessionsDrawerState extends State<RemoteSessionsDrawer>
    with WidgetsBindingObserver {
  RemoteDrawerSnapshot? _accepted;
  RemoteDrawerSource? _boundSource;
  RemoteWorkbenchGateway? _boundGateway;
  int _targetRevision = 0;
  final _targetChanges = ValueNotifier<int>(0);
  late RemoteDrawerRenameTitles _renameTitles = RemoteDrawerRenameTitles(
    _applyConfirmedTitles,
  );
  int _directorySeq = 0;
  int _networkSeq = 0;
  int _viewRevision = 0;
  int? _foregroundRead;
  _DrawerRead? _pendingRead;
  StreamSubscription<HostLinkState>? _linkSubscription;
  late final UnreadWatermarkStore _watermarks =
      widget.watermarks ?? UnreadWatermarkStore();
  RemoteDrawerFilterSet _filter = RemoteDrawerFilterSet.all;
  String? _workspaceId;
  final ScrollController _listScrollController = ScrollController();

  /// 折叠记忆（持久化）+ 用户顺序 + 总览态拖拽：装配细节都在 drawer 里的
  /// `remote_drawer_workspace_layout.dart`，这里只持有一个对象。
  late final RemoteDrawerWorkspaceLayoutController _layout =
      RemoteDrawerWorkspaceLayoutController(
        store: widget.layoutStore ?? RemoteDrawerLayoutStore(),
        scrollController: _listScrollController,
        stackKey: _listStackKey,
        onSetState: (VoidCallback fn) {
          if (mounted) setState(fn);
        },
        onPanelVerticalLock: _lockPanelVerticalDrag,
      );
  final GlobalKey _listStackKey = GlobalKey();
  final Map<String, GlobalKey> _handoffRowKeys = <String, GlobalKey>{};
  bool _activeSectionExpanded = true;
  bool _showArchived = false;
  bool _refreshFailed = false;
  Timer? _ticker;

  /// 底栏连通胶囊用的已测传输路径（lan / p2p / turn / relay 的原始短名）。
  ///
  /// 只存网关实测给到的值：测不到就保持 null，胶囊如实显示「未测量」，绝不编造。
  String? _networkPath;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.openListenable?.addListener(_onOpenChanged);
    _observeLink();
    _syncSource();
    unawaited(_load());
    // 抽屉一打开就取一次连通路径，与列表首刷同一拍，不让底栏空着等 15 秒。
    unawaited(_refreshNetwork());
    _syncTicker();
  }

  @override
  void didUpdateWidget(RemoteSessionsDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.openListenable != widget.openListenable) {
      oldWidget.openListenable?.removeListener(_onOpenChanged);
      widget.openListenable?.addListener(_onOpenChanged);
      _syncTicker();
    }
    // 换了网关（页面重建或切主机）就立刻按新链路取一次路径，别让底栏胶囊
    // 挂着上一台电脑的旧值等下一个 15 秒拍。
    if (!identical(oldWidget.gateway, widget.gateway)) _observeLink();
    if (_syncSource() || !identical(oldWidget.gateway, widget.gateway)) {
      unawaited(_load());
      unawaited(_refreshNetwork());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _targetChanges.dispose();
    _layout.dispose();
    _ticker?.cancel();
    unawaited(_linkSubscription?.cancel());
    _listScrollController.dispose();
    widget.openListenable?.removeListener(_onOpenChanged);
    super.dispose();
  }

  void _onOpenChanged() {
    _syncTicker();
    if (!_isOpen) {
      // 抽屉被关掉（含硬件返回）时取消在途拖拽：不能挂 onClosed，那个回调已被页面占用。
      _layout.cancelDrag();
      return;
    }
    unawaited(_load(silent: true));
    unawaited(_refreshNetwork());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 退到后台时拖拽状态没法复位：直接取消并退出总览态。
    if (state != AppLifecycleState.resumed) _layout.cancelDrag();
  }

  bool get _isOpen => widget.openListenable?.value ?? true;

  /// 链路状态（底栏「重连中」用）。
  ///
  /// 窄接口里 [RemoteWorkbenchGateway.linkState] 是必备成员，但既有测试假实现与
  /// 更早的注入实现未必给出该成员；取不到就退回 [HostLinkState.idle]，底栏按
  /// 「未连接 / 已连接 + 实测路径」如实显示，不让整块抽屉因为一个装饰性状态崩掉。
  HostLinkState get _linkState {
    try {
      return widget.gateway.linkState;
    } on Object {
      return HostLinkState.idle;
    }
  }

  /// 打开期间每 15 秒一次静默增量刷新；关闭即停表。
  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    if (!_isOpen) return;
    _ticker = Timer.periodic(kRemoteDrawerRefreshInterval, (_) {
      unawaited(_load(silent: true, pollTitles: true));
      unawaited(_refreshNetwork());
    });
  }

  /// 折叠/展开点击：总览态里一律吞掉（`InkWell` 的 tap 识别器压不住长按）。
  void _toggleGroup(String wsKey) {
    if (_source != null && _source == _boundSource) _layout.toggle(wsKey);
  }

  /// 长按工作区头进总览态（筛选态与不足两个可拖工作区由控制器挡掉）。
  void _beginWorkspaceDrag(String workspaceId, Offset down, Offset now) {
    if (_source == null || _source != _boundSource) return;
    _layout.beginDrag(
      workspaceId,
      down,
      now,
      treeMode: _filter.isAll,
      hasActiveFilter: _hasActiveFilter,
    );
  }

  /// 拖拽期间压住面板内的横向开合（解除放在 PointerUp 之后一帧）。
  void _lockPanelVerticalDrag(bool locked) {
    RemoteShellDrawerHost.maybeStateOf(context)?.lockPanelVerticalDrag(locked);
  }

  bool get _hasActiveFilter =>
      !_filter.isAll || _workspaceId != null || _showArchived;

  void _clearFilters() {
    setState(() {
      _filter = RemoteDrawerFilterSet.all;
      _workspaceId = null;
      _showArchived = false;
    });
  }

  void _openRowActions(RemoteSessionSummary s) {
    final int target = _targetRevision;
    final RemoteDrawerSource? source = _source;
    if (source == null || !_containsPaintedSession(s)) return;
    bool current() => mounted && target == _targetRevision && _source == source;
    unawaited(
      openRemoteDrawerRowActions(
        context: context,
        session: s,
        gateway: source.gateway,
        isCurrent: current,
        renameTitles: _renameTitles,
        targetChanges: _targetChanges,
        onReloadSilent: () async {
          if (current()) await _load(silent: true);
        },
        onSelectSession: (String id) {
          if (current()) widget.onSelectSession(id);
        },
        onOpenTransfer:
            widget.onOpenTransfer == null ||
                widget.activeSessionId != s.sessionId
            ? null
            : () {
                if (current() && widget.activeSessionId == s.sessionId) {
                  widget.onOpenTransfer?.call();
                }
              },
        onInsertReference: widget.onInsertReference,
        filePreviewOpener:
            widget.onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener,
      ),
    );
  }

  void _openExtraFilterSheet() {
    final gateway = widget.gateway;
    final source = _source;
    final int target = _targetRevision;
    bool current() =>
        mounted &&
        identical(gateway, widget.gateway) &&
        source == _source &&
        target == _targetRevision;
    unawaited(
      openRemoteDrawerExtraFilterSheet(
        context,
        getFilter: () => _filter,
        getShowArchived: () => _showArchived,
        onToggleAttachments: () {
          if (!current()) return;
          setState(() {
            _filter = _filter.copyWith(hasAttachments: !_filter.hasAttachments);
          });
        },
        onToggleReadOnly: () {
          if (!current()) return;
          setState(() {
            _filter = _filter.copyWith(readOnly: !_filter.readOnly);
          });
        },
        onToggleShowArchived: () {
          if (!current()) return;
          final bool next = !_showArchived;
          setState(() => _showArchived = next);
          if (next) unawaited(_load());
        },
        onOpenWorkspaceManage: () {
          if (current()) widget.onOpenWorkspaceManage();
        },
        onMarkAllRead: () {
          if (current()) unawaited(_markAllVisibleRead());
        },
      ),
    );
  }

  List<String> _resolveWorkspaceHandoffChain(
    List<RemoteDrawerWorkspaceBucket> buckets,
  ) {
    final List<RemoteSessionSummary> visibleRoots = <RemoteSessionSummary>[
      for (final RemoteDrawerWorkspaceBucket ws in buckets)
        if (!_layout.persistedCollapsedKeys.contains('ws:${ws.workspaceId}'))
          for (final RemoteSessionFamilyGroup g in ws.families) g.parent,
    ];
    return extractActiveRemoteHandoffChain(
      activeSessionId: widget.activeSessionId,
      visibleRootSessions: visibleRoots,
      handoffForward: _snapshot.handoffForward,
    );
  }

  void _change(VoidCallback fn) => setState(fn);

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteDrawerSource? source = _source;
    final bool sourceMatches = source != null && source == _boundSource;
    final bool connected = widget.gateway.isConnected;
    final bool known = sourceMatches && _accepted != null;
    final int viewRevision = _viewRevision;
    final List<RemoteWorkspacePreference> prefs =
        _snapshot.workspacePreferences;
    final List<RemoteSessionSummary> scoped = scopeRemoteDrawerEntries(
      _snapshot.entries,
      workspaceId: _workspaceId,
      showArchived: _showArchived,
      subagentSessionIds: _snapshot.subagentSessionIds,
    );
    final List<({String label, int index, int count})> filterCounts =
        countRemoteDrawerFilters(scoped);
    final List<RemoteSessionSummary> visible = sortVisibleRemoteDrawerEntries(
      scoped,
      _filter,
    );
    final bool isTreeMode = _filter.isAll;

    List<RemoteDrawerWorkspaceBucket> workspaceBuckets =
        const <RemoteDrawerWorkspaceBucket>[];
    List<String> handoffChain = const <String>[];

    if (isTreeMode) {
      final List<RemoteSessionFamilyGroup> families =
          buildRemoteSessionFamilies(
            visible,
            subagentSessionIds: _snapshot.subagentSessionIds,
          );
      workspaceBuckets = groupRemoteDrawerFamiliesByWorkspace(
        families,
        prefs,
        order: _layout.order,
      );
      handoffChain = _resolveWorkspaceHandoffChain(workspaceBuckets);
    } else {
      workspaceBuckets = groupRemoteDrawerFlatByWorkspace(
        visible,
        prefs,
        order: _layout.order,
      );
    }

    final bool overview = sourceMatches && _layout.overview;
    // 总览态期间用冻结桶：15 秒刷新不换序；无归属兜底桶不是工作区，不进总览。
    final List<RemoteDrawerWorkspaceBucket> bucketsForView = overview
        ? <RemoteDrawerWorkspaceBucket>[
            for (final RemoteDrawerWorkspaceBucket b in _layout.frozenBuckets)
              if (b.rawWorkspaceId.isNotEmpty) b,
          ]
        : workspaceBuckets;
    _layout.lastBuckets = workspaceBuckets;
    final Set<String> collapsedGroups = _layout.renderCollapsedGroups(
      bucketsForView,
    );
    final RemoteDrawerWorkspaceDragBinding drag = _layout.binding(
      buckets: bucketsForView,
      onStart: (workspace, down, now) {
        if (viewRevision == _viewRevision && source == _source) {
          _beginWorkspaceDrag(workspace, down, now);
        }
      },
    );
    if (!overview) _schedulePendingDirectory();
    final Widget sessionList = RemoteDrawerSessionList(
      loading: !known && (!_refreshFailed || !sourceMatches),
      loadError: null,
      hasAnySessions: _snapshot.sessions.isNotEmpty,
      isTreeMode: isTreeMode,
      hasActiveFilter: _hasActiveFilter,
      activeSessionId: sourceMatches ? widget.activeSessionId : null,
      activeSectionExpanded: _activeSectionExpanded,
      collapsedGroups: collapsedGroups,
      overview: overview,
      workspaceDrag: drag,
      workspacePreferences: prefs,
      activeFamilyGroups: const <RemoteSessionFamilyGroup>[],
      idleFamilyBuckets:
          const <({String label, List<RemoteSessionFamilyGroup> groups})>[],
      handoffChain: handoffChain,
      handoffRowKeys: _handoffRowKeys,
      listStackKey: _listStackKey,
      listScrollController: _listScrollController,
      activeFlatEntries: const <RemoteSessionSummary>[],
      idleFlatBuckets:
          const <({String label, List<RemoteSessionSummary> rows})>[],
      workspaceBuckets: bucketsForView,
      openListenable: widget.openListenable,
      onRetryLoad: _retryDirectory,
      onClearFilters: _clearFilters,
      onToggleActiveSection: () =>
          setState(() => _activeSectionExpanded = !_activeSectionExpanded),
      onToggleGroup: (workspace) {
        if (viewRevision == _viewRevision && source == _source) {
          _toggleGroup(workspace);
        }
      },
      onSelectSession: (row) =>
          _selectPaintedSession(row, viewRevision, source),
      onOpenRowActions: (row) {
        if (viewRevision == _viewRevision && source == _source) {
          _openRowActions(row);
        }
      },
      truncation: _snapshot.truncation,
    );
    final Widget body;
    if (_linkState == HostLinkState.reconnecting) {
      body = RemoteDrawerRecovery.reconnecting(
        host: widget.gateway.activeHostName,
      );
    } else if (_linkState == HostLinkState.connecting) {
      body = const RemoteDrawerRecovery.connecting();
    } else if (!connected) {
      body = RemoteDrawerRecovery.chooseHost(onOpenHosts: widget.onOpenHosts);
    } else if (source == null) {
      body = RemoteDrawerRecovery.unverified(onOpenHosts: widget.onOpenHosts);
    } else if (sourceMatches && _refreshFailed && _snapshot.sessions.isEmpty) {
      body = RemoteDrawerRecovery.readFailed(
        host: widget.gateway.activeHostName,
        onRetry: _retryDirectory,
        retrying: _foregroundRead != null,
      );
    } else {
      // The explanation follows the filter counts and qualifies the list
      // below. The keyed list keeps its state when the note enters or leaves.
      final bool retainingLastRead = known && _refreshFailed;
      body = Column(
        children: <Widget>[
          if (retainingLastRead)
            RemoteDrawerStaleNotice(
              onRetry: _retryDirectory,
              retrying: _foregroundRead != null,
            ),
          Expanded(
            key: const ValueKey<String>('remote.drawer.sessionListRegion'),
            child: RemoteDrawerRetainedRead(
              retainingLastRead: retainingLastRead,
              child: sessionList,
            ),
          ),
        ],
      );
    }

    return Material(
      color: tokens.drawerSurface,
      child: SafeArea(
        right: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            RemoteDrawerTopBar(
              counts: filterCounts,
              primaryIndex: _filter.primaryIndex,
              hasExtraFilter:
                  _filter.hasAttachments || _filter.readOnly || _showArchived,
              // 总览态期间顶栏筛选与新建入口一律吞掉：切筛选会让树形语义失效。
              onSelectPrimary: overview
                  ? (int _) {}
                  : (int idx) =>
                        setState(() => _filter = _filter.selectPrimary(idx)),
              onOpenSearch: widget.onOpenSearch,
              onOpenExtraFilters: overview ? () {} : _openExtraFilterSheet,
              onNewSession: overview
                  ? () {}
                  : () {
                      final ValueChanged<String?>? inWorkspace =
                          widget.onNewSessionInWorkspace;
                      if (inWorkspace != null) {
                        inWorkspace(_workspaceId);
                      } else {
                        widget.onNewSession();
                      }
                    },
            ),
            const RemoteDivider(),
            Expanded(child: body),
            RemoteDrawerFooter(
              hostName: widget.gateway.activeHostName,
              connected: connected,
              linkState: _linkState,
              networkPath: sourceMatches ? _networkPath : null,
              liveJobCount: sourceMatches ? widget.liveJobCount : null,
              onOpenJobs: widget.onOpenJobs,
              onOpenHosts: widget.onOpenHosts,
              onOpenConnectionDetails: widget.onOpenConnectionDetails,
            ),
          ],
        ),
      ),
    );
  }
}
