/// 完整对话页薄壳：构造参数、生命周期、界面能力与顶栏菜单文案。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/material.dart';

import '../app/app_shell.dart' show InnerRouteVisibilityMixin;
import '../app/dev_home_page.dart';
import '../app/partner_chat_page_actions.dart';
import '../app/partner_home_seat_cover.dart';
import '../app/runtime/app_runtime_container.dart';
import '../app/runtime/attention_turn_bootstrap.dart';
import '../app/partner_page_drafts.dart';
import '../core/config/keystore_secret_store.dart';
import '../core/config/router_model_config.dart' show RouterModelConfig;
import '../core/config/router_settings.dart';
import '../core/platform/document_picker_channel.dart';
import '../core/tts/tts_read_aloud_controller.dart';
import '../present/host_launcher.dart';
import '../present/presence_coordinator.dart';
import '../present/presentation_state.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/quote_aware_text_editing_controller.dart';
import 'host_ask_inbox_page.dart' show HostAskInboxPage;
import 'partner/partner_chat_controller.dart';
import 'partner/partner_chat_runner_bridge.dart' show PartnerChatServices;
import '../app/partner_frontend_scope.dart';
import 'partner/partner_chat_shell_frame.dart';
import 'partner/partner_chat_test_hooks.dart';
import 'partner/partner_chat_view_models.dart';
import 'partner/partner_context_anchor.dart';
import 'partner/quick_chat_focus.dart';

export 'partner/partner_chat_view_models.dart'
    show
        kPinnedToBottomSlack,
        kNewSessionSentinel,
        kArchivedSessionsSentinel,
        PartnerMessageAttachment,
        PartnerMessageKind,
        PartnerMessage,
        projectSessionEntries,
        mergeRestoredMessages,
        PartnerChatPresentationMode;

/// 完整对话页（兼作快聊卡片内容承载页）。
class PartnerConversationPage extends StatefulWidget {
  const PartnerConversationPage({
    super.key,
    this.initialState = PresentationState.idle,
    this.initialTier = PresentationTier.animated,
    this.title,
    this.initialDraft,
    this.handoffRevision,
    this.initialContextAnchor,
    this.onContextAnchorChanged,
    this.bubbleContext,
    this.presentationMode = PartnerChatPresentationMode.fullPage,
    this.onDismissOverlay,
    this.onExpandToFull,
    this.onOpenCockpit,
    this.onTapContextAnchor,
    this.scrollController,
    this.documentPicker,
    this.cameraImagePicker,
    this.modelConfigReader,
  });

  final PresentationState initialState;
  final PresentationTier initialTier;
  final String? title;
  final String? initialDraft;

  /// 每次外部请求展开完整对话时递增，普通重建不回填已编辑或已发出的草稿。
  final int? handoffRevision;
  final PartnerContextAnchor? initialContextAnchor;
  final ValueChanged<PartnerContextAnchor?>? onContextAnchorChanged;
  final String? bubbleContext;
  final PartnerChatPresentationMode presentationMode;
  final VoidCallback? onDismissOverlay;
  final ValueChanged<String>? onExpandToFull;
  final VoidCallback? onOpenCockpit;
  final ValueChanged<PartnerContextAnchor>? onTapContextAnchor;

  @visibleForTesting
  final ScrollController? scrollController;

  @visibleForTesting
  final DocumentPickerChannel? documentPicker;

  @visibleForTesting
  final Future<PickedDocument?> Function()? cameraImagePicker;

  @visibleForTesting
  final Future<RouterModelConfig?> Function()? modelConfigReader;

  @override
  State<PartnerConversationPage> createState() =>
      PartnerConversationPageState();
}

/// 薄壳 State：持有输入框与滚动控制器，将界面能力交给控制器。
class PartnerConversationPageState extends State<PartnerConversationPage>
    with
        PartnerChatTestHooks<PartnerConversationPage>,
        InnerRouteVisibilityMixin<PartnerConversationPage>
    implements PartnerChatHost {
  final QuoteAwareTextEditingController _draft =
      QuoteAwareTextEditingController();
  final FocusNode _draftFocus = FocusNode();
  QuickChatFocus? _quickFocus;
  late final ScrollController _scroll =
      widget.scrollController ?? ScrollController();

  late final PartnerChatController _chat = PartnerChatController(
    services: PartnerFrontendScope.read(context)?.chat ?? const PartnerChatServices(),
    host: this,
    initialDraft: widget.initialDraft,
    initialContextAnchor: widget.initialContextAnchor,
    onContextAnchorChanged: widget.onContextAnchorChanged,
    draftController: _draft,
    draftFocus: _draftFocus,
    quickOverlay:
        widget.presentationMode == PartnerChatPresentationMode.quickOverlay,
  );

  bool _lastVisible = true;
  bool _widgetVisible = true;
  bool _innerRouteCovered = false;

  /// 当前挂在输入框上方的事项引用锚点（供快聊升格全屏读取）。
  PartnerContextAnchor? get currentContextAnchor => _chat.contextAnchor.value;

  @override
  PartnerChatController get testController => _chat;

  @override
  void initState() {
    super.initState();
    _chat.tier = widget.initialTier;
    _chat.state = widget.initialState;
    _chat.publishSeat();
    _chat.attach();
    if (widget.presentationMode == PartnerChatPresentationMode.quickOverlay) {
      _chat.desktop.addListener(_syncQuickInput);
      _quickFocus = QuickChatFocus(
        context,
        _draftFocus,
        _draft,
        external:
            AppRuntimeContainer.instance.quickChatMode.value ==
            QuickChatHostMode.externalTransparent,
      );
    }
  }

  @override
  void didUpdateWidget(covariant PartnerConversationPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.handoffRevision != oldWidget.handoffRevision) {
      _pageDrafts.handoff(
        widget.initialDraft ?? '',
        widget.initialContextAnchor,
      );
      return;
    }
    if (widget.initialContextAnchor != oldWidget.initialContextAnchor &&
        widget.initialContextAnchor != null) {
      _chat.setContextAnchor(widget.initialContextAnchor);
    }
  }

  late final _pageDrafts = PartnerPageDrafts(
    _chat,
    _draft,
    _draftFocus,
    setState,
  );

  @override
  bool get observeInnerRouteVisibility =>
      widget.presentationMode == PartnerChatPresentationMode.fullPage;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!observeInnerRouteVisibility) return;
    _widgetVisible = Visibility.of(context);
    _syncEffectiveFullPageVisibility();
  }

  @override
  void onInnerRouteCoveredChanged(bool covered) {
    _innerRouteCovered = covered;
    AppRuntimeContainer.instance.setInnerRouteCovered(
      covered || _homeSeatClaimed,
    );
    _syncEffectiveFullPageVisibility();
  }

  void _syncEffectiveFullPageVisibility() {
    final bool effectiveVisible =
        _widgetVisible && !_innerRouteCovered && !_homeSeatClaimed;
    if (effectiveVisible == _lastVisible) return;
    _lastVisible = effectiveVisible;
    if (!effectiveVisible) {
      unawaited(TtsReadAloudController.shared.stopForLifecycle());
    }
    _chat.noteFullPageVisibility(visible: effectiveVisible);
  }

  @override
  void dispose() {
    // 离开这一页就停播：整页退出、快聊浮窗收起、切走或压入二级页同一条规则。
    unawaited(TtsReadAloudController.shared.stopForLifecycle());
    final PresenceCoordinator? coordinator =
        AppRuntimeContainer.instance.presenceCoordinator;
    if (observeInnerRouteVisibility) {
      AppRuntimeContainer.instance.setInnerRouteCovered(false);
      unawaited(coordinator?.setFullPageVisible(false) ?? Future<void>.value());
      if (AppRuntimeContainer.instance.presenceCoordinator == null) {
        unawaited(PartnerHostLauncher.setDesiredVisible(true));
      }
    } else {
      unawaited(
        coordinator?.setQuickOverlayVisible(false) ?? Future<void>.value(),
      );
    }
    ensureLightweightAttentionTurnTrigger();
    if (_quickFocus != null) _chat.desktop.removeListener(_syncQuickInput);
    _quickFocus?.dispose();
    _draftFocus.dispose();
    _draft.dispose();
    _chat.dispose();
    if (widget.scrollController == null) _scroll.dispose();
    super.dispose();
  }

  void _syncQuickInput() {
    final current = _chat.desktop.active;
    _quickFocus?.transfer(current?.focus ?? _draftFocus, current?.field ?? _draft);
  }

  @override
  Future<RouterModelConfig?> readModelConfig() {
    final Future<RouterModelConfig?> Function()? reader =
        widget.modelConfigReader;
    if (reader != null) return reader();
    return RouterSettings(secrets: KeystoreSecretStore()).readConfig();
  }

  @override
  void showToast(String message, {bool warning = false}) {
    if (!mounted) return;
    AppToast.show(
      context,
      message: message,
      type: warning ? ToastType.warning : ToastType.hint,
      autoDismissDuration: const Duration(milliseconds: 1800),
    );
  }

  @override
  void openHostAskInbox() => unawaited(
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            HostAskInboxPage(previewEntries: _chat.devPreviewAsks.value),
      ),
    ),
  );

  /// 占席状态与打开流程在 lib/app/partner_home_seat_cover.dart（薄壳只装配）。
  late final PartnerHomeSeatClaim _seatClaim = PartnerHomeSeatClaim(
    onClaimChanged: _onSeatClaimChanged,
  );

  bool get _homeSeatClaimed => _seatClaim.claimed;

  void _onSeatClaimChanged(bool claimed) {
    if (!mounted) return;
    setState(() {});
    AppRuntimeContainer.instance.setInnerRouteCovered(
      claimed || _innerRouteCovered,
    );
    if (!claimed) _syncEffectiveFullPageVisibility();
  }

  @override
  void openPartnerHome() {
    if (_homeSeatClaimed || !mounted) return;
    _draftFocus.unfocus();
    _seatClaim.open(
      context,
      seat: _chat.seat,
      phase: _chat.phaseStatus,
      quick: !observeInnerRouteVisibility,
    );
  }

  @override
  void openRemoteWorkbench() => _pushRemoteWorkbench(null);

  /// 打开远控工作台并定位到指定远端会话（在运会话面板点行用）。
  void openRemoteSession(String sessionId) => _pushRemoteWorkbench(sessionId);

  void _pushRemoteWorkbench(String? sessionId) =>
      openRemoteWorkbenchPage(context, initialSessionId: sessionId);

  @override
  void openDevHome() => unawaited(
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (BuildContext _) => const DevHomePage()),
    ),
  );

  @override
  void navigateToFullPage(String draft) => widget.onExpandToFull?.call(draft);

  @override
  Future<PickedDocument?> pickDocument() async =>
      widget.documentPicker?.pickFile();

  @override
  Future<PickedDocument?> pickCameraImage() async =>
      widget.cameraImagePicker?.call();

  void _handleTapContextAnchor(PartnerContextAnchor anchor) {
    final ValueChanged<PartnerContextAnchor>? externalHandler =
        widget.onTapContextAnchor;
    if (externalHandler != null) {
      externalHandler(anchor);
      return;
    }
    if (widget.onOpenCockpit != null) {
      widget.onOpenCockpit!();
      return;
    }
    showToast('${anchor.badgeLabel} · ${anchor.title}');
  }

  @override
  Widget build(BuildContext context) {
    final bool isQuick =
        widget.presentationMode == PartnerChatPresentationMode.quickOverlay;
    final double statusBarTop = isQuick
        ? 0.0
        : MediaQuery.paddingOf(context).top;
    final frame = PartnerChatShellFrame(
      controller: _chat,
      mode: widget.presentationMode,
      statusBarTop: statusBarTop,
      moreMenuItems: partnerConversationActions(
        context,
        _chat,
        openPartnerHome: openPartnerHome,
        openHostAskInbox: openHostAskInbox,
        openCockpit: widget.onOpenCockpit,
      ),
      bubbleContext: widget.bubbleContext,
      onOpenHostAskInbox: openHostAskInbox,
      onTapRemote: openRemoteWorkbench,
      onOpenRemoteSession: openRemoteSession,
      onSeatTap: openPartnerHome,
      onSeatLongPress: kDebugMode ? openDevHome : openPartnerHome,
      onSeatDoubleTap: _chat.handleDoubleTapSeat,
      onExpandToFull: widget.onExpandToFull,
      onDismissOverlay: widget.onDismissOverlay,
      onOpenCockpit: widget.onOpenCockpit,
      onTapContextAnchor: _handleTapContextAnchor,
      draftController: _draft,
      draftFocus: _draftFocus,
      scrollController: _scroll,
      documentPicker: widget.documentPicker,
      cameraImagePicker: widget.cameraImagePicker,
    );
    return PartnerSeatCover(
      occupied: _homeSeatClaimed,
      child: isQuick || widget.handoffRevision == null
          ? frame
          : Column(
              children: [
                Expanded(child: frame),
                ListenableBuilder(
                  listenable: _chat.seat,
                  builder: (_, _) => _pageDrafts.switcher(),
                ),
              ],
            ),
    );
  }
}
