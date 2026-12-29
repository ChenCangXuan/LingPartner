part of 'partner_chat_shell_frame.dart';

extension _PartnerChatShellInteractions on _PartnerChatShellFrameState {
  Future<void> _expandQuick() async {
    final desktop = _desktop;
    if (desktop != null) {
      if (desktop.writable && !await desktop.prepareExpansion()) {
        if (mounted) {
          AppToast.show(
            context,
            message: desktop.fresh
                ? '完整对话有其他草稿或暂时无法保存。本次输入仍在快聊。'
                : '未能保存草稿，请重试',
            type: ToastType.warning,
          );
        }
        return;
      }
      if (!mounted || desktop != _desktop) return;
      desktop.expandPreview();
      // 电脑原稿已跟随配对保存，不能另塞一份到手机输入框。
      widget.onExpandToFull?.call('');
      return;
    }
    widget.onExpandToFull?.call(widget.draftController.text);
  }

  Future<void> _loadEarlierDesktopMessages(DesktopConversation desktop) async {
    final previous = desktop.messages.firstOrNull;
    await desktop.refresh(older: true);
    if (!mounted ||
        _desktop != desktop ||
        desktop.messages.firstOrNull == previous) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || desktop != _desktop || desktop.messages.isEmpty) return;
      unawaited(_locateMessage(desktop.messages.first.stableTimestampKey));
    });
  }

  ValueChanged<String>? _quoteFor(DesktopConversation? desktop) {
    if (desktop != null && !desktop.writable) return null;
    return (text) {
      if (!mounted || desktop != _desktop) return;
      if (desktop == null) {
        _controller.quoteIntoComposer(text);
      } else if (desktop.writable) {
        insertPartnerChatQuote(desktop.field, desktop.focus, text);
      }
    };
  }

  void _jumpToQuote(String quote, String exclude) {
    if (_desktop == null) {
      _controller.locateQuotedMessage(quote, excludeMessageKey: exclude);
      return;
    }
    // 手机前缀与电脑后续排在同一条时间线上，引用跳转按合成后的列表找原文。
    final key = quotedSourceMessageKey(
      _visibleMessages,
      quote,
      excludeKey: exclude,
    );
    if (key == null) {
      _controller.host.showToast('未在已加载的消息中找到原文');
    } else {
      unawaited(_locateMessage(key));
    }
  }

  void _onCommand(PartnerChatUiCommand command) {
    if (_desktop != null) return;
    switch (command) {
      case PartnerChatScrollToBottom():
        _kernel.scrollToBottom();
      case PartnerChatShowSessionsPanel():
        unawaited(_historyPanelFlow.openConversationHistory());
      case PartnerChatShowRenameDialog(
        :final String sessionId,
        :final String currentTitle,
      ):
        unawaited(_historyPanelFlow.rename(sessionId, currentTitle));
      case PartnerChatShowArchiveConfirm(:final String sessionId):
        unawaited(_historyPanelFlow.archive(sessionId));
      case PartnerChatShowArchivedPanel():
        unawaited(_historyPanelFlow.openArchived());
      case PartnerChatShowDeleteConfirm(:final String sessionId):
        unawaited(_historyPanelFlow.deleteArchived(sessionId));
      case PartnerChatLocateQuotedMessage(:final String messageKey):
        unawaited(_locateMessage(messageKey));
    }
  }

  Future<void> _locateMessage(String messageKey) async {
    final bool found =
        await (_messageListKey.currentState?.scrollToMessage(messageKey) ??
            Future<bool>.value(false));
    if (!found && mounted) {
      AppToast.show(context, message: '未在当前对话中找到原消息', type: ToastType.hint);
    }
  }

  double _bubbleScreenWidth() {
    final double rawScreenWidth = MediaQuery.sizeOf(context).width;
    if (widget.mode != PartnerChatPresentationMode.quickOverlay) {
      return rawScreenWidth;
    }
    final double capped =
        rawScreenWidth - PartnerChatMetrics.quickOverlayMarginH * 2;
    return capped < PartnerChatMetrics.quickOverlayMaxWidth
        ? capped
        : PartnerChatMetrics.quickOverlayMaxWidth;
  }

  /// 快聊浮窗与整页共用一套气泡，但停播时机不同：浮窗收起即停，
  /// 所以来源标识按呈现形态分开拼（见 `partner_read_aloud_action.dart`）。
  bool get _isQuickOverlay =>
      widget.mode == PartnerChatPresentationMode.quickOverlay;

  /// 这条消息的朗读来源标识。
  String _readAloudSourceIdOf(PartnerMessage message) =>
      partnerReadAloudSourceIdFor(
        message.stableTimestampKey,
        quick: _isQuickOverlay,
      );

  /// 顶栏喇叭轻点：切换全局自动播放总开关（两态；关闭时自动停播）。
  Future<void> _toggleTopBarReadAloud() async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    await tts.initialize();
    await tts.setEnabled(!tts.settings.value.enabled);
  }

  /// 这条气泡是否属于当前电脑那份。电脑消息的稳定键带专属前缀，手机原记录
  /// 没有；缺可靠标识时不按正文或时间猜成电脑的。
  bool _remoteOwns(PartnerMessage message) =>
      _liveDesktop != null && isDesktopPartnerMessage(message);

  void _openMoreSheet(PartnerMessage message, {String? readAloudSourceId}) {
    final remote = _remoteOwns(message) ? _liveDesktop : null;
    // 手机前缀上的旧话只读：当前电脑的引用不能塞进它的草稿。
    final quote =
        (_desktop != null || _controller.desktop.cachedMessages != null) &&
            remote == null
        ? null
        : _quoteFor(remote);
    unawaited(
      showPartnerMessageMoreSheet(
        context,
        text: message.text,
        createdAt: message.createdAt,
        onQuoteWhole: quote == null ? null : () => quote(message.text),
        readAloudSourceId: readAloudSourceId ?? _readAloudSourceIdOf(message),
        readAloudSessionId: remote == null ? _controller.sessionId : 'desktop',
      ),
    );
  }

  Widget _buildBubble(
    PartnerMessage message, {
    bool seamAbove = false,
    bool seamBelow = false,
  }) {
    final live = _liveDesktop;
    // 合并后的时间线里只有带电脑稳定标识的消息才挂电脑操作。手机原记录即使
    // 与电脑消息并排显示也保持只读；缺可靠标识时按手机侧处理，不猜来源。
    final desktop = live != null && isDesktopPartnerMessage(message)
        ? live
        : null;
    final session = _controller.sessionId;
    final persona = _controller.personaKey;
    final layer = desktop == null ? _controller.services.dataLayer : null;
    final generation = layer?.databaseGroup.databaseGeneration;
    void confirm(String planId) {
      if (!mounted ||
          desktop != _liveDesktop ||
          (_desktop != null && desktop == null)) {
        return;
      }
      unawaited(
        desktop == null
            ? _controller.confirmCard(planId)
            : desktop.decide(message, planId, confirm: true),
      );
    }

    void cancel(String planId) {
      if (!mounted ||
          desktop != _liveDesktop ||
          (_desktop != null && desktop == null)) {
        return;
      }
      unawaited(
        desktop == null
            ? _controller.cancelCard(planId)
            : desktop.decide(message, planId, confirm: false),
      );
    }

    final card = desktop?.previewFor(message);
    if (desktop != null && card != null) {
      return PartnerTodoPreview(
        key: ObjectKey(card),
        batch: card.draft.batch!,
        edit: desktop.editFor(message),
        seconds: card.seconds,
        remainingSeconds: card.remainingSeconds,
        busy: card.busy || !desktop.canSend,
        warning: card.warning,
        onShown: () => unawaited(desktop.acknowledgePreview(card)),
        onPause: () => unawaited(desktop.pausePreview(card)),
        onConfirm: () => confirm(card.draft.planId),
        onCancel: () => cancel(card.draft.planId),
      );
    }
    final undo = desktop?.undoFor(message);
    return PartnerMessageBubble(
      message: message,
      todoEdit: desktop?.editFor(message),
      openRemoteCollection: desktop == null || !desktop.canReadCollection
          ? null
          : (context, slot, current) => openPairedCollectionDetail(
              context,
              message,
              desktop,
              slot,
              () => mounted && desktop == _desktop && current(),
            ),
      receiptAction: undo == null
          ? null
          : AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              label: message is PartnerDeliveryMessage ? '撤销待办' : '撤销本次',
              onPressed: desktop!.canSend
                  ? () async {
                      if (!mounted || desktop != _liveDesktop) return;
                      final text = await undo();
                      if (mounted && desktop == _liveDesktop) {
                        if (message is PartnerDeliveryMessage &&
                            desktop.messages
                                .whereType<PartnerDeliveryMessage>()
                                .any(
                                  (item) =>
                                      item.group == message.group &&
                                      item.parts.any(
                                        (part) => part.text == text,
                                      ),
                                )) {
                          return;
                        }
                        AppToast.show(
                          context,
                          message: text,
                          type: ToastType.hint,
                        );
                      }
                    }
                  : null,
            ),
      loadedPack: _controller.loadedPack,
      labels: _controller.pack,
      screenWidth: _bubbleScreenWidth(),
      seamAbove: seamAbove,
      seamBelow: seamBelow,
      onConfirmCard: confirm,
      onCancelCard: cancel,
      onSized: _kernel.scrollToBottomIfPinned,
      onTapContextAnchor: desktop == null ? widget.onTapContextAnchor : null,
      onOpenResult: (item) => unawaited(
        openPartnerResult(
          context,
          item,
          message: message,
          layer: layer,
          desktop: desktop,
          current: () =>
              mounted &&
              desktop == _liveDesktop &&
              session == _controller.sessionId &&
              persona == _controller.personaKey &&
              (desktop != null ||
                  identical(layer, _controller.services.dataLayer)) &&
              generation == layer?.databaseGroup.databaseGeneration,
        ),
      ),
      // 电脑还没有可读消息时，眼前这份是手机原记录：只读，不把引用塞进
      // 看不见的那份草稿。
      onQuote:
          desktop == null &&
              (_desktop != null || _controller.desktop.cachedMessages != null)
          ? null
          : _quoteFor(desktop),
      onJumpToQuotedMessage: (quote) =>
          _jumpToQuote(quote, message.stableTimestampKey),
      onMore: () => _openMoreSheet(message),
      readAloudSourceId: _readAloudSourceIdOf(message),
      readAloudSessionId: desktop == null ? _controller.sessionId : 'desktop',
    );
  }

  Widget _buildStreamingBubble(String streaming) {
    // 流式正文每一帧都在变长，用正文拼来源标识会让「正在念」那一帧之后
    // 立刻认不出自己（按钮从「停止」跳回「朗读」）。整轮流式只有一个，
    // 所以这一格用固定标识。
    final String streamingReadAloudSourceId = partnerReadAloudSourceIdFor(
      'streaming',
      quick: _isQuickOverlay,
    );
    final PartnerMessage streamingMessage = PartnerMessage(
      text: streaming,
      fromPartner: true,
      packVersion: _controller.pack?.packVersion,
      kind: PartnerMessageKind.streaming,
    );
    return PartnerStreamingBubble(
      message: streamingMessage,
      loadedPack: _controller.loadedPack,
      labels: _controller.pack,
      screenWidth: _bubbleScreenWidth(),
      onQuote: _quoteFor(null),
      onMore: () {
        if (_liveDesktop == null) {
          _openMoreSheet(
            streamingMessage,
            readAloudSourceId: streamingReadAloudSourceId,
          );
        }
      },
      readAloudSourceId: streamingReadAloudSourceId,
      readAloudSessionId: _controller.sessionId,
    );
  }
}
