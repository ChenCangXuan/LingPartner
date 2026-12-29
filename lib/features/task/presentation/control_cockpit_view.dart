/// 手机事项中的交办视图。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../app/worker_detail_page.dart';
import '../../../core/accessibility/motion_helper.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/partner/companion_profile.dart'
    show activeCompanionNotifier;
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/work/work_types.dart' show WorkKey;
import '../../../data/database/task_database.dart';
import '../../../data/db/databases.dart' show RoutineRow;
import '../../../observe/automation/automation_rule_store.dart';
import '../../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../../ui/host_ask_inbox_page.dart' show HostAskInboxPage;
import '../../../ui/partner/partner_context_anchor.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../worker/mission_board_aggregator.dart';
import '../../../worker/work_query.dart';
import './cockpit/cockpit_ask_and_mission_cards.dart';
import './cockpit/cockpit_file_preview_wiring.dart';
import './cockpit/cockpit_overview_widgets.dart';
import './cockpit/cockpit_shared_widgets.dart';
import './cockpit/cockpit_status_and_fast_track.dart';
import './cockpit/cockpit_today_tasks_section.dart';
import './cockpit/cockpit_work_controls.dart';
import './cockpit/control_cockpit_controller.dart';
import './cockpit/cockpit_work_rows.dart';
import './cockpit/cockpit_work_search_page.dart';
import './cockpit/cockpit_work_state.dart';
import './mission_review_card.dart';
import './task_board_dialogs.dart';
import './task_board_view_model.dart';
import './task_sheet/task_sheet.dart';
import './cockpit/cockpit_work_sessions.dart';
import './cockpit/cockpit_work_session_source.dart';
import './cockpit/work_discussion_gateway.dart';
import './cockpit/night_sleep_entry.dart';

export './cockpit/cockpit_status_and_fast_track.dart'
    show CockpitFilePreviewRequest, CockpitOpenFilePreviewCallback;

part 'cockpit/control_cockpit_view_actions.dart';

part 'cockpit/control_cockpit_work_links.dart';

/// 查看交办进展、决定和交付。
class ControlCockpitView extends ConsumerStatefulWidget {
  const ControlCockpitView({
    super.key,
    required this.onSwitchToChecklist,
    this.aggregator,
    this.initialSnapshot,
    this.workQuery,
    this.sessionLoader,
    this.resolveResult,
    this.initialWorkSnapshot,
    this.workAccessChanges,
    this.automationRuleStore,
    this.overrideRoutines,
    this.overrideTodayTasks,
    this.onOpenPartnerWithContext,
    this.onHandleAsk,
    this.onRespondApproval,
    this.onRespondQuestion,
    this.onOpenFilePreview,
    this.onOpenMissionDetail,
    this.onOpenTodayTask,
    this.onToggleTodayTask,
    this.clock,
  });

  /// 返回我的待办。
  final VoidCallback onSwitchToChecklist;

  /// 可选注入根事项聚合器（生产缺省按 `AppRuntimeContainer.instance.partnerDataLayer` 装配）。
  final MissionBoardAggregator? aggregator;

  /// 可选初始快照（测试/预览可直供，零数据库依赖）。
  final MissionBoardSnapshot? initialSnapshot;

  /// Optional authoritative work-page source. When supplied, the cockpit
  /// refreshes work rows only through this query and keeps the aggregator for
  /// legacy approvals, deliveries and running-session compatibility.
  final WorkQuery? workQuery;
  final WorkSessionLoader? sessionLoader;
  final WorkResultResolver? resolveResult;

  /// Optional first work snapshot, useful when the production query was
  /// resolved before the widget mounted.
  final WorkPageSnapshot? initialWorkSnapshot;

  /// Optional access-generation signal used to re-read the same query.
  final Listenable? workAccessChanges;

  /// 可选注入本机自动触发规则仓储（生产缺省按 `filesDir` 读取 `FileAutomationRuleStore`）。
  final AutomationRuleStore? automationRuleStore;

  /// 可选覆盖定时例行任务列表（测试用）。
  final List<RoutineRow>? overrideRoutines;

  /// 可选覆盖今日待办列表（测试用；生产默认实时订阅 `taskBoardBucketedProvider`）。
  final List<Task>? overrideTodayTasks;

  /// 可选覆盖「问伙伴」回调（生产默认走 `AppRuntimeContainer.instance.openPartnerWithContext`）。
  final void Function(PartnerContextAnchor anchor)? onOpenPartnerWithContext;

  /// 可选覆盖「处理」审批/提问回调（辅助展开至 `HostAskInboxPage`）。
  final void Function(HostAskEntry entry)? onHandleAsk;

  /// 可选覆盖原地执行审批回调（测试/宿主桥注入）。
  final Future<void> Function(HostAskEntry entry, String decisionWire)?
  onRespondApproval;

  /// 可选覆盖原地澄清提问回调（测试/宿主桥注入）。
  final Future<void> Function(
    HostAskEntry entry,
    Map<String, List<String>> answers,
  )?
  onRespondQuestion;

  /// 可选覆盖当轮真实交付物的应用内文件直览入口。
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  /// 可选覆盖进入任务详情回调（生产默认打开 `WorkerDetailPage`）。
  final Future<void> Function(RootMissionItem item)? onOpenMissionDetail;

  /// 可选覆盖打开今日待办详情回调（生产默认打开 `showTaskSheet`）。
  final Future<void> Function(Task task)? onOpenTodayTask;

  /// 可选覆盖勾选今日待办回调（生产默认走 `TaskBoardBatchActions.toggleComplete`）。
  final Future<void> Function(Task task)? onToggleTodayTask;

  /// 可选时钟函数（便于测试固定时间）。
  final DateTime Function()? clock;

  @override
  ConsumerState<ControlCockpitView> createState() => _ControlCockpitViewState();
}

class _ControlCockpitViewState extends ConsumerState<ControlCockpitView> {
  final GlobalKey _needsYouAnchorKey = GlobalKey();
  final GlobalKey _pendingReviewAnchorKey = GlobalKey();
  final GlobalKey _runningAnchorKey = GlobalKey();
  final GlobalKey _scheduleAnchorKey = GlobalKey();

  final ScrollController _scroll = ScrollController();
  int _jumpId = 0;
  late final ControlCockpitController _controller;
  late final CockpitWorkState _workState;
  late String _workPersona;
  WorkBoardScope _workScope = WorkBoardScope.all;
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    _controller = ControlCockpitController(
      onShowToast: _showToast,
      aggregator: widget.aggregator,
      initialSnapshot: widget.initialSnapshot,
      workQuery: widget.workQuery,
      initialWorkSnapshot: widget.initialWorkSnapshot,
      automationRuleStore: widget.automationRuleStore,
      overrideRoutines: widget.overrideRoutines,
      clock: widget.clock,
    );
    final workConfigured =
        widget.workQuery != null ||
        _controller.effectiveAggregator?.workView != null ||
        _controller.snapshot.work != null;
    _workState = CockpitWorkState(
      configured: workConfigured,
      initial: _controller.snapshot.work,
      loading: _controller.loading,
    );
    _workPersona = activeCompanionNotifier.value.activePersonaKey;
    _controller.addListener(_onControllerChanged);
    activeCompanionNotifier.addListener(_onCompanionChanged);
    widget.workAccessChanges?.addListener(_onWorkAccessChanged);
    _controller.start();
    _lifecycle = AppLifecycleListener(onResume: _controller.refreshAll);
  }

  @override
  void didUpdateWidget(covariant ControlCockpitView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _controller.updateConfig(
      aggregator: widget.aggregator,
      initialSnapshot: widget.initialSnapshot,
      workQuery: widget.workQuery,
      initialWorkSnapshot: widget.initialWorkSnapshot,
      automationRuleStore: widget.automationRuleStore,
      overrideRoutines: widget.overrideRoutines,
      clock: widget.clock,
    );
    if (oldWidget.workAccessChanges != widget.workAccessChanges) {
      oldWidget.workAccessChanges?.removeListener(_onWorkAccessChanged);
      widget.workAccessChanges?.addListener(_onWorkAccessChanged);
    }
    _syncWorkState();
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    widget.workAccessChanges?.removeListener(_onWorkAccessChanged);
    _lifecycle?.dispose();
    _scroll.dispose();
    _workState.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _syncWorkState() {
    final aggregator = _controller.effectiveAggregator;
    _workState.reconcile(
      configured:
          _workState.configured ||
          aggregator?.workView != null ||
          _controller.snapshot.work != null,
      work: _controller.snapshot.work,
      failed: _controller.lastRefreshFailed,
      loading: _controller.loading,
    );
  }

  void _onControllerChanged() {
    _syncWorkState();
    if (mounted) setState(() {});
  }

  void _onCompanionChanged() {
    final next = activeCompanionNotifier.value.activePersonaKey;
    if (next == _workPersona) return;
    _workPersona = next;
    _workScope = WorkBoardScope.all;
    _workState.clearForIdentityChange();
    if (mounted) setState(() {});
    unawaited(_controller.refreshAll());
  }

  void _onWorkAccessChanged() {
    unawaited(_controller.refreshAll());
  }

  void _showToast(String message, ToastType type) {
    if (!mounted) return;
    AppToast.show(context, message: message, type: type);
  }

  void _showAllWork() {
    ++_jumpId;
    if (_workScope != WorkBoardScope.all) {
      setState(() => _workScope = WorkBoardScope.all);
    }
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.minScrollExtent);
  }

  Future<void> _scrollToSection(GlobalKey sectionKey) async {
    // 总览在列表开头，目标只可能位于其后。按视口查找尚未构建的行，
    // 避免预建整份任务列表，也不依赖任一活动卡片的固定高度。
    final ticket = ++_jumpId;
    while (mounted &&
        ticket == _jumpId &&
        _scroll.hasClients &&
        sectionKey.currentContext == null) {
      final position = _scroll.position;
      if (position.isScrollingNotifier.value ||
          position.extentAfter <= 0 ||
          position.viewportDimension <= 0) {
        return;
      }
      _scroll.jumpTo(
        (position.pixels + position.viewportDimension).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
      await WidgetsBinding.instance.endOfFrame;
    }
    if (!mounted || ticket != _jumpId) return;
    final BuildContext? targetCtx = sectionKey.currentContext;
    if (targetCtx == null || !targetCtx.mounted) return;
    unawaited(
      Scrollable.ensureVisible(
        targetCtx,
        duration: MotionHelper.effectiveDuration(context, PartnerTheme.normal),
        curve: Curves.easeOutCubic,
        alignment: 0.05,
      ),
    );
  }

  Future<void> _openMissionDetail(RootMissionItem item) async {
    unawaited(_controller.markMissionRead(item));
    if (widget.onOpenMissionDetail != null) {
      await widget.onOpenMissionDetail!(item);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => WorkerDetailPage(
          assignmentId: item.assignmentId ?? item.rootSessionId ?? item.id,
          initialMission: item,
          aggregator: _controller.effectiveAggregator,
          onOpenFilePreview:
              widget.onOpenFilePreview ??
              buildDefaultCockpitFilePreviewOpener(context),
        ),
      ),
    );
    if (mounted) {
      unawaited(_controller.refreshAll());
    }
  }

  @override
  Widget build(BuildContext context) {
    final bucketed = widget.overrideTodayTasks == null
        ? ref.watch(taskBoardBucketedProvider).value
        : null;
    final todayProgress = resolveCockpitTodayTaskProgress(
      override: widget.overrideTodayTasks,
      bucketed: bucketed,
      now: _controller.now,
    );
    final List<Task> todayTasks = todayProgress.pending;
    final MissionBoardSnapshot snapshot = _controller.snapshot;
    final List<HostAskEntry> asks = snapshot.needsYouAsks;
    final reviews = _controller.visibleReviews;
    final List<RootMissionItem> running = snapshot.runningMissions;
    late final completionScope = cockpitCompletionScope(_controller);
    final List<RootMissionItem> muted = snapshot.mutedMissions;
    final work = _workState.snapshot;
    final WorkPageSnapshot? visibleWork = work != null && work.authorized
        ? work
        : null;
    final workVisible = visibleWork != null;
    final workFeature = _workState.configured || workVisible;
    final hasLegacy =
        asks.isNotEmpty || reviews.isNotEmpty || running.isNotEmpty;
    final bool isCalm = !workFeature && !hasLegacy && !_controller.loading;
    final firstMission = asks.isNotEmpty
        ? _needsYouAnchorKey
        : reviews.isNotEmpty
        ? _pendingReviewAnchorKey
        : _runningAnchorKey;
    final ink = context.tokenColors;
    final showWorkSummary =
        visibleWork != null &&
        !(visibleWork.coverage == BoardCoverage.failed &&
            visibleWork.page().items.isEmpty &&
            visibleWork.page().total == 0);
    final DateTime now = _controller.now;

    final board = RefreshIndicator(
      onRefresh: _controller.refreshAll,
      child: ListView(
        key: const ValueKey<String>('control_cockpit_list'),
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.none,
          AppSpacing.pageMargin,
          AppSpacing.section,
        ),
        children: <Widget>[
          if (showWorkSummary) ...[
            CockpitWorkSummary(
              showHeading: false,
              snapshot: visibleWork,
              scope: _workScope,
              onOtherMissions: hasLegacy
                  ? () => _scrollToSection(firstMission)
                  : null,
              onWorkspace: () => unawaited(
                _openWorkSearch(WorkSearchTab.current, workspace: true),
              ),
              onScopeChanged: (scope) => setState(() => _workScope = scope),
              onSearch: () => unawaited(_openWorkSearch(WorkSearchTab.current)),
            ),
            const SizedBox(height: AppSpacing.sm),
          ] else if (isCalm && !_controller.loading) ...<Widget>[
            CockpitCalmStateCard(
              now: now,
              doneCount: todayProgress.doneCount,
              totalCount: todayProgress.totalCount,
              onSwitchToChecklist: widget.onSwitchToChecklist,
            ),
          ] else if (hasLegacy) ...<Widget>[
            CockpitOverviewMetricBar(
              askCount: asks.length,
              reviewCount: reviews.length,
              failedCount: reviews
                  .where((RootMissionItem item) => item.isFailed)
                  .length,
              runningCount: running.length,
              doneCount: todayProgress.doneCount,
              totalCount: todayProgress.totalCount,
              onTapNeedsYou: () => _scrollToSection(_needsYouAnchorKey),
              onTapPendingReview: () =>
                  _scrollToSection(_pendingReviewAnchorKey),
              onTapRunning: () => _scrollToSection(_runningAnchorKey),
              onTapSchedule: workFeature
                  ? null
                  : () => _scrollToSection(_scheduleAnchorKey),
            ),
          ],
          if (!showWorkSummary && !_controller.loading)
            const SizedBox(height: CockpitCardTokens.sectionGap),

          if ((_workState.loading || _controller.loading) &&
              !workVisible &&
              _workState.configured) ...[
            const CockpitWorkLoading(),
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ] else if (_workState.unavailable &&
              !workVisible &&
              _workState.configured) ...[
            const CockpitWorkUnavailable(),
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ] else if (_workState.failed &&
              !workVisible &&
              _workState.configured) ...[
            CockpitWorkFailure(
              onRetry: () => unawaited(_controller.refreshAll()),
            ),
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ] else if (visibleWork != null) ...[
            CockpitWorkRows(
              snapshot: visibleWork,
              access: _workState.failed
                  ? WorkAccess.failed
                  : WorkAccess.available,
              accessChanges: _workState,
              boardScope: _workScope,
              onBoardScopeChanged: (scope) =>
                  setState(() => _workScope = scope),
              showSearchAction: false,
              showSummary: false,
              hasOtherMissions: hasLegacy,
              onOpenSearch: (tab) => unawaited(_openWorkSearch(tab)),
              source: () =>
                  _workState.snapshot ??
                  _controller.snapshot.work ??
                  visibleWork,
              staleCheck: () => _workState.failed,
              onRefresh: _controller.refreshAll,
              onBindOwner: _controller.bindWorkOwner,
              resolveResult: widget.resolveResult,
              sessionLoader: _sessionLoader,
              discussionGatewayBuilder: _discussionGatewayBuilder,
            ),
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ],
          // 第一段：等我决定（原地完成审批/提问，0 项自动收起）
          if (asks.isNotEmpty) ...<Widget>[
            KeyedSubtree(
              key: _needsYouAnchorKey,
              child: CockpitSectionHeader(
                key: const ValueKey<String>('cockpit_section_needs_you'),
                title: '等我决定',
                tone: ink.primaryText,
                count: asks.length,
              ),
            ),
            const SizedBox(height: CockpitCardTokens.sectionHeaderGap),
            for (int i = 0; i < asks.length; i++) ...<Widget>[
              _askCard(asks[i]),
              const CockpitRowDivider(),
            ],
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ],

          // 第二段：新交付与待处理（含新交付 / 出错 / 已停下；支持左滑已读与段尾全部已读）
          if (reviews.isNotEmpty) ...<Widget>[
            KeyedSubtree(
              key: _pendingReviewAnchorKey,
              child: CockpitSectionHeader(
                key: const ValueKey<String>('cockpit_section_pending_review'),
                title: '新交付与待处理',
                tone: reviews.any((item) => item.isFailed)
                    ? ink.statusError
                    : ink.textSecondary,
                count: reviews.length,
                trailing: CockpitMinimalTextLink(
                  key: const ValueKey<String>('cockpit_mark_all_read'),
                  label: '全部标为已读',
                  onTap: () => unawaited(
                    _controller.markAllRead(
                      reviews.where((item) => !item.isRead).toList(),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: CockpitCardTokens.sectionHeaderGap),
            for (int i = 0; i < reviews.length; i++) ...<Widget>[
              Dismissible(
                key: ValueKey<String>('cockpit_swipe_read_${reviews[i].id}'),
                direction: DismissDirection.endToStart,
                background: const SizedBox.shrink(),
                secondaryBackground: CockpitSwipeActionBackground(
                  key: ValueKey<String>(
                    'cockpit_swipe_action_${reviews[i].id}',
                  ),
                  icon: reviews[i].isFailed
                      ? AppIcons.eyeOff
                      : AppIcons.archive,
                  label: '标为已读',
                  tint: reviews[i].isFailed
                      ? SemanticColors.errorOf(context)
                      : null,
                ),
                confirmDismiss: (_) async =>
                    _controller.stageReviewSwipe(reviews[i]),
                child: MissionReviewCard(
                  item: reviews[i],
                  boardTime: now,
                  aggregator: _controller.effectiveAggregator,
                  busy: _controller.isMissionBusy(reviews[i].id),
                  onApprove: _controller.approveMission,
                  onRework: _controller.reworkMission,
                  onRetry: _controller.retryFailedMission,
                  onDismissError: _controller.acknowledgeFailedMission,
                  onOpenFilePreview:
                      widget.onOpenFilePreview ??
                      buildDefaultCockpitFilePreviewOpener(context),
                  onOpenDetail: () => unawaited(_openMissionDetail(reviews[i])),
                  onAskPartner: _openPartner,
                ),
              ),
              const CockpitRowDivider(),
            ],
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ],

          // 第三段：后台推进中（0 项自动收起）+ 已隐藏事项恢复区
          if (running.isNotEmpty) ...<Widget>[
            KeyedSubtree(
              key: _runningAnchorKey,
              child: CockpitSectionHeader(
                key: const ValueKey<String>('cockpit_section_running'),
                title: '进行中',
                tone: ink.statusInfo,
                count: running.length,
              ),
            ),
            const SizedBox(height: CockpitCardTokens.sectionHeaderGap),
            for (int i = 0; i < running.length; i++) ...<Widget>[
              // 左滑「暂不在看板显示」：真实跟手移出，3 秒内可撤销回滚。
              Dismissible(
                key: ValueKey<String>('cockpit_swipe_hide_${running[i].id}'),
                direction: DismissDirection.endToStart,
                background: const SizedBox.shrink(),
                secondaryBackground: CockpitSwipeActionBackground(
                  key: ValueKey<String>(
                    'cockpit_swipe_action_${running[i].id}',
                  ),
                  icon: AppIcons.eyeOff,
                  label: '暂不在看板显示',
                ),
                confirmDismiss: (DismissDirection _) async {
                  final RootMissionItem item = running[i];
                  // 只留带「撤销」的那条提示，不再叠加顶部同义说明条。
                  final ok = await _controller.setMutedOnBoard(
                    item,
                    true,
                    silentToast: true,
                  );
                  if (!mounted || !ok) return false;
                  _showUndoToast(
                    '已暂不在看板显示',
                    () => unawaited(_controller.setMutedOnBoard(item, false)),
                  );
                  return !_controller.snapshot.runningMissions.any(
                    (RootMissionItem m) => m.id == item.id,
                  );
                },
                child: CockpitRunningCard(
                  item: running[i],
                  busy: _controller.isMissionBusy(running[i].id),
                  now: now,
                  onAskPartner: _openPartner,
                  onMute: () =>
                      unawaited(_controller.setMutedOnBoard(running[i], true)),
                  onOpenDetail: () => unawaited(_openMissionDetail(running[i])),
                  completionScope: completionScope,
                  onComplete: cockpitCompletionAction(
                    controller: _controller,
                    opened: running[i],
                    scope: completionScope,
                    isMounted: () => mounted,
                  ),
                  onStop: () => unawaited(_controller.stopMission(running[i])),
                  onSendFastTrack: _controller.sendFastTrackInstruction,
                ),
              ),
              const CockpitRowDivider(),
            ],
            if (muted.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.md),
              CockpitMutedExpansion(
                muted: muted,
                expanded: _controller.mutedExpanded,
                onToggleExpanded: _controller.toggleMutedExpanded,
                onRestore: (RootMissionItem item) =>
                    unawaited(_controller.setMutedOnBoard(item, false)),
              ),
            ],
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ] else if (muted.isNotEmpty) ...<Widget>[
            CockpitMutedExpansion(
              muted: muted,
              expanded: _controller.mutedExpanded,
              onToggleExpanded: _controller.toggleMutedExpanded,
              onRestore: (RootMissionItem item) =>
                  unawaited(_controller.setMutedOnBoard(item, false)),
            ),
            const SizedBox(height: CockpitCardTokens.sectionGap),
          ],

          // Only show this bridge when a schedule or an automation exists.
          if (!workFeature ||
              _controller.routines.isNotEmpty ||
              _controller.automationRules.isNotEmpty) ...[
            KeyedSubtree(
              key: _scheduleAnchorKey,
              child: CockpitSectionHeader(
                key: const ValueKey<String>('cockpit_section_schedule'),
                title: workFeature ? '自动化' : '今日排期与自动化',
                trailing: CockpitMinimalTextLink(
                  key: const ValueKey<String>('cockpit_open_checklist'),
                  label: '我的待办',
                  onTap: widget.onSwitchToChecklist,
                ),
              ),
            ),
            const SizedBox(height: CockpitCardTokens.sectionHeaderGap),
            ...buildCockpitScheduleAndAutomationCards(
              todayTasks: workFeature ? const <Task>[] : todayTasks,
              routines: _controller.routines,
              rules: _controller.automationRules,
              now: now,
              onSwitchToChecklist: widget.onSwitchToChecklist,
              onToggleTodayTask: (Task task) =>
                  unawaited(_toggleTodayTask(task)),
              onOpenTodayTask: (Task task) => unawaited(_openTodayTask(task)),
              onAskPartner: _openPartner,
            ),
          ],
          // 无排期和自动规则时，仍能从看板查看安睡安排。
          const NightSleepEntry(),
        ],
      ),
    );
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.xs,
          ),
          child: CockpitBoardHeading(
            selected: !showWorkSummary || _workScope == WorkBoardScope.all,
            onShowAll: showWorkSummary ? _showAllWork : null,
          ),
        ),
        Expanded(child: board),
        if (_controller.swipedCount > 0)
          CockpitSwipeReadBar(
            count: _controller.swipedCount,
            failures: _controller.swipedFailures,
            committing: _controller.committingSwipes,
            onUndo: _controller.undoSwipes,
          ),
      ],
    );
  }
}
