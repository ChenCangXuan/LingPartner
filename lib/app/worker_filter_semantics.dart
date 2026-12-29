/// 工作列表五个筛选档位的统一口径（契约 `08` §8.5.1、`02` §2.16）。
///
/// 旧列表快照与统一 [WorkQuery] 共用同一份判定：
/// - `全部`：当前与历史里所有未隐藏项（含已完成、已取消与未完结）；
/// - `新交付`：已交付未读/近期交付，以及尚未处理的异常（阻塞、退回、
///   待确认推进、已提交候选待验收）；
/// - `进行中`：仍未完结的工作，含等待回复、等待他人与暂停中；
/// - `已完成`：只认确认完成（统一工作 `WorkStage.done` / 旧验收通过或
///   已收官报告），未验收候选、取消与打回续跑都不算；
/// - `已隐藏`：静音/隐藏项。
///
/// 与 [WorkQuery] 的对应关系写在 [workerQuerySelectionFor]：`全部` 走
/// 跨当前与历史的检索快照并排除静音，`新交付` 走近期交付快照再并上异常，
/// `进行中` 走当前开放区，`已完成` 走历史区后裁掉取消，`已隐藏` 只看静音。
library;

import 'package:flutter/foundation.dart' show immutable;

import '../core/work/work_types.dart';
import '../data/db/databases.dart' show WorkerAssignmentRow;
import '../worker/mission_board/mission_board_models.dart';
import '../worker/models/workpad_proof_models.dart' show MissionReviewState;
import '../worker/work_query.dart';

/// 近期交付窗口；与 [WorkQuery] 的「最近交付」七天口径保持一致。
const int kRecentDeliveryWindowDays = 7;

/// 双端任务看板筛选档位。
enum MissionBoardFilter {
  all('全部'),
  pendingReview('新交付'),
  running('进行中'),
  done('已完成'),
  muted('已隐藏');

  const MissionBoardFilter(this.label);

  final String label;

  String get key => name;

  static MissionBoardFilter fromKey(String? raw) {
    for (final MissionBoardFilter value in MissionBoardFilter.values) {
      if (value.key == raw) return value;
    }
    return MissionBoardFilter.all;
  }
}

/// 一条工作对五个档位的客观事实。
@immutable
final class WorkerItemFacts {
  const WorkerItemFacts({
    required this.muted,
    required this.confirmedDone,
    required this.inProgress,
    required this.anomalyPending,
    required this.recentDelivery,
    required this.cancelled,
  });

  final bool muted;
  final bool confirmedDone;
  final bool inProgress;
  final bool anomalyPending;
  final bool recentDelivery;
  final bool cancelled;

  bool matches(MissionBoardFilter filter) => switch (filter) {
    MissionBoardFilter.muted => muted,
    MissionBoardFilter.all => !muted,
    MissionBoardFilter.done =>
      !muted && confirmedDone && !cancelled,
    MissionBoardFilter.running =>
      !muted && inProgress && !confirmedDone && !cancelled,
    MissionBoardFilter.pendingReview =>
      !muted &&
          !cancelled &&
          ((!confirmedDone && anomalyPending) || recentDelivery),
  };
}

bool _withinRecentWindow(DateTime at, DateTime now) =>
    !at.isBefore(now.subtract(const Duration(days: kRecentDeliveryWindowDays)));

/// 旧根事项（看板快照）的客观事实。
WorkerItemFacts rootMissionFacts(RootMissionItem item, {DateTime? now}) {
  final bool pendingCandidate = item.isPendingReview;
  final bool reworked = item.isReworkRequested;
  final bool failed = item.isFailed;
  final bool stoppedUnreported = item.isStoppedUnreported;
  final bool completedReport = item.latestReportState == 'completed';
  final bool confirmedDone =
      !pendingCandidate &&
      !reworked &&
      !failed &&
      !stoppedUnreported &&
      (item.isApproved || completedReport);
  final bool anomaly =
      !confirmedDone && !pendingCandidate && (failed || stoppedUnreported);
  final bool active =
      !confirmedDone &&
      !pendingCandidate &&
      !failed &&
      !stoppedUnreported &&
      (item.isRunning || item.hasPendingAsk || reworked);
  final DateTime clock = now ?? DateTime.now();
  final bool recent = confirmedDone && _withinRecentWindow(item.updatedAt, clock);
  return WorkerItemFacts(
    muted: item.mutedOnBoard,
    confirmedDone: confirmedDone,
    inProgress: active,
    anomalyPending: anomaly,
    recentDelivery: pendingCandidate || recent,
    cancelled: false,
  );
}

bool _workRejected(WorkState work) {
  for (final String id in work.current.parts.keys) {
    final material = work.current.materials[id];
    if (material == null) continue;
    final check = work.current.checks[id];
    if (check == null) continue;
    final verified =
        check.passed &&
        check.materialId == material.id &&
        check.version == material.version &&
        check.checkedBy != material.producer;
    if (!verified) return true;
  }
  return false;
}

/// 统一工作状态的客观事实。
WorkerItemFacts workStateFacts(
  WorkState work,
  WorkLabels? labels, {
  required DateTime now,
}) {
  final bool cancelled =
      work.stage == WorkStage.cancelled ||
      work.progress.phase == WorkPhase.cancelled;
  final bool confirmedDone = work.stage == WorkStage.done && !cancelled;
  final bool open = work.stage == WorkStage.open && !cancelled;
  final bool rejected = _workRejected(work);
  final bool anomaly =
      open &&
      (work.progress.blocked ||
          work.progress.operations.isNotEmpty ||
          rejected);
  final bool allPartsSubmitted =
      work.current.parts.isNotEmpty &&
      work.current.parts.keys.every(work.current.materials.containsKey);
  final bool deliveryCandidate =
      open && allPartsSubmitted && !rejected && !anomaly;
  final bool inProgress = open && !anomaly && !deliveryCandidate;
  final bool recentDone =
      confirmedDone &&
      ((labels?.unread ?? false) || _withinRecentWindow(work.changedAt, now));
  return WorkerItemFacts(
    muted: work.progress.muted,
    confirmedDone: confirmedDone,
    inProgress: inProgress,
    anomalyPending: anomaly,
    recentDelivery: recentDone || deliveryCandidate,
    cancelled: cancelled,
  );
}

/// 看板查询行（[BoardItem]）的客观事实。
WorkerItemFacts boardItemFacts(BoardItem item, {required DateTime now}) {
  final bool cancelled = item.cancelled;
  final bool confirmedDone = !cancelled && item.group == WorkGroup.history;
  final bool open = !confirmedDone && !cancelled;
  final bool anomaly =
      open &&
      (item.pendingOperations > 0 ||
          item.blocked ||
          item.rejected > 0 ||
          item.overdue ||
          item.missingOwner);
  final bool deliveryCandidate =
      open &&
      item.requiredParts > 0 &&
      item.missing == 0 &&
      item.rejected == 0 &&
      !anomaly;
  final bool inProgress = open && !anomaly && !deliveryCandidate;
  final bool recentDone =
      confirmedDone && _withinRecentWindow(item.updatedAt, now);
  return WorkerItemFacts(
    muted: item.muted,
    confirmedDone: confirmedDone,
    inProgress: inProgress,
    anomalyPending: anomaly,
    recentDelivery: recentDone || deliveryCandidate,
    cancelled: cancelled,
  );
}

/// 旧派活行的客观事实（伙伴主页最近工作与列表共用）。
WorkerItemFacts assignmentRowFacts(
  WorkerAssignmentRow row, {
  DateTime? now,
}) {
  final DateTime clock = now ?? DateTime.now();
  final bool pendingCandidate =
      row.reviewState == MissionReviewState.pendingReview.wireValue;
  final bool reworked =
      row.reviewState == MissionReviewState.reworkRequested.wireValue;
  final bool approved =
      row.reviewState == MissionReviewState.approved.wireValue;
  final String? reportState = row.latestReportState;
  final bool failed =
      (row.dispatchFailureCode?.trim().isNotEmpty ?? false) ||
      reportState == 'failed' ||
      row.activity == 'error';
  final bool confirmedDone =
      !pendingCandidate &&
      !reworked &&
      !failed &&
      (approved || reportState == 'completed');
  final bool anomaly =
      !confirmedDone &&
      !pendingCandidate &&
      !approved &&
      (failed || reportState == 'blocked' || reportState == 'waiting-human');
  final bool active =
      !confirmedDone &&
      !pendingCandidate &&
      !failed &&
      !anomaly;
  final DateTime? at =
      DateTime.tryParse(row.latestReportAt ?? '') ??
      DateTime.tryParse(row.updatedAt);
  final bool recent =
      confirmedDone && at != null && _withinRecentWindow(at, clock);
  return WorkerItemFacts(
    muted: row.mutedOnBoard != 0,
    confirmedDone: confirmedDone,
    inProgress: active,
    anomalyPending: anomaly,
    recentDelivery: pendingCandidate || recent,
    cancelled: false,
  );
}

bool rootMissionMatches(
  RootMissionItem item,
  MissionBoardFilter filter, {
  DateTime? now,
}) => rootMissionFacts(item, now: now).matches(filter);

List<RootMissionItem> filterRootMissions(
  Iterable<RootMissionItem> items,
  MissionBoardFilter filter, {
  String query = '',
  DateTime? now,
}) {
  final String term = query.trim().toLowerCase();
  return <RootMissionItem>[
    for (final RootMissionItem item in items)
      if (rootMissionMatches(item, filter, now: now) &&
          (term.isEmpty || item.title.toLowerCase().contains(term)))
        item,
  ];
}

List<WorkerAssignmentRow> filterWorkerRows(
  Iterable<WorkerAssignmentRow> rows,
  MissionBoardFilter filter, {
  DateTime? now,
}) => <WorkerAssignmentRow>[
  for (final WorkerAssignmentRow row in rows)
    if (assignmentRowFacts(row, now: now).matches(filter)) row,
];

/// [MissionBoardFilter] 对应的统一查询档位。
typedef WorkerQuerySelection = ({
  BoardFilter boardFilter,
  WorkStatusFilter status,
  WorkMuteFilter mute,
});

WorkerQuerySelection workerQuerySelectionFor(MissionBoardFilter filter) =>
    switch (filter) {
      MissionBoardFilter.all => (
        boardFilter: BoardFilter.search,
        status: WorkStatusFilter.any,
        mute: WorkMuteFilter.unmuted,
      ),
      MissionBoardFilter.pendingReview => (
        boardFilter: BoardFilter.recent,
        status: WorkStatusFilter.any,
        mute: WorkMuteFilter.unmuted,
      ),
      MissionBoardFilter.running => (
        boardFilter: BoardFilter.current,
        status: WorkStatusFilter.any,
        mute: WorkMuteFilter.unmuted,
      ),
      MissionBoardFilter.done => (
        boardFilter: BoardFilter.history,
        status: WorkStatusFilter.any,
        mute: WorkMuteFilter.unmuted,
      ),
      MissionBoardFilter.muted => (
        boardFilter: BoardFilter.search,
        status: WorkStatusFilter.any,
        mute: WorkMuteFilter.muted,
      ),
    };

Future<List<BoardItem>> _allPages(WorkPageSnapshot snapshot) async {
  final List<BoardItem> result = <BoardItem>[];
  BoardCursor? cursor;
  while (true) {
    final BoardPage page = snapshot.page(after: cursor);
    result.addAll(page.items);
    cursor = page.after;
    if (cursor == null) break;
  }
  return result;
}

/// 把统一查询快照按列表档位展开成可见行。
///
/// `新交付` 需要把「近期交付」与「尚未处理的异常」并起来，所以除近期交付
/// 快照外再读当前开放区，按 [boardItemFacts] 取异常与候选，按工作身份去重。
Future<List<BoardItem>> collectWorkBoardItems(
  WorkPageSnapshot source,
  MissionBoardFilter filter, {
  String query = '',
  DateTime? now,
}) async {
  final DateTime clock = now ?? source.asOf;
  final WorkerQuerySelection selection = workerQuerySelectionFor(filter);
  final WorkPageSnapshot base = await source.withFilters(
    filter: selection.boardFilter,
    text: query,
    status: selection.status,
    mute: selection.mute,
  );
  final List<BoardItem> merged = <BoardItem>[
    for (final BoardItem item in await _allPages(base))
      if (boardItemFacts(item, now: clock).matches(filter)) item,
  ];
  if (filter == MissionBoardFilter.pendingReview) {
    final WorkPageSnapshot current = await source.withFilters(
      filter: BoardFilter.current,
      text: query,
      status: WorkStatusFilter.any,
      mute: WorkMuteFilter.unmuted,
    );
    final Set<WorkKey> seen = <WorkKey>{
      for (final BoardItem item in merged) item.key,
    };
    for (final BoardItem item in await _allPages(current)) {
      if (!seen.add(item.key)) continue;
      if (boardItemFacts(item, now: clock).matches(filter)) merged.add(item);
    }
  }
  return List<BoardItem>.unmodifiable(merged);
}

/// 看板查询行的一句话状态（候选列表与列表卡片共用）。
String workerBoardStatusLabel(BoardItem item) {
  if (item.cancelled) return '已取消';
  if (item.muted) return '已隐藏';
  if (item.group == WorkGroup.history) return '已完成';
  if (item.blocked) return '卡住了';
  if (item.rejected > 0) return '有材料被退回';
  if (item.missing > 0) return '还在补材料';
  if (item.checking > 0) return '材料正在核实';
  if (item.questions > 0) return '等你答复';
  if (item.group == WorkGroup.decisions) return '等你拍板';
  if (item.stopped) return '已暂停';
  if (item.group == WorkGroup.risk) return '待处理';
  return '进行中';
}
