/// 电脑工作台通过抽屉切换会话，标题进入详情，路径标签查看连接状态。
/// 断线保留会话内容。切换服务时重建抽屉、消息和输入区，隔离不同电脑的状态。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/material.dart';

import '../../app/back_dispatcher.dart';
import '../../app/runtime/app_runtime_container.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../remote/relay_backend_adapter.dart' show RemoteRelayBackend;
import '../../remote/relay_models.dart';
import '../../remote/remote_diagnostics.dart';
import '../../remote/remote_session_port.dart';
import '../../remote/stream_lease_ledger.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_toast.dart';
import '../../worker/mission_board/remote_workbench_ack_bridge.dart';
import 'drawer/remote_drawer_source.dart';
import 'preview/remote_file_preview_wiring.dart';
import 'remote_connection_page.dart';
import 'remote_draft_recovery_page.dart';
import 'remote_jobs_page.dart';
import 'remote_network_details_sheet.dart';
import 'remote_search_access.dart';
import 'remote_search_page.dart';
import 'remote_session_detail_page.dart';
import 'remote_session_picker.dart';
import 'remote_session_transfer_sheet.dart';
import 'remote_subagent_list_page.dart';
import 'remote_sessions_drawer.dart';
import 'remote_shell_drawer.dart';
import 'remote_toolbox_page.dart';
import 'remote_workbench_models.dart';
import 'workbench/remote_workbench_body.dart';
import 'workbench/remote_workbench_controller.dart';
import 'workbench/remote_workbench_pickers.dart';
import 'workbench/remote_new_session_flow.dart';
import 'workbench/remote_workspace_manage_flow.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'workbench/remote_workbench_network_details.dart';
part 'workbench/remote_drawer_routes.dart';

/// 电脑会话主工作台。
class RemoteWorkbenchPage extends StatefulWidget {
  const RemoteWorkbenchPage({
    super.key,
    this.initialSessionId,
    this.gateway,
    this.portProvider,
    this.onOpenFilePreview,
    this.onMissionUserAction,
    @visibleForTesting this.debugState,
  });

  /// 可选直接打开的远端会话 ID。
  final String? initialSessionId;

  /// 测试注入用网关；为空时自动基于 `AppRuntimeContainer.instance.remoteSessionPort` 构建。
  final RemoteWorkbenchGateway? gateway;

  /// 可选端口提供方；用于测试注入。
  final RemoteSessionPort? Function()? portProvider;

  /// 可选文件直览打开回调；缺省直连 W2-A `RemoteFilePreviewLauncher`。
  final RemoteOpenFilePreview? onOpenFilePreview;

  /// 用户在远控工作台查看/发送/审批/回答/停止时的任务水位线同步钩子（供 W3 接线）。
  final RemoteMissionUserActionCallback? onMissionUserAction;

  /// 仅用于模拟器视觉取证的七态快照，release 构建不产生行为差异。
  final RemoteWorkbenchDebugState? debugState;

  @override
  State<RemoteWorkbenchPage> createState() => _RemoteWorkbenchPageState();
}

class _RemoteWorkbenchPageState extends State<RemoteWorkbenchPage>
    with BackHandlerMixin<RemoteWorkbenchPage>, WidgetsBindingObserver {
  GlobalKey<RemoteShellDrawerHostState> _shellKey =
      GlobalKey<RemoteShellDrawerHostState>();

  /// 抽屉是否展开（驱动顶栏菜单键语义与 15 秒增量刷新）。
  final ValueNotifier<bool> _drawerOpen = ValueNotifier<bool>(false);

  // Only search shares this latch across closing and reopening its route.
  ({RemoteDrawerSource source, RemoteSearchAccess access})? _searchAccess;
  late RemoteWorkbenchController _controller;
  RemoteSessionPort? _boundPort;
  RemoteSessionPort? get _currentPort => widget.portProvider == null
      ? AppRuntimeContainer.instance.remoteSessionPort : widget.portProvider!();

  RemoteWorkbenchController _newController(String? initial) => RemoteWorkbenchController(
    initialSessionId: initial,
    injectedGateway: widget.gateway,
    portProvider: widget.portProvider,
    onMissionUserAction:
        widget.onMissionUserAction ??
        RemoteMissionUserActionBridge.defaultHandler ??
        buildRemoteWorkbenchMissionAckHandler(),
  );

  late final RemoteOpenFilePreview _defaultFilePreviewOpener =
      buildDefaultRemoteFilePreviewOpener(portProvider: widget.portProvider);

  RemoteOpenFilePreview get _effectiveFilePreviewOpener =>
      widget.onOpenFilePreview ??
      RemoteFilePreviewBridge.defaultOpener ??
      _defaultFilePreviewOpener;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _controller = _newController(widget.initialSessionId);
    _boundPort = _currentPort;
    if (widget.gateway == null && widget.portProvider == null) {
      AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(_rebindPort);
    }
    // 初始会话标识只用于导航：正文尚未上屏，不能当作「用户正在看」。
    _controller.initGateway();
    final RemoteWorkbenchDebugState? dbg = widget.debugState;
    if (dbg == null) {
      unawaited(_controller.bootstrap());
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _controller.applyDebugState(dbg);
      });
    }
  }

  void _rebindPort() {
    if (!mounted ||
        widget.gateway != null ||
        identical(_boundPort, _currentPort)) {
      return;
    }
    _boundPort = _currentPort;
    _controller.dispose();
    _drawerOpen.value = false;
    setState(() {
      _shellKey = GlobalKey<RemoteShellDrawerHostState>();
      _controller = _newController(null)..initGateway();
    });
    unawaited(_controller.bootstrap());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 被别的页面盖住（弹窗/抽屉/详情页）时不算在看；返回后恢复。
    _controller.setRouteCovered(!(ModalRoute.of(context)?.isCurrent ?? true));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(TtsReadAloudController.shared.stopForLifecycle());
    }
    _controller.handleAppLifecycleState(state);
  }

  @override
  void dispose() {
    unawaited(TtsReadAloudController.shared.stopForLifecycle());
    WidgetsBinding.instance.removeObserver(this);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(_rebindPort);
    _controller.dispose();
    _drawerOpen.dispose();
    super.dispose();
  }

  /// 抽屉打开时先收抽屉，不直接退页（契约 08 §8.17.1 返回逐层回退）。
  @override
  bool handleBack() {
    if (!_drawerOpen.value) return false;
    _closeDrawer();
    return true;
  }

  Future<void> _openSessionPicker() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    if (gw == null || !gw.isConnected) {
      AppToast.show(context, message: '电脑还没连上，先连上再切会话');
      return;
    }
    final controller = _controller;
    final RemoteDrawerSource? source = controller.currentDrawerSource;
    if (source == null) return;
    bool current() =>
        mounted &&
        identical(controller, _controller) &&
        source == controller.currentDrawerSource;
    final List<RemoteSessionSummary> sessions =
        controller.drawer.entries
            .where((RemoteSessionSummary s) => !s.isArchived)
            .toList()
          ..sort((RemoteSessionSummary a, RemoteSessionSummary b) {
            if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
            return b.updatedAt.compareTo(a.updatedAt);
          });
    await showRemoteSessionPicker(
      context,
      sessions: sessions,
      activeSessionId: _controller.activeSessionId,
      subagentSessionIds: _controller.drawer.subagentSessionIds,
      onSelect: (String sessionId) {
        if (!current() || sessionId == controller.activeSessionId) return;
        unawaited(_controller.openSession(sessionId));
      },
      onOpenDetail: _controller.activeSessionId == null
          ? null
          : () {
              if (current()) unawaited(_openSessionDetail());
            },
      onNewSession: () {
        if (current()) unawaited(_createSessionQuick());
      },
    );
  }

  Object? _openModelScope;
  int _pickerTicket = 0;
  Future<void> _openModelPicker() async {
    final scope = (page: _controller.modelPickerScope, action: _pickerTicket);
    if (_openModelScope == scope) return;
    _openModelScope = scope;
    var ticket = _pickerTicket;
    var attempts = 0;
    await showRemoteTopBarModelPicker(
      context,
      waitForExit: widget.debugState == null,
      connected: _controller.gateway?.isConnected ?? false,
      readCurrent: _controller.effectiveModelSelection,
      isCurrent: () =>
          ticket == _pickerTicket && _controller.modelPickerScope == scope.page,
      loadCatalog: () => _controller.ensureModelCatalog(force: attempts++ > 0),
      onSelect: (model) {
        ticket = ++_pickerTicket;
        return _controller.selectModel(model);
      },
    ).whenComplete(() {
      if (_openModelScope == scope) _openModelScope = null;
    });
  }
  void _openDrawer() => unawaited(_shellKey.currentState?.open());
  void _closeDrawer() => unawaited(_shellKey.currentState?.close());
  void _openDebugPhases() {
    showRemoteDebugPhasesSheet(
      context,
      gateway: _controller.gateway,
      activeSessionId: _controller.activeSessionId,
      pageBuilder: (RemoteWorkbenchDebugState debugState) =>
          RemoteWorkbenchPage(
            initialSessionId: 'debug-session',
            gateway: widget.gateway,
            portProvider: widget.portProvider,
            debugState: debugState,
          ),
    );
  }

  Future<void> _openConnectionPage() async {
    final previous = _controller;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteConnectionPage(
          portProvider: widget.portProvider,
          onOpenWorkbench: () => Navigator.of(context).pop(),
        ),
      ),
    );
    if (!mounted) return;
    _rebindPort();
    if (identical(previous,_controller)) unawaited(_controller.bootstrap());
  }

  /// 顶栏标题药丸点开：竖向会话列表，选中即切换。
  ///
  /// 数据直接取页面已持有的抽屉快照（与抽屉同源），不再单独拉一次；
  /// 列表里只放未归档会话，置顶优先、其余按最近活动倒序，与抽屉顺序一致。
  Future<void> _openSessionDetail() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    final String? sid = _controller.activeSessionId;
    if (gw == null || !gw.isConnected || sid == null) {
      AppToast.show(context, message: '请先选择一条电脑会话');
      return;
    }
    final Route<dynamic>? workbenchRoute = ModalRoute.of(context);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteSessionDetailPage(
          sessionId: sid,
          sessionTitle: _controller.currentSessionTitle(),
          transcript: _controller.transcript,
          gateway: gw,
          transcriptNotifier: _controller.transcriptRevision,
          onOpenFilePreview: _effectiveFilePreviewOpener,
          onQuote: (String text) =>
              _controller.composer.quoteIntoComposer(sid, text),
          onInsertReference: (String mention) =>
              _controller.composer.insertSkillText(sid, mention),
          workbenchRoute: workbenchRoute,
        ),
      ),
    );
  }

  Future<void> _openJobsPage() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    final String? sid = _controller.activeSessionId;
    if (gw == null || !gw.isConnected || sid == null) {
      AppToast.show(context, message: '请先选择一条电脑会话');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteJobsPage(sessionId: sid, gateway: gw),
      ),
    );
  }

  /// 打开子代理列表页（当前活跃会话的派生任务）。
  Future<void> _openSubagentsPage(String? sid) async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    if (gw == null || sid == null || sid.isEmpty) {
      AppToast.show(context, message: '请先选择一条电脑会话');
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteSubagentListPage(
          sessionId: sid,
          gateway: gw,
          parentSessionTitle: _controller.currentSessionTitle(),
        ),
      ),
    );
  }

  Future<void> _openToolboxPage() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    final String? sid = _controller.activeSessionId;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RemoteToolboxPage(
          sessionId: sid,
          gateway: gw,
          portProvider: widget.portProvider,
          onInsertSkill: sid == null
              ? null
              : (String text) => _controller.composer.insertSkillText(
                  sid,
                  text,
                ),
        ),
      ),
    );
  }

  Future<void> _openTransferSheet() async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    final String? sid = _controller.activeSessionId;
    if (gw == null || !gw.isConnected || sid == null) {
      AppToast.show(context, message: '请先选择一条电脑会话');
      return;
    }
    final RemoteSessionTransferResult? result =
        await showRemoteSessionTransferSheet(
          context,
          sessionId: sid,
          sessionTitle: _controller.currentSessionTitle(),
          transcript: _controller.transcript,
          gateway: gw,
          hosts: _controller.hosts,
        );
    if (!mounted || result?.newSessionId == null) return;
    await _controller.refreshDrawerAndNetwork();
    unawaited(_controller.openSession(result!.newSessionId!));
    if (mounted) {
      AppToast.show(
        context,
        message: '已迁移至「${result.switchedToHost?.name ?? '目标电脑'}」的新会话',
        type: ToastType.success,
      );
    }
  }

  Future<void> _handleToggleFeedback(
    String messageId,
    FeedbackRating rating,
  ) async {
    final bool ok = await _controller.toggleFeedback(messageId, rating);
    if (!ok && mounted) {
      AppToast.show(context, message: '提交反馈失败', type: ToastType.error);
    }
  }

  Future<void> _handleForkFromSeq(int seq) async {
    try {
      final String? forkedId = await _controller.forkFromSeq(seq);
      if (!mounted || forkedId == null) return;
      AppToast.show(context, message: '已创建分叉会话', type: ToastType.success);
      await _controller.refreshDrawerAndNetwork();
      unawaited(_controller.openSession(forkedId));
    } on Object {
      if (mounted) {
        AppToast.show(context, message: '分叉会话失败', type: ToastType.error);
      }
    }
  }

  Future<void> _handleRegenerateFrom(int assistantSeq) async {
    final String? warning = await _controller.composer.regenerateFrom(
      assistantSeq,
    );
    if (warning != null && mounted) {
      AppToast.show(context, message: warning, type: ToastType.warning);
    }
  }

  Future<void> _createSessionQuick({String? workspaceId}) async {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    if (gw == null || !gw.isConnected) {
      await _openConnectionPage();
      return;
    }
    final bool started = await startRemoteNewSession(
      context,
      controller: _controller,
      workspaceId: workspaceId,
    );
    if (!mounted || !started) return;
  }

  Future<void> _openWorkspaceManagePage() => openRemoteWorkspaceManage(
    context,
    controller: _controller,
    onNeedConnection: _openConnectionPage,
  );

  /// 顶栏右槽「更多」的菜单：三组一跳直达（契约 08 §8.17.3）。
  ///
  /// 分组顺序按「用户此刻最可能想做什么」排：先当前会话（详情、迁移导出），
  /// 再这台电脑（工具箱、后台任务、连接与切换），最后一条分隔线之下才是
  /// 停止全部在途任务——它是全局破坏性动作，永远垫底。
  List<AppOverflowMenuItem> _buildTopBarMenuItems(BuildContext context) {
    final RemoteWorkbenchGateway? gw = _controller.gateway;
    final String? sid = _controller.activeSessionId;
    final bool ready = gw != null && gw.isConnected && sid != null;
    return <AppOverflowMenuItem>[
      AppOverflowMenuItem(
        icon: AppIcons.info,
        label: '会话详情',
        onTap: () => unawaited(_openSessionDetail()),
      ),
      // 「子代理」排在「会话详情」之后：先看当前会话是什么，再看它拆出去的活。
      // 没有活跃会话时入口仍在，但点了只给一句提示（溢出菜单没有禁用态）。
      AppOverflowMenuItem(
        icon: AppIcons.gitBranch,
        label: '子代理',
        onTap: () => unawaited(_openSubagentsPage(sid)),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.arrowLeftRight,
        label: '迁移与导出会话',
        onTap: () => unawaited(_openTransferSheet()),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.toolbox,
        label: '电脑工具箱',
        dividerBefore: true,
        onTap: () => unawaited(_openToolboxPage()),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.listChecks,
        label: '后台任务',
        onTap: () => unawaited(_openJobsPage()),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.archiveRestore,
        label: '找回草稿',
        onTap: () =>
            unawaited(openRemoteDraftRecovery(context, controller: _controller)),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.activity,
        label: '连接详情',
        onTap: _openNetworkDetails,
      ),
      AppOverflowMenuItem(
        icon: AppIcons.monitor,
        label: '切换与管理电脑',
        onTap: () => unawaited(_openHostSwitcher()),
      ),
      AppOverflowMenuItem(
        icon: AppIcons.stop,
        label: '停止全部在途任务',
        dividerBefore: true,
        isDestructive: true,
        onTap: ready
            ? () => unawaited(confirmAndStopAllRemoteAssignments(context))
            : () => AppToast.show(context, message: '请先选择一条电脑会话'),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      key: ObjectKey(_controller),
      listenable: _controller,
      builder: (BuildContext context, Widget? _) {
        final controller = _controller;
        final RemoteWorkbenchGateway? gw = controller.gateway;
        final RemoteWorkbenchDebugState? dbg = widget.debugState;
        final bool connected = dbg != null || (gw != null && gw.isConnected);
        // 预设清单懒加载：连上才读，读到之前不渲染预设行。
        if (connected) unawaited(_controller.composer.ensureAgentPresets());
        final String? sid = dbg != null
            ? (widget.initialSessionId ?? 'debug-session')
            : _controller.activeSessionId;

        final Widget drawer = gw == null
            ? RemoteWorkbenchOfflineDrawer(
                onOpenConnection: () {
                  _closeDrawer();
                  unawaited(_openConnectionPage());
                },
              )
            : RemoteSessionsDrawer(
                gateway: gw,
                activeSessionId: sid,
                openListenable: _drawerOpen,
                onSnapshotLoaded: (snapshot) {
                  final source = controller.currentDrawerSource;
                  if (!identical(controller, _controller) ||
                      source == null || !identical(source.gateway, gw)) {
                    return;
                  }
                  controller.updateDrawerSnapshot(snapshot, source: source, fromDrawer: true);
                },
                onSelectSession: (String sessionId) {
                  final source = controller.currentDrawerSource;
                  if (!identical(controller, _controller) ||
                      source == null || !identical(source.gateway, gw)) {
                    return;
                  }
                  _closeDrawer();
                  if (source == controller.currentDrawerSource) {
                    unawaited(controller.openSession(sessionId));
                  }
                },
                onNewSession: () {
                  _closeDrawer();
                  unawaited(_createSessionQuick());
                },
                onNewSessionInWorkspace: (String? workspaceId) {
                  _closeDrawer();
                  unawaited(_createSessionQuick(workspaceId: workspaceId));
                },
                onOpenSearch: () {
                  _closeDrawer();
                  unawaited(_openSearchPage());
                },
                onOpenWorkspaceManage: () {
                  _closeDrawer();
                  unawaited(_openWorkspaceManagePage());
                },
                onOpenToolbox: () {
                  _closeDrawer();
                  unawaited(_openToolboxPage());
                },
                onOpenJobs: () {
                  _closeDrawer();
                  unawaited(_openJobsPage());
                },
                // 后台任务入口徽标：只报电脑端真给到的运行中数量，未知时不显示。
                liveJobCount: _controller.liveJobCount,
                onOpenHosts: () {
                  _closeDrawer();
                  unawaited(_openHostSwitcher());
                },
                onOpenConnectionDetails: () {
                  _closeDrawer();
                  unawaited(_openConnectionPage());
                },
                onStopAll: () {
                  _closeDrawer();
                  unawaited(confirmAndStopAllRemoteAssignments(context));
                },
                onOpenTransfer: () {
                  final current = controller.currentDrawerSource;
                  if (!identical(controller, _controller) || current == null ||
                      !identical(current.gateway, gw) || sid == null ||
                      controller.activeSessionId != sid) {
                    return;
                  }
                  _closeDrawer();
                  unawaited(_openTransferSheet());
                },
                onOpenFilePreview: _effectiveFilePreviewOpener,
                onInsertReference: (String sessionId, String mention) {
                  _closeDrawer();
                  if (_controller.activeSessionId != sessionId) {
                    unawaited(_controller.openSession(sessionId));
                  }
                  _controller.composer.insertSkillText(sessionId, mention);
                },
              );

        return RemoteShellDrawerHost(
          key: _shellKey,
          drawer: drawer,
          blendBackdropIntoPagePaper: true,
          onOpened: () {
            _drawerOpen.value = true;
            _controller.setDrawerOpen(true);
          },
          onClosed: () {
            _drawerOpen.value = false;
            _controller.setDrawerOpen(false);
          },
          child: RemoteWorkbenchBody(
            liveTranscriptEdges: dbg == null,
            controller: _controller,
            connected: connected,
            sessionId: sid,
            onOpenDrawer: _openDrawer,
            onTapConnect: () => unawaited(_controller.connectConfigured()),
            onTapSessionPicker: () => unawaited(_openSessionPicker()),
            onLongPressDebug: kDebugMode && widget.debugState == null
                ? _openDebugPhases
                : null,
            onOpenNetworkDetails: _openNetworkDetails,
            topBarMenuItems: _buildTopBarMenuItems(context),
            onOpenModelPicker: _openModelPicker,
            onOpenConnectionPage: () => unawaited(_openConnectionPage()),
            onCreateSessionQuick: () => unawaited(_createSessionQuick()),
            onToggleFeedback: _handleToggleFeedback,
            onForkFromSeq: _handleForkFromSeq,
            onRegenerateFrom: _handleRegenerateFrom,
            onOpenFilePreview: _effectiveFilePreviewOpener,
          ),
        );
      },
    );
  }
}
