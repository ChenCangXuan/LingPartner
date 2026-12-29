part of '../control_cockpit_view.dart';

extension _ControlCockpitWorkLinks on _ControlCockpitViewState {
  Future<void> _openWorkSearch(
    WorkSearchTab tab, {
    bool workspace = false,
  }) async {
    final work = _workState.snapshot ?? _controller.snapshot.work;
    if (work == null || !work.authorized) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CockpitWorkSearchPage(
          initialSnapshot: work,
          initialTab: tab,
          openWorkspacePicker: workspace,
          source: () =>
              _workState.snapshot ?? _controller.snapshot.work ?? work,
          accessChanges: _workState,
          staleCheck: () => _workState.failed,
          onRefresh: _controller.refreshAll,
          onBindOwner: _controller.bindWorkOwner,
          resolveResult: widget.resolveResult,
          sessionLoader: _sessionLoader,
          discussionGatewayBuilder: _discussionGatewayBuilder,
        ),
      ),
    );
    if (mounted) await _controller.refreshAll();
  }

  WorkSessionLoader? get _sessionLoader {
    if (widget.sessionLoader != null) return widget.sessionLoader;
    final aggregator = _controller.effectiveAggregator;
    if (aggregator?.workBinding == null) return null;
    return (key, detail) => loadBoundWorkSessions(
      aggregator: aggregator!,
      key: key,
      detail: detail,
      decisionFor: _decisionFor,
      preview:
          widget.onOpenFilePreview ??
          buildDefaultCockpitFilePreviewOpener(context),
    );
  }

  WidgetBuilder? _decisionFor(String sessionId) {
    List<HostAskEntry> pending() => _controller.snapshot.needsYouAsks
        .where(
          (entry) => entry.isPending && entry.request.sessionId == sessionId,
        )
        .toList(growable: false);
    if (pending().isEmpty) return null;
    return (_) => ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final asks = pending();
        if (asks.isEmpty) return const Text('当前没有待答问题');
        return Column(children: [for (final ask in asks) _askCard(ask)]);
      },
    );
  }

  CockpitAskCard _askCard(HostAskEntry entry) => CockpitAskCard(
    key: ValueKey('cockpit_ask_entry_${entry.request.eventId}'),
    entry: entry,
    now: _controller.now,
    onAskPartner: _openPartner,
    onHandle: () => unawaited(_handleAsk(entry)),
    onRespondApproval:
        widget.onRespondApproval ?? _controller.respondApprovalDefault,
    onRespondQuestion:
        widget.onRespondQuestion ?? _controller.respondQuestionDefault,
  );

  WorkDiscussionGateway _discussionGatewayBuilder(
    WorkKey key,
    WorkDetailSnapshot detail,
  ) => CoordinationWorkDiscussionGateway(
    open: () => _controller.coordinationForWork(
      key,
      revision: detail.currentRev,
      recordVersion: detail.recordVersion,
    ),
  );
}
