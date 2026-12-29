/// 对话页的状态机与数据入口：持有通知位、落桥事件、转发动作（不构造 Widget / 不碰 BuildContext）。
library;

import 'dart:async';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart' show ValueChanged, ValueListenable, ValueNotifier;
import 'package:flutter/widgets.dart'
    show FocusNode, TextEditingController, TextEditingValue, TextSelection;

import '../../app/runtime/app_runtime_container.dart';
import '../../app/runtime/emotion_dispatch.dart' show dispatchEmotionIds;
import '../../app/runtime/lightweight_runner.dart' show lightweightTurnCompletedNotifier;
import '../../bootstrap/edition_ports.dart';
import '../../core/config/debug_tools.dart';
import '../../core/events/partner_domain_event_bus.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/partner/emotion_marker.dart' show PartnerEmotionMarker, PartnerEmotionSegment;
import '../../core/partner/pack_manifest.dart';
import '../../core/partner/session_entry_projection.dart' as projection;
import '../../core/config/router_model_config.dart';
import '../../core/config/router_settings.dart';
import '../../data/partner_data_layer.dart';
import '../../present/attention_turn_trigger.dart';
import '../../present/pack_loader.dart';
import '../../present/pack_prefs.dart' show currentCompanionPackId, partnerPackConfigNotifier;
import '../../present/presentation_state.dart';
import '../../present/presence_coordinator.dart';
import '../../present/short_event_bus.dart';
import '../../present/session_list_rows.dart' show PartnerConversationHistoryEntry;
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../../worker/host_ask_debounce.dart' show HostAskPendingCounter;
import '../../remote/host_link.dart' show HostLinkState;
import '../../router/conversation_runner.dart' show PartnerConversationRunner, PartnerReply;
import '../../router/input_ref.dart';
import '../../router/model_request.dart' show ModelContentPart;
import '../../router/router_service.dart' show kSurfaceHintCompactOverlay, kSurfaceHintFullChat;
import '../../router/session_entry_json.dart' show PersistedChatAttachment;
import '../../router/session_registry.dart' show PartnerArchivedSessionVersion, PartnerSessionIds;
import '../../router/status_tag.dart' show StatusPhraseDebouncer, stripStatusBlocks;
import '../../services/file_library/chat_attachment_io.dart';
import '../../services/file_library/chat_attachment_service.dart';
import '../../services/file_library/material_collection_intent.dart';
import '../../widgets/common/quote_aware_text_editing_controller.dart';
import '../partner_write_flow.dart';
import '../partner_draft_stash.dart';
import 'partner_attachment_submission.dart';
import 'partner_local_draft_recovery.dart';
import 'partner_chat_history_loader.dart';
import 'partner_chat_runner_bridge.dart';
import 'partner_chat_view_models.dart';
import 'partner_chat_write_flow.dart';
import 'partner_context_anchor.dart';
import 'partner_desktop_entry.dart';
import 'partner_desktop_source.dart';
import 'partner_present_store.dart';
import '../../core/tts/tts_input_gate.dart';
import '../../core/tts/tts_input_surface.dart';
import 'partner_read_aloud_auto.dart';

export 'partner_chat_view_models.dart'
    show PartnerChatHost, PartnerChatLocateQuotedMessage, PartnerChatScrollToBottom, PartnerChatUiCommand;

part 'partner_chat_controller_lifecycle.dart';

/// 对话页的状态机（笔 6 起承载全部业务状态：消息、会话、写链、在场）。
class PartnerChatController {
  PartnerChatController({
    required this.services,
    required this.host,
    this.initialDraft,
    this.initialContextAnchor,
    this.onContextAnchorChanged,
    this.draftController,
    this.draftFocus,
    this.quickOverlay = false,
  }) {
    contextAnchor.value = initialContextAnchor;
    _bridge = PartnerChatRunnerBridge(
      services: services,
      emit: _onEvent,
      sessionId: () => sessionId,
      personaKey: () => personaKey,
      allowSend: () => sessionId == mainSessionId,
    );
    _writeFlow = PartnerChatWriteFlow(
      services: services,
      sessionId: () => sessionId,
      attached: () => _attached,
      ownerPersonaKey: () => personaKey,
      messages: () => messages.value,
      setMessages: _setMessages,
      sending: () => sending.value,
      onScrollToBottom: scrollToBottom,
    );
    _packLoader = PartnerChatPackLoader(services: services);
    _presenceLink = PartnerChatPresenceLink(services: services, attached: () => _attached);
    _historyLoader = PartnerChatHistoryLoader(
      dataLayer: () => services.dataLayer,
      loadedPack: () => loadedPack,
      pack: () => pack,
      loadCards: loadCardsForProposals,
    );
    _bridge.historyLoader = _historyLoader;
    _phaseDebouncer = StatusPhraseDebouncer(
      onEmit: (String? phrase) {
        if (!_attached) return;
        phaseStatus.value = phrase;
      },
    );
    _bridge.bindPhaseListener((String? status) {
      _phaseDebouncer.push(status);
    });
    seat = ValueNotifier<PartnerSeatVm>(_seatVm());
  }

  final PartnerChatServices services;
  final PartnerChatHost host;
  final String? initialDraft;
  final PartnerContextAnchor? initialContextAnchor;
  final ValueChanged<PartnerContextAnchor?>? onContextAnchorChanged;
  final TextEditingController? draftController;
  final FocusNode? draftFocus;
  final bool quickOverlay;
  Object _account = Object();
  bool hasOtherPageDrafts = false;
  late final desktop = PartnerDesktopSource(
    () => (account: _account, persona: personaKey, session: sessionId),
    quick: quickOverlay,
    fresh: quickOverlay &&
        AppRuntimeContainer.instance.quickChatMode.value == QuickChatHostMode.externalTransparent &&
        initialContextAnchor == null &&
        (initialDraft?.isEmpty ?? true),
    entry: EditionPorts.personal
        ? PartnerDesktopEntry(
            dataLayer: () => services.dataLayer,
            settings: () => services.routerSettings,
            phoneState: _phoneState,
          )
        : null,
  );

  void _onAccountChanged() {
    _account = Object();
    desktop.releaseOwner();
    _tryDesktopEntry();
  }

  late PartnerChatRunnerBridge _bridge;
  late final PartnerChatHistoryLoader _historyLoader;
  late final StatusPhraseDebouncer _phaseDebouncer;

  final ValueNotifier<List<PartnerMessage>> messages = ValueNotifier<List<PartnerMessage>>(const <PartnerMessage>[]);
  final ValueNotifier<String?> streamingPrefix = ValueNotifier<String?>(null);
  final ValueNotifier<bool> hasStreaming = ValueNotifier<bool>(false);
  final ValueNotifier<bool> sending = ValueNotifier<bool>(false);
  final ValueNotifier<String?> blockedReason = ValueNotifier<String?>(null);
  final ValueNotifier<String?> phaseStatus = ValueNotifier<String?>(null);
  late final ValueNotifier<PartnerSeatVm> seat;
  final ValueNotifier<PartnerScrollVm> scroll = ValueNotifier<PartnerScrollVm>(
    const PartnerScrollVm(showScrollToBottom: false, composerHeight: 0, pinnedToBottom: true),
  );
  final ValueNotifier<List<ChatStagedAttachment>> stagedAttachments = ValueNotifier<List<ChatStagedAttachment>>(
    const <ChatStagedAttachment>[],
  );
  final ValueNotifier<PartnerContextAnchor?> contextAnchor = ValueNotifier<PartnerContextAnchor?>(null);
  final ValueNotifier<PartnerWorklineVm> workline = ValueNotifier<PartnerWorklineVm>(
    const PartnerWorklineVm(assignmentIds: <String>[]),
  );
  final ValueNotifier<HostLinkState> _hostLinkNotifier = ValueNotifier<HostLinkState>(HostLinkState.idle);
  final StreamController<PartnerChatUiCommand> _commands = StreamController<PartnerChatUiCommand>.broadcast();

  String personaKey = CompanionProfileStore.activePersonaKey;
  String sessionId = PartnerSessionIds.mainConversation;
  PresentationTier tier = PresentationTier.animated;
  PresentationState state = PresentationState.idle;
  bool partnerHidden = false;
  PartnerPackManifest? pack;
  LoadedPack? loadedPack;

  late final PartnerChatWriteFlow _writeFlow;
  late final PartnerChatPackLoader _packLoader;
  late final PartnerChatPresenceLink _presenceLink;
  void Function()? scrollToBottomIfPinned;

  bool _checkingSend = false;
  String _lastObservedDraftText = '';

  /// 未发送内容按「伙伴 + 会话」暂存，见 lib/ui/partner_draft_stash.dart。
  late final PartnerDraftStash _drafts = PartnerDraftStash(
    field: draftController,
    staged: stagedAttachments,
    onObservedText: (String text) => _lastObservedDraftText = text,
    hooks: (
      viewEpoch: () => _historyActions.viewEpoch,
      personaKey: () => personaKey,
      sessionId: () => sessionId,
      attached: () => _attached,
      stopReadAloud: PartnerReadAloudAuto.stop,
      releaseRunner: _bridge.releasePooledRunner,
      beginSwitch: () {
        desktop.close();
        _bridge.beginSessionSwitch();
      },
      setSessionId: (String id) => sessionId = id,
      resetUi: _resetSessionUiState,
      wire: wire,
    ),
  );
  bool _attached = false;
  late final PartnerChatHistoryActions _historyActions = PartnerChatHistoryActions(
    loader: _historyLoader,
    current: () => (attached: _attached, id: sessionId, main: mainSessionId, personaKey: personaKey),
    onSwitch: (id) => _drafts.switchTo(id),
  );
  String? _lastDoubleTapAction;
  PresenceCoordinator? _boundPresence;
  StreamSubscription<HostSessionStateEvent>? _hostSessionEventSub;
  StreamSubscription<PartnerConversationUpdatedEvent>? _conversationUpdatedSub;
  final Random _seatRng = Random();

  /// 意图流。
  Stream<PartnerChatUiCommand> get commands => _commands.stream;

  /// 桥（供壳读在飞轮数等只读量）。
  PartnerChatRunnerBridge get bridge => _bridge;

  /// 历史投影器（壳读窗口时用）。
  PartnerChatHistoryLoader get historyLoader => _historyLoader;

  /// 宿主连接状态（顶部胶囊订阅）。
  ValueListenable<HostLinkState> get hostLink => _hostLinkNotifier;

  /// 换伙伴后算「当前这条主对话」。
  String get mainSessionId => PartnerSessionIds.mainConversationFor(personaKey);

  PartnerSeatVm _seatVm() => PartnerSeatVm(
    state: deriveSeatPresentationState(
      fallbackState: state,
      sending: sending.value,
      streaming: hasStreaming.value,
      phaseStatus: phaseStatus.value,
    ),
    tier: tier,
    pack: pack,
    loadedPack: loadedPack,
    hidden: partnerHidden,
    statusLabel: null,
    seatSize: partnerPackConfigNotifier.value.seatSize,
    streaming: hasStreaming.value,
  );

  /// 把当前状态推进座位通知位（状态/档位/资源包变了就调）。
  void publishSeat() => seat.value = _seatVm();

  /// 接上页面生命周期：读初始会话、挂五个监听、装配一次。
  void attach() {
    if (_attached) return;
    _attached = true;
    _historyActions.invalidateView();
    personaKey = CompanionProfileStore.activePersonaKey;
    sessionId = PartnerSessionIds.mainConversationFor(personaKey);
    _packLoader.seedSelection(currentCompanionPackId);
    final String? draft = initialDraft;
    final TextEditingController? controller = draftController;
    if (draft != null && draft.isNotEmpty && controller != null) {
      controller.text = draft;
      controller.selection = TextSelection.collapsed(offset: controller.text.length);
    }
    _lastObservedDraftText = controller?.text ?? '';
    controller?.addListener(_onDraftTextChanged);
    partnerPackConfigNotifier.addListener(_onPackConfigChanged);
    activeCompanionNotifier.addListener(_onCompanionChanged);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.addListener(_onAccountChanged);
    AppRuntimeContainer.instance.remoteAccountRevision.addListener(_onAccountChanged);
    RouterSettings.addConfigChangeListener(_onModelConfigHotReload);
    lightweightTurnCompletedNotifier.addListener(_onLightweightTurnCompleted);
    AppRuntimeContainer.instance.presenceCoordinatorNotifier.addListener(_rebindPresence);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(_rebindRemotePort);
    _hostSessionEventSub = PartnerDomainEventBus.shared.on<HostSessionStateEvent>().listen(_onHostSessionStateEvent);
    _conversationUpdatedSub = PartnerDomainEventBus.shared.on<PartnerConversationUpdatedEvent>().listen(
      _onConversationUpdatedEvent,
    );
    phaseStatus.addListener(publishSeat);
    sending.addListener(publishSeat);
    hasStreaming.addListener(publishSeat);
    // 首次绑定与后续替换均由 _rebindPresence 发起交接，每次只上报一个首帧。
    _rebindPresence();
    _rebindRemotePort();
    unawaited(loadPack());
    unawaited(wire());
    _tryDesktopEntry();
  }

  /// 摘掉所有监听与运行器引用（页面 dispose）。
  void detach() {
    if (!_attached) return;
    _attached = false;
    _historyActions.invalidateView();
    _packLoader.invalidateCurrentLoad();
    draftController?.removeListener(_onDraftTextChanged);
    partnerPackConfigNotifier.removeListener(_onPackConfigChanged);
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    AppRuntimeContainer.instance.partnerDataLayerNotifier.removeListener(_onAccountChanged);
    AppRuntimeContainer.instance.remoteAccountRevision.removeListener(_onAccountChanged);
    desktop.close();
    RouterSettings.removeConfigChangeListener(_onModelConfigHotReload);
    lightweightTurnCompletedNotifier.removeListener(_onLightweightTurnCompleted);
    AppRuntimeContainer.instance.presenceCoordinatorNotifier.removeListener(_rebindPresence);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(_rebindRemotePort);
    _boundPresence?.removeListener(_onCoordinatorChanged);
    _boundPresence = null;
    unawaited(_hostSessionEventSub?.cancel() ?? Future<void>.value());
    _hostSessionEventSub = null;
    unawaited(_conversationUpdatedSub?.cancel() ?? Future<void>.value());
    _conversationUpdatedSub = null;
    _phaseDebouncer.clear();
    phaseStatus.removeListener(publishSeat);
    sending.removeListener(publishSeat);
    hasStreaming.removeListener(publishSeat);
    _bridge.detachHostLink();
    _bridge.release();
    unawaited(_commands.close());
  }

  void _onDraftTextChanged() {
    final String current = draftController?.text ?? '';
    if (current == _lastObservedDraftText) return;
    _lastObservedDraftText = current;
    if (current.trim().isNotEmpty) {
      AttentionTurnTrigger.noteUserTyping();
    }
  }

  void _rebindPresence() {
    if (!_attached) return;
    final PresenceCoordinator? next = services.presence;
    if (!identical(_boundPresence, next)) {
      _boundPresence?.removeListener(_onCoordinatorChanged);
      _boundPresence = next;
      next?.addListener(_onCoordinatorChanged);
      if (next != null) {
        unawaited(_beginHandoffToFullPage());
      }
    }
    _syncStateFromCoordinator();
  }

  void _rebindRemotePort() {
    if (!_attached) return;
    _bridge.bindGlobalHostAsks(_hostLinkNotifier);
    _bridge.startAttentionFeeds();
  }

  void _onHostSessionStateEvent(HostSessionStateEvent event) {
    if (!_attached || event.running) return;
    if (event.stopReason == 'unmanaged_idle') return;
    if (_bridge.inFlightUserTurns > 0 || _bridge.runner == null) return;
    unawaited(_bridge.wakeFromInbox());
  }

  void _onConversationUpdatedEvent(PartnerConversationUpdatedEvent event) {
    if (!_attached || _bridge.inFlightUserTurns > 0) return;
    if (event.sessionId != sessionId) return;
    unawaited(_bridge.syncFromOverlayTurn());
  }

  /// 更新当前输入框上方的纯事项引用锚点。
  void setContextAnchor(PartnerContextAnchor? next) {
    if (contextAnchor.value == next) return;
    contextAnchor.value = next;
    onContextAnchorChanged?.call(next);
  }

  /// 清除当前输入框上方的事项引用锚点。
  void clearContextAnchor() => setContextAnchor(null);

  /// 记录用户在看板/页面上的直接操作回执（轻量零 Token 写入主对话历史）。
  Future<void> recordUiActionReceipt({required String actionSummary, PartnerContextAnchor? anchor}) async {
    final PartnerConversationRunner? runner = _bridge.runner;
    if (runner != null) {
      await runner.recordUiActionReceipt(summary: actionSummary, contextAnchor: anchor);
      return;
    }
    final layer = services.dataLayer;
    if (layer == null) return;
    await PartnerConversationRunner.recordUiActionReceiptToHistory(
      db: layer.partnerDatabase,
      personaKey: personaKey,
      sessionId: sessionId,
      summary: actionSummary,
      contextAnchor: anchor,
    );
  }

  /// 装配一次运行器（切会话、换伙伴、配置热重载都走它）。
  Future<void> wire({bool restoreMessages = true}) async {
    await _bridge.wire(restoreMessages: restoreMessages);
  }

  void _onEvent(PartnerChatEvent event) {
    switch (event) {
      case PartnerChatStreamDelta(:final String? prefix):
        _setStreaming(prefix);
      case PartnerChatProcessSegment(:final String segment):
        // 这一段已经说完并落成正式气泡，正在长的前缀让位（同一次写入）。
        _setStreaming(null);
        _appendMessage(
          PartnerMessage(
            text: segment,
            fromPartner: true,
            packVersion: pack?.packVersion,
            kind: PartnerMessageKind.process,
            createdAt: DateTime.now(),
          ),
        );
      case PartnerChatTurnFinished(
        :final PartnerReply reply,
        :final int processSegments,
        :final bool fromInbox,
        :final String? sentText,
      ):
        unawaited(_finishTurn(reply, processSegments: processSegments, fromInbox: fromInbox, sentText: sentText));
      case PartnerChatBlocked(:final String? reason):
        blockedReason.value = reason;
      case PartnerChatMessagesRestored(:final List<PartnerMessage> messages, :final bool overlay):
        if (overlay) {
          _writeFlow.applyOverlayReprojection(messages);
        } else {
          _applyRestoredWindow(messages);
        }
      case PartnerChatTurnActivity(:final bool busy):
        sending.value = busy;
    }
  }

  void _setStreaming(String? prefix) {
    final bool wasStreaming = streamingPrefix.value != null;
    streamingPrefix.value = prefix;
    final bool nowStreaming = prefix != null;
    if (nowStreaming && prefix.isNotEmpty) {
      _phaseDebouncer.clear();
    }
    if (wasStreaming != nowStreaming) hasStreaming.value = nowStreaming;
  }

  void _setMessages(List<PartnerMessage> next) {
    messages.value = List<PartnerMessage>.unmodifiable(next);
  }

  void _appendMessage(PartnerMessage message) {
    _setMessages(<PartnerMessage>[...messages.value, message]);
  }

  Future<void> _finishTurn(
    PartnerReply reply, {
    required int processSegments,
    required bool fromInbox,
    String? sentText,
  }) async {
    // 卡片加载要 await，期间可能已经切走。只查 attached 不够：伙伴与会话 id
    // 还可能 A→B→A 转回原样，那时只有视图代际认得出页面已经换过一轮。
    final String ownerSession = sessionId;
    final String ownerPersona = personaKey;
    final int ownerEpoch = _historyActions.viewEpoch;
    bool stillOnOwner() =>
        isStillOnOwner(_attached, sessionId, personaKey, ownerSession, ownerPersona) &&
        _historyActions.viewEpoch == ownerEpoch;
    _setStreaming(null);
    _phaseDebouncer.clear();
    phaseStatus.value = null;
    if (reply.superseded || reply.absorbed || reply.cancelled || reply.errorCode == PartnerReply.cancelledCode) {
      if (_bridge.inFlightUserTurns == 0) {
        sending.value = false;
        state = PresentationState.idle;
        publishSeat();
        services.presence?.onTurnCompleted();
      }
      return;
    }
    final results = await PartnerPresentStore.notes(services.dataLayer, reply.savedNotes);
    if (!stillOnOwner()) return;
    final List<ConfirmCardState> cards = await loadCardsForProposals(reply.proposalIds);
    if (!stillOnOwner()) return;
    final String bodyText = reply.finalText.trim().isNotEmpty
        ? reply.finalText
        : (processSegments > 0 || results.isNotEmpty ? '' : reply.text);
    final bool hasBody = bodyText.trim().isNotEmpty;
    final List<PartnerEmotionSegment> segments = !hasBody
        ? const <PartnerEmotionSegment>[]
        : PartnerEmotionMarker.parseTolerant(
            bodyText,
            emotionIds: projection.partnerEmotionIds(loadedPack: loadedPack, pack: pack),
            labels: <String, String>{
              for (final MapEntry<String, PartnerPackEmotion> entry
                  in (pack?.emotions ?? const <String, PartnerPackEmotion>{}).entries)
                entry.key: entry.value.label,
            },
          );
    final bool stillBusy = _bridge.inFlightUserTurns > 0;
    sending.value = stillBusy;
    if (!stillBusy) {
      state = reply.ok ? PresentationState.idle : PresentationState.unavailable;
      publishSeat();
      services.presence?.onTurnCompleted();
    }
    if (hasBody || cards.isNotEmpty || results.isNotEmpty) {
      final List<String> emotionIds = <String>[
        for (final PartnerEmotionSegment segment in segments)
          if (segment.isEmotion) segment.emotionId,
      ];
      _appendMessage(
        PartnerMessage(
          text: hasBody ? bodyText : cards.isNotEmpty ? PartnerReadAloudAuto.confirmPrompt : '已保存笔记。',
          results: results,
          fromPartner: true,
          segments: segments,
          packVersion: pack?.packVersion,
          emotionId: emotionIds.isEmpty ? null : emotionIds.last,
          worklineIds: reply.assignmentIds,
          cards: cards,
          createdAt: DateTime.now(),
          seq: reply.replySeq,
        ),
      );
    } else if (!reply.ok) {
      _appendMessage(
        PartnerMessage(
          text: '这次请求未能完成，请检查网络或模型配置后重试。',
          fromPartner: true,
          packVersion: pack?.packVersion,
          createdAt: DateTime.now(),
        ),
      );
      // 只回填这一轮的原文，且只还回它自己那个会话；收件箱轮次没有原话。
      if (sentText != null && stillOnOwner()) _drafts.restoreFailed(sentText);
    }
    // 自动朗读只在真的追加了一条时触发：同一轮不会重播（来源标识去重）。
    if (hasBody || cards.isNotEmpty || !reply.ok) {
      unawaited(
        PartnerReadAloudAuto.announceTurn(
          messages.value.last,
          sessionId: sessionId,
          personaKey: personaKey,
          quick: quickOverlay,
        ),
      );
    }
    _setMessages(
      backfillTurnMessageSeqs(
        messages.value,
        userSeq: reply.userSeq,
        processSeqs: reply.processSeqs,
        replySeq: reply.replySeq,
      ),
    );
    _commands.add(const PartnerChatScrollToBottom());
    if (hasBody) {
      dispatchEmotionIds(<String>[
        for (final PartnerEmotionSegment segment in segments)
          if (segment.isEmotion) segment.emotionId,
      ]);
    }
    if (cards.isNotEmpty) unawaited(syncOverlayConfirmSummary());
  }

  /// 发送是强结束信号：与清空正文同一同步帧通知闸门，不能等发送返回。
  void _noteSubmitted() => TtsInputGate.shared.noteSubmitted(kPartnerInputSurfaceId);

  Future<void> send() async {
    if (desktop.blockPhoneSend) return;
    if (sessionId != mainSessionId) {
      blockedReason.value = '旧对话只能查看，不能在这里继续。请回到当前对话里接着说。';
      host.showToast('旧对话只能查看，不能在这里继续。回到当前对话就能接着聊。');
      return;
    }
    if (_checkingSend) return;
    final submittedRunner = _bridge.runner;
    final int submittedEpoch = _historyActions.viewEpoch;
    final PartnerAttachmentSubmission submission = PartnerAttachmentSubmission(
      draftController: draftController,
      stagedAttachments: stagedAttachments,
      contextAnchor: contextAnchor,
      persona: personaKey,
      scope: sessionId,
      localTime: DateTime.now(),
    );
    if (submission.isEmpty) {
      submission.stop();
      return;
    }
    final InputRef inputRef = submission.inputRef;
    final String rawDraft = submission.rawDraft;
    final String text = submission.text;
    final List<ChatStagedAttachment> staged = submission.staged;
    bool isOriginalTarget() =>
        _attached &&
        !desktop.blockPhoneSend &&
        inputRef.scope == sessionId &&
        inputRef.persona == personaKey &&
        _historyActions.viewEpoch == submittedEpoch && // 切走再切回也须中止
        identical(submittedRunner, _bridge.runner);
    bool canContinue() => submission.stillMatches(targetIsOriginal: isOriginalTarget);
    _checkingSend = true;
    bool handedOff = false;
    try {
      if (staged.any((ChatStagedAttachment a) => a.isImage)) {
        final RouterModelConfig? config = await host.readModelConfig();
        if (!canContinue()) return;
        if (config != null && !config.multimodal) {
          host.showToast('当前模型「${config.defaultModelId}」不支持图片输入，请切换多模态模型或移除图片后再发送。', warning: true);
          return;
        }
      }

      final List<ChatStagedAttachment> verified;
      try {
        verified = await submission.verifyOriginals();
      } on FormatException {
        if (!canContinue()) return;
        host.showToast('所选的附件已变化或无法读取，草稿已保留，请移除后重新选择。', warning: true);
        return;
      }
      if (!canContinue()) return;

      if (_bridge.runner == null) {
        if (verified.isNotEmpty || desktop.entry != null || desktop.hasPairedComputer) {
          host.showToast('未送达，草稿已保留。请连接电脑或检查手机模型。', warning: true);
          return;
        }
        _appendMessage(PartnerMessage(text: blockedReason.value ?? '还没有配置对话模型，请先前往「设置 → 大脑与模型」完成配置。', fromPartner: true));
        _commands.add(const PartnerChatScrollToBottom());
        return;
      }

      final List<ModelContentPart> parts = buildSubmittedChatParts(text, verified);
      final List<PendingWorkspaceFile> submittedFiles = buildSubmittedPhoneFiles(
        originalUserText: rawDraft.trim(),
        staged: verified,
        hasQuotedContext: submission.hasQuotedContext,
      );
      final List<PersistedChatAttachment> historyAttachments = await persistChatAttachmentsToDir(
        chatAttachmentPersistenceInputs(verified),
        rootFilesDir: AppRuntimeContainer.instance.partnerDataLayer?.filesDir,
      );
      if (!canContinue()) {
        await discardPersistedChatAttachments(historyAttachments);
        return;
      }
      final persistedAttachments = bindSubmittedWorkspaceFiles(historyAttachments, submittedFiles);
      final bubbleAttachments = submission.messageAttachments(verified);
      final utteranceText = submission.utteranceText(verified);
      submission.stop();
      _appendMessage(
        PartnerMessage(
          text: text,
          fromPartner: false,
          attachments: bubbleAttachments,
          createdAt: inputRef.localTime,
          contextAnchor: inputRef.quotedItem,
        ),
      );
      draftController?.clear();
      _drafts.forgetFor(personaKey, sessionId);
      _noteSubmitted();
      stagedAttachments.value = const <ChatStagedAttachment>[];
      if (identical(contextAnchor.value, inputRef.quotedItem)) clearContextAnchor();
      _bridge.noteTurnStarted();
      sending.value = true;
      _commands.add(const PartnerChatScrollToBottom());
      _checkingSend = false;
      handedOff = true;
      await deliverWithLocalDraftRecovery(
        sent: submission,
        field: draftController,
        staged: stagedAttachments,
        anchor: contextAnchor,
        restoreAnchor: setContextAnchor,
        sameConversation: () =>
            _attached && !desktop.blockPhoneSend &&
            _historyActions.viewEpoch == submittedEpoch &&
            personaKey == inputRef.persona && sessionId == inputRef.scope,
        attachmentChanged: () => host.showToast('有附件已变更或无法读取，请重新选择。', warning: true),
        deliver: () => _bridge.deliver(
          utteranceText,
          attachments: bubbleAttachments,
          persistedAttachments: persistedAttachments,
          parts: parts,
          inputRef: inputRef,
          surfaceHint: quickOverlay ? kSurfaceHintCompactOverlay : kSurfaceHintFullChat,
        ),
      );
    } finally {
      submission.stop();
      if (!handedOff) _checkingSend = false;
    }
  }

  /// 物理中止当前这一轮生成：同步收起界面流式/忙态并中止底层在途请求。
  void cancel() {
    _setStreaming(null);
    _phaseDebouncer.clear();
    phaseStatus.value = null;
    sending.value = false;
    state = PresentationState.idle;
    publishSeat();
    services.presence?.onTurnCompleted();
    unawaited(_bridge.cancelActiveTurn());
  }

  /// 追加一条气泡（开发期验证入口与测试都要用它，不整份替换）。
  void appendMessage(PartnerMessage message) => _appendMessage(message);

  /// 清空当前对话：同步清除本地会话历史与窗口缓存，避免切页或重启后消息复活。
  void clearMessages() {
    if (messages.value.isEmpty) return;
    PartnerReadAloudAuto.stop(sessionId);
    _setStreaming(null);
    _phaseDebouncer.clear();
    phaseStatus.value = null;
    sending.value = false;
    _setMessages(const <PartnerMessage>[]);
    final String targetId = sessionId;
    unawaited(
      _historyLoader.clearSessionHistory(personaKey: personaKey, sessionId: targetId).then((bool ok) async {
        if (ok && _attached && sessionId == targetId) {
          await wire(restoreMessages: false);
        }
      }),
    );
  }

  /// 把一段话以蓝色内联芯片（或兼容纯文本控制器时以引用块）插入输入框。
  void quoteIntoComposer(String text) => insertPartnerChatQuote(draftController, draftFocus, text);

  /// 把旧档原话带回当前对话草稿，保留已有正文与选区，不改写草稿。
  void carryLegacyQuoteIntoComposer(String text) {
    final TextEditingController? controller = draftController;
    if (controller == null) return;
    final String cleaned = PartnerEmotionMarker.stripInvisiblePlaceholders(
      stripStatusBlocks(text),
    ).trim();
    if (cleaned.isEmpty) return;
    if (controller is QuoteAwareTextEditingController) {
      controller.insertQuote(cleaned, at: controller.text.length);
    } else {
      final String quoted = formatMarkdownBlockquote(cleaned);
      final String body = controller.text.trimRight();
      final String next = body.isEmpty ? '$quoted\n\n' : '$body\n$quoted\n\n';
      controller.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    }
    draftFocus?.requestFocus();
  }

  /// 按引用原文倒查被引原消息，命中即发出定位滚动意图（未命中提示找不到原消息）。
  void locateQuotedMessage(String quote, {required String excludeMessageKey}) {
    final String? key = quotedSourceMessageKey(messages.value, quote, excludeKey: excludeMessageKey);
    if (key == null) {
      host.showToast('未在当前对话中找到原消息');
      return;
    }
    _commands.add(PartnerChatLocateQuotedMessage(key));
  }

  void _resetSessionUiState() {
    _writeFlow.resetForSessionSwitch();
    _setStreaming(null);
    _phaseDebouncer.clear();
    phaseStatus.value = null;
    _setMessages(const <PartnerMessage>[]);
    stagedAttachments.value = const <ChatStagedAttachment>[];
    blockedReason.value = null;
    sending.value = false;
    state = PresentationState.idle;
    publishSeat();
  }

  PartnerChatHistoryActions get historyActions => _historyActions;
  Future<void> createSession() async {
    host.showToast('每位伙伴只有一条对话，直接在眼前这条里说就行。');
  }

  Future<bool> deleteArchivedSession(String targetId, PartnerArchivedSessionVersion expected) =>
      deleteArchivedWithDraftCleanup(
        _drafts,
        personaKey: () => personaKey,
        targetId: targetId,
        expected: expected,
        delete: _historyLoader.deleteArchivedSession,
      );

  Future<PartnerChatSessionsData?> loadSessions() =>
      _historyLoader.loadSessions(mainSessionId: mainSessionId, ownerPersonaKey: personaKey);
  Future<List<PartnerConversationHistoryEntry>?> loadConversationHistoryFor({
    required String ownerPersonaKey,
    required String expectedMainSessionId,
    PartnerDataLayer? expectedDataLayer,
    bool Function()? isStillCurrent,
  }) => _historyLoader.loadConversationHistory(
    mainSessionId: expectedMainSessionId,
    ownerPersonaKey: ownerPersonaKey,
    expectedDataLayer: expectedDataLayer,
    isStillCurrent: isStillCurrent,
  );

  Future<PartnerConversationHistoryDetail?> loadConversationHistoryDetailFor({
    required String ownerPersonaKey,
    required String targetId,
    required String expectedMainSessionId,
    PartnerDataLayer? expectedDataLayer,
    bool Function()? isStillCurrent,
  }) => _historyLoader.loadConversationHistoryDetail(
    ownerPersonaKey: ownerPersonaKey,
    sessionId: targetId,
    mainSessionId: expectedMainSessionId,
    expectedDataLayer: expectedDataLayer,
    isStillCurrent: isStillCurrent,
  );
  void requestSessionsPanel() => _commands.add(const PartnerChatShowSessionsPanel());
  Future<void> confirmCard(String planId) => _writeFlow.confirmCard(planId);
  Future<void> cancelCard(String planId) => _writeFlow.cancelCard(planId);
  Future<void> syncOverlayConfirmSummary() => _writeFlow.syncOverlayConfirmSummary();
  Future<List<ConfirmCardState>> loadCardsForProposals(List<String> planIds) =>
      _writeFlow.loadCardsForProposals(planIds);
  Future<PartnerWriteFlow?> ensureWriteFlow() => _writeFlow.ensureWriteFlow();
  String? get workspaceRoot => _writeFlow.workspaceRoot;

  void _applyRestoredWindow(List<PartnerMessage> restored) {
    if (restored.isEmpty) return;
    _setMessages(mergeRestoredMessages(existing: messages.value, restored: restored));
    final void Function()? pinned = scrollToBottomIfPinned;
    if (pinned != null) {
      pinned();
      return;
    }
    _commands.add(const PartnerChatScrollToBottom());
  }

  void applyRestoredWindow(List<PartnerMessage> restored) => _applyRestoredWindow(restored);
  void setStagedAttachments(List<ChatStagedAttachment> next) =>
      stagedAttachments.value = List<ChatStagedAttachment>.unmodifiable(next);
  void setPartnerHiddenLocally(bool hidden) {
    if (partnerHidden == hidden) return;
    partnerHidden = hidden;
    publishSeat();
  }

  final ValueNotifier<List<HostAskEntry>> devPreviewAsks = ValueNotifier<List<HostAskEntry>>(const <HostAskEntry>[]);
  void adoptRunner(PartnerConversationRunner runner) {
    _bridge.adoptRunnerForTest(runner);
    blockedReason.value = null;
  }

  void noteTurnStarted() => _bridge.noteTurnStarted();
  void seedMessages(List<PartnerMessage> next) => _setMessages(List<PartnerMessage>.unmodifiable(next));
  Future<void> deliverForTest(String text) => _bridge.deliver(text);

  void dispose() {
    detach();
    desktop.dispose();
    for (final ValueNotifier<Object?> n in <ValueNotifier<Object?>>[
      messages,
      streamingPrefix,
      hasStreaming,
      sending,
      blockedReason,
      phaseStatus,
      seat,
      scroll,
      stagedAttachments,
      contextAnchor,
      workline,
      _hostLinkNotifier,
      devPreviewAsks,
    ]) {
      n.dispose();
    }
    _phaseDebouncer.dispose();
    scrollToBottomIfPinned = null;
  }

  void scrollToBottom() => _commands.add(const PartnerChatScrollToBottom());
  void publishScroll(PartnerScrollVm vm) => scroll.value = vm;
  void noteFullPageVisibility({required bool visible}) {
    desktop.setVisible(visible);
    if (visible) _tryDesktopEntry();
    _presenceLink.noteFullPageVisibility(visible: visible);
  }

  void scheduleGreetingIfNeeded() => _presenceLink.scheduleGreetingIfNeeded(packReady: loadedPack != null);
  Future<void> _beginHandoffToFullPage() => _presenceLink.beginHandoffToFullPage(quickOverlay: quickOverlay);
  bool get verifyingWrite => debugToolsNotifier.value.writeChainProbe;
  bool get attached => _attached;
}
