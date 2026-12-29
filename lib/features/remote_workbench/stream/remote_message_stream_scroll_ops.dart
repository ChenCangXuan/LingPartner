/// 远控消息流的双向中心锚定跟随、手指锁响应、上翻偏移补偿与行分界派生逻辑。
part of '../remote_message_stream.dart';

extension _RemoteMessageStreamScrollOps on RemoteMessageStreamState {
  void _afterFrame(VoidCallback action) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  void _scheduleFollow() {
    if (_followScheduled) return;
    _followScheduled = true;
    int attempts = 0;
    void step(Duration _) {
      if (!mounted || !_scroll.hasClients || !_pinned) {
        _followScheduled = false;
        return;
      }
      final ScrollPosition p = _scroll.position;
      if (_followNow) {
        _followNow = false;
        p.jumpTo(p.pixels);
      } else if (_userHasList) {
        _followScheduled = false;
        _followWaiting = true;
        return;
      }
      if ((p.maxScrollExtent - p.pixels).abs() > 0.5) {
        p.jumpTo(p.maxScrollExtent);
      }
      attempts += 1;
      if (attempts < 4 && p.pixels < p.maxScrollExtent - 0.5) {
        WidgetsBinding.instance.addPostFrameCallback(step);
      } else {
        _followScheduled = false;
      }
    }

    WidgetsBinding.instance.addPostFrameCallback(step);
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _resumeFollow() {
    if (!_followWaiting || _userHasList) return;
    _followWaiting = false;
    if (!_pinned) return;
    _held = false;
    _scheduleFollow();
  }

  void _onFingerUp() {
    if (_fingers > 0) _fingers -= 1;
    _resumeFollow();
  }

  void _scrollToBottom() {
    if (!_scroll.hasClients) return;
    _pinned = true;
    _goingUp = false;
    _held = false;
    _followNow = true;
    _showJump.value = false;
    _seenNewestSeq = widget.transcript.newestSeq ?? _seenNewestSeq;
    final Duration duration = MotionHelper.effectiveDuration(
      context,
      const Duration(milliseconds: 220),
    );
    if (duration == Duration.zero) {
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    } else {
      unawaited(
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: duration,
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  void _consumeMetrics(
    ScrollMetrics metrics,
    void Function(ScrollMetrics) consume,
  ) {
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      final ScrollPosition? pos = _scroll.hasClients ? _scroll.position : null;
      _afterFrame(() {
        if (_scroll.hasClients && identical(_scroll.position, pos)) {
          consume(_scroll.position);
        }
      });
    } else {
      consume(metrics);
    }
  }

  bool _onMetricsNotification(ScrollMetricsNotification notification) {
    if (notification.depth != 0) return false;
    _consumeMetrics(notification.metrics, (ScrollMetrics m) {
      if (_held && _pinned && !_atBottom()) {
        _pinned = false;
        if (!_showJump.value &&
            !_atBottom(PartnerChatMetrics.scrollToBottomThreshold)) {
          _showJump.value = true;
        }
      }
    });
    return false;
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    _consumeMetrics(notification.metrics, (ScrollMetrics metrics) {
      if (notification is UserScrollNotification) {
        _held = false;
        if (notification.direction == ScrollDirection.forward) {
          _pinned = false;
          _goingUp = true;
        } else if (notification.direction == ScrollDirection.reverse) {
          _goingUp = false;
        }
      } else if (notification is ScrollEndNotification) {
        _goingUp = false;
        if (!_followWaiting || !_pinned) {
          _pinned = _atBottom();
        }
        scheduleMicrotask(() {
          if (mounted) _resumeFollow();
        });
      } else if (notification is ScrollUpdateNotification &&
          !_goingUp &&
          !_followWaiting) {
        _pinned = _atBottom();
      }

      final double threshold = _showJump.value
          ? RemoteMessageStreamState._kAtBottomSlop
          : PartnerChatMetrics.scrollToBottomThreshold;
      final bool far = !_atBottom(threshold);
      if (_showJump.value != far) _showJump.value = far;
      if (!far) {
        _seenNewestSeq = widget.transcript.newestSeq ?? _seenNewestSeq;
      }

      if (metrics.pixels - metrics.minScrollExtent <= AppSpacing.space12 &&
          widget.transcript.hasMoreHistory &&
          !widget.loadingMore) {
        unawaited(widget.onLoadMore());
      }
    });
    return false;
  }

  Iterable<({String key, RenderBox body, double offset})> _laidOutForwardRows(
    List<RemoteStreamRow> rows,
    int split,
  ) sync* {
    final RenderObject? sliver = _centerKey.currentContext?.findRenderObject();
    if (sliver is! RenderSliverMultiBoxAdaptor) return;
    for (
      RenderBox? child = sliver.firstChild;
      child != null;
      child = sliver.childAfter(child)
    ) {
      final SliverMultiBoxAdaptorParentData data =
          child.parentData! as SliverMultiBoxAdaptorParentData;
      final int? idx = data.index;
      if (idx == null || data.layoutOffset == null) continue;
      final int at = split + idx;
      if (at < 0 || at >= rows.length) continue;
      RenderBox? box = child;
      while (box != null && box is! RenderPadding) {
        box = switch (box) {
          RenderProxyBox(:final RenderBox? child) ||
          RenderShiftedBox(:final RenderBox? child) => child,
          _ => null,
        };
      }
      if (box is RenderPadding && box.child != null && box.child!.hasSize) {
        final RenderBox body = box.child!;
        yield (
          key: remoteStreamRowKey(rows[at]),
          body: body,
          offset:
              data.layoutOffset! +
              body.localToGlobal(Offset.zero, ancestor: child).dy,
        );
      }
    }
  }

  void _rememberPrependAnchor(
    List<RemoteStreamRow> previousRows,
    int previousSplit,
  ) {
    for (final ({String key, RenderBox body, double offset}) row
        in _laidOutForwardRows(previousRows, previousSplit)) {
      if (!_index.containsKey(row.key)) continue;
      final RenderAbstractViewport viewport = RenderAbstractViewport.of(
        row.body,
      );
      final double top = row.body
          .localToGlobal(Offset.zero, ancestor: viewport)
          .dy;
      if (top + row.body.size.height <= _topInset ||
          top >= (_lastViewport ?? 0) - RemoteMessageStreamState._kBottomPad) {
        continue;
      }
      _prependAnchor = (key: row.key, offset: row.offset);
      return;
    }
  }

  double _prependCorrection() {
    final ({String key, double offset})? anchor = _prependAnchor;
    _prependAnchor = null;
    if (anchor == null) return 0;
    for (final ({String key, RenderBox body, double offset}) row
        in _laidOutForwardRows(_rows, _split)) {
      if (row.key == anchor.key) return row.offset - anchor.offset;
    }
    return 0;
  }

  String? _lastStableKey({int? beforeSeq}) {
    for (int i = _rows.length - 1; i >= 0; i -= 1) {
      final RemoteStreamRow row = _rows[i];
      if (!row.isStableSplitAnchor) continue;
      if (beforeSeq != null) {
        final int? seq = row.anchorSeq;
        if (seq == null || seq >= beforeSeq) continue;
      }
      return remoteStreamRowKey(row);
    }
    return null;
  }

  void _deriveRowsAndSplit({
    required List<ChatItem> items,
    required List<ApprovalRequest> heldApprovals,
    required List<UserQuestionRequest> pendingQuestions,
    required List<RemoteTurnArtifactsGroup> artifactGroups,
    required List<RemoteRevokedNotice> revokedNotices,
  }) {
    final List<RemoteStreamRow> previousRows = _rows;
    final int previousSplit = _split;
    final int? previousOldest = _oldestRowSeq;

    int? oldest;
    for (final ChatItem item in items) {
      final int? seq = chatItemSeqOf(item);
      if (seq != null) {
        oldest = seq;
        break;
      }
    }
    _oldestRowSeq = oldest;
    final bool prepended =
        previousOldest != null && oldest != null && oldest < previousOldest;

    _rows = _rowCache.update(
      transcript: widget.transcript,
      items: items,
      echoes: widget.echoes,
      approvals: heldApprovals,
      questions: pendingQuestions,
      artifactGroups: artifactGroups,
      pendingPrompts: widget.transcript.inbox,
      revokedNotices: revokedNotices,
      pageReceipt: widget.pageReceipt,
      sendReceipt: widget.sendReceipt,
      gapNotice: widget.gapNotice,
    );
    _index = _rowCache.index;

    final int? unchanged = _rowCache.unchangedPrefix;
    if (unchanged == null) {
      _forgetBuiltRows();
    } else if (unchanged < previousSplit) {
      _historySliver = null;
    }

    int? runningTurnStartSeq;
    for (final TurnTrace t in widget.transcript.turns.reversed) {
      if (t.running) {
        runningTurnStartSeq = t.startSeq;
        break;
      }
    }

    bool dateDividerCrossedCenter = false;
    if (prepended) {
      for (int i = previousSplit; i < previousRows.length; i += 1) {
        final RemoteStreamRow prev = previousRows[i];
        if (prev is DateDividerRow) {
          final int? newIdx = _index[remoteStreamRowKey(prev)];
          if (newIdx != null && newIdx < previousSplit) {
            dateDividerCrossedCenter = true;
            break;
          }
        }
      }
    }

    if ((prepended || dateDividerCrossedCenter) && _splitChosen && !_pinned) {
      _rememberPrependAnchor(previousRows, previousSplit);
    }

    if (widget.awaitingLiveSnapshot) {
      _splitChosen = false;
      _splitKey = _lastStableKey(beforeSeq: runningTurnStartSeq);
    } else if (!_splitChosen && _rows.isNotEmpty) {
      _splitChosen = true;
      _splitKey = _lastStableKey(beforeSeq: runningTurnStartSeq);
    } else if (_splitKey == null && prepended) {
      final int cutoff = runningTurnStartSeq == null
          ? previousOldest
          : math.min(previousOldest, runningTurnStartSeq);
      _splitKey = _lastStableKey(beforeSeq: cutoff);
    } else if (_splitKey != null && !_index.containsKey(_splitKey)) {
      _splitKey = _lastStableKey(beforeSeq: runningTurnStartSeq);
    }

    if (_split != previousSplit || dateDividerCrossedCenter) {
      _historySliver = null;
    }

    if (_pinned && !_userHasList) {
      final int? newest = widget.transcript.newestSeq;
      if (newest != null && newest > _seenNewestSeq) {
        _seenNewestSeq = newest;
        _scheduleFollow();
      } else if (widget.transcript.running &&
          _rows.length != previousRows.length) {
        _scheduleFollow();
      }
    }
  }

  Widget _buildEmptyState() {
    if (widget.phase == RemoteStreamPhase.connecting ||
        widget.phase == RemoteStreamPhase.loading) {
      return RemoteStreamLoadingState(
        phase: widget.phase ?? RemoteStreamPhase.connecting,
        detail: widget.streamDetail,
        onOpenLinkDetails: widget.onOpenLinkDetails,
        onRetry: widget.onRetryStream,
        onCancelConnect: widget.onCancelConnect,
      );
    }
    if (widget.phase == RemoteStreamPhase.streamBroken) {
      return RemoteStreamBrokenState(
        phase: widget.phase ?? RemoteStreamPhase.streamBroken,
        detail: widget.streamDetail,
        onOpenLinkDetails: widget.onOpenLinkDetails,
        onRetry: widget.onRetryStream,
        onCancelConnect: widget.onCancelConnect,
      );
    }
    if (widget.phase == null) {
      return const RemoteStreamFirstPromptState();
    }
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.none,
          ),
          child: RemoteStreamStatusBar(
            phase: widget.phase!,
            detail: widget.streamDetail,
            onOpenLinkDetails: widget.onOpenLinkDetails,
            onRetry: widget.onRetryStream,
            onCancelConnect: widget.onCancelConnect,
          ),
        ),
        const Expanded(child: SizedBox.shrink()),
      ],
    );
  }

  Widget _buildRowCached(BuildContext context, int index, {int? slot}) {
    final RemoteStreamRow row = _rows[index];
    final String key = remoteStreamRowKey(row);
    final RemoteStreamBubbleSeams bubbleSeams =
        remoteStreamBubbleSeams(_rows, index);
    final _BuiltRemoteRow? cached = _built[key];
    if (cached != null &&
        identical(cached.row, row) &&
        cached.gap == row.gapBefore &&
        cached.bubbleSeams == bubbleSeams &&
        cached.slot == slot) {
      return cached.widget;
    }
    _debugRowBuildCalls += 1;
    final Widget frame = KeyedSubtree(
      key: ValueKey<String>(key),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          row.gapBefore,
          AppSpacing.pageMargin,
          0,
        ),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: kRemoteReadingColumnMaxWidth,
            ),
            child: buildRemoteStreamRowWidget(
              row: row,
              bubbleSeams: bubbleSeams,
              transcript: widget.transcript,
              feedbackByMessageId: widget.feedbackByMessageId,
              loadingMore: widget.loadingMore,
              pageReceipt: widget.pageReceipt,
              sendReceipt: widget.sendReceipt,
              gapNotice: widget.gapNotice,
              readOnlyReason: widget.readOnlyReason,
              imageLoader: widget.imageLoader,
              onLoadMore: widget.onLoadMore,
              onRetryPage: widget.onRetryPage,
              onRetrySend: widget.onRetrySend,
              onFillGap: widget.onFillGap,
              onDecideApproval: widget.onDecideApproval,
              onAnswerQuestion: widget.onAnswerQuestion,
              onRejectQuestion: widget.onRejectQuestion,
              onToggleFeedback: widget.onToggleFeedback,
              onForkFromSeq: widget.onForkFromSeq,
              onSteerPending: widget.onSteerPending,
              onRemovePending: widget.onRemovePending,
              onRegenerate: widget.onRegenerate,
              onQuote: widget.onQuote,
              onOpenStepDetail: _openStepDetail,
              onMarkApprovalDecided: _approvalHold.markDecided,
              sessionId: widget.sessionId,
              hostId: widget.hostId,
              onOpenFilePreview: _effectivePreviewOpener,
              verifyBarePath: widget.verifyBarePath,
              onExpandTruncatedTool: widget.onExpandTruncatedTool,
              versionSelectionFor: widget.versionSelectionFor,
              onSwitchReplyVersion: widget.onSwitchReplyVersion,
            ),
          ),
        ),
      ),
    );
    _built[key] = (
      row: row,
      gap: row.gapBefore,
      bubbleSeams: bubbleSeams,
      slot: slot,
      widget: frame,
    );
    return frame;
  }
}
