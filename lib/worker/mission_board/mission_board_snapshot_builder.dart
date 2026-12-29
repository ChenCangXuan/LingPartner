/// 掌控看板快照聚合器：归并托管派活与桌面自开根会话、执行上板筛选与分桶排序。
library;

import '../../data/db/databases.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../deliverable_ingest_helper.dart'
    show partitionDeliverablesAndEngineering;
import '../models/workpad_proof_models.dart';
import '../report_tool.dart' show ReportPlanItem, ReportState;
import '../stopped_unreported_tracker.dart';
import 'mission_ack_sync.dart';
import 'mission_board_lineage.dart';
import 'mission_board_metrics.dart';
import 'mission_board_models.dart';

/// 看板快照构建协作者（无 IO、无全局依赖，供生产与单测共用）。
class MissionBoardSnapshotBuilder {
  const MissionBoardSnapshotBuilder({
    required this.clock,
    this.ackCoordinator,
    this.stoppedUnreportedLookup,
  });

  final DateTime Function() clock;
  final MissionControlSyncCoordinator? ackCoordinator;
  final StoppedUnreportedRecord? Function(String sessionId)?
      stoppedUnreportedLookup;

  MissionControlSyncCoordinator get _acks =>
      ackCoordinator ?? MissionControlSyncCoordinator.shared;

  /// 纯函数聚合入口：将派活行、宿主镜像、报告与阻塞提问聚合成 [MissionBoardSnapshot]。
  ///
  /// [sessionRunningProbe] 是宿主实时活跃态的只读查询口（`runningOf` 原值：
  /// `true` / `false` / 没观测到的 `null`）。落定活动态时用它做权威对账：
  /// 宿主明确说会话已经不在跑，本地镜像与派活行的「在跑」就不再作数。
  /// 不传则行为与对账前完全一致（六个间接调用方零改动）。
  MissionBoardSnapshot aggregate({
    required List<WorkerAssignmentRow> assignments,
    required List<HostSessionMirrorRow> mirrors,
    required List<HostSessionReportRow> reports,
    required List<HostAskEntry> pendingAsks,
    Map<String, List<WorkerAskRow>> openWorkerAsksByAssignment =
        const <String, List<WorkerAskRow>>{},
    Map<String, SessionRuntimeMetric> sessionMetrics =
        const <String, SessionRuntimeMetric>{},
    bool? Function(String sessionId)? sessionRunningProbe,
    DateTime? now,
  }) {
    final DateTime referenceNow = now ?? clock();

    // 1. 过滤并去重所有阻塞型 HostAsk（即使所属会话已 mutedOnBoard，仍必须透出到 needsYouAsks）。
    final List<HostAskEntry> needsYouAsks = dedupPendingAsks(pendingAsks);

    // 2. 构建镜像索引与血缘父链，按 rootSessionId 折叠子会话与子代理。
    final MissionSessionLineage lineage = MissionSessionLineage.build(
      assignments: assignments,
      mirrors: mirrors,
      reports: reports,
      needsYouAsks: needsYouAsks,
    );

    // 3. 聚合已建账派活项（本机与电脑端；换壳链统一归拢至 canonicalLatestRoot 单卡）。
    final List<RootMissionItem> collected = <RootMissionItem>[];
    final Set<String> claimedRootSessions = <String>{};

    for (final WorkerAssignmentRow row in assignments) {
      collected.add(
        _buildAssignmentItem(
          row: row,
          lineage: lineage,
          claimedRootSessions: claimedRootSessions,
          openWorkerAsksByAssignment: openWorkerAsksByAssignment,
          sessionRunningProbe: sessionRunningProbe,
          referenceNow: referenceNow,
        ),
      );
    }

    // 4. 聚合桌面自开根会话（无 worker_assignments 行，跳过子会话与已退役旧壳，按自动上板三条件筛选）。
    final Set<String> candidateRoots = _collectUnmanagedCandidateRoots(
      lineage: lineage,
      claimedRootSessions: claimedRootSessions,
    );
    for (final String rootId in candidateRoots) {
      final RootMissionItem? item = _buildUnmanagedItem(
        rootId: rootId,
        lineage: lineage,
        sessionMetrics: sessionMetrics,
        sessionRunningProbe: sessionRunningProbe,
        referenceNow: referenceNow,
      );
      if (item != null) {
        collected.add(item);
      }
    }

    // 5. 分桶并按最近更新时间倒序排序。
    return _bucketAndSort(needsYouAsks: needsYouAsks, collected: collected);
  }

  RootMissionItem _buildAssignmentItem({
    required WorkerAssignmentRow row,
    required MissionSessionLineage lineage,
    required Set<String> claimedRootSessions,
    required Map<String, List<WorkerAskRow>> openWorkerAsksByAssignment,
    required bool? Function(String sessionId)? sessionRunningProbe,
    required DateTime referenceNow,
  }) {
    final String sid = row.sessionId.trim();
    final bool isRemote = row.kind != 'local';
    final String canonicalSid = isRemote && sid.isNotEmpty
        ? lineage.resolveCanonicalHandoff(sid)
        : sid;
    if (isRemote && canonicalSid.isNotEmpty) {
      final String rootId = lineage.resolveRoot(canonicalSid);
      claimedRootSessions.add(sid);
      claimedRootSessions.add(canonicalSid);
      claimedRootSessions.addAll(
        lineage.handoffMembersByCanonical[canonicalSid] ?? const <String>{},
      );
      if (rootId == canonicalSid) {
        claimedRootSessions.add(rootId);
      }
    } else if (sid.isNotEmpty) {
      // 本机行同样认领自己的壳侧会话 id：本机报告也落 `host_session_reports`
      // （为了让 `plan` / `next` / `blocker` 与电脑端同源），那一行会让这个会话
      // 出现在「桌面自开根会话」候选里，不认领就会多出一张重复卡片。
      claimedRootSessions.add(sid);
    }
    final HostSessionMirrorRow? mirror = canonicalSid.isEmpty
        ? null
        : (lineage.mirrorById[canonicalSid] ?? lineage.mirrorById[sid]);
    final List<HostSessionReportRow> sessionReports = canonicalSid.isEmpty
        ? const <HostSessionReportRow>[]
        : lineage.reportsForChain(canonicalSid);
    final HostSessionReportRow? latestReport = sessionReports.isEmpty
        ? null
        : sessionReports.last;

    final WorkpadSnapshot assignmentWorkpad =
        WorkpadSnapshot.fromJsonStringOrEmpty(row.workpadJson);
    final WorkpadSnapshot reportWorkpad = foldWorkpadFromReports(
      sessionReports,
    );
    final WorkpadSnapshot effectiveWorkpad = assignmentWorkpad.isNotEmpty
        ? assignmentWorkpad
        : reportWorkpad;

    final List<ProofItem> assignmentProof = ProofItem.decodeListJson(
      row.proofJson,
    );
    final List<ProofItem> reportProof = foldProofFromReports(sessionReports);
    final List<ProofItem> effectiveProof = assignmentProof.isNotEmpty
        ? assignmentProof
        : reportProof;
    final ({List<ProofItem> deliverables, List<ProofItem> engineering})
        partitioned = partitionDeliverablesAndEngineering(effectiveProof);

    final MissionReviewState reviewState =
        MissionReviewState.tryParse(row.reviewState) ?? MissionReviewState.none;
    final int directAsks = canonicalSid.isEmpty
        ? 0
        : (lineage.directAskCountByRoot[canonicalSid] ?? 0);
    final int childAsks = canonicalSid.isEmpty
        ? 0
        : (lineage.childAskCountByRoot[canonicalSid] ?? 0);
    final bool hasWorkerAsks =
        (openWorkerAsksByAssignment[row.id] ?? const <WorkerAskRow>[])
            .isNotEmpty;
    final bool hasPendingAsk =
        directAsks > 0 || childAsks > 0 || hasWorkerAsks;
    final bool? hostRunning = _hostRunningOf(
      sessionRunningProbe,
      canonicalSid.isEmpty ? sid : canonicalSid,
    );
    // 宿主实时视图明确说父会话没在跑时，逐条用宿主探针复核子会话，防止已停僵尸子镜像拖住父会话。
    final int activeChildCount = canonicalSid.isEmpty
        ? 0
        : _reconciledActiveChildCount(
            canonicalSid,
            lineage,
            sessionRunningProbe,
            hostRunning: hostRunning,
          );
    final bool hasActiveSubagents =
        canonicalSid.isNotEmpty &&
        hostRunning != false &&
        lineage.hasActiveSubagentsOf(canonicalSid);

    final List<ReportPlanItem> plan = latestReport == null
        ? const <ReportPlanItem>[]
        : HostSessionMirrorStore.decodePlanJson(latestReport.planJson);
    final int planDone = plan
        .where((ReportPlanItem item) => item.isDone)
        .length;
    final int planTotal = plan.length;

    // 宿主实时视图对账：宿主明确说这个会话没在跑时，本地派活行的在跑判定与
    // 残留 running 停止态一起作废，绝不继续冒充运行态（未观测则原样保留）。
    final ({String activity, String? stopState}) hostReconciled =
        reconcileActivityWithHostView(
          activity: normalizeAssignmentActivity(
            row: row,
            mirror: mirror,
            reviewState: reviewState,
            hasPendingAsk: hasPendingAsk,
            activeChildCount: activeChildCount,
            hasActiveSubagents: hasActiveSubagents,
          ),
          stopState: (row.latestReportState == ReportState.completed.wire &&
                  row.stopState == 'running')
              ? 'stopped'
              : row.stopState,
          hostRunning: hostRunning,
        );
    final String normalizedActivity = hostReconciled.activity;

    final String? effectiveReportState =
        row.latestReportState ?? latestReport?.state;
    final bool isHumanAborted = mirror?.lastStopReason == 'human_abort';
    final bool isFailed =
        !isHumanAborted &&
        (row.dispatchFailureCode != null ||
            normalizedActivity == 'error' ||
            effectiveReportState == ReportState.failed.wire);
    final StoppedUnreportedRecord? stoppedRecord = canonicalSid.isEmpty
        ? null
        : stoppedUnreportedLookup?.call(canonicalSid);
    final bool isStoppedUnreported =
        !isHumanAborted &&
        !isFailed &&
        !hasPendingAsk &&
        normalizedActivity != 'working' &&
        reviewState != MissionReviewState.approved &&
        effectiveReportState != ReportState.completed.wire &&
        (mirror?.lastStopReason ==
                StoppedUnreportedTracker.kStopReasonStoppedUnreported ||
            stoppedRecord != null);

    final List<DateTime?> activityTimes = <DateTime?>[
      tryParseMissionDate(row.updatedAt),
      tryParseMissionDate(row.latestReportAt),
      tryParseMissionDate(latestReport?.reportedAt),
      tryParseMissionDate(mirror?.observedAt),
    ];
    final DateTime updatedAt = latestMissionDateTime(
      activityTimes,
      fallback: referenceNow,
    );
    // 面板要显示「最近一次活动时间」：一个真实时刻都没有时留空，
    // 不拿 referenceNow 顶替（那会把「此刻」当成活动时间显示出来）。
    final DateTime? lastActivityAt =
        activityTimes.any((DateTime? t) => t != null) ? updatedAt : null;

    final String summary = firstNonEmptyText(<String?>[
      row.latestReportSummary,
      latestReport?.summary,
      stoppedRecord?.lastReplyExcerpt,
      row.plainSummary,
      effectiveWorkpad.objective,
      row.description,
    ]);
    final String? lastReplyExcerpt =
        stoppedRecord?.lastReplyExcerpt ??
        (isStoppedUnreported && summary.isNotEmpty ? summary : null);

    final bool waitingChildrenOnly =
        normalizedActivity == 'working' &&
        mirror?.activity != 'working' &&
        (activeChildCount > 0 || hasActiveSubagents);
    final String progressLabel = computeMissionProgressLabel(
      reviewState: reviewState,
      activity: normalizedActivity,
      latestReportState: effectiveReportState,
      stopState: row.stopState,
      dispatchFailureCode: row.dispatchFailureCode,
      hasPendingAsk: hasPendingAsk,
      planDone: planDone,
      planTotal: planTotal,
      waitingActiveChildren: waitingChildrenOnly ? activeChildCount : 0,
      waitingSubagents:
          waitingChildrenOnly && activeChildCount == 0 && hasActiveSubagents,
      isStoppedUnreported: isStoppedUnreported,
    );

    final int latestSeq =
        latestReport?.seq ??
        (effectiveReportState != null || isFailed || isStoppedUnreported
            ? 1
            : 0);
    final String ackKey =
        canonicalSid.isNotEmpty ? canonicalSid : 'assignment:${row.id}';
    final bool isRead = _acks.isRead(ackKey, latestSeq);
    final bool isHandoffRerouted =
        isRemote && sid.isNotEmpty && canonicalSid != sid;
    final String resolvedTitle = row.title.trim().isEmpty
        ? (effectiveWorkpad.hasMeaningfulObjective
              ? effectiveWorkpad.objective
              : '后台任务')
        : row.title.trim();

    return RootMissionItem(
      id: 'assignment:${row.id}',
      assignmentId: row.id,
      rootSessionId: canonicalSid.isEmpty ? null : canonicalSid,
      isRemote: isRemote,
      title: resolvedTitle,
      summary: summary,
      activity: normalizedActivity,
      workpad: effectiveWorkpad,
      proof: effectiveProof,
      reviewState: reviewState,
      mutedOnBoard: row.mutedOnBoard != 0,
      linkedTaskId: row.linkedTaskId,
      childSessionCount: canonicalSid.isEmpty
          ? 0
          : lineage.childCountOf(canonicalSid),
      childPendingAskCount: childAsks,
      hasPendingAsk: hasPendingAsk,
      updatedAt: updatedAt,
      lastActivityAt: lastActivityAt,
      progressLabel: progressLabel,
      hostId: row.hostId ?? mirror?.hostId,
      stopState: hostReconciled.stopState,
      latestReportState: effectiveReportState,
      dispatchFailureCode: row.dispatchFailureCode,
      reopenCount: row.reopenCount,
      nextText: latestReport?.nextText,
      blockerText: latestReport?.blocker,
      planItems: plan,
      planDoneCount: planDone,
      planTotalCount: planTotal,
      isStoppedUnreported: isStoppedUnreported,
      lastReplyExcerpt: lastReplyExcerpt,
      latestReportSeq: latestSeq,
      isRead: isRead,
      canonicalTargetSessionId: canonicalSid.isEmpty ? null : canonicalSid,
      canonicalTargetTitle: firstNonEmptyText(<String?>[
        mirror?.title,
        resolvedTitle,
      ]),
      isHandoffRerouted: isHandoffRerouted,
      presentedDeliverables: partitioned.deliverables,
      engineeringProofs: partitioned.engineering,
    );
  }

  /// 取宿主实时视图里的运行态原值：没注入查询口或没有会话 id 都按「未观测」处理，
  /// 不许把「查不到」写成 false。
  bool? _hostRunningOf(
    bool? Function(String sessionId)? probe,
    String sessionId,
  ) {
    if (probe == null || sessionId.isEmpty) return null;
    return probe(sessionId);
  }

  /// 用宿主实时运行探针复核活跃子会话数，避免已结束的僵尸子镜像把父会话锁死在「运行中」。
  int _reconciledActiveChildCount(
    String rootId,
    MissionSessionLineage lineage,
    bool? Function(String sessionId)? probe, {
    required bool? hostRunning,
  }) {
    final Set<String> children =
        lineage.childSessionsByRoot[rootId] ?? const <String>{};
    if (children.isEmpty) return 0;
    if (probe == null || hostRunning != false) {
      return lineage.activeChildCountOf(rootId);
    }
    int count = 0;
    for (final String childId in children) {
      final HostSessionMirrorRow? cm = lineage.mirrorById[childId];
      if (cm == null || cm.activity != 'working') continue;
      if (probe(childId) == true) count++;
    }
    return count;
  }

  Set<String> _collectUnmanagedCandidateRoots({
    required MissionSessionLineage lineage,
    required Set<String> claimedRootSessions,
  }) {
    final Set<String> candidateRoots = <String>{};
    for (final String sid in lineage.allKnownSessionIds) {
      if (lineage.isChildSession(sid)) continue;
      if (lineage.supersededByHandoff.contains(sid)) continue;
      if (claimedRootSessions.contains(sid)) continue;
      candidateRoots.add(sid);
    }
    // 若某子会话产生阻塞提问，而其根会话尚未出现在镜像里，仍将规范根会话拉入候选。
    for (final String rootId in <String>{
      ...lineage.directAskCountByRoot.keys,
      ...lineage.childAskCountByRoot.keys,
    }) {
      final String canonical = lineage.resolveCanonicalHandoff(rootId);
      if (!claimedRootSessions.contains(canonical) &&
          !lineage.supersededByHandoff.contains(canonical) &&
          !lineage.isChildSession(canonical)) {
        candidateRoots.add(canonical);
      }
    }
    return candidateRoots;
  }

  RootMissionItem? _buildUnmanagedItem({
    required String rootId,
    required MissionSessionLineage lineage,
    required Map<String, SessionRuntimeMetric> sessionMetrics,
    required bool? Function(String sessionId)? sessionRunningProbe,
    required DateTime referenceNow,
  }) {
    final HostSessionMirrorRow? mirror = lineage.mirrorById[rootId];
    final List<HostSessionReportRow> rootReports = lineage.reportsForChain(
      rootId,
    );
    final HostSessionReportRow? latestReport = rootReports.isEmpty
        ? null
        : rootReports.last;

    final WorkpadSnapshot workpad = foldWorkpadFromReports(rootReports);
    final List<ProofItem> proof = foldProofFromReports(rootReports);
    final ({List<ProofItem> deliverables, List<ProofItem> engineering})
        partitioned = partitionDeliverablesAndEngineering(proof);
    final MissionReviewState reviewState = latestReport == null
        ? MissionReviewState.none
        : HostSessionMirrorStore.decodeReviewState(latestReport.reviewState);
    final bool mutedOnBoard = latestReport?.mutedOnBoard == 1;
    final String? linkedTaskId = latestReport?.linkedTaskId;

    final int directAsks = lineage.directAskCountByRoot[rootId] ?? 0;
    final int childAsks = lineage.childAskCountByRoot[rootId] ?? 0;
    final bool hasPendingAsk = directAsks > 0 || childAsks > 0;
    final int childCount = lineage.childCountOf(rootId);
    final bool? hostRunning = _hostRunningOf(sessionRunningProbe, rootId);
    final int activeChildCount = _reconciledActiveChildCount(
      rootId,
      lineage,
      sessionRunningProbe,
      hostRunning: hostRunning,
    );
    final bool hasActiveSubagents =
        hostRunning != false && lineage.hasActiveSubagentsOf(rootId);

    final List<ReportPlanItem> plan = latestReport == null
        ? const <ReportPlanItem>[]
        : HostSessionMirrorStore.decodePlanJson(latestReport.planJson);
    final int planDone = plan
        .where((ReportPlanItem item) => item.isDone)
        .length;
    final int planTotal = plan.length;

    final SessionRuntimeMetric metric = resolveSessionRuntimeMetric(
      rootId: rootId,
      mirror: mirror,
      rootReports: rootReports,
      childSessionIds: lineage.childSessionsByRoot[rootId] ?? const <String>{},
      reportsBySession: lineage.reportsBySession,
      planTotal: planTotal,
      childCount: childCount,
      maxSubagentElapsedMs: lineage.maxSubagentElapsedMsByRoot[rootId] ?? 0,
      overrideMetric: sessionMetrics[rootId],
      now: referenceNow,
    );

    final StoppedUnreportedRecord? stoppedRecord =
        stoppedUnreportedLookup?.call(rootId);
    final bool hasPresentedDeliverables = partitioned.deliverables.isNotEmpty;
    // 桌面自开会话自动上板条件（满足任一即上板；<90s 但有 present 交付物也上板，普通短查询静默归档）：
    // ① workpad.hasMeaningfulObjective
    // ② 存在待处理 HostAsk（含子会话冒泡）
    // ③ 存在当轮真实 present 交付物
    // ④ 运行时长 >= 90 秒 且 工具/步骤数 >= 4
    final bool autoBoardQualified =
        workpad.hasMeaningfulObjective ||
        hasPendingAsk ||
        hasPresentedDeliverables ||
        (metric.runtime >= kMissionAutoBoardMinRuntime &&
            metric.stepCount >= kMissionAutoBoardMinSteps);

    if (!autoBoardQualified &&
        !mutedOnBoard &&
        reviewState != MissionReviewState.pendingReview &&
        latestReport?.state != ReportState.failed.wire &&
        stoppedRecord == null &&
        mirror?.lastStopReason !=
            StoppedUnreportedTracker.kStopReasonStoppedUnreported) {
      return null;
    }

    final String activity = reconcileActivityWithHostView(
      activity: normalizeUnmanagedActivity(
        mirror: mirror,
        latestReport: latestReport,
        reviewState: reviewState,
        hasPendingAsk: hasPendingAsk,
        activeChildCount: activeChildCount,
        hasActiveSubagents: hasActiveSubagents,
      ),
      stopState: null,
      hostRunning: hostRunning,
    ).activity;
    final bool isHumanAborted = mirror?.lastStopReason == 'human_abort';
    final bool isFailed =
        !isHumanAborted &&
        (activity == 'error' || latestReport?.state == ReportState.failed.wire);
    final bool isStoppedUnreported =
        !isHumanAborted &&
        !isFailed &&
        !hasPendingAsk &&
        activity != 'working' &&
        reviewState != MissionReviewState.approved &&
        latestReport?.state != ReportState.completed.wire &&
        (mirror?.lastStopReason ==
                StoppedUnreportedTracker.kStopReasonStoppedUnreported ||
            stoppedRecord != null);

    final List<DateTime?> activityTimes = <DateTime?>[
      tryParseMissionDate(latestReport?.reportedAt),
      tryParseMissionDate(mirror?.observedAt),
      tryParseMissionDate(mirror?.lastIdleAt),
    ];
    final DateTime updatedAt = latestMissionDateTime(
      activityTimes,
      fallback: referenceNow,
    );
    // 面板要显示「最近一次活动时间」：一个真实时刻都没有时留空，
    // 不拿 referenceNow 顶替（那会把「此刻」当成活动时间显示出来）。
    final DateTime? lastActivityAt =
        activityTimes.any((DateTime? t) => t != null) ? updatedAt : null;

    final String title = firstNonEmptyText(<String?>[
      mirror?.title,
      workpad.objective,
      latestReport?.summary,
    ], fallback: '电脑端会话');

    final String summary = firstNonEmptyText(<String?>[
      latestReport?.summary,
      stoppedRecord?.lastReplyExcerpt,
      workpad.objective,
      mirror?.title,
    ]);
    final String? lastReplyExcerpt =
        stoppedRecord?.lastReplyExcerpt ??
        (isStoppedUnreported && summary.isNotEmpty ? summary : null);

    final bool waitingChildrenOnly =
        activity == 'working' &&
        mirror?.activity != 'working' &&
        (activeChildCount > 0 || hasActiveSubagents);
    final String progressLabel = computeMissionProgressLabel(
      reviewState: reviewState,
      activity: activity,
      latestReportState: latestReport?.state,
      stopState: null,
      dispatchFailureCode: null,
      hasPendingAsk: hasPendingAsk,
      planDone: planDone,
      planTotal: planTotal,
      waitingActiveChildren: waitingChildrenOnly ? activeChildCount : 0,
      waitingSubagents:
          waitingChildrenOnly && activeChildCount == 0 && hasActiveSubagents,
      isStoppedUnreported: isStoppedUnreported,
    );

    final int latestSeq =
        latestReport?.seq ??
        (isFailed || isStoppedUnreported || hasPresentedDeliverables ? 1 : 0);
    final bool isRead = _acks.isRead(rootId, latestSeq);
    final bool isHandoffRerouted =
        lineage.orderedHandoffChain(rootId).length > 1;

    return RootMissionItem(
      id: 'session:$rootId',
      assignmentId: null,
      rootSessionId: rootId,
      isRemote: true,
      title: title,
      summary: summary,
      activity: activity,
      workpad: workpad,
      proof: proof,
      reviewState: reviewState,
      mutedOnBoard: mutedOnBoard,
      linkedTaskId: linkedTaskId,
      childSessionCount: childCount,
      childPendingAskCount: childAsks,
      hasPendingAsk: hasPendingAsk,
      updatedAt: updatedAt,
      lastActivityAt: lastActivityAt,
      progressLabel: progressLabel,
      hostId: mirror?.hostId,
      stopState: activity == 'working' || activity == 'waiting'
          ? 'running'
          : 'stopped',
      latestReportState: latestReport?.state,
      nextText: latestReport?.nextText,
      blockerText: latestReport?.blocker,
      planItems: plan,
      planDoneCount: planDone,
      planTotalCount: planTotal,
      isStoppedUnreported: isStoppedUnreported,
      lastReplyExcerpt: lastReplyExcerpt,
      latestReportSeq: latestSeq,
      isRead: isRead,
      canonicalTargetSessionId: rootId,
      canonicalTargetTitle: title,
      isHandoffRerouted: isHandoffRerouted,
      presentedDeliverables: partitioned.deliverables,
      engineeringProofs: partitioned.engineering,
    );
  }

  MissionBoardSnapshot _bucketAndSort({
    required List<HostAskEntry> needsYouAsks,
    required List<RootMissionItem> collected,
  }) {
    final List<RootMissionItem> pendingReview = <RootMissionItem>[];
    final List<RootMissionItem> running = <RootMissionItem>[];
    final List<RootMissionItem> archivedOrDone = <RootMissionItem>[];
    final List<RootMissionItem> muted = <RootMissionItem>[];

    for (final RootMissionItem item in collected) {
      final String ackKey =
          (item.rootSessionId?.trim().isNotEmpty ?? false)
          ? item.rootSessionId!.trim()
          : item.id;
      final bool errorVisible =
          item.isFailed && !_acks.isErrorDismissed(ackKey, item.latestReportSeq);
      final bool stoppedVisible =
          item.isStoppedUnreported &&
          !_acks.isErrorDismissed(ackKey, item.latestReportSeq);
      if (item.mutedOnBoard) {
        muted.add(item);
      } else if (item.isFailed
          ? errorVisible
          : (item.isPendingReview || stoppedVisible)) {
        pendingReview.add(item);
      } else if (!item.isApproved && (item.isRunning || item.hasPendingAsk)) {
        running.add(item);
      } else {
        archivedOrDone.add(item);
      }
    }

    int compareMissions(RootMissionItem a, RootMissionItem b) {
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return b.id.compareTo(a.id);
    }

    pendingReview.sort(compareMissions);
    running.sort(compareMissions);
    archivedOrDone.sort(compareMissions);
    muted.sort(compareMissions);

    return MissionBoardSnapshot(
      needsYouAsks: needsYouAsks,
      pendingReviewMissions: List<RootMissionItem>.unmodifiable(pendingReview),
      runningMissions: List<RootMissionItem>.unmodifiable(running),
      archivedOrDoneMissions: List<RootMissionItem>.unmodifiable(
        archivedOrDone,
      ),
      mutedMissions: List<RootMissionItem>.unmodifiable(muted),
    );
  }
}
