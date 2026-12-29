part of 'partner_chat_shell_frame.dart';

/// Both local and paired conversations keep their normal send path.
extension _PartnerChatShellComposer on _PartnerChatShellFrameState {
  Widget _buildBottomChrome(PartnerTokenColors tokens) {
    final bool isQuick =
        widget.mode == PartnerChatPresentationMode.quickOverlay;
    final source = _quickSourceChrome(tokens);
    return Positioned(
      key: const ValueKey<String>('bottom-chrome-fade'),
      left: 0,
      right: 0,
      bottom: 0,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          PartnerScrollToBottomButton(
            visible: _showScrollToBottom,
            onTap: _kernel.scrollToBottom,
          ),
          ?source,
          _buildComposer(),
          // 快聊卡片底端为视觉把手预留 20dp，实际交互由卡片外层的跨底边热区承载。
          if (isQuick) const SizedBox(height: kQuickChatHandleHeight),
        ],
      ),
    );
  }

  /// 输入区（含待处理入口条）。
  ///
  /// 待办件数跟着 [PartnerChatController.devPreviewAsks] 变：开发期预览入口
  /// 只往那个通知位里塞条目、不 setState，所以这里必须自己订一次，
  /// 否则点完「预览待答卡」入口条不会出现（改造前页面靠 setState 重建）。
  Widget _buildComposer() {
    final desktop = _desktop;
    if (desktop != null) return _desktopComposer(desktop);
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[
        _controller.devPreviewAsks,
        _controller.stagedAttachments,
        _controller.contextAnchor,
      ]),
      builder: (BuildContext context, _) {
        final List<ChatStagedAttachment> staged =
            _controller.stagedAttachments.value;
        final PartnerContextAnchor? anchor = _controller.contextAnchor.value;
        final int pendingCount = pendingHostAsks(<HostAskEntry>[
          ...HostAskCoordination.instance.currentEntries,
          ..._controller.devPreviewAsks.value,
        ]).length;
        final source = widget.bubbleContext;
        final inReference =
            _isQuickOverlay &&
            _quickBudget.folded &&
            anchor != null &&
            source != null &&
            source.trim().isNotEmpty;
        return PartnerComposerBar(
          quickTight: _isQuickOverlay && _quickBudget.tight,
          maxVisibleLines: _isQuickOverlay ? _quickBudget.visibleDraftLines : 4,
          contextSourceAction: inReference
              ? buildPartnerQuickSourceAction(
                  context,
                  detached: false,
                  onOpen: () => unawaited(_openQuickSource(source)),
                )
              : null,
          controller: widget.draftController,
          focusNode: widget.draftFocus,
          desktopStatus:
              _phoneDesktopStatus() ??
              (anchor == null &&
                      staged.isEmpty &&
                      !_controller.desktop.blockPhoneSend
                  ? PhoneScheduleAction(
                      controller: widget.draftController,
                      owner: () =>
                          '${_controller.personaKey}\u0000${_controller.sessionId}',
                    )
                  : null),
          hasInput:
              !_controller.desktop.blockPhoneSend &&
              (_hasInputText || staged.isNotEmpty),
          multiline: _composerMultiline,
          staged: staged,
          pendingHostAskCount: pendingCount,
          contextAnchor: anchor,
          onClearContextAnchor: _controller.clearContextAnchor,
          onSend: () => unawaited(_controller.send()),
          onOpenHostAskInbox: widget.onOpenHostAskInbox,
          onStagedChanged: _controller.setStagedAttachments,
          onHeightChanged: (_) => _publishCombinedBottomClearance(),
          pendingSurfaceKey: _pendingDockKey,
          referenceSurfaceKey: _referenceDockKey,
          inputSurfaceKey: _inputDockKey,
          documentPicker: widget.documentPicker,
          cameraImagePicker: widget.cameraImagePicker,
          // 选附件要等系统面板，回来时按这个判是不是还在同一个会话/伙伴。
          ownerIdentity: () =>
              '${_controller.personaKey}\u0000${_controller.sessionId}',
        );
      },
    );
  }

  Widget _desktopComposer(DesktopConversation desktop) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: desktop.field,
      builder: (context, value, _) => PartnerComposerBar(
        quickTight: _isQuickOverlay && _quickBudget.tight,
        maxVisibleLines: _isQuickOverlay ? _quickBudget.visibleDraftLines : 4,
        desktopStatus:
            _desktopStatus(desktop) ??
            (desktop.personal && desktop.writable && !desktop.hasAttachments
                ? PhoneScheduleAction(
                    controller: desktop.field,
                    owner: () => '${desktop.persona}\u0000${desktop.sessionId}',
                  )
                : null),
        models: desktop.models,
        key: ObjectKey(desktop),
        desktopConversation: true,
        documentPicker: widget.documentPicker,
        cameraImagePicker: widget.cameraImagePicker,
        ownerIdentity: () => '${desktop.persona}\u0000${desktop.sessionId}',
        desktopReadOnly: !desktop.writable,
        controller: desktop.field,
        focusNode: desktop.focus,
        hasInput:
            desktop.canSend &&
            (desktop.field.hasMeaningfulContent || desktop.hasAttachments),
        multiline: desktop.field.hasQuotes || value.text.contains('\n'),
        staged: desktop.staged,
        pendingHostAskCount: 0,
        onSend: () => unawaited(desktop.send()),
        onOpenHostAskInbox: widget.onOpenHostAskInbox,
        onStagedChanged: (next) {
          final warning = desktop.setStaged(next);
          if (warning != null && mounted) {
            AppToast.show(context, message: warning, type: ToastType.warning);
          }
        },
        onHeightChanged: (_) => _publishCombinedBottomClearance(),
        pendingSurfaceKey: _pendingDockKey,
        inputSurfaceKey: _desktopInputKey,
      ),
    );
  }

  Widget? _phoneDesktopStatus() {
    final source = _controller.desktop;
    if (source.opening) {
      if (source.personal) return null;
      return _connectionHint('正在连接电脑', '取消', source.close);
    }
    final notice = source.notice;
    if (notice == null) return null;
    return _connectionHint(
      notice,
      '重新连接',
      () => unawaited(continueOnDesktop(context, _controller)),
    );
  }

  Widget? _desktopStatus(DesktopConversation desktop) {
    final status = desktop.status;
    if (status.isEmpty) return null;
    if (desktop.draftSaveFailed && !desktop.needsPairing) {
      return _connectionHint(
        status,
        '重试保存',
        () => unawaited(desktop.saveDraft()),
      );
    }
    if (desktop.disconnected) {
      return _connectionHint(
        status,
        '重新连接',
        () => unawaited(desktop.refresh()),
      );
    }
    if (desktop.needsPairing) {
      return _connectionHint(
        status,
        '去配对',
        () => unawaited(requestDesktopPairing(context, _controller)),
      );
    }
    if (desktop.canSendAsNew) {
      return _connectionHint(
        status,
        '另发一条',
        () => unawaited(confirmNewDesktopSend(context, desktop)),
      );
    }
    return _connectionHint(status);
  }

  Widget _connectionHint(String text, [String? label, VoidCallback? action]) =>
      Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.xs),
        child: Row(
          children: [
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: context.tokenColors.textSecondary,
                ),
              ),
            ),
            if (label != null)
              AppButton(
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                label: label,
                onPressed: action,
              ),
          ],
        ),
      );
}
