part of 'worker_detail_page.dart';

/// 详情页的链接解析、草稿记忆、过期与提交失败状态。
final class _WorkerDetailFlow {
  final ScrollController scroll = ScrollController();
  void Function(VoidCallback)? applyState;
  VoidCallback? companionListener;
  VoidCallback? draftListener;
  String? workId;
  String? pendingWorkId;
  String? persona;
  WorkerLinkResolution? outcome;
  WorkerLinkRequest? lastRequest;
  WorkDetailSnapshot? workDetail;
  bool stale = false;
  bool loadFailed = false;
  bool resolving = false;
  bool submitFailed = false;
  bool ignoreSeeded = false;
  bool draftSuppress = false;
  int request = 0;

  bool get hasContent => workDetail != null || outcome != null || stale;
}

extension _WorkerDetailFlowViews on _WorkerDetailPageState {
  String get _flowDraftKey => _flow.workId ?? widget.assignmentId;

  String? _seedWorkId() {
    final RootMissionItem? mission = widget.initialMission;
    if (mission != null) {
      return mission.assignmentId ?? mission.rootSessionId ?? mission.id;
    }
    return widget.assignmentId.isEmpty ? null : widget.assignmentId;
  }

  void _initFlow() {
    _flow.persona = activeCompanionNotifier.value.activePersonaKey;
    _flow.workId = _seedWorkId();
    _flow.companionListener = _onCompanionChangedFlow;
    _flow.draftListener = _onDraftChangedFlow;
    activeCompanionNotifier.addListener(_flow.companionListener!);
    _reworkController.addListener(_flow.draftListener!);
    _restoreDraftFlow();
  }

  void _disposeFlow() {
    final VoidCallback? companion = _flow.companionListener;
    if (companion != null) activeCompanionNotifier.removeListener(companion);
    final VoidCallback? draft = _flow.draftListener;
    if (draft != null) _reworkController.removeListener(draft);
    _flow.companionListener = null;
    _flow.draftListener = null;
    _flow.scroll.dispose();
  }

  void _onDraftChangedFlow() {
    if (!mounted) return;
    if (_flow.draftSuppress) return;
    widget.historyMemory?.saveDraft(_flowDraftKey, _reworkController.text);
  }

  void _restoreDraftFlow({bool notify = false}) {
    final WorkerHistoryMemory? memory = widget.historyMemory;
    if (memory == null) return;
    final String saved = memory.draftOf(_flowDraftKey);
    if (saved.isEmpty || _reworkController.text.isNotEmpty) return;
    _reworkController.text = saved;
    _reworkOpen = true;
    if (notify && mounted) _flow.applyState?.call(() {});
  }

  void _resetFlowForNewTarget() {
    _flow.pendingWorkId = null;
    _flow.outcome = null;
    _flow.workDetail = null;
    _flow.stale = false;
    _flow.loadFailed = false;
    _flow.resolving = false;
    _flow.submitFailed = false;
    _flow.ignoreSeeded = false;
    _flow.workId = _seedWorkId();
    _flow.draftSuppress = true;
    _reworkController.clear();
    _flow.draftSuppress = false;
    _restoreDraftFlow();
  }

  void _onCompanionChangedFlow() {
    if (!mounted) return;
    final String next = activeCompanionNotifier.value.activePersonaKey;
    if (next == _flow.persona) return;
    _flow.persona = next;
    widget.historyMemory?.switchPersona(next);
    _flow.ignoreSeeded = true;
    _flow.workDetail = null;
    _flow.outcome = null;
    _flow.pendingWorkId = null;
    _flow.workId = null;
    _flow.stale = false;
    _flow.loadFailed = false;
    _flow.resolving = false;
    _flow.submitFailed = false;
    _flow.draftSuppress = true;
    _reworkController.clear();
    _flow.draftSuppress = false;
    _row = null;
    _mission = null;
    _steps = const <WorkerStep>[];
    _selectedReport = null;
    _reviewRefreshNeeded = false;
    _markedReadMissionId = null;
    _shownReportCall = null;
    if (!mounted) return;
    _flow.applyState?.call(() {
      _loading = true;
      _reworkOpen = false;
    });
    unawaited(_load());
  }

  Future<WorkerLinkResolver?> _linkResolverFlow() async {
    final WorkerLinkResolver? injected = widget.linkResolver;
    if (injected != null) return injected;
    WorkQuery? query;
    try {
      query = _effectiveAggregator?.lastWorkQuery;
    } on Object {
      query = null;
    }
    if (query == null) return null;
    final database =
        AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    return WorkerLinkResolver(
      catalog: WorkQueryLinkCatalog(query: query, database: database),
    );
  }

  /// 统一加载入口：核心读取失败保留旧内容并标过期；无行/无根事项时走链接解析。
  Future<void> _load() async {
    final int request = ++_flow.request;
    try {
      await _loadCore();
    } on Object {
      if (!mounted || request != _flow.request) return;
      final bool hasContent =
          _row != null || _mission != null || _flow.workDetail != null;
      _flow.applyState?.call(() {
        _loading = false;
        _flow.resolving = false;
        _flow.loadFailed = !hasContent;
        _flow.stale = hasContent;
      });
      return;
    }
    if (!mounted || request != _flow.request) return;
    if (_row != null || _mission != null) {
      final RootMissionItem? mission = _mission;
      _flow.workId = mission != null
          ? (mission.assignmentId ?? mission.rootSessionId ?? mission.id)
          : _row!.id;
      final bool clearFlow =
          _flow.outcome != null ||
          _flow.workDetail != null ||
          _flow.stale ||
          _flow.loadFailed ||
          _flow.resolving;
      if (clearFlow) {
        _flow.applyState?.call(() {
          _flow.outcome = null;
          _flow.workDetail = null;
          _flow.stale = false;
          _flow.loadFailed = false;
          _flow.resolving = false;
        });
      }
      _restoreDraftFlow(notify: true);
      return;
    }
    final WorkerLinkResolver? resolver = await _linkResolverFlow();
    if (!mounted || request != _flow.request) return;
    if (resolver == null) {
      if (_flow.workDetail != null) {
        if (_flow.stale) _flow.applyState?.call(() => _flow.stale = false);
        return;
      }
      if (_flow.outcome == null && !_flow.resolving) {
        _flow.applyState?.call(() {
          _flow.stale = false;
          _flow.loadFailed = false;
        });
      }
      return;
    }
    final String? pendingWorkId = _flow.pendingWorkId;
    final WorkerLinkRequest linkRequest = pendingWorkId != null
        ? WorkerLinkRequest(
            value: pendingWorkId,
            kind: WorkerLinkKind.workId,
          )
        : (widget.linkRequest ??
              WorkerLinkRequest(value: widget.assignmentId));
    _flow.lastRequest = linkRequest;
    if (!_flow.resolving) {
      _flow.applyState?.call(() => _flow.resolving = true);
    }
    WorkerLinkResolution resolved;
    try {
      resolved = await resolver.resolve(linkRequest);
    } on Object {
      if (!mounted || request != _flow.request) return;
      _flow.applyState?.call(() {
        _flow.resolving = false;
        _flow.stale = _flow.workDetail != null;
        _flow.loadFailed = _flow.workDetail == null;
      });
      return;
    }
    if (!mounted || request != _flow.request) return;
    if (resolved is WorkerLinkFound) {
      final WorkerLinkCandidate matched = resolved.work;
      WorkDetailResult detail;
      try {
        detail = await resolver.detail(matched.key);
      } on Object {
        if (!mounted || request != _flow.request) return;
        _flow.applyState?.call(() {
          _flow.resolving = false;
          _flow.stale = _flow.workDetail != null;
          _flow.loadFailed = _flow.workDetail == null;
        });
        return;
      }
      if (!mounted || request != _flow.request) return;
      if (detail.state == WorkDetailState.available && detail.detail != null) {
        _flow.applyState?.call(() {
          _flow.workDetail = detail.detail;
          _flow.workId = matched.workId;
          _flow.outcome = null;
          _flow.resolving = false;
          _flow.stale = false;
          _flow.loadFailed = false;
        });
        _restoreDraftFlow();
        return;
      }
      if (detail.state == WorkDetailState.denied) {
        _flow.applyState?.call(() {
          _flow.outcome = WorkerLinkDenied(linkRequest.value);
          _flow.workDetail = null;
          _flow.resolving = false;
          _flow.stale = false;
          _flow.loadFailed = false;
        });
        return;
      }
      if (detail.state == WorkDetailState.missing) {
        _flow.applyState?.call(() {
          _flow.outcome = WorkerLinkMissing(linkRequest.value);
          _flow.workDetail = null;
          _flow.resolving = false;
          _flow.stale = false;
          _flow.loadFailed = false;
        });
        return;
      }
      _flow.applyState?.call(() {
        _flow.resolving = false;
        _flow.stale = _flow.workDetail != null;
        _flow.loadFailed = _flow.workDetail == null;
      });
      return;
    }
    _flow.applyState?.call(() {
      _flow.outcome = resolved;
      _flow.workDetail = null;
      _flow.resolving = false;
      _flow.stale = false;
      _flow.loadFailed = false;
    });
  }

  Future<void> _refreshFlow() => _load();

  bool get _showFlowStaleBanner =>
      _flow.stale &&
      (_row != null ||
          _mission != null ||
          (_flow.workDetail != null && _flow.outcome == null));

  Future<void> _retryLinksFlow() async {
    if (!mounted) return;
    _flow.applyState?.call(() {
      _flow.outcome = null;
      _flow.loadFailed = false;
      _flow.stale = _flow.workDetail != null;
    });
    await _load();
  }

  Future<void> _selectCandidateFlow(WorkerLinkCandidate candidate) async {
    if (!mounted) return;
    _flow.applyState?.call(() {
      _flow.pendingWorkId = candidate.workId;
      _flow.workId = candidate.workId;
      _flow.outcome = null;
      _flow.workDetail = null;
      _flow.resolving = true;
    });
    await _load();
  }

  List<Widget> _submitFailureWidgets(BuildContext context) =>
      _flow.submitFailed
      ? <Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            '这条补充没有发出去，草稿还在，可以重试。',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: SemanticColors.warningOf(context),
            ),
          ),
        ]
      : const <Widget>[];

  Widget _missingWorkBody(BuildContext context, PartnerTokenColors tokens) {
    if (_flow.resolving) {
      return Center(
        child: Text(
          '正在核对这条工作链接',
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: tokens.textSecondary,
          ),
        ),
      );
    }
    final WorkerLinkResolution? outcome = _flow.outcome;
    if (outcome != null) {
      return WorkerLinkOutcomeView(
        resolution: outcome,
        onRetry: () => unawaited(_retryLinksFlow()),
        onBack: () {
          final NavigatorState navigator = Navigator.of(context);
          if (navigator.canPop()) navigator.maybePop();
        },
        onSelectCandidate: (WorkerLinkCandidate candidate) =>
            unawaited(_selectCandidateFlow(candidate)),
      );
    }
    final WorkDetailSnapshot? detail = _flow.workDetail;
    if (detail != null) return _resolvedWorkDetailBody(context, tokens, detail);
    if (_flow.loadFailed) {
      return AppErrorState(
        title: '这条工作记录暂时读不到',
        description: '可以重试，或先返回工作列表。',
        onRetry: () => unawaited(_refreshFlow()),
      );
    }
    return Center(
      child: Text(
        '这条工作记录找不到了',
        style: TextStyle(
          fontSize: PartnerTypography.bodyMedium,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Widget _resolvedWorkDetailBody(
    BuildContext context,
    PartnerTokenColors tokens,
    WorkDetailSnapshot detail,
  ) => RefreshIndicator(
    onRefresh: _refreshFlow,
    child: ListView(
      key: const ValueKey<String>('worker_detail_body'),
      controller: _flow.scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        Wrap(
          spacing: AppSpacing.xs,
          runSpacing: AppSpacing.xs,
          children: <Widget>[
            AppInfoPill(
              label: detail.statusLabel,
              tone: AppInfoPillTone.primary,
            ),
            if (detail.muted)
              const AppInfoPill(
                label: '已静音',
                tone: AppInfoPillTone.secondary,
              ),
            if (detail.stopped)
              const AppInfoPill(
                label: '已暂停',
                tone: AppInfoPillTone.warning,
              ),
            if (detail.cancelled)
              const AppInfoPill(
                label: '已取消',
                tone: AppInfoPillTone.secondary,
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          detail.title,
          style: PartnerTypography.cardTitle(
            tokens,
            size: PartnerTypography.h2,
          ),
        ),
        if ((detail.workspace ?? '').trim().isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          AppInfoPill(
            label: detail.workspace!.trim(),
            tone: AppInfoPillTone.secondary,
          ),
        ],
        if ((detail.goal ?? '').trim().isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          Text(
            '目标：${detail.goal!.trim()}',
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: tokens.textPrimary,
            ),
          ),
        ],
        if (detail.currentRequirements.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.lg),
          Text(
            '当前要求',
            style: PartnerTypography.sectionTitleOf(
              tokens,
              size: PartnerTypography.bodyMedium,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          for (final requirement in detail.currentRequirements)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xs),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      requirement.label,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  AppInfoPill(
                    label: requirement.stateLabel,
                    tone: AppInfoPillTone.secondary,
                  ),
                ],
              ),
            ),
        ],
      ],
    ),
  );

  Widget _buildWorkpadCard(PartnerTokenColors tokens, WorkpadSnapshot workpad) {
    Widget heading(String label) => Text(
      label,
      style: TextStyle(
        fontSize: PartnerTypography.caption,
        color: tokens.textTertiary,
        fontWeight: FontWeight.w500,
      ),
    );
    Widget lines(String label, List<String> items, Color color) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        heading(label),
        const SizedBox(height: AppSpacing.xs),
        for (final item in items)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.half),
            child: Text(
              '· $item',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: color,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ),
      ],
    );
    final sections = <Widget>[
      if (workpad.hasMeaningfulObjective)
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            heading('总目标'),
            const SizedBox(height: AppSpacing.half),
            Text(
              workpad.objective,
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textPrimary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
        ),
      if (workpad.constraints.isNotEmpty)
        lines('硬约束', workpad.constraints, tokens.textSecondary),
      if (workpad.decisions.isNotEmpty)
        lines('已拍板决策', workpad.decisions, tokens.textPrimary),
    ];
    return AppCard(
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                AppIcons.target,
                size: AppIconSize.xs,
                color: tokens.primaryText,
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '活目标板',
                style: PartnerTypography.sectionTitleOf(
                  tokens,
                  size: PartnerTypography.bodyMedium,
                ),
              ),
            ],
          ),
          for (int i = 0; i < sections.length; i++) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            if (i > 0) ...<Widget>[
              Divider(
                height: AppSpacing.hairline,
                thickness: AppSpacing.dividerWidth,
                color: tokens.dividerSubtle,
              ),
              const SizedBox(height: AppSpacing.sm),
            ],
            sections[i],
          ],
        ],
      ),
    );
  }
}
