/// 对话页的外壳骨架：单层 Stack 的六层装配 + 快聊卡片外壳 + 面板/对话框出口。
///
/// 从 lib/ui/partner_conversation_page.dart 拆出（P3 笔 0.5），笔 6 起它同时
/// 承担**装配权**与**视图侧状态**：页面只创建控制器并转发生命周期，
/// 消息列表、输入区、顶栏、调参浮层、会话面板与三个对话框都在这里 new。
///
/// ## 为什么它认识控制器
///
/// 笔 6 把逻辑搬进了 [PartnerChatController]：状态在控制器的 notifier 里，
/// 意图（滚动、弹面板）走控制器的命令流。本文件只做两件事——把 notifier
/// 接成 widget，把命令流接成面板与对话框。它不持有业务判断：谁来切会话、
/// 改名成不成功，都是控制器说了算。
///
/// ## 为什么调参浮层在这里 new
///
/// 它需要 LoadedPack；若由页面 new，页面就得 import partner_seat_badge.dart，
/// 装配权又漏回页面。故本帧读控制器的 loadedPack、自行构造，页面只给控制器。
///
/// ## 不自建 Scaffold（07 §7.17 第 1 条）
///
/// 本页是「伙伴」导航项的内容，底栏由外层 AppShell 提供。
///
/// ## 单层 Stack 六层（2026-11-22 W2 重构，方案 §3.1）
///
/// 修前是 SafeArea → Column[顶栏, Expanded(内容), 输入框]：顶栏与输入框各占一条
/// 布局带，内容区被夹在中间，滚动到边界时气泡贴着两条实边裁断。现在六层全部叠在
/// 同一个 Stack 里，内容区通铺全屏，只有顶部渐隐；底部由真实输入面遮挡，浮动三件套
/// 与输入胶囊浮在其上——层次靠明度与投影交代，不靠布局切带。
///
/// **为什么不再包 SafeArea**：六层各自要用**同一个**状态栏高度定位（顶部托底高度、
/// 顶栏起点、列表上留白三处必须相等），包在 SafeArea 里会让内层的
/// MediaQuery.padding.top 归零，三处只能各猜一个常量。这里由调用方读一次
/// MediaQuery.paddingOf 的 top 传进来（statusBarTop），三处共用一个值。
///
/// ## 层序是硬约束
///
/// Stack 必须是本页 widget 树里的**第一个** Stack（layout_test 取
/// find.byType(Stack).first 断言 fit == StackFit.expand）；isQuick 的外层
/// Align / Padding / ConstrainedBox / Material 四层顺序逐字照搬，否则
/// quick_chat_overlay_test 的两个 backdrop 键会定位漂移。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show PaintingContext, RenderObjectVisitor, RenderParagraph, RenderProxyBox;

import '../../app/partner_chat_page_actions.dart';
import '../../app/partner_local_history.dart';
import '../../app/runtime/app_runtime_container.dart';
import '../../app/worker_detail_page.dart';
import '../../core/config/debug_tools.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/platform/document_picker_channel.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/partner/companion_profile.dart' show CompanionProfileStore;
import '../../core/partner/partner_copy.dart';
import '../../core/partner/persona_keys.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../data/partner_data_layer.dart';
import '../../data/partner_session_read_store.dart';
import '../../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/partner_directory.dart' show DirectoryScope;
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/chat_reading_edges.dart';
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import '../../widgets/common/unfocus_on_tap.dart';
import '../host_ask_inbox_page.dart' show pendingHostAsks;
import 'partner_active_session_controller.dart';
import 'partner_active_session_panel.dart';
import 'partner_chat_bubble_context_banner.dart';
import 'automation/phone_schedule_action.dart';
import 'partner_chat_controller.dart';
import 'partner_chat_top_bar.dart';
import 'partner_chat_view_models.dart';
import 'partner_chat_write_flow.dart' show insertPartnerChatQuote;
import 'partner_composer_bar.dart';
import 'partner_context_anchor.dart';
import 'partner_conversation_activity.dart';
import 'partner_delivery_message.dart';
import 'partner_desktop_source.dart';
import 'partner_todo_preview.dart';
import 'partner_message_bubble.dart';
import 'partner_message_list.dart';
import 'partner_message_selection.dart';
import 'partner_collection_detail.dart' show openPairedCollectionDetail;
import 'partner_present_open.dart';
import 'partner_quick_chat_handle.dart';
import 'partner_read_aloud_action.dart';
import 'tts_quick_settings_sheet.dart';
import 'partner_seat_badge.dart';
import 'partner_sessions_panel.dart';

part 'partner_chat_quick_empty_guide.dart';
part 'partner_chat_quick_pressure.dart';
part 'partner_chat_shell_interactions.dart';
part 'partner_chat_shell_composer.dart';

/// 对话页六层装配：内容区 → 顶栏 → 底部控制层 → 调参浮层 →（快聊）卡片外壳。
class PartnerChatShellFrame extends StatefulWidget {
  const PartnerChatShellFrame({
    super.key,
    required this.controller,
    required this.mode,
    required this.statusBarTop,
    required this.moreMenuItems,
    this.onMoreBranchTap,
    required this.bubbleContext,
    required this.onOpenHostAskInbox,
    required this.onTapRemote,
    required this.onSeatTap,
    required this.onSeatLongPress,
    this.onSeatDoubleTap,
    this.onExpandToFull,
    this.onDismissOverlay,
    this.onOpenCockpit,
    this.onOpenRemoteSession,
    this.onTapContextAnchor,
    required this.draftController,
    required this.draftFocus,
    required this.scrollController,
    this.documentPicker,
    this.cameraImagePicker,
  });

  /// 本页的控制器（状态、命令、会话面板数据都从它来）。
  final PartnerChatController controller;

  /// 呈现模式：快聊浮层换掉两端按钮并加卡片外壳，其余完全一致。
  final PartnerChatPresentationMode mode;

  /// 状态栏高度（快聊为 0）：顶栏起点、顶部渐隐、列表上留白共用这一个值。
  final double statusBarTop;

  /// 「更多」菜单项：文案与语义决策属页面，本帧只负责挂上去。
  final List<AppOverflowMenuItem> moreMenuItems;

  /// 「更多」里目录型菜单项的下级打开方式，透传给顶栏胶囊。
  final ValueChanged<AppOverflowMenuItem>? onMoreBranchTap;

  /// 输入框控制器与焦点（页面持有并负责 dispose，控制器与输入区共用同一份）。
  final TextEditingController draftController;
  final FocusNode draftFocus;

  /// 滚动控制器（页面持有：注入的由测试 dispose，自建的由页面 dispose）。
  final ScrollController scrollController;

  /// 快聊浮层的气泡来源提示（非快聊时页面传 null）。
  final String? bubbleContext;

  final VoidCallback onOpenHostAskInbox;
  final VoidCallback onTapRemote;
  final VoidCallback onSeatTap;
  final VoidCallback onSeatLongPress;
  final VoidCallback? onSeatDoubleTap;
  final ValueChanged<String>? onExpandToFull;
  final VoidCallback? onDismissOverlay;
  final VoidCallback? onOpenCockpit;

  /// 打开远控工作台并定位到指定会话；缺省时退回 [onTapRemote]。
  final ValueChanged<String>? onOpenRemoteSession;
  final ValueChanged<PartnerContextAnchor>? onTapContextAnchor;

  /// 注入点（仅测试用）：生产路径为 null，走真实通道。
  final DocumentPickerChannel? documentPicker;
  final Future<PickedDocument?> Function()? cameraImagePicker;

  @override
  State<PartnerChatShellFrame> createState() => _PartnerChatShellFrameState();
}

class _PartnerChatShellFrameState extends State<PartnerChatShellFrame> {
  /// 滚动内核：贴底判定与三连补滚都在 partner_message_list.dart 里。
  late final PartnerScrollKernel _kernel = PartnerScrollKernel(
    widget.scrollController,
    onAwayChanged: _onAway,
    readHistoryLayout: () {
      if (widget.mode != PartnerChatPresentationMode.fullPage) return null;
      final layout = _messageListKey.currentState?.readingLayoutVersion;
      if (layout == null) return null;
      return (
        _controller,
        _controller.personaKey,
        _controller.sessionId,
        _desktop,
        layout,
      );
    },
  );

  StreamSubscription<PartnerChatUiCommand>? _commandSub;

  final GlobalKey<PartnerMessageListState> _messageListKey =
      GlobalKey<PartnerMessageListState>();

  bool _hasInputText = false;
  bool _composerMultiline = false;
  bool _showScrollToBottom = false;

  /// 在运会话面板的数据源（角标与面板共用一份）。
  ActiveSessionController? _sessionController;

  /// 席位名牌的测量键与实测下缘（外壳坐标系，dp）。
  final GlobalKey _seatKey = GlobalKey();
  final _seatBottom = ValueNotifier((seat: 0.0, recovery: 0.0));
  final _chatStackKey = GlobalKey();
  final _readingHeaderKey = GlobalKey();
  final _pendingDockKey = GlobalKey();
  final _referenceDockKey = GlobalKey();
  final _inputDockKey = GlobalKey();
  final _desktopInputKey = GlobalKey();
  final _desktopPhase = ValueNotifier<String?>(null);
  DesktopConversation? _desktop;
  String? _latestDesktopMessage;
  final _bubbleContextBannerKey = GlobalKey();
  final _opaqueDockHeight = ValueNotifier<({double height, bool rounded})>((
    height: AppSpacing.none,
    rounded: false,
  ));
  double _quickDragDy = 0;
  _QuickReadingBudget _quickBudget = const _QuickReadingBudget();
  Duration? _quickBudgetFrame;
  bool _quickSourceReaderOpen = false;

  PartnerChatController get _controller => widget.controller;

  /// 电脑已经接手但最新一页还是空的（刚连上、断线重连、对方返回空列表）。
  /// 这时手机原记录顶上，电脑那份的卡片、撤销、引用都不能挂上去。
  DesktopConversation? get _liveDesktop {
    final desktop = _desktop;
    if (desktop == null || desktop.messages.isEmpty) return null;
    return desktop;
  }

  /// 个人版的同一伙伴主聊：手机原记录只读在前，电脑接手后的消息在后。
  /// 非个人版、换过伙伴或不在主聊时仍只显示一侧，不能把别人的往来拼进来。
  bool get _sameMainChat {
    final desktop = _desktop;
    return desktop != null &&
        desktop.personal &&
        widget.mode == PartnerChatPresentationMode.fullPage &&
        desktop.persona == _controller.personaKey &&
        _controller.sessionId == _controller.mainSessionId;
  }

  List<PartnerMessage> get _visibleMessages => partnerChatVisibleMessages(
    desktopMessages: _desktop?.messages ?? _controller.desktop.cachedMessages,
    phoneMessages: _controller.messages.value,
    sameMainChat:
        _sameMainChat ||
        (_desktop == null && _controller.desktop.cachedMessages != null),
  );

  /// 手机主聊「更多」：进手机旧记录不依赖电脑是否已经连上。
  List<AppOverflowMenuItem> get _phoneMoreMenuItems => <AppOverflowMenuItem>[
    if (widget.mode == PartnerChatPresentationMode.fullPage)
      AppOverflowMenuItem(
        icon: AppIcons.history,
        label: '手机旧记录',
        onTap: () => unawaited(
          openPhoneHistory(
            context,
            _controller,
            openHistory: () =>
                unawaited(_historyPanelFlow.openConversationHistory()),
            openInbox: widget.onOpenHostAskInbox,
          ),
        ),
      ),
    ...widget.moreMenuItems,
  ];

  PartnerSessionPanelFlow get _historyPanelFlow {
    final PartnerChatController controller = _controller;
    return PartnerSessionPanelFlow(
      context: context,
      controller: controller,
      isHostCurrent: () => mounted && identical(controller, _controller),
      isHostVisible: () =>
          mounted &&
          Visibility.of(context) &&
          (ModalRoute.of(context)?.isCurrent ?? true),
    );
  }

  @override
  void initState() {
    super.initState();
    _kernel.attach();
    // 恢复历史后的补滚要落在「本来就贴底才补」，判定在视图侧。
    _controller.scrollToBottomIfPinned = () {
      if (_desktop == null) _kernel.scrollToBottomIfPinned();
    };
    _controller.desktop.addListener(_onDesktopChanged);
    _commandSub = _controller.commands.listen(_onCommand);
    widget.draftController.addListener(_onDraftChanged);
    _onDraftChanged();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A full chat in the five-page shell opens the paired directory.
    // Only an independently mounted legacy viewer can use its own session.
    if (AppRuntimeContainer.instance.remoteSessionPort == null ||
        DirectoryScope.maybeOf(context) != null) {
      _sessionController?.dispose();
      _sessionController = null;
      return;
    }
    _sessionController ??= ActiveSessionController(
      readStore: AppRuntimeContainer.instance.partnerDataLayer == null
          ? null
          : PartnerSessionReadStore(personaKey: _resolvePersonaKey()),
    )..start();
  }

  void _onDesktopChanged() {
    if (!mounted) return;
    final next = _controller.desktop.active;
    final latest = (next?.messages ?? _controller.desktop.cachedMessages)
        ?.lastOrNull
        ?.stableTimestampKey;
    if (next != _desktop) {
      _desktop = next;
      unawaited(TtsReadAloudController.shared.stopForLifecycle());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && next == _desktop) _kernel.scrollToBottomIfPinned();
      });
    } else if (latest != _latestDesktopMessage) {
      _kernel.scrollToBottomIfPinned();
    }
    _latestDesktopMessage = latest;
    setState(() {});
  }

  String _resolvePersonaKey() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return PartnerPersonaKeys.dafeiyu;
    return CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        PartnerPersonaKeys.dafeiyu;
  }

  Future<void> _openActiveSessionPanel(Rect anchor) async {
    final ActiveSessionController? controller = _sessionController;
    if (!mounted) return;
    // 未配对或未选电脑时面板里没有电脑事项，直接进连接页（08 §8.4.5）。
    final port = AppRuntimeContainer.instance.remoteSessionPort;
    if (controller == null || (port?.activeHostId ?? '').isEmpty) {
      widget.onTapRemote();
      return;
    }
    await showPartnerActiveSessionPanel(
      context,
      minTop: _topClearance(widget.statusBarTop),
      anchor: anchor,
      controller: controller,
      onOpenRemote: widget.onTapRemote,
      onOpenSession: (ActiveSessionItem item) {
        unawaited(controller.markRead(item.id));
        if (!item.isRemote) {
          unawaited(
            Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => WorkerDetailPage(
                  assignmentId: item.mission?.assignmentId ?? item.id,
                  initialMission: item.mission,
                  aggregator: controller.effectiveAggregator,
                ),
              ),
            ),
          );
          return;
        }
        final String? sessionId = item.rootSessionId;
        final ValueChanged<String>? open = widget.onOpenRemoteSession;
        if (sessionId == null || sessionId.isEmpty || open == null) {
          widget.onTapRemote();
          return;
        }
        open(sessionId);
      },
    );
  }

  @override
  void dispose() {
    _controller.desktop.removeListener(_onDesktopChanged);
    _desktopPhase.dispose();
    widget.draftController.removeListener(_onDraftChanged);
    unawaited(_commandSub?.cancel() ?? Future<void>.value());
    _commandSub = null;
    _seatBottom.dispose();
    _opaqueDockHeight.dispose();
    _sessionController?.dispose();
    _sessionController = null;
    _controller.scrollToBottomIfPinned = null;
    _kernel.detach();
    super.dispose();
  }

  void _onAway(bool away) {
    if (!mounted) return;
    setState(() => _showScrollToBottom = away);
    _publishScroll();
  }

  void _publishScroll() {
    _controller.publishScroll(
      PartnerScrollVm(
        showScrollToBottom: _showScrollToBottom,
        composerHeight: _controller.scroll.value.composerHeight,
        pinnedToBottom: _kernel.pinnedToBottom,
      ),
    );
  }

  void _onDraftChanged() {
    final TextEditingController controller = widget.draftController;
    final bool hasInput = controller is QuoteAwareTextEditingController
        ? controller.hasMeaningfulContent
        : controller.text.trim().isNotEmpty;
    final bool multiline = controller is QuoteAwareTextEditingController
        ? (controller.hasQuotes || controller.displayPreviewText.contains('\n'))
        : controller.text.contains('\n');
    if (hasInput == _hasInputText && multiline == _composerMultiline) return;
    setState(() {
      _hasInputText = hasInput;
      _composerMultiline = multiline;
    });
  }

  // ==================== 三层装配 ====================

  double _topClearance(double statusBarTop) {
    final base = PartnerChatMetrics.topOverlayClearance(statusBarTop);
    final seat = _seatBottom.value.seat;
    return seat > base ? seat : base;
  }

  /// 外壳净空不变，绘制恢复界只量阅读区内实排的头部。
  void _measureSeatBottom() {
    if (!mounted) return;
    final old = _seatBottom.value;
    final seat = chatReadingHeaderBottom(context, _seatKey.currentContext);
    final recovery = chatReadingHeaderBottom(
      _chatStackKey.currentContext,
      _readingHeaderKey.currentContext,
    );
    final next = (
      seat: seat != null && (seat - old.seat).abs() > 0.5 ? seat : old.seat,
      recovery: recovery != null && (recovery - old.recovery).abs() > 0.5
          ? recovery
          : old.recovery,
    );
    if (old != next) _seatBottom.value = next;
  }

  Widget _buildTopBar() {
    final Widget bar = ValueListenableBuilder<PartnerSeatVm>(
      valueListenable: _controller.seat,
      builder: (BuildContext context, PartnerSeatVm seatVm, _) {
        final desktop = _desktop;
        final activity = desktop == null
            ? PartnerConversationActivity.idle
            : PartnerConversationActivity.read(
                desktop.messages,
                pending: desktop.pending,
                connected: !desktop.needsPairing && !desktop.disconnected,
              );
        return PartnerChatTopBar(
          seatMeasureKey: _seatKey,
          mode: widget.mode,
          moreMenuItems:
              _controller.desktop.opening && !_controller.desktop.personal
              ? [
                  AppOverflowMenuItem(
                    icon: AppIcons.close,
                    label: '取消连接',
                    onTap: _controller.desktop.close,
                  ),
                ]
              : desktop == null
              ? _phoneMoreMenuItems
              : desktopConversationActions(
                  context,
                  _controller,
                  desktop,
                  openHistory: () =>
                      unawaited(_historyPanelFlow.openConversationHistory()),
                  openInbox: widget.onOpenHostAskInbox,
                  openCockpit: widget.onOpenCockpit,
                  loadOlder: () =>
                      unawaited(_loadEarlierDesktopMessages(desktop)),
                ),
          onMoreBranchTap: widget.onMoreBranchTap,
          phaseStatus: desktop == null
              ? _controller.phaseStatus
              : _desktopPhase,
          seatVm: desktop == null
              ? seatVm
              : PartnerSeatVm(
                  state: activity.state,
                  tier: seatVm.tier,
                  pack: seatVm.pack,
                  loadedPack: seatVm.loadedPack,
                  hidden: seatVm.hidden,
                  statusLabel: activity.label,
                  seatSize: seatVm.seatSize,
                ),
          currentDraft: () =>
              desktop?.field.text ?? widget.draftController.text,
          onReturnToPartner:
              !_controller.desktop.personal &&
                  (desktop != null || _controller.desktop.opening)
              ? _controller.desktop.close
              : null,
          onOpenSessions: desktop == null
              ? _controller.requestSessionsPanel
              : desktop.canLoadOlder
              ? () => unawaited(_loadEarlierDesktopMessages(desktop))
              : () => unawaited(
                  openPhoneHistory(
                    context,
                    _controller,
                    openHistory: () =>
                        unawaited(_historyPanelFlow.openConversationHistory()),
                    openInbox: widget.onOpenHostAskInbox,
                  ),
                ),
          showHistory:
              !_controller.desktop.opening &&
              (desktop == null || desktop.personal || desktop.canLoadOlder),
          onTapRemote: _openActiveSessionPanel,
          badgeStatus: _sessionController?.badgeStatus,
          onSeatTap: widget.onSeatTap,
          onSeatDoubleTap: widget.onSeatDoubleTap,
          onSeatLongPress: widget.onSeatLongPress,
          onExpandToFull: widget.onExpandToFull == null
              ? null
              : (_) => unawaited(_expandQuick()),
          onDismissOverlay: widget.onDismissOverlay,
          onToggleReadAloud: () => unawaited(_toggleTopBarReadAloud()),
          onOpenReadAloudSettings: () => showTtsQuickSettingsSheet(context),
        );
      },
    );
    final Widget measured = NotificationListener<SizeChangedLayoutNotification>(
      onNotification: (SizeChangedLayoutNotification notification) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _measureSeatBottom(),
        );
        return false;
      },
      child: bar,
    );
    final ActiveSessionController? controller = _sessionController;
    if (controller == null) return measured;
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, Widget? _) => measured,
    );
  }

  bool _onListMetrics(ScrollMetricsNotification notification) {
    final scroll = widget.scrollController;
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.vertical ||
        scroll.positions.length != 1) {
      return false;
    }
    final position = scroll.position;
    if (!identical(
      notification.context,
      position.context.notificationContext,
    )) {
      return false;
    }
    _kernel.onListMetrics(position);
    return false;
  }

  Widget _buildContent(double statusBarTop) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[
        _seatBottom,
        _controller.streamingPrefix,
        _controller.messages,
        _controller.sending,
        _controller.scroll,
      ]),
      builder: (BuildContext context, _) {
        final desktop = _desktop;
        final String? streaming = desktop == null
            ? _controller.streamingPrefix.value
            : null;
        final List<PartnerMessage> messages = _visibleMessages;
        final bool sending = desktop?.pending ?? _controller.sending.value;
        if (desktop != null && desktop.needsPairing && messages.isEmpty) {
          return Center(child: Text(desktop.status));
        }
        if (_isQuickOverlay && _hasQuickEmptyTurn) {
          return const SizedBox.expand();
        }
        return PartnerMessageList(
          key: _messageListKey,
          quickOverlay: _isQuickOverlay,
          messages: messages,
          streamingBuilder: streaming == null
              ? null
              : (BuildContext context) => _buildStreamingBubble(streaming),
          showPreparing: sending && streaming == null,
          topClearanceOverride: _topClearance(statusBarTop),
          topFadeRecoveryBottom: _seatBottom.value.recovery,
          bubbleBuilder: (
            BuildContext context,
            PartnerMessage message, {
            bool seamAbove = false,
          }) => _buildBubble(message, seamAbove: seamAbove),
          seamBubbleBuilder:
              (
                BuildContext context,
                PartnerMessage message, {
                bool seamAbove = false,
                bool seamBelow = false,
              }) => _buildBubble(
                message,
                seamAbove: seamAbove,
                seamBelow: seamBelow,
              ),
          scrollController: widget.scrollController,
          statusBarTop: statusBarTop,
          composerHeight: _controller.scroll.value.composerHeight,
          trailingReadingSpace: _isQuickOverlay
              ? _quickBudget.trailingSpace
              : AppSpacing.md,
        );
      },
    );
  }

  void _publishCombinedBottomClearance() {
    if (!mounted) return;
    final aboveInput =
        chatReadingDockHeight(_chatStackKey, _pendingDockKey.currentContext) ??
        chatReadingDockHeight(_chatStackKey, _referenceDockKey.currentContext);
    final opaque =
        aboveInput ??
        chatReadingDockHeight(
          _chatStackKey,
          (_desktop == null ? _inputDockKey : _desktopInputKey).currentContext,
        );
    if (opaque == null) return;
    final rounded = aboveInput == null;
    if ((opaque - _opaqueDockHeight.value.height).abs() >=
            AppSpacing.hairline ||
        _opaqueDockHeight.value.rounded != rounded) {
      _opaqueDockHeight.value = (height: opaque, rounded: rounded);
    }
    // This card is translucent, but text under its label is not readable.
    final banner = chatReadingDockHeight(
      _chatStackKey,
      _bubbleContextBannerKey.currentContext,
    );
    final total = banner != null && banner > opaque ? banner : opaque;
    if (_isQuickOverlay) {
      _auditQuickBudget(opaque, banner, (next) {
        setState(() => _quickBudget = next);
      });
    }
    final double previous = _controller.scroll.value.composerHeight;
    if ((total - previous).abs() < AppSpacing.hairline) return;
    _controller.publishScroll(
      PartnerScrollVm(
        showScrollToBottom: _showScrollToBottom,
        composerHeight: total,
        pinnedToBottom: _kernel.pinnedToBottom,
      ),
    );
    if (total > previous + AppSpacing.hairline) {
      _kernel.scrollToBottomIfPinned();
    }
  }

  @override
  Widget build(BuildContext context) {
    // 名牌下缘要等这一帧排完才量得到；量到的值变了才回写通知。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureSeatBottom();
      _publishCombinedBottomClearance();
    });
    final PartnerTokenColors tokens = context.tokenColors;
    final bool isQuick =
        widget.mode == PartnerChatPresentationMode.quickOverlay;
    final double topBarInset = isQuick
        ? AppTopBarGeometry.horizontalPadding
        : PartnerChatMetrics.topChromeInset;
    final Widget chatStack = Stack(
      key: _chatStackKey,
      fit: StackFit.expand,
      children: <Widget>[
        // ---- 层 1：内容区（只有上沿渐隐）----
        UnfocusOnTap(
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: _onListMetrics,
            child: _buildContent(widget.statusBarTop),
          ),
        ),
        // ---- 层 2：顶部悬浮三件套 ----
        Positioned(
          top: widget.statusBarTop,
          left: 0,
          right: 0,
          child: Column(
            key: _readingHeaderKey,
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: EdgeInsets.only(top: topBarInset),
                child: _buildTopBar(),
              ),
            ],
          ),
        ),
        // Only the measured solid dock occludes text; buttons remain above it.
        ValueListenableBuilder(
          valueListenable: _opaqueDockHeight,
          builder: (context, dock, _) => dock.height <= 0
              ? const SizedBox.shrink()
              : ChatReadingDockBackdrop(
                  height: dock.height,
                  followInput: dock.rounded,
                ),
        ),
        _buildBottomChrome(tokens),
        if (isQuick) _buildQuickEmptyGuide(),
        // ---- 调参浮层（仅 debug，三层门：kDebugMode / 设置页开关 / Agent 直控）----
        // 挂在对话页而不是开发台，因为调的就是这一页的席位素材；bottom 取
        // AppSpacing.section * 2 + 56，让按钮底边落在输入框上沿之上。
        if (!isQuick && kDebugMode)
          ValueListenableBuilder<DebugToolSwitches>(
            valueListenable: debugToolsNotifier,
            builder: (BuildContext context, DebugToolSwitches tools, _) {
              if (!tools.seatTuning) return const SizedBox.shrink();
              return ValueListenableBuilder<PartnerSeatVm>(
                valueListenable: _controller.seat,
                builder: (BuildContext context, PartnerSeatVm seatVm, _) {
                  return Positioned(
                    right: AppSpacing.md,
                    bottom: AppSpacing.section * 2 + 56,
                    child: PartnerSeatTuningOverlay(pack: seatVm.loadedPack),
                  );
                },
              );
            },
          ),
      ],
    );
    if (!isQuick) {
      final desktop = _controller.desktop;
      if (desktop.personal) return chatStack;
      final intercept =
          Visibility.of(context) && (desktop.active != null || desktop.opening);
      return PopScope<Object?>(
        canPop: !intercept,
        onPopInvokedWithResult: (popped, _) {
          if (!popped && intercept) desktop.close();
        },
        child: chatStack,
      );
    }

    final BorderRadius cardRadius = BorderRadius.circular(
      PaletteShape.of(context).radius3xl,
    );
    // 键盘弹起时卡片紧贴键盘上方 12dp（契约 §8.4.4）：可用高度要把
    // 这块间隙一起扣掉，否则卡片底边会压在键盘上沿。
    final double availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.paddingOf(context).top -
        MediaQuery.paddingOf(context).bottom -
        MediaQuery.viewInsetsOf(context).bottom -
        PartnerChatMetrics.quickOverlayMarginTop * 2;
    final double safeMaxHeight = availableHeight > 0
        ? availableHeight * PartnerChatMetrics.quickOverlayMaxHeightFactor
        : PartnerChatMetrics.quickOverlayMinHeight;
    final double safeMinHeight =
        safeMaxHeight < PartnerChatMetrics.quickOverlayMinHeight
        ? safeMaxHeight
        : PartnerChatMetrics.quickOverlayMinHeight;
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          PartnerChatMetrics.quickOverlayMarginH,
          PartnerChatMetrics.quickOverlayMarginTop,
          PartnerChatMetrics.quickOverlayMarginH,
          AppSpacing.none,
        ),
        child: Transform.translate(
          offset: Offset(0, _quickDragDy.clamp(-120.0, 40.0)),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: PartnerChatMetrics.quickOverlayMaxWidth,
              minHeight: safeMinHeight + kQuickChatHandleOutwardReach,
              maxHeight: safeMaxHeight + kQuickChatHandleOutwardReach,
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(
                    bottom: kQuickChatHandleOutwardReach,
                  ),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: Container(
                      decoration: smoothDecoration(
                        borderRadius: cardRadius,
                        shadows: AppElevation.shadow2xl(context),
                      ),
                      child: Material(
                        color: tokens.surfaceBase,
                        shape: SmoothRectangleBorder(
                          borderRadius: cardRadius,
                          side: AppElevation.floatingControlBorder(context),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: LayoutBuilder(
                          builder: (context, _) {
                            WidgetsBinding.instance.addPostFrameCallback(
                              (_) => _publishCombinedBottomClearance(),
                            );
                            return chatStack;
                          },
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: AppSpacing.xl,
                  right: AppSpacing.xl,
                  bottom: 0,
                  height: kQuickChatHandleHeight + kQuickChatHandleOutwardReach,
                  child: PartnerQuickChatHandle(
                    key: const ValueKey<String>('quick_chat_handle'),
                    keyboardVisible:
                        MediaQuery.viewInsetsOf(context).bottom > 0,
                    onDragOffsetChanged: (double dy) {
                      if ((dy - _quickDragDy).abs() > 0.5) {
                        setState(() => _quickDragDy = dy);
                      }
                    },
                    onDismiss: () => widget.onDismissOverlay?.call(),
                    onExpand: () => unawaited(_expandQuick()),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
