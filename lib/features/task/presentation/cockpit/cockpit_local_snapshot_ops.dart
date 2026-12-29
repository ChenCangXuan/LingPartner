/// 掌控驾驶舱本地乐观快照变换（纯函数，无 IO；用于无聚合器注入或测试预览模式）。
library;

import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/models/workpad_proof_models.dart';

/// 乐观标记指定事项为已读。
MissionBoardSnapshot markCockpitMissionsReadLocal(
  MissionBoardSnapshot snap,
  Set<String> targetIds,
) {
  RootMissionItem mark(RootMissionItem m) {
    if (!targetIds.contains(m.id) || m.isRead) return m;
    return _cloneMission(m, isRead: true);
  }

  return MissionBoardSnapshot(
    work: snap.work,
    stillAuthorized: snap.stillAuthorized,
    needsYouAsks: snap.needsYouAsks,
    pendingReviewMissions: snap.pendingReviewMissions
        .map(mark)
        .toList(growable: false),
    runningMissions: snap.runningMissions.map(mark).toList(growable: false),
    archivedOrDoneMissions: snap.archivedOrDoneMissions,
    mutedMissions: snap.mutedMissions,
  );
}

/// 乐观移除新交付/待处理区中的单条事项。
MissionBoardSnapshot removeCockpitPendingReviewLocal(
  MissionBoardSnapshot snap,
  String targetId,
) {
  return MissionBoardSnapshot(
    work: snap.work,
    stillAuthorized: snap.stillAuthorized,
    needsYouAsks: snap.needsYouAsks,
    pendingReviewMissions: snap.pendingReviewMissions
        .where((RootMissionItem item) => item.id != targetId)
        .toList(growable: false),
    runningMissions: snap.runningMissions,
    archivedOrDoneMissions: snap.archivedOrDoneMissions,
    mutedMissions: snap.mutedMissions,
  );
}

/// 乐观将新交付/出错/已停下事项翻回绿点运行中。
MissionBoardSnapshot moveCockpitReviewToRunningLocal(
  MissionBoardSnapshot snap,
  RootMissionItem target,
) {
  final RootMissionItem reopened = _cloneMission(
    target,
    activity: 'working',
    reviewState: MissionReviewState.reworkRequested,
    progressLabel: '进行中',
    stopState: 'running',
    reopenCount: target.reopenCount + 1,
    isStoppedUnreported: false,
    isRead: false,
  );
  return MissionBoardSnapshot(
    work: snap.work,
    stillAuthorized: snap.stillAuthorized,
    needsYouAsks: snap.needsYouAsks,
    pendingReviewMissions: snap.pendingReviewMissions
        .where((RootMissionItem item) => item.id != target.id)
        .toList(growable: false),
    runningMissions: <RootMissionItem>[reopened, ...snap.runningMissions],
    archivedOrDoneMissions: snap.archivedOrDoneMissions,
    mutedMissions: snap.mutedMissions,
  );
}

/// 乐观移除后台运行区中的单条事项。
MissionBoardSnapshot removeCockpitRunningLocal(
  MissionBoardSnapshot snap,
  String targetId,
) {
  return MissionBoardSnapshot(
    work: snap.work,
    stillAuthorized: snap.stillAuthorized,
    needsYouAsks: snap.needsYouAsks,
    pendingReviewMissions: snap.pendingReviewMissions,
    runningMissions: snap.runningMissions
        .where((RootMissionItem item) => item.id != targetId)
        .toList(growable: false),
    archivedOrDoneMissions: snap.archivedOrDoneMissions,
    mutedMissions: snap.mutedMissions,
  );
}

/// 乐观切换单条事项的隐藏状态。
MissionBoardSnapshot toggleCockpitMutedLocal(
  MissionBoardSnapshot snap,
  RootMissionItem target,
  bool muted,
) {
  final RootMissionItem updated = _cloneMission(target, mutedOnBoard: muted);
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
  } else if (updated.isPendingReview ||
      updated.isFailed ||
      updated.isStoppedUnreported) {
    pending.add(updated);
  } else if (updated.isRunning || updated.hasPendingAsk) {
    running.add(updated);
  } else {
    done.add(updated);
  }
  return MissionBoardSnapshot(
    work: snap.work,
    stillAuthorized: snap.stillAuthorized,
    needsYouAsks: snap.needsYouAsks,
    pendingReviewMissions: pending,
    runningMissions: running,
    archivedOrDoneMissions: done,
    mutedMissions: mutedList,
  );
}

RootMissionItem _cloneMission(
  RootMissionItem m, {
  String? activity,
  MissionReviewState? reviewState,
  bool? mutedOnBoard,
  String? progressLabel,
  String? stopState,
  int? reopenCount,
  bool? isStoppedUnreported,
  bool? isRead,
}) {
  return RootMissionItem(
    id: m.id,
    assignmentId: m.assignmentId,
    rootSessionId: m.rootSessionId,
    isRemote: m.isRemote,
    title: m.title,
    summary: m.summary,
    activity: activity ?? m.activity,
    workpad: m.workpad,
    proof: m.proof,
    reviewState: reviewState ?? m.reviewState,
    mutedOnBoard: mutedOnBoard ?? m.mutedOnBoard,
    linkedTaskId: m.linkedTaskId,
    childSessionCount: m.childSessionCount,
    childPendingAskCount: m.childPendingAskCount,
    hasPendingAsk: m.hasPendingAsk,
    updatedAt: m.updatedAt,
    lastActivityAt: m.lastActivityAt,
    progressLabel: progressLabel ?? m.progressLabel,
    hostId: m.hostId,
    stopState: stopState ?? m.stopState,
    latestReportState: m.latestReportState,
    dispatchFailureCode: m.dispatchFailureCode,
    reopenCount: reopenCount ?? m.reopenCount,
    nextText: m.nextText,
    blockerText: m.blockerText,
    planItems: m.planItems,
    planDoneCount: m.planDoneCount,
    planTotalCount: m.planTotalCount,
    isStoppedUnreported: isStoppedUnreported ?? m.isStoppedUnreported,
    lastReplyExcerpt: m.lastReplyExcerpt,
    latestReportSeq: m.latestReportSeq,
    isRead: isRead ?? m.isRead,
    canonicalTargetSessionId: m.canonicalTargetSessionId,
    canonicalTargetTitle: m.canonicalTargetTitle,
    isHandoffRerouted: m.isHandoffRerouted,
    presentedDeliverables: m.presentedDeliverables,
    engineeringProofs: m.engineeringProofs,
  );
}
