part of 'partner_chat_shell_frame.dart';

enum _QuickPressure { regular, tight, folded }

double _quickPressureLine(BuildContext context, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(text: '字', style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  );
  final height = painter.preferredLineHeight;
  painter.dispose();
  return height;
}

/// Visual state is monotone for one IME session. Predict the least compact
/// mode first, then use its actual layout on the next frame to verify space.
class _QuickReadingBudget {
  const _QuickReadingBudget([
    this.mode = _QuickPressure.regular,
    this.visibleDraftLines = 4,
  ]);

  final _QuickPressure mode;
  final int visibleDraftLines;
  bool get tight => mode != _QuickPressure.regular;
  bool get folded => mode == _QuickPressure.folded;
  double get trailingSpace => tight ? AppSpacing.xs : AppSpacing.md;

  _QuickReadingBudget afterLayout({
    required bool imeOpen,
    required double height,
    required double top,
    required double opaque,
    required double? banner,
    required bool hasReference,
    required double bodyLine,
    required double inputLine,
    required bool hasMessages,
  }) {
    if (!imeOpen) return tight ? const _QuickReadingBudget() : this;
    if (!hasMessages || bodyLine <= 0 || inputLine <= 0) return this;
    final clear = banner != null && banner > opaque ? banner : opaque;
    final band = height - top - clear;
    final need =
        bodyLine +
        PartnerChatMetrics.bubblePadV +
        trailingSpace +
        AppSpacing.hairline;
    if (band >= need) return this;
    final compactNeed = need - trailingSpace + AppSpacing.xs;
    final lower = tight
        ? 0.0
        : PartnerChatMetrics.composerGapBottom - AppSpacing.xs;
    final upper = banner == null
        ? 0.0
        : PartnerChatMetrics.composerGapTop -
              AppSpacing.xs +
              AppSpacing.xs +
              (AppSpacing.xs - AppSpacing.half) * 2;
    final tightBand = tight ? band : band + lower + upper;
    if (!tight && tightBand >= compactNeed) {
      return const _QuickReadingBudget(_QuickPressure.tight);
    }

    // The source shares the reference row when present. Without a reference,
    // the full-size standalone action is only a win if it really frees room.
    final foldedBand =
        height -
        top -
        opaque +
        lower -
        (hasReference
            ? PartnerTheme.sizeTouchTarget -
                  ContextAnchorChipTokens.closeTouchTarget
            : PartnerTheme.sizeTouchTarget + AppSpacing.xs);
    final foldSource =
        folded ||
        (banner != null && foldedBand > tightBand + AppSpacing.hairline);
    final nextMode = foldSource ? _QuickPressure.folded : _QuickPressure.tight;
    final nextBand = folded
        ? band
        : foldSource
        ? foldedBand
        : tightBand;
    final fewer = ((compactNeed - nextBand) / inputLine).ceil().clamp(0, 2);
    // Flutter injects a newline-stripping formatter at maxLines == 1.
    // Keep the real editor multiline even if the room is still insufficient.
    final lines = (visibleDraftLines - fewer).clamp(2, 4).toInt();
    if (mode == nextMode && lines == visibleDraftLines) return this;
    return _QuickReadingBudget(nextMode, lines);
  }
}

extension _QuickReadingChrome on _PartnerChatShellFrameState {
  Future<void> _openQuickSource(String source) async {
    if (_quickSourceReaderOpen || !mounted) return;
    _quickSourceReaderOpen = true;
    final navigator = Navigator.of(context);
    final originRoute = ModalRoute.of(context);
    final originFocus = FocusManager.instance.primaryFocus;
    final originController = widget.controller;
    final originSession = originController.sessionId;
    final originPersona = originController.personaKey;
    final reader = buildPartnerQuickSourceRoute(context, source);
    try {
      await navigator.push<void>(reader);
      // Don't hand keys to either surface during the reverse transition.
      await reader.completed;
      if (!mounted ||
          !navigator.mounted ||
          originRoute?.isCurrent != true ||
          !identical(originRoute, ModalRoute.of(context)) ||
          !identical(originController, widget.controller) ||
          originSession != widget.controller.sessionId ||
          originPersona != widget.controller.personaKey ||
          originFocus == null ||
          originFocus.context?.mounted != true ||
          !originFocus.canRequestFocus) {
        return;
      }
      // Pointer opening returns to the editor; keyboard opening can return
      // to the trigger. Neither path rewrites text, selection or composing.
      originFocus.requestFocus();
    } finally {
      _quickSourceReaderOpen = false;
    }
  }

  void _auditQuickBudget(
    double opaque,
    double? banner,
    ValueChanged<_QuickReadingBudget> commit,
  ) {
    final stack = _chatStackKey.currentContext?.findRenderObject();
    if (stack is! RenderBox || !stack.hasSize) return;
    final frame = WidgetsBinding.instance.currentFrameTimeStamp;
    if (frame == _quickBudgetFrame) return;
    _quickBudgetFrame = frame;
    final theme = context.tokenColors;
    final tightened = _quickBudget.afterLayout(
      // Scaffold has already resized this stack. The raw view only marks the
      // IME session here; never subtract its inset a second time.
      imeOpen: View.of(context).viewInsets.bottom > 0,
      height: stack.size.height,
      top: _topClearance(widget.statusBarTop),
      opaque: opaque,
      banner: banner,
      hasReference: _referenceDockKey.currentContext != null,
      bodyLine: _quickPressureLine(context, PartnerTypography.chatBody(theme)),
      inputLine: _quickPressureLine(
        context,
        PartnerTypography.chatInput(theme),
      ),
      hasMessages:
          (_desktop?.messages ?? _controller.messages.value).isNotEmpty ||
          _controller.streamingPrefix.value != null,
    );
    if (tightened == _quickBudget) return;
    commit(tightened);
  }

  Widget? _quickSourceChrome(PartnerTokenColors tokens) {
    final raw = widget.bubbleContext;
    if (!_isQuickOverlay || raw == null || raw.trim().isEmpty) return null;
    return ValueListenableBuilder<PartnerContextAnchor?>(
      valueListenable: _controller.contextAnchor,
      builder: (context, anchor, _) {
        if (_quickBudget.folded && anchor != null) {
          return const SizedBox.shrink();
        }
        return KeyedSubtree(
          key: _bubbleContextBannerKey,
          child: _quickBudget.folded
              ? buildPartnerQuickSourceAction(
                  context,
                  detached: true,
                  onOpen: () => unawaited(_openQuickSource(raw)),
                )
              : buildPartnerBubbleContextBanner(
                  context,
                  tokens,
                  raw.trim(),
                  tight: _quickBudget.tight,
                ),
        );
      },
    );
  }
}
