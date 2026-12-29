/// 双端工作记录：待验收先看成品，运行先看报告的当前步骤。
///
/// 执行过程仍只来自执行事件。预览、已读、验收与指令各走既有入口，
/// 不根据摘要猜进度或改变会话状态。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart' show activeCompanionNotifier;
import '../core/partner/partner_copy.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/semantic_colors.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_data_layer.dart';
import '../devtest/automation_keys.dart';
import '../features/remote_workbench/remote_workbench_page.dart';
import '../features/task/presentation/cockpit/cockpit_file_preview_wiring.dart';
import '../features/task/presentation/cockpit/cockpit_status_and_fast_track.dart' show CockpitOpenFilePreviewCallback;
import '../worker/mission_board/remote_workbench_ack_bridge.dart';
import '../present/partner_workline_status.dart';
import '../remote/remote_session_port.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_card.dart';
import '../widgets/common/app_error_state.dart';
import '../widgets/common/app_info_pill.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/proof_preview_sheet.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../worker/dsh_session_port.dart';
import '../worker/mission_board_aggregator.dart';
import '../worker/models/workpad_proof_models.dart';
import '../worker/phone/phone_worker_assembly.dart';
import '../worker/report_tool.dart' show ReportPlanItem;
import '../worker/work_query.dart'
    show
        WorkDetailResult,
        WorkDetailSnapshot,
        WorkDetailState,
        WorkQuery;
import 'runtime/app_runtime_container.dart';
import 'worker_detail_plan_blocker.dart';
import 'worker_detail_steps.dart';
import 'worker_history_anchor.dart';
import 'worker_list_widgets.dart';
import 'worker_link_outcome_view.dart';
import 'worker_link_resolver.dart';

export 'worker_detail_plan_blocker.dart';
export 'worker_detail_steps.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'worker_detail_page_views.dart';
/// 双端任务详情页（支持派活记录与电脑端自开根会话）。
class WorkerDetailPage extends StatefulWidget {
  const WorkerDetailPage({
    super.key,
    required this.assignmentId,
    this.initialRow,
    this.initialMission,
    this.transport,
    this.store,
    this.aggregator,
    this.onOpenPartnerWithContext,
    this.onOpenFilePreview,
    this.linkResolver,
    this.linkRequest,
    this.historyMemory,
  });

  final String assignmentId;

  /// 测试注入用：给了就跳过派活表读取。
  final WorkerAssignmentRow? initialRow;

  /// 看板直传的根事项快照（同时支持电脑端自开无派活行会话）。
  final RootMissionItem? initialMission;

  /// 测试注入用：远程步骤的事件通道；为空时用当前电脑端连接。
  final DshSessionTransport? transport;

  /// 测试注入用：工作线仓储；为空时用全局数据层现取。
  final WorkerAssignmentStore? store;

  /// 可选注入的根事项聚合器（用于确认完成 / 打回修改 / 停止操作）。
  final MissionBoardAggregator? aggregator;

  /// 可选覆盖「问伙伴」回调（生产默认走 `AppRuntimeContainer.instance.openPartnerWithContext`）。
  final void Function(PartnerContextAnchor anchor)? onOpenPartnerWithContext;

  /// 可选覆盖交付物应用内文件直览回调（默认直连 W2-A 12 格式直览引擎）。
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  /// 可选注入的旧链接解析器、入口请求与草稿记忆。
  final WorkerLinkResolver? linkResolver;
  final WorkerLinkRequest? linkRequest;
  final WorkerHistoryMemory? historyMemory;

  @override
  State<WorkerDetailPage> createState() => _WorkerDetailPageState();
}

class _WorkerDetailPageState extends State<WorkerDetailPage> {
  final _WorkerDetailFlow _flow = _WorkerDetailFlow();
  WorkerAssignmentRow? _row;
  RootMissionItem? _mission;
  List<WorkerStep> _steps = const <WorkerStep>[];
  bool _loading = true;
  bool _actionBusy = false;
  bool _reworkOpen = false;
  String? _markedReadMissionId;
  String? _shownReportCall;
  HostSessionReportRow? _selectedReport;
  bool _reviewRefreshNeeded = false;

  final TextEditingController _reworkController = TextEditingController();
  WorkerAssignmentStore? _store;
  MissionBoardAggregator? _ownedAggregator;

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
    _flow.applyState = setState;
    _initFlow();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant WorkerDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.assignmentId != widget.assignmentId ||
        oldWidget.initialRow != widget.initialRow ||
        oldWidget.initialMission?.id != widget.initialMission?.id) {
      _reworkOpen = false;
      _reworkController.clear();
      _markedReadMissionId = null;
      _shownReportCall = null;
      _selectedReport = null;
      _reviewRefreshNeeded = false;
      _resetFlowForNewTarget();
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _disposeFlow();
    _reworkController.dispose();
    super.dispose();
  }

  Future<void> _loadCore() async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    _store ??=
        widget.store ??
        (layer == null
            ? null
            : WorkerAssignmentStore(db: layer.partnerDatabase));
    WorkerAssignmentRow? row = _flow.ignoreSeeded ? null : widget.initialRow;
    if (row == null && !_flow.ignoreSeeded) {
      final String lookupId =
          widget.initialMission?.assignmentId ?? widget.assignmentId;
      row = await _store?.findById(lookupId);
    }

    RootMissionItem? mission = _flow.ignoreSeeded
        ? null
        : widget.initialMission;
    if (row != null) {
      // 本机行的 `plan` / `next` / `blocker` 与电脑端同源落在 `host_session_reports`
      // （见派活流程写报告行），这里读回来，两边看到同一份进度。
      HostSessionReportRow? localReport;
      final String localSid = row.kind == 'local' ? row.sessionId.trim() : '';
      if (localSid.isNotEmpty && layer != null) {
        localReport = await HostSessionMirrorStore(
          db: layer.partnerDatabase,
        ).latestReportForSession(localSid);
      }
      mission = await _missionFromRow(row, fallback: mission, report: localReport);
    } else if (mission == null && layer != null && !_flow.ignoreSeeded) {
      final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(
        db: layer.partnerDatabase,
      );
      final HostSessionMirrorRow? mirror = await mirrorStore.mirrorOf(
        widget.assignmentId,
      );
      final HostSessionReportRow? latestReport = await mirrorStore
          .latestReportForSession(widget.assignmentId);
      if (mirror != null || latestReport != null) {
        final WorkpadSnapshot workpad = latestReport == null
            ? WorkpadSnapshot.empty
            : HostSessionMirrorStore.decodeWorkpadJson(latestReport.planJson);
        final List<ProofItem> proof = latestReport == null
            ? const <ProofItem>[]
            : HostSessionMirrorStore.decodeProofJson(latestReport.proofJson);
        final MissionReviewState reviewState = latestReport == null
            ? MissionReviewState.none
            : HostSessionMirrorStore.decodeReviewState(
                latestReport.reviewState,
              );
        final DateTime updatedAt =
            parseWorkerIso(latestReport?.reportedAt) ??
            parseWorkerIso(mirror?.observedAt) ??
            DateTime.now();
        mission = RootMissionItem(
          id: 'session:${widget.assignmentId}',
          assignmentId: null,
          rootSessionId: widget.assignmentId,
          isRemote: true,
          title: (mirror?.title.trim().isNotEmpty ?? false)
              ? mirror!.title.trim()
              : (workpad.hasMeaningfulObjective ? workpad.objective : '电脑端会话'),
          summary: (latestReport?.summary.trim().isNotEmpty ?? false)
              ? latestReport!.summary.trim()
              : workpad.objective,
          activity: mirror?.activity == 'working' ? 'working' : 'idle',
          workpad: workpad,
          proof: proof,
          reviewState: reviewState,
          mutedOnBoard: latestReport?.mutedOnBoard == 1,
          linkedTaskId: latestReport?.linkedTaskId,
          childSessionCount: 0,
          childPendingAskCount: 0,
          hasPendingAsk: false,
          updatedAt: updatedAt,
          progressLabel: reviewState == MissionReviewState.pendingReview
              ? '新交付'
              : workerReportStateLabel(
                  latestReport?.state,
                  dispatchFailureCode: null,
                ),
          hostId: mirror?.hostId,
          latestReportState: latestReport?.state,
          latestReportSeq: latestReport?.seq ?? 0,
          nextText: latestReport?.nextText,
          blockerText: latestReport?.blocker,
          planItems: latestReport == null
              ? const <ReportPlanItem>[]
              : HostSessionMirrorStore.decodePlanJson(latestReport.planJson),
        );
      }
    }

    final latest = mission?.isRemote == true
        ? (await _readRemoteReview(mission!, row)).report
        : null;
    final List<WorkerStep> steps = await _stepsFor(row, mission);
    if (!mounted) return;
    setState(() {
      _row = row;
      _mission = mission;
      _steps = steps;
      _shownReportCall = latest?.seq == mission?.latestReportSeq ? latest?.callId : null;
      _loading = false;
    });
    if (mission != null && _markedReadMissionId != mission.id) {
      _markedReadMissionId = mission.id;
      unawaited(MissionBoardAggregator.markMissionViewed(mission, aggregator: _effectiveAggregator));
    }
  }

  Future<RootMissionItem> _missionFromRow(
    WorkerAssignmentRow row, {
    RootMissionItem? fallback,
    HostSessionReportRow? report,
  }) async {
    final WorkpadSnapshot workpad = WorkpadSnapshot.fromJsonStringOrEmpty(
      row.workpadJson,
    );
    final List<ProofItem> proof = ProofItem.decodeListJson(row.proofJson);
    final MissionReviewState reviewState =
        MissionReviewState.tryParse(row.reviewState) ?? MissionReviewState.none;
    final DateTime updatedAt =
        workerRowSortAt(row) ?? fallback?.updatedAt ?? DateTime.now();
    final rowReportAt = parseWorkerIso(row.latestReportAt);
    final rowSession = row.sessionId.trim();
    final snapshotRoot = fallback?.canonicalTargetSessionId ?? fallback?.rootSessionId;
    final store = _store;
    final mirrors = store == null ? null : HostSessionMirrorStore(db: store.db);
    // 保留看板已经解析的规范根，但不能把另一宿主或旧报告的凭证带进来。
    final sameBinding = fallback != null &&
        row.kind == 'remote' &&
        fallback.isRemote &&
        fallback.assignmentId == row.id &&
        snapshotRoot != null &&
        (row.hostId == null || fallback.hostId == row.hostId) &&
        (snapshotRoot == rowSession ||
            (fallback.isHandoffRerouted && mirrors != null &&
                row.hostId?.trim().isNotEmpty == true &&
                await mirrors.resolveCanonicalLatestRoot(rowSession) == snapshotRoot &&
                (await mirrors.mirrorOf(snapshotRoot))?.hostId == row.hostId));
    final latest = sameBinding && fallback.latestReportSeq > 0
        ? await mirrors?.latestReportForSession(snapshotRoot)
        : null;
    final sameRemoteReport = sameBinding &&
        (rowReportAt == null || !rowReportAt.isAfter(fallback.updatedAt)) &&
        (latest == null ||
            (latest.seq == fallback.latestReportSeq &&
                latest.personaKey == row.personaKey &&
                (latest.assignmentId == null || latest.assignmentId == row.id)));
    final snapshot = sameRemoteReport ? fallback : null;
    final proofSnapshot = snapshot != null &&
        (proof.isEmpty || ProofItem.encodeListJson(proof) == ProofItem.encodeListJson(snapshot.proof))
        ? snapshot
        : null;
    final plan = report != null
        ? HostSessionMirrorStore.decodePlanJson(report.planJson)
        : snapshot?.planItems ?? const <ReportPlanItem>[];
    return RootMissionItem(
      id: 'assignment:${row.id}',
      assignmentId: row.id,
      rootSessionId: sameBinding ? snapshotRoot : (rowSession.isEmpty ? null : rowSession),
      isRemote: row.kind != 'local',
      title: row.title,
      summary: workerRowSummary(row),
      activity: row.activity,
      workpad: workpad.isNotEmpty
          ? workpad
          : (fallback?.workpad ?? WorkpadSnapshot.empty),
      proof: proof.isNotEmpty
          ? proof
          : (proofSnapshot?.proof ?? (row.kind == 'local' ? fallback?.proof : null) ?? const <ProofItem>[]),
      reviewState: reviewState,
      mutedOnBoard: row.mutedOnBoard != 0,
      linkedTaskId: row.linkedTaskId,
      childSessionCount: fallback?.childSessionCount ?? 0,
      childPendingAskCount: fallback?.childPendingAskCount ?? 0,
      hasPendingAsk: fallback?.hasPendingAsk ?? false,
      updatedAt: updatedAt,
      progressLabel: reviewState == MissionReviewState.pendingReview
          ? '新交付'
          : workerReportStateLabel(
              row.latestReportState,
              dispatchFailureCode: row.dispatchFailureCode,
            ),
      hostId: row.hostId ?? (sameBinding ? fallback.hostId : null),
      stopState: row.stopState,
      latestReportState: row.latestReportState,
      dispatchFailureCode: row.dispatchFailureCode,
      reopenCount: row.reopenCount,
      nextText: report?.nextText ?? snapshot?.nextText,
      blockerText: report?.blocker ?? snapshot?.blockerText,
      planItems: plan,
      planDoneCount: plan.where((item) => item.isDone).length,
      planTotalCount: plan.length,
      latestReportSeq: snapshot?.latestReportSeq ?? 0,
      canonicalTargetSessionId: snapshot?.canonicalTargetSessionId,
      canonicalTargetTitle: snapshot?.canonicalTargetTitle,
      isHandoffRerouted: snapshot?.isHandoffRerouted ?? false,
      presentedDeliverables: proofSnapshot?.presentedDeliverables ?? const [],
      engineeringProofs: proofSnapshot?.engineeringProofs ?? const [],
      isRead: snapshot?.isRead ?? false,
    );
  }

  /// 步骤只来自执行事件，按来源分流；拿不到就返回空列表。
  Future<List<WorkerStep>> _stepsFor(
    WorkerAssignmentRow? row,
    RootMissionItem? mission,
  ) async {
    if (row != null && row.kind == 'local') {
      final List<WorkerStep> memory =
          PhoneWorkerRuntime.current?.stepsOf(row.id) ?? const <WorkerStep>[];
      if (memory.isNotEmpty) return memory;
      final WorkerAssignmentStore? store = _store;
      if (store == null) return const <WorkerStep>[];
      final List<WorkerStepDataRow> stored = await store.stepsOf(row.id);
      return <WorkerStep>[
        for (final WorkerStepDataRow r in stored)
          WorkerStep(
            group: r.group,
            title: r.title,
            at: r.at,
            detail: r.detail,
            ok: r.ok,
          ),
      ];
    }
    final String sessionId =
        (row?.sessionId.trim().isNotEmpty == true
            ? row!.sessionId.trim()
            : mission?.rootSessionId?.trim()) ??
        '';
    if (sessionId.isEmpty) return const <WorkerStep>[];
    final RemoteSessionPort? port = widget.transport == null
        ? AppRuntimeContainer.instance.remoteSessionPort
        : null;
    if (port != null) {
      try {
        return await loadRemoteWorkerStepsFromPort(
          port: port,
          sessionId: sessionId,
        );
      } on Object {
        return const <WorkerStep>[];
      }
    }
    DshSessionTransport? transport = widget.transport;
    if (transport == null) {
      final DshClient? client =
          AppRuntimeContainer.instance.remoteSessionPort?.client;
      if (client == null) return const <WorkerStep>[];
      transport = DshClientTransport(client);
    }
    try {
      return await loadRemoteWorkerSteps(
        transport: transport,
        sessionId: sessionId,
      );
    } on Object {
      return const <WorkerStep>[];
    }
  }

  void _openPartner(RootMissionItem mission) {
    final PartnerContextAnchor anchor = mission.toContextAnchor();
    final void Function(PartnerContextAnchor)? override =
        widget.onOpenPartnerWithContext;
    if (override != null) {
      override(anchor);
      return;
    }
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _openRemoteWorkbench(String sessionId) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RemoteWorkbenchPage(initialSessionId: sessionId, onMissionUserAction: buildRemoteWorkbenchMissionAckHandler())));
  }

  // 报告、规范会话和主机必须来自同一份本地只读快照。
  Future<({bool bound, HostSessionReportRow? report})> _readRemoteReview(
    RootMissionItem mission, WorkerAssignmentRow? openedRow,
  ) async {
    final store = _store;
    final root = mission.canonicalTargetSessionId ?? mission.rootSessionId;
    if (store == null) return (bound: true, report: null);
    return store.db.transaction(() async {
      const unavailable = (bound: false, report: null);
      if (root == null || root.isEmpty) return unavailable;
      final id = mission.assignmentId;
      final row = id == null ? null : await store.findById(id);
      if (id != null && (row == null || openedRow == null ||
          (row.personaKey, row.workspaceId, row.sessionId, row.kind, row.hostId) !=
          (openedRow.personaKey, openedRow.workspaceId, openedRow.sessionId, openedRow.kind, openedRow.hostId))) {
        return unavailable;
      }
      final mirrors = HostSessionMirrorStore(db: store.db);
      if (await mirrors.resolveCanonicalLatestRoot(row?.sessionId ?? root) != root) return unavailable;
      final mirrorHost = (await mirrors.mirrorOf(root))?.hostId;
      final knownHost = row?.hostId ?? mirrorHost;
      if (knownHost != mission.hostId ||
          (mirrorHost?.isNotEmpty == true && mirrorHost != knownHost)) {
        return unavailable;
      }
      final report = await mirrors.latestReportForSession(root);
      if (report != null && (knownHost?.trim().isNotEmpty != true ||
          (report.assignmentId != null && report.assignmentId != id) ||
          (row != null && report.personaKey != row.personaKey))) {
        return unavailable;
      }
      if (report == null && row?.latestReportAt != openedRow?.latestReportAt) return unavailable;
      return (bound: true, report: report);
    });
  }

  Future<bool> _confirmShownReview(RootMissionItem mission, {bool showLatest = false}) async {
    if (!mission.isRemote || _store == null) return true;
    final store = _store;
    final layer = AppRuntimeContainer.instance.partnerDataLayer;
    final live = await _readRemoteReview(mission, _row);
    if (!mounted || !identical(mission, _mission)) return false;
    final liveHost = AppRuntimeContainer.instance.remoteSessionPort?.activeHostId;
    if (!live.bound || (live.report == null && _shownReportCall != null) ||
        !identical(layer, AppRuntimeContainer.instance.partnerDataLayer) ||
        (widget.store == null && !identical(layer?.partnerDatabase, store?.db)) ||
        (liveHost?.isNotEmpty == true && liveHost != mission.hostId)) {
      if (_reviewRefreshNeeded) setState(() => _reviewRefreshNeeded = false);
      AppToast.show(context, message: '交付来源已变化，请返回掌控后重新打开。', type: ToastType.warning);
      return false;
    }
    final report = live.report;
    if (report == null) return true;
    if (report.seq == mission.latestReportSeq && report.callId == _shownReportCall) return true;
    if (showLatest) {
      setState(() {
        _selectedReport = report;
        _shownReportCall = report.callId;
        _reviewRefreshNeeded = false;
        _mission = _copyWithReview(mission, HostSessionMirrorStore.decodeReviewState(report.reviewState), report: report);
      });
    } else if (!_reviewRefreshNeeded) {
      setState(() => _reviewRefreshNeeded = true);
    }
    return false; // 一次旧版操作不得自动预览或验收新版。
  }

  Future<void> _openVerifiedProof(
    RootMissionItem mission, ProofItem proof, List<ProofItem> siblings,
  ) async {
    if (!await _confirmShownReview(mission) || !mounted) return;
    openMissionProofPreview(context, mission, proof, siblings: siblings, override: widget.onOpenFilePreview);
  }

  Future<void> _approve(RootMissionItem mission) async {
    if (_actionBusy) return;
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) return;
    setState(() => _actionBusy = true);
    try {
      if (!await _confirmShownReview(mission) || !mounted) return;
      final MissionActionResult res = await agg.approveMission(mission);
      if (!mounted) return;
      if (res.ok) {
        setState(() {
          _mission = _copyWithReview(mission, MissionReviewState.approved);
        });
        await _refreshRowFromStore();
        if (!mounted) return;
        AppToast.show(
          context,
          message: res.linkedTaskUpdated ? '已验收，并勾选关联待办' : '已验收',
          type: ToastType.success,
        );
      } else {
        AppToast.show(
          context,
          message: res.message ?? '没能完成验收，请稍后再试',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _submitRework(RootMissionItem mission) async {
    if (_actionBusy) return;
    final String feedback = _reworkController.text.trim();
    if (feedback.isEmpty) {
      AppToast.show(context, message: '请先填写需要修改的意见', type: ToastType.warning);
      return;
    }
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) {
      setState(() => _flow.submitFailed = true);
      return;
    }
    setState(() => _actionBusy = true);
    try {
      if ((mission.isPendingReview && !await _confirmShownReview(mission)) ||
          !mounted) {
        return;
      }
      MissionActionResult res;
      try {
        res = await agg.reworkMission(mission, feedback);
      } on Object {
        if (!mounted) return;
        setState(() => _flow.submitFailed = true);
        AppToast.show(
          context,
          message: '修改意见发送失败，草稿还在，可以重试',
          type: ToastType.warning,
        );
        return;
      }
      if (!mounted) return;
      if (res.ok) {
        widget.historyMemory?.clearDraft(_flowDraftKey);
        _flow.draftSuppress = true;
        _reworkController.clear();
        _flow.draftSuppress = false;
        setState(() {
          _flow.submitFailed = false;
          _reworkOpen = false;
          _mission = _copyWithReview(
            mission,
            MissionReviewState.reworkRequested,
          );
        });
        await _refreshRowFromStore();
        if (!mounted) return;
        AppToast.show(context, message: '已退回继续修改', type: ToastType.success);
      } else {
        setState(() => _flow.submitFailed = true);
        AppToast.show(
          context,
          message: res.message ?? '修改意见发送失败，草稿还在，可以重试',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _stop(RootMissionItem mission) async {
    if (_actionBusy) return;
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) return;
    setState(() => _actionBusy = true);
    try {
      final MissionActionResult res = await agg.stopMission(mission);
      if (!mounted) return;
      if (res.ok) {
        await _refreshRowFromStore();
        if (!mounted) return;
        AppToast.show(context, message: '已停止该任务', type: ToastType.info);
      } else {
        AppToast.show(
          context,
          message: res.message ?? '停止操作未成功',
          type: ToastType.warning,
        );
      }
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _refreshRowFromStore() async {
    final String? id = _row?.id ?? _mission?.assignmentId;
    if (id == null || _store == null) return;
    final WorkerAssignmentRow? updated = await _store!.findById(id);
    if (!mounted || updated == null) return;
    final before = _mission;
    final refreshed = await _missionFromRow(updated, fallback: before);
    if (!mounted || !identical(_mission, before)) return;
    setState(() {
      _row = updated;
      final selected = _selectedReport;
      _mission = selected != null && refreshed.latestReportSeq == selected.seq
          ? _copyWithReview(refreshed, refreshed.reviewState, report: selected)
          : refreshed;
    });
  }

  static RootMissionItem _copyWithReview(
    RootMissionItem item,
    MissionReviewState nextReview, {
    HostSessionReportRow? report,
  }) {
    final freshProof = report == null ? null : HostSessionMirrorStore.decodeProofJson(report.proofJson);
    return RootMissionItem(
      id: item.id,
      assignmentId: item.assignmentId,
      rootSessionId: item.rootSessionId,
      isRemote: item.isRemote,
      title: item.title,
      summary: report?.summary ?? item.summary,
      activity: nextReview == MissionReviewState.reworkRequested
          ? 'working'
          : item.activity,
      workpad: item.workpad,
      proof: freshProof ?? item.proof,
      reviewState: nextReview,
      mutedOnBoard: item.mutedOnBoard,
      linkedTaskId: item.linkedTaskId,
      childSessionCount: item.childSessionCount,
      childPendingAskCount: item.childPendingAskCount,
      hasPendingAsk: item.hasPendingAsk,
      updatedAt: parseWorkerIso(report?.reportedAt) ?? item.updatedAt,
      lastActivityAt: item.lastActivityAt,
      progressLabel: switch (nextReview) {
        MissionReviewState.approved => '已完成',
        MissionReviewState.reworkRequested => '修改中',
        MissionReviewState.pendingReview => '新交付',
        MissionReviewState.none => item.progressLabel,
      },
      hostId: item.hostId,
      stopState: item.stopState,
      latestReportState: report?.state ?? item.latestReportState,
      dispatchFailureCode: item.dispatchFailureCode,
      reopenCount: item.reopenCount,
      nextText: item.nextText,
      blockerText: item.blockerText,
      planItems: item.planItems,
      planDoneCount: item.planDoneCount,
      planTotalCount: item.planTotalCount,
      latestReportSeq: report?.seq ?? item.latestReportSeq,
      canonicalTargetSessionId: item.canonicalTargetSessionId,
      canonicalTargetTitle: item.canonicalTargetTitle,
      isHandoffRerouted: item.isHandoffRerouted,
      presentedDeliverables: freshProof == null ? item.presentedDeliverables : const [],
      engineeringProofs: freshProof == null ? item.engineeringProofs : const [],
      isRead: item.isRead,
    );
  }

  static AppInfoPillTone _statePillTone(String? reportState) =>
      switch (reportState) {
        'completed' => AppInfoPillTone.primary,
        'failed' || 'blocked' => AppInfoPillTone.error,
        'waiting-human' => AppInfoPillTone.warning,
        'progress' => AppInfoPillTone.primary,
        _ => AppInfoPillTone.secondary,
      };

  String _buildCopyText() {
    final active = _mission;
    if (active == null) return '';
    final String summary = active.summary;
    final StringBuffer buf = StringBuffer()..writeln(active.title.trim());
    if (summary.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln(summary.trim());
    }
    if (active.workpad.hasMeaningfulObjective) {
      buf
        ..writeln()
        ..writeln('总目标：${active.workpad.objective.trim()}');
    }
    for (final (label, values) in [('约束', active.workpad.constraints), ('关键决定', active.workpad.decisions)]) {
      if (values.isEmpty) continue;
      buf.writeln('$label：');
      for (final value in values) {
        if (value.trim().isNotEmpty) buf.writeln('- ${value.trim()}');
      }
    }
    if (active.proof.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('交付成果：');
      for (final ProofItem item in active.proof) {
        final String value = item.value.trim();
        buf.writeln(
          value.isEmpty ? '- ${item.label}' : '- ${item.label}：$value',
        );
      }
    }
    if (_steps.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('执行记录：');
      for (final WorkerStep step in _steps) {
        final String detail = step.detail?.trim() ?? '';
        buf.writeln(
          detail.isEmpty ? '- ${step.title}' : '- ${step.title}：$detail',
        );
      }
    }
    return buf.toString().trim();
  }

  Future<void> _copyBody() async {
    final String payload = _buildCopyText();
    if (payload.isEmpty) {
      AppToast.show(
        context,
        message: '暂无可复制的正文内容',
        type: ToastType.warning,
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: payload));
    if (!mounted) return;
    AppToast.show(context, message: '已复制正文', type: ToastType.success);
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Scaffold(
      key: AutomationKeys.partnerWorklineDetail,
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '工作记录',
            leading: AppTopBarButton.back(context),
            liftMenuSurface: true,
            menuItems: _mission != null || _row != null || _flow.hasContent
                ? <AppOverflowMenuItem>[
                    AppOverflowMenuItem(
                      icon: AppIcons.refresh,
                      label: '刷新',
                      onTap: () => unawaited(_refreshFlow()),
                    ),
                    AppOverflowMenuItem(
                      icon: AppIcons.copy,
                      label: '复制正文',
                      onTap: () => unawaited(_copyBody()),
                    ),
                  ]
                : <AppOverflowMenuItem>[
                    AppOverflowMenuItem(
                      icon: AppIcons.refresh,
                      label: '刷新',
                      onTap: () => unawaited(_refreshFlow()),
                    ),
                  ],
          ),
          Expanded(
            child: Column(
              children: <Widget>[
                if (_showFlowStaleBanner)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.sm,
                      AppSpacing.pageMargin,
                      0,
                    ),
                    child: WorkerStaleNotice(
                      message: '刷新没有成功，仍显示上次读到的内容。',
                      onRetry: () => unawaited(_refreshFlow()),
                    ),
                  ),
                Expanded(child: _buildBody(context, tokens)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, PartnerTokenColors tokens) {
    if (_loading) {
      return Center(
        child: Text(
          '正在读这条工作记录',
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: tokens.textSecondary,
          ),
        ),
      );
    }
    final WorkerAssignmentRow? row = _row;
    final RootMissionItem? mission = _mission;
    if (row == null && mission == null) {
      return _missingWorkBody(context, tokens);
    }

    final RootMissionItem activeMission = mission!;
    final String stateLabel = row != null
        ? workerReportStateLabel(
            row.latestReportState,
            dispatchFailureCode: row.dispatchFailureCode,
          )
        : activeMission.progressLabel;
    final String? failureLabel = row != null
        ? workerDispatchFailureLabel(row.dispatchFailureCode)
        : null;
    final DateTime? at = _selectedReport == null && row != null
        ? parseWorkerIso(row.latestReportAt)
        : activeMission.updatedAt.toLocal();
    final String time = at == null ? '时间未知' : formatWorkerClock(at);
    final String summary = activeMission.summary;
    final WorkpadSnapshot workpad = activeMission.workpad;
    final bool canOpenRemote =
        activeMission.isRemote &&
        activeMission.rootSessionId != null &&
        activeMission.rootSessionId!.isNotEmpty;

    final currentStep = _currentStepOf(activeMission);
    final isRunning = activeMission.isRunning;
    final files = activeMission.effectivePresentedDeliverables;
    final status = activeMission.isApproved
        ? '已验收'
        : activeMission.isPendingReview
        ? '待验收'
        : activeMission.isStoppedUnreported
        ? '已停下'
        : activeMission.isReworkRequested
        ? '续跑中'
        : stateLabel;

    return ListView(
      key: const ValueKey<String>('worker_detail_body'),
      controller: _flow.scroll,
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
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            AppInfoPill(
              label: status,
              tone: _statePillTone(
                row?.latestReportState ?? activeMission.latestReportState,
              ),
            ),
            AppInfoPill(
              label: activeMission.isRemote ? '电脑端' : '手机本机',
              icon: activeMission.isRemote
                  ? AppIcons.monitor
                  : AppIcons.smartphone,
              tone: AppInfoPillTone.secondary,
            ),
            Text(
              time,
              style: PartnerTypography.monoNum(
                tokens.textTertiary,
                size: PartnerTypography.caption,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          activeMission.title,
          style: PartnerTypography.cardTitle(
            tokens,
            size: PartnerTypography.h2,
          ),
        ),
        if (currentStep != null) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          _buildCurrentStep(context, tokens, activeMission, currentStep, canOpenRemote),
        ],
        if (failureLabel != null) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            failureLabel,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        ],
        if (summary.trim().isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            summary,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
        if (isRunning && hasPlanOrBlocker(activeMission)) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          WorkerDetailPlanBlockerCard(mission: activeMission),
        ],
        if (_reviewRefreshNeeded) ...[
          const SizedBox(height: AppSpacing.md),
          Text('交付已更新。旧成品、验收和修改意见已暂停。${_reworkOpen ? '草稿仍保留。' : ''}'),
          Align(alignment: AlignmentDirectional.centerStart, child: AppButton(
            label: '查看最新交付', variant: AppButtonVariant.secondary,
            onPressed: () => unawaited(_confirmShownReview(activeMission, showLatest: true)),
          )),
        ],
        if (files.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          _buildProofCard(context, tokens, activeMission, files),
        ],
        const SizedBox(height: AppSpacing.md),
        _buildActionCard(context, tokens, activeMission),
        if (workpad.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.lg),
          _buildWorkpadCard(tokens, workpad),
        ],
        if (row != null) ...<Widget>[
          const SizedBox(height: AppSpacing.lg),
          Text(
            '${PartnerCopy.pronoun}自己的话',
            style: PartnerTypography.sectionTitleOf(
              tokens,
              size: PartnerTypography.bodyMedium,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          AppCard(
            inset: AppCardInset.compact,
            child: partnerRichMarkdownText(
              context,
              _plainSummaryOf(row),
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textPrimary,
                height: AppSpacing.textLineHeightRelaxed,
              ),
            ),
          ),
        ],

        if (!isRunning && hasPlanOrBlocker(activeMission)) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          WorkerDetailPlanBlockerCard(mission: activeMission),
        ],

        const SizedBox(height: AppSpacing.lg),
        Row(
          children: <Widget>[
            Text('执行过程', style: PartnerTypography.sectionTitleOf(tokens)),
            if (_steps.isNotEmpty) ...<Widget>[
              const SizedBox(width: AppSpacing.sm),
              AppInfoPill(
                label: '${_steps.length}',
                tone: AppInfoPillTone.secondary,
              ),
            ],
            const Spacer(),
            if (canOpenRemote && currentStep == null)
              AppButton(
                variant: AppButtonVariant.secondary,
                size: AppButtonSize.small,
                icon: AppIcons.externalLink,
                label: '打开完整电脑会话',
                onPressed: () => unawaited(
                  _openRemoteWorkbench(activeMission.rootSessionId!),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        if (_steps.isEmpty)
          Padding(
            key: AutomationKeys.partnerWorklineDetailSteps,
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(
              '没有留下执行步骤',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            ),
          )
        else
          ..._buildStepGroups(tokens),
        if (activeMission.effectiveEngineeringProofs.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          AppCard(
            inset: AppCardInset.none,
            child: Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
                key: const ValueKey<String>('worker_detail_engineering_details'),
                tilePadding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
                childrenPadding: const EdgeInsets.fromLTRB(AppSpacing.md, AppSpacing.none, AppSpacing.md, AppSpacing.md),
                title: Text('工程明细（${activeMission.effectiveEngineeringProofs.length}）', style: PartnerTypography.sectionTitleOf(tokens, size: PartnerTypography.bodyMedium)),
                children: <Widget>[
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Wrap(
                      spacing: AppSpacing.s1_5,
                      runSpacing: AppSpacing.s1_5,
                      children: <Widget>[
                        for (final ProofItem item in activeMission.effectiveEngineeringProofs)
                          ProofBadgeChip(proof: item, onOpenFilePreview: (p) => _openVerifiedProof(activeMission, p, activeMission.effectiveEngineeringProofs)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.xl),
      ],
    );
  }

  static ReportPlanItem? _currentStepOf(RootMissionItem mission) {
    if (!mission.isRunning) return null;
    ReportPlanItem? current;
    for (final item in mission.planItems) {
      if (item.status != 'active') continue;
      // Multiple active entries are not one current step.
      if (current != null || item.text.trim().isEmpty) return null;
      current = item;
    }
    return current;
  }

  Widget _buildCurrentStep(
    BuildContext context,
    PartnerTokenColors tokens,
    RootMissionItem mission,
    ReportPlanItem step,
    bool canOpenRemote,
  ) => DecoratedBox(
    key: const ValueKey<String>('worker_detail_current_step'),
    decoration: BoxDecoration(
      border: BorderDirectional(start: BorderSide(color: tokens.primaryText)),
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.md, AppSpacing.xs, 0, AppSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('当前步骤', style: PartnerTypography.sectionTitleOf(tokens)),
          const SizedBox(height: AppSpacing.half),
          Text(step.text.trim(), style: context.textTheme.titleMedium),
          if (canOpenRemote)
            AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              icon: AppIcons.externalLink,
              label: '打开完整电脑会话',
              onPressed: () => unawaited(_openRemoteWorkbench(mission.rootSessionId!)),
            ),
        ],
      ),
    ),
  );

  Widget _buildProofCard(BuildContext context, PartnerTokenColors tokens, RootMissionItem mission, List<ProofItem> proof) {
    final infoColor = SemanticColors.infoOf(context);
    void open(ProofItem file) => unawaited(_openVerifiedProof(mission, file, proof));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          Text('交付成品', style: PartnerTypography.sectionTitleOf(tokens)),
          const SizedBox(width: AppSpacing.sm),
          Text('${proof.length}', style: context.textTheme.bodySmall),
        ]),
        const SizedBox(height: AppSpacing.sm),
        for (final (index, item) in proof.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: item.kind == ProofKind.file || item.kind == ProofKind.screenshot
                ? AppCard(
                    inset: AppCardInset.none,
                    child: AppTapTarget(
                      key: ValueKey<String>('worker_detail_deliverable_$index'),
                      borderRadius: BorderRadius.circular(context.shape.radiusMd),
                      onTap: _reviewRefreshNeeded ? null : () => open(item),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.md, vertical: AppSpacing.sm,
                        ),
                        child: Row(children: [
                          Icon(proofKindIcon(item.kind), color: infoColor, size: AppIconSize.md),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(item.label.trim().isEmpty ? item.value : item.label,
                                    style: context.textTheme.titleSmall),
                                Text(_reviewRefreshNeeded ? '旧版 · 暂停预览' : proofKindLabel(item.kind), style: context.textTheme.bodySmall),
                              ],
                            ),
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          if (!_reviewRefreshNeeded) const Icon(AppIcons.chevronRight, size: AppIconSize.sm),
                        ]),
                      ),
                    ),
                  )
                : Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: ProofBadgeChip(proof: item, onOpenFilePreview: open),
                  ),
          ),
      ],
    );
  }

  Widget _buildActionCard(
    BuildContext context,
    PartnerTokenColors tokens,
    RootMissionItem mission,
  ) {
    final bool canReview =
        mission.isPendingReview || mission.isStoppedUnreported;
    final bool canStop = mission.isRunning;
    final bool canFastTrack =
        canReview || mission.isFailed || canStop;

    return AppCard(
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (canFastTrack && _reworkOpen) ...<Widget>[
            AppInput(
              controller: _reworkController,
              enabled: !_actionBusy,
              hint: '写下修改意见或下一步指令',
              minLines: 1,
              maxLines: 3,
              isDense: true,
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
          ..._submitFailureWidgets(context),
          Wrap(
            spacing: CockpitCardTokens.actionGap,
            runSpacing: AppSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (canFastTrack && !_reworkOpen)
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  icon: AppIcons.edit,
                  label: '发指令',
                  onPressed: _actionBusy ? null : () => setState(() => _reworkOpen = true),
                ),
              if (canFastTrack && _reworkOpen) ...[
                AppButton(
                  variant: canStop ? AppButtonVariant.secondary : AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  icon: AppIcons.send,
                  label: '发送指令',
                  loading: _actionBusy,
                  onPressed: _actionBusy || (mission.isPendingReview && _reviewRefreshNeeded) ? null : () => unawaited(_submitRework(mission)),
                ),
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  label: '收起指令',
                  onPressed: _actionBusy ? null : () => setState(() => _reworkOpen = false),
                ),
              ],
              if (canReview)
                AppButton(
                  variant: _reworkOpen ? AppButtonVariant.secondary : AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  icon: AppIcons.check,
                  label: mission.isStoppedUnreported ? '确认完成' : '验收完成',
                  loading: _actionBusy,
                  onPressed: _actionBusy || _reviewRefreshNeeded ? null : () => unawaited(_approve(mission)),
                ),
              if (canStop)
                AppButton(
                  variant: AppButtonVariant.ghost,
                  size: AppButtonSize.small,
                  icon: AppIcons.uncheckedSquare,
                  label: '停止',
                  loading: _actionBusy,
                  onPressed: _actionBusy ? null : () => unawaited(_stop(mission)),
                ),
              AppButton(
                variant: AppButtonVariant.ghost,
                size: AppButtonSize.small,
                icon: AppIcons.aiSpark,
                label: '问伙伴',
                onPressed: () => _openPartner(mission),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 「她自己的话」正文：她真讲过就显示她的话，没有就用回退句（08 §8.5.2 白话正文）。
  String _plainSummaryOf(WorkerAssignmentRow row) {
    final String text = (row.plainSummary ?? '').trim();
    return text.isEmpty ? kPlainSummaryFallback : text;
  }

  List<Widget> _buildStepGroups(PartnerTokenColors tokens) {
    final List<Widget> out = <Widget>[];
    String? currentGroup;
    for (int i = 0; i < _steps.length; i++) {
      final WorkerStep step = _steps[i];
      if (step.group != currentGroup) {
        currentGroup = step.group;
        out.add(
          Padding(
            padding: const EdgeInsets.only(
              top: AppSpacing.md,
              bottom: AppSpacing.sm,
            ),
            child: Text(
              step.group,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                fontWeight: FontWeight.w500,
                color: tokens.textTertiary,
              ),
            ),
          ),
        );
      }
      final bool isLastInGroup =
          i == _steps.length - 1 || _steps[i + 1].group != step.group;
      out.add(WorkerStepRow(step: step, isLast: isLastInGroup));
    }
    return out;
  }
}


/// 派活链路态失败码 → 用户可见的一句话。
String? workerDispatchFailureLabel(String? code) =>
    PartnerWorklineStatus.dispatchFailureReasonLabel(code);

/// 报告 state → 用户可见的完成状态。
///
/// 没有报告时的措辞分两种（契约 08 §8.5.2）：这一行**有失败码**说明它中途断了，
/// 显示「没留下汇报」，与失败码那句人话原因并读才不打架；既没有报告、也没有
/// 失败码的行才显示「未知」，如实表达「不知道」，不假成功也不假中断。
String workerReportStateLabel(String? state, {String? dispatchFailureCode}) {
  switch (state) {
    case 'progress':
      return '进行中';
    case 'completed':
      return '已完成';
    case 'blocked':
      return '卡在条件上';
    case 'waiting-human':
      return '等你回答';
    case 'failed':
      return '失败';
  }
  final bool hasReportState = state != null && state.trim().isNotEmpty;
  if (!hasReportState &&
      dispatchFailureCode != null &&
      dispatchFailureCode.trim().isNotEmpty) {
    return kNoReportLabel;
  }
  return '未知';
}

/// 有失败码但没留下报告时的完成状态词（契约 08 §8.5.2）。
const String kNoReportLabel = '没留下汇报';

/// 「她自己的话」没有正文时的回退句（原文保留，不改措辞）。
const String kPlainSummaryFallback = '这部分要等伙伴看完报告后自己讲，现在还没有。';

