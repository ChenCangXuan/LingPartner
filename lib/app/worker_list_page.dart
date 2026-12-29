/// 双端统一任务看板与工作记录列表（契约 `08` §8.5.1、§8.19）。
///
/// 接入 [MissionBoardAggregator]，同屏展示手机本机与电脑端根事项（自动折叠子会话
/// 与子代理计数），顶部采用平面 `AppSegmentedControl` 筛选条，卡片排版与掌控驾驶舱
/// 同源（人文衬线标题 + `AppInfoPill` 等宽计数/时刻 + `ProofBadgeChip` 成果凭证）。
/// 同时保留既有 [WorkerRecordTile] 及时间分组/排序纯函数，保证外围调用与测试向后兼容。
library;

import 'dart:async';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:flutter/material.dart';

import '../core/events/partner_domain_event_bus.dart';
import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/cockpit_tokens.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../data/db/databases.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../features/task/presentation/cockpit/cockpit_status_and_fast_track.dart'
    show CockpitStatusDot;
import '../features/task/presentation/cockpit/cockpit_work_detail_page.dart';
import '../remote/host_ask_bridge.dart' show HostAskEntry;
import '../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../ui/partner/partner_context_anchor.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/proof_preview_sheet.dart';
import '../worker/mission_board_aggregator.dart';
import '../worker/models/workpad_proof_models.dart';
import '../worker/work_query.dart';
import 'runtime/app_runtime_container.dart';
import 'worker_detail_page.dart';
import 'worker_filter_semantics.dart';
import 'worker_history_anchor.dart';
import 'worker_link_outcome_view.dart';
import 'worker_link_resolver.dart';
import 'worker_list_widgets.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

export 'worker_filter_semantics.dart' show MissionBoardFilter;
export 'worker_list_widgets.dart';

part 'worker_list_page_cards.dart';

final class _WorkerListEntry {
  const _WorkerListEntry.work(this.id, BoardItem item)
    : mission = null,
      work = item;

  const _WorkerListEntry.mission(this.id, RootMissionItem item)
    : mission = item,
      work = null;

  final String id;
  final RootMissionItem? mission;
  final BoardItem? work;

  String get slotKey => work != null ? 'work:$id' : 'mission:$id';
}

/// 双端统一任务看板页（同屏展示手机本机与电脑端根事项）。
class WorkerListPage extends StatefulWidget {
  const WorkerListPage({
    super.key,
    this.aggregator,
    this.previewSnapshot,
    this.onOpenPartnerWithContext,
    this.linkResolver,
    this.linkRequest,
    this.historyMemory,
  });

  /// 可选注入的根事项聚合器（测试与定制入口复用）。
  final MissionBoardAggregator? aggregator;

  /// 可选静态预览快照（测试或设计走查注入，跳过数据库读取）。
  final MissionBoardSnapshot? previewSnapshot;

  /// 可选覆盖「问伙伴」回调（生产默认走 `AppRuntimeContainer.instance.openPartnerWithContext`）。
  final void Function(PartnerContextAnchor anchor)? onOpenPartnerWithContext;

  /// 可选注入的旧链接解析器与入口链接。
  final WorkerLinkResolver? linkResolver;
  final WorkerLinkRequest? linkRequest;

  /// 可选注入的列表阅读记忆（默认共享）。
  final WorkerHistoryMemory? historyMemory;

  @override
  State<WorkerListPage> createState() => _WorkerListPageState();
}

class _WorkerListPageState extends State<WorkerListPage> {
  static const String _viewKey = 'worker_list';
  static const int _pageSize = 30;

  MissionBoardSnapshot _snapshot = MissionBoardSnapshot.empty;
  MissionBoardFilter _filter = MissionBoardFilter.all;
  bool _loading = true;
  bool _loadFailed = false;
  bool _stale = false;
  final Set<String> _mutingIds = <String>{};
  final Set<String> _expandedIds = <String>{};
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final WorkerHistoryMemory _memory;
  String? _persona;
  String _query = '';
  int _visibleLimit = _pageSize;
  int _loadEpoch = 0;
  int _sectionEpoch = 0;
  Map<MissionBoardFilter, List<RootMissionItem>> _legacyBySection = const {};
  Map<MissionBoardFilter, List<BoardItem>> _workBySection = const {};
  final Map<String, GlobalKey> _entryKeys = <String, GlobalKey>{};
  WorkerLinkResolution? _linkOutcome;
  WorkerLinkRequest? _lastLinkRequest;
  WorkerLinkResolver? _activeResolver;

  MissionBoardAggregator? _ownedAggregator;
  StreamSubscription<Set<TableUpdate>>? _assignmentsSub;
  StreamSubscription<Set<TableUpdate>>? _mirrorsSub;
  StreamSubscription<Set<TableUpdate>>? _reportsSub;
  StreamSubscription<List<HostAskEntry>>? _asksSub;
  StreamSubscription<WorklineUpdatedEvent>? _worklineEventSub;
  StreamSubscription<LinkedTaskApprovedEvent>? _linkedTaskEventSub;
  Timer? _debounce;

  MissionBoardAggregator? get _effectiveAggregator {
    if (widget.aggregator != null) return widget.aggregator;
    if (_ownedAggregator != null) return _ownedAggregator;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return null;
    _ownedAggregator = MissionBoardAggregator.forLayer(
      layer,
      workIdentity: AppRuntimeContainer.instance.assignmentWorkIdentity,
      clientOf: () => AppRuntimeContainer.instance.remoteSessionPort?.client,
      activeHostIdProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
    );
    return _ownedAggregator;
  }

  @override
  void initState() {
    super.initState();
    _persona = activeCompanionNotifier.value.activePersonaKey;
    _memory = widget.historyMemory ?? WorkerHistoryMemory.shared;
    _memory.switchPersona(_persona);
    activeCompanionNotifier.addListener(_onCompanionChanged);
    final HistoryAnchor? saved = _memory.anchorOf(_viewKey);
    if (saved != null && saved.persona == _persona) {
      _filter = saved.boardFilter;
      _query = saved.query;
      _searchController.text = saved.query;
      _expandedIds.addAll(saved.expandedItemIds);
    }
    if (widget.previewSnapshot == null) _subscribeUpdates();
    unawaited(_load().then((_) {
      final WorkerLinkRequest? request = widget.linkRequest;
      if (mounted && request != null) unawaited(_resolveLinkRequest(request));
    }));
  }

  void _subscribeUpdates() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer != null) {
      final PartnerDatabase db = layer.partnerDatabase;
      _assignmentsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.workerAssignments))
          .listen((_) => _scheduleReload());
      _mirrorsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.hostSessionMirror))
          .listen((_) => _scheduleReload());
      _reportsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.hostSessionReports))
          .listen((_) => _scheduleReload());
    }
    _asksSub = HostAskCoordination.instance.entries.listen(
      (_) => _scheduleReload(),
    );
    _worklineEventSub = PartnerDomainEventBus.shared
        .on<WorklineUpdatedEvent>()
        .listen((_) => _scheduleReload());
    _linkedTaskEventSub = PartnerDomainEventBus.shared
        .on<LinkedTaskApprovedEvent>()
        .listen((_) => _scheduleReload());
  }

  void _scheduleReload() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 150), () {
      if (!mounted) return;
      unawaited(_load());
    });
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    _debounce?.cancel();
    _searchController.dispose();
    _scrollController.dispose();
    unawaited(_assignmentsSub?.cancel());
    unawaited(_mirrorsSub?.cancel());
    unawaited(_reportsSub?.cancel());
    unawaited(_asksSub?.cancel());
    unawaited(_worklineEventSub?.cancel());
    unawaited(_linkedTaskEventSub?.cancel());
    super.dispose();
  }

  void _onCompanionChanged() {
    final String next = activeCompanionNotifier.value.activePersonaKey;
    if (next == _persona) return;
    _persona = next;
    _memory.switchPersona(next);
    _entryKeys.clear();
    if (!mounted) return;
    setState(() {
      _snapshot = MissionBoardSnapshot.empty;
      _legacyBySection = const {};
      _workBySection = const {};
      _linkOutcome = null;
      _expandedIds.clear();
      _visibleLimit = _pageSize;
      _stale = false;
      _loading = widget.previewSnapshot == null;
    });
    if (widget.previewSnapshot == null) unawaited(_load());
  }

  Map<MissionBoardFilter, List<RootMissionItem>> _buildLegacySections(
    MissionBoardSnapshot source,
  ) => <MissionBoardFilter, List<RootMissionItem>>{
    for (final MissionBoardFilter filter in MissionBoardFilter.values)
      filter: filterRootMissions(
        source.allMissions,
        filter,
        query: _query,
      ),
  };

  Future<void> _load() async {
    final int epoch = ++_loadEpoch;
    if (widget.previewSnapshot != null) {
      final MissionBoardSnapshot next = widget.previewSnapshot!;
      if (!mounted) return;
      setState(() {
        _snapshot = next;
        _loading = false;
        _loadFailed = false;
        _stale = false;
        _legacyBySection = _buildLegacySections(next);
        _workBySection = const {};
      });
      await _reloadWorkSections(++_sectionEpoch, next);
      return;
    }
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) {
      if (!mounted) return;
      setState(() {
        _snapshot = MissionBoardSnapshot.empty;
        _legacyBySection = const {};
        _workBySection = const {};
        _loading = false;
        _loadFailed = false;
        _stale = false;
      });
      return;
    }
    try {
      final MissionBoardSnapshot next = await agg.loadSnapshot();
      if (!mounted || epoch != _loadEpoch) return;
      setState(() {
        _snapshot = next;
        _loading = false;
        _loadFailed = false;
        _stale = false;
        _legacyBySection = _buildLegacySections(next);
        _workBySection = const {};
      });
      await _reloadWorkSections(++_sectionEpoch, next);
    } on Object {
      if (!mounted || epoch != _loadEpoch) return;
      final bool hasContent =
          _snapshot.allMissions.isNotEmpty || _snapshot.work != null;
      setState(() {
        _loading = false;
        _loadFailed = !hasContent;
        _stale = hasContent;
      });
    }
  }

  Future<void> _reloadWorkSections(
    int epoch,
    MissionBoardSnapshot source,
  ) async {
    final WorkPageSnapshot? work = source.work;
    if (work == null) {
      if (mounted && epoch == _sectionEpoch) {
        setState(() => _workBySection = const {});
      }
      return;
    }
    final Map<MissionBoardFilter, List<BoardItem>> next =
        <MissionBoardFilter, List<BoardItem>>{};
    for (final MissionBoardFilter filter in MissionBoardFilter.values) {
      next[filter] = await collectWorkBoardItems(
        work,
        filter,
        query: _query,
      );
    }
    if (!mounted || epoch != _sectionEpoch) return;
    setState(() => _workBySection = next);
  }

  List<_WorkerListEntry> _entriesFor(MissionBoardFilter filter) =>
      <_WorkerListEntry>[
        for (final BoardItem item
            in _workBySection[filter] ?? const <BoardItem>[])
          _WorkerListEntry.work(item.key.workId, item),
        for (final RootMissionItem item
            in _legacyBySection[filter] ?? const <RootMissionItem>[])
          _WorkerListEntry.mission(_missionWorkId(item), item),
      ];

  List<_WorkerListEntry> _visibleEntries() {
    final List<_WorkerListEntry> entries = _entriesFor(_filter);
    return entries.length <= _visibleLimit
        ? entries
        : entries.sublist(0, _visibleLimit);
  }

  int _countForFilter(MissionBoardFilter filter) =>
      (_workBySection[filter]?.length ?? 0) +
      (_legacyBySection[filter]?.length ?? 0);

  static String _missionWorkId(RootMissionItem item) =>
      item.assignmentId ?? item.rootSessionId ?? item.id;

  void _onQueryChanged(String value) {
    final String next = value.trim();
    if (next == _query) return;
    _query = next;
    setState(() {
      _visibleLimit = _pageSize;
      _legacyBySection = _buildLegacySections(_snapshot);
      _workBySection = const {};
    });
    unawaited(_reloadWorkSections(++_sectionEpoch, _snapshot));
  }

  void _onFilterChanged(MissionBoardFilter next) {
    if (next == _filter) return;
    setState(() {
      _filter = next;
      _visibleLimit = _pageSize;
    });
  }

  void _toggleExpanded(String id) {
    setState(() {
      if (!_expandedIds.remove(id)) _expandedIds.add(id);
    });
  }

  HistoryAnchor _captureAnchor({String? workId}) {
    final List<_WorkerListEntry> entries = _entriesFor(_filter);
    final int index = workId == null
        ? 0
        : entries.indexWhere((_WorkerListEntry e) => e.id == workId);
    return HistoryAnchor(
      query: _query,
      persona: _persona,
      filter: _filter.key,
      workId: workId,
      visibleIndex: index < 0 ? 0 : index,
      relativeOffset: _scrollController.hasClients
          ? _scrollController.offset
          : 0,
      expandedItemIds: Set<String>.of(_expandedIds),
      draft: workId == null ? '' : _memory.draftOf(workId),
    );
  }

  Future<WorkerLinkResolver> _catalogResolver() async {
    final WorkerLinkResolver? injected = widget.linkResolver;
    if (injected != null) return injected;
    final PartnerDatabase? db =
        AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
    final WorkPageSnapshot? work = _snapshot.work;
    if (work != null) {
      return WorkerLinkResolver(
        catalog: WorkSnapshotLinkCatalog(snapshot: work, database: db),
      );
    }
    final WorkQuery? query = _effectiveAggregator?.lastWorkQuery;
    if (query != null) {
      return WorkerLinkResolver(
        catalog: WorkQueryLinkCatalog(query: query, database: db),
      );
    }
    return WorkerLinkResolver(
      catalog: MissionSnapshotLinkCatalog(_snapshot, persona: _persona),
    );
  }

  Future<void> _resolveLinkRequest(WorkerLinkRequest request) async {
    _lastLinkRequest = request;
    final WorkerLinkResolver resolver = await _catalogResolver();
    _activeResolver = resolver;
    final WorkerLinkResolution res = await resolver.resolve(request);
    if (!mounted) return;
    if (res is WorkerLinkFound) {
      await _openResolved(res.work, resolver);
      return;
    }
    setState(() => _linkOutcome = res);
  }

  void _retryLink() {
    final WorkerLinkRequest? request = _lastLinkRequest;
    if (request == null) return;
    setState(() => _linkOutcome = null);
    unawaited(_resolveLinkRequest(request));
  }

  Future<void> _openResolved(
    WorkerLinkCandidate candidate,
    WorkerLinkResolver resolver,
  ) async {
    RootMissionItem? mission;
    for (final RootMissionItem item in _snapshot.allMissions) {
      if (_missionWorkId(item) == candidate.workId ||
          item.assignmentId == candidate.workId ||
          item.rootSessionId == candidate.workId ||
          item.id == candidate.workId ||
          item.id == 'assignment:${candidate.workId}' ||
          item.id == 'session:${candidate.workId}') {
        mission = item;
        break;
      }
    }
    if (mission != null) {
      await _openDetail(mission, resolvedWorkId: candidate.workId);
      return;
    }
    final HistoryAnchor anchor = _captureAnchor(workId: candidate.workId);
    _memory.rememberAnchor(_viewKey, anchor);
    final WorkPageSnapshot? work = _snapshot.work;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => work != null
            ? CockpitWorkDetailPage(
                snapshot: work,
                workKey: candidate.key,
                source: () => _snapshot.work ?? work,
                staleCheck: () => _stale,
                onRefresh: _load,
              )
            : WorkerResolvedWorkDetailPage(
                resolver: resolver,
                workKey: candidate.key,
                initialTitle: candidate.title,
              ),
      ),
    );
    if (mounted) await _restoreAfterDetail(anchor);
  }

  Future<void> _restoreAfterDetail(HistoryAnchor? anchor) async {
    await _load();
    if (!mounted || anchor == null) return;
    final List<_WorkerListEntry> entries = _entriesFor(_filter);
    final List<String> ids = <String>[
      for (final _WorkerListEntry entry in entries) entry.id,
    ];
    final HistoryAnchorTarget target = resolveHistoryAnchorTarget(
      workIds: ids,
      anchor: anchor,
      fallbackVisibleIndex: anchor.visibleIndex,
    );
    if (target.index >= _visibleLimit) {
      setState(() => _visibleLimit = target.index + 1);
    }
    final String? targetSlot = entries.isEmpty
        ? null
        : entries[target.index].slotKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final BuildContext? ctx = targetSlot == null
          ? null
          : _entryKeys[targetSlot]?.currentContext;
      if (ctx != null && ctx.mounted) {
        unawaited(Scrollable.ensureVisible(ctx, alignment: 0.05));
      } else if (_scrollController.hasClients && target.offset > 0) {
        final ScrollPosition pos = _scrollController.position;
        _scrollController.jumpTo(
          target.offset.clamp(pos.minScrollExtent, pos.maxScrollExtent),
        );
      }
    });
  }

  Future<void> _openDetail(
    RootMissionItem item, {
    String? resolvedWorkId,
  }) async {
    final String workId = resolvedWorkId ?? _missionWorkId(item);
    final WorkerLinkResolver resolver = await _catalogResolver();
    _activeResolver = resolver;
    final WorkerLinkRequest request = WorkerLinkRequest(
      value: workId,
      kind: WorkerLinkKind.workId,
    );
    _lastLinkRequest = request;
    final WorkerLinkResolution res = await resolver.resolve(request);
    if (!mounted) return;
    if (res is WorkerLinkDenied || res is WorkerLinkCandidates) {
      setState(() => _linkOutcome = res);
      return;
    }
    final HistoryAnchor anchor = _captureAnchor(workId: workId);
    _memory.rememberAnchor(_viewKey, anchor);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WorkerDetailPage(
          assignmentId: item.assignmentId ?? item.rootSessionId ?? item.id,
          initialMission: item,
          aggregator: _effectiveAggregator,
          onOpenPartnerWithContext: widget.onOpenPartnerWithContext,
          historyMemory: _memory,
          linkResolver: resolver,
        ),
      ),
    );
    if (mounted) await _restoreAfterDetail(anchor);
  }

  Future<void> _openWork(BoardItem item) async {
    final WorkerLinkResolver resolver = await _catalogResolver();
    _activeResolver = resolver;
    final WorkerLinkRequest request = WorkerLinkRequest(
      value: item.key.workId,
      kind: WorkerLinkKind.workId,
    );
    _lastLinkRequest = request;
    final WorkerLinkResolution res = await resolver.resolve(request);
    if (!mounted) return;
    if (res is! WorkerLinkFound) {
      setState(() => _linkOutcome = res);
      return;
    }
    final HistoryAnchor anchor = _captureAnchor(workId: item.key.workId);
    _memory.rememberAnchor(_viewKey, anchor);
    final WorkPageSnapshot? work = _snapshot.work;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => work != null
            ? CockpitWorkDetailPage(
                snapshot: work,
                workKey: item.key,
                source: () => _snapshot.work ?? work,
                staleCheck: () => _stale,
                onRefresh: _load,
              )
            : WorkerResolvedWorkDetailPage(
                resolver: resolver,
                workKey: item.key,
                initialTitle: item.title,
              ),
      ),
    );
    if (mounted) await _restoreAfterDetail(anchor);
  }

  void _openPartner(PartnerContextAnchor anchor) {
    final void Function(PartnerContextAnchor)? override =
        widget.onOpenPartnerWithContext;
    if (override != null) {
      override(anchor);
      return;
    }
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _toggleMuted(RootMissionItem item) async {
    if (_mutingIds.contains(item.id)) return;
    final bool nextMuted = !item.mutedOnBoard;
    setState(() => _mutingIds.add(item.id));
    try {
      final MissionBoardAggregator? agg = _effectiveAggregator;
      if (agg != null && widget.previewSnapshot == null) {
        await agg.setMutedOnBoard(item, nextMuted);
        await _load();
      } else if (widget.previewSnapshot != null) {
        final MissionBoardSnapshot next = _toggleInPreviewSnapshot(
          _snapshot,
          item,
          nextMuted,
        );
        setState(() {
          _snapshot = next;
          _legacyBySection = _buildLegacySections(next);
          _workBySection = const {};
        });
        await _reloadWorkSections(++_sectionEpoch, next);
      }
      if (!mounted) return;
      AppToast.show(
        context,
        message: nextMuted ? '已从看板隐藏，阻塞提醒仍会照常通知' : '已恢复在看板显示',
        type: ToastType.info,
      );
    } on Object {
      if (mounted) {
        AppToast.show(
          context,
          message: '这次没有改成功，请稍后再试',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _mutingIds.remove(item.id));
    }
  }

  static MissionBoardSnapshot _toggleInPreviewSnapshot(
    MissionBoardSnapshot snap,
    RootMissionItem target,
    bool muted,
  ) {
    final RootMissionItem updated = RootMissionItem(
      id: target.id,
      assignmentId: target.assignmentId,
      rootSessionId: target.rootSessionId,
      isRemote: target.isRemote,
      title: target.title,
      summary: target.summary,
      activity: target.activity,
      workpad: target.workpad,
      proof: target.proof,
      reviewState: target.reviewState,
      mutedOnBoard: muted,
      linkedTaskId: target.linkedTaskId,
      childSessionCount: target.childSessionCount,
      childPendingAskCount: target.childPendingAskCount,
      hasPendingAsk: target.hasPendingAsk,
      updatedAt: target.updatedAt,
      lastActivityAt: target.lastActivityAt,
      progressLabel: target.progressLabel,
      hostId: target.hostId,
      stopState: target.stopState,
      latestReportState: target.latestReportState,
      dispatchFailureCode: target.dispatchFailureCode,
      reopenCount: target.reopenCount,
      nextText: target.nextText,
      blockerText: target.blockerText,
      planItems: target.planItems,
      planDoneCount: target.planDoneCount,
      planTotalCount: target.planTotalCount,
    );
    final List<RootMissionItem> pending = snap.pendingReviewMissions
        .where((RootMissionItem m) => m.id != target.id)
        .toList();
    final List<RootMissionItem> running = snap.runningMissions
        .where((RootMissionItem m) => m.id != target.id)
        .toList();
    final List<RootMissionItem> done = snap.archivedOrDoneMissions
        .where((RootMissionItem m) => m.id != target.id)
        .toList();
    final List<RootMissionItem> mutedList = snap.mutedMissions
        .where((RootMissionItem m) => m.id != target.id)
        .toList();
    if (muted) {
      mutedList.add(updated);
    } else if (updated.isPendingReview) {
      pending.add(updated);
    } else if (updated.isRunning || updated.hasPendingAsk) {
      running.add(updated);
    } else {
      done.add(updated);
    }
    return MissionBoardSnapshot(
      needsYouAsks: snap.needsYouAsks,
      pendingReviewMissions: pending,
      runningMissions: running,
      archivedOrDoneMissions: done,
      mutedMissions: mutedList,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: AutomationKeys.partnerWorklineList,
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '双端任务看板',
            leading: AppTopBarButton.back(context),
            menuItems: const <AppOverflowMenuItem>[],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.sm,
              AppSpacing.pageMargin,
              0,
            ),
            child: AppInput(
              key: const ValueKey<String>('workerListSearch'),
              controller: _searchController,
              enabled: _linkOutcome == null,
              hint: '搜工作名称或旧称',
              prefixIcon: AppIcons.search,
              isDense: true,
              onChanged: _onQueryChanged,
            ),
          ),
          AppSegmentedControl.singleValue<MissionBoardFilter>(
            placement: SegmentedPlacement.subToolbar,
            selectedValue: _filter,
            onValueChanged: _onFilterChanged,
            segments: <SegmentItem<MissionBoardFilter>>[
              for (final MissionBoardFilter filter in MissionBoardFilter.values)
                _buildFilterSegment(filter),
            ],
          ),
          Expanded(
            child: Column(
              children: <Widget>[
                if (_stale && _linkOutcome == null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                      AppSpacing.pageMargin,
                      0,
                    ),
                    child: WorkerStaleNotice(
                      message: '刷新没有成功，仍显示上次读到的内容。',
                      onRetry: () => unawaited(_load()),
                    ),
                  ),
                Expanded(
                  child: _linkOutcome != null
                      ? WorkerLinkOutcomeView(
                          resolution: _linkOutcome!,
                          onRetry: _retryLink,
                          onBack: () => setState(() => _linkOutcome = null),
                          onSelectCandidate: (WorkerLinkCandidate candidate) {
                            final WorkerLinkResolver? resolver = _activeResolver;
                            if (resolver != null) {
                              unawaited(_openResolved(candidate, resolver));
                            }
                          },
                        )
                      : RefreshIndicator(
                          onRefresh: _load,
                          child: _buildList(context),
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildList(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<_WorkerListEntry> visible = _visibleEntries();
    final int total = _countForFilter(_filter);
    return ListView(
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        if (_loading)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xl),
            child: Center(
              child: Text(
                '正在读工作记录',
                style: TextStyle(
                  fontSize: PartnerTypography.bodyMedium,
                  color: tokens.textSecondary,
                ),
              ),
            ),
          )
        else if (_loadFailed && visible.isEmpty)
          AppErrorState(
            title: '工作记录暂时读不到',
            description: '请稍后再试。',
            onRetry: () => unawaited(_load()),
          )
        else if (visible.isEmpty)
          Padding(
            key: AutomationKeys.partnerWorklineEmpty,
            padding: const EdgeInsets.only(top: AppSpacing.xl),
            child: Text(
              _emptyHintFor(_filter),
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textSecondary,
              ),
            ),
          )
        else ...<Widget>[
          for (int i = 0; i < visible.length; i++) ...<Widget>[
            KeyedSubtree(
              key: _entryKeys.putIfAbsent(
                visible[i].slotKey,
                () => GlobalKey(),
              ),
              child: visible[i].work != null
                  ? _buildWorkCard(context, visible[i].work!)
                  : _buildMissionCard(context, visible[i].mission!),
            ),
            if (i < visible.length - 1)
              const SizedBox(height: CockpitCardTokens.cardGap),
          ],
          if (total > visible.length)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.md),
              child: AppButton(
                key: const ValueKey<String>('workerListLoadMore'),
                variant: AppButtonVariant.secondary,
                size: AppButtonSize.small,
                label: '加载更多',
                onPressed: () => setState(() => _visibleLimit += _pageSize),
              ),
            ),
        ],
      ],
    );
  }

}
