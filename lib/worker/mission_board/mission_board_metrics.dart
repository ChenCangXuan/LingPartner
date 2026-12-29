/// 看板聚合纯函数：提问去重、报告折叠、运行时指标推算、活动态与进度文案归一化。
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../data/db/databases.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../models/workpad_proof_models.dart';
import '../report_tool.dart' show ReportState;
import 'mission_board_models.dart';

/// 桌面自开会话自动上板条件 ③：运行时长下限（90 秒）。
const Duration kMissionAutoBoardMinRuntime = Duration(seconds: 90);

/// 桌面自开会话自动上板条件 ③：工具/步骤数下限（4 步）。
const int kMissionAutoBoardMinSteps = 4;

/// 解析后的父镜像子代理摘要（子代理 id 集合 + 最大耗时）。
class ParsedSubagents {
  const ParsedSubagents({
    this.ids = const <String>{},
    this.maxElapsedMs = 0,
  });

  final Set<String> ids;
  final int maxElapsedMs;
}

/// 过滤待处理阻塞型 HostAsk，按 `eventId` 去重并按接收时间倒序排列。
List<HostAskEntry> dedupPendingAsks(List<HostAskEntry> entries) {
  final Map<String, HostAskEntry> byId = <String, HostAskEntry>{};
  for (final HostAskEntry entry in entries) {
    if (!entry.isPending) continue;
    final String eventId = entry.request.eventId.trim();
    if (eventId.isEmpty || byId.containsKey(eventId)) continue;
    byId[eventId] = entry;
  }
  final List<HostAskEntry> sorted = byId.values.toList()
    ..sort(
      (HostAskEntry a, HostAskEntry b) =>
          b.request.receivedAt.compareTo(a.request.receivedAt),
    );
  return List<HostAskEntry>.unmodifiable(sorted);
}

/// 会话报告按序号与上报时刻升序比较。
int compareMissionReportsAsc(
  HostSessionReportRow a,
  HostSessionReportRow b,
) {
  final int bySeq = a.seq.compareTo(b.seq);
  if (bySeq != 0) return bySeq;
  return a.reportedAt.compareTo(b.reportedAt);
}

/// 将按升序排列的会话报告折叠为最新有效 [WorkpadSnapshot]。
WorkpadSnapshot foldWorkpadFromReports(
  List<HostSessionReportRow> ascReports,
) {
  WorkpadSnapshot acc = WorkpadSnapshot.empty;
  for (final HostSessionReportRow row in ascReports) {
    final WorkpadSnapshot decoded = HostSessionMirrorStore.decodeWorkpadJson(
      row.planJson,
    );
    if (decoded.isEmpty) continue;
    acc = WorkpadSnapshot(
      objective: decoded.hasMeaningfulObjective
          ? decoded.objective
          : acc.objective,
      constraints: decoded.constraints.isNotEmpty
          ? decoded.constraints
          : acc.constraints,
      decisions: decoded.decisions.isNotEmpty
          ? decoded.decisions
          : acc.decisions,
    );
  }
  return acc;
}

/// 将按升序排列的会话报告折叠并去重为交付凭证列表。
List<ProofItem> foldProofFromReports(
  List<HostSessionReportRow> ascReports,
) {
  List<ProofItem> acc = const <ProofItem>[];
  for (final HostSessionReportRow row in ascReports) {
    final List<ProofItem> items = HostSessionMirrorStore.decodeProofJson(
      row.proofJson,
    );
    if (items.isNotEmpty) {
      acc = ProofItem.mergeProofItems(acc, items);
    }
  }
  return acc;
}

/// 解析父镜像 `subagentSummaryJson` 中的子代理 id 与最大耗时。
ParsedSubagents parseSubagentsJson(String rawJson) {
  try {
    final Object? decoded = jsonDecode(rawJson);
    if (decoded is! List) return const ParsedSubagents();
    final Set<String> ids = <String>{};
    int maxElapsedMs = 0;
    for (final Object? entry in decoded) {
      if (entry is! Map) continue;
      final Object? rawId = entry['id'];
      if (rawId is String && rawId.trim().isNotEmpty) {
        ids.add(rawId.trim());
      }
      final Object? rawMs = entry['elapsedMs'];
      if (rawMs is num && rawMs > maxElapsedMs) {
        maxElapsedMs = rawMs.toInt();
      }
    }
    return ParsedSubagents(ids: ids, maxElapsedMs: maxElapsedMs);
  } on FormatException {
    return const ParsedSubagents();
  }
}

/// 计算桌面自开根会话的运行时长与步骤数观测。
SessionRuntimeMetric resolveSessionRuntimeMetric({
  required String rootId,
  required HostSessionMirrorRow? mirror,
  required List<HostSessionReportRow> rootReports,
  required Set<String> childSessionIds,
  required Map<String, List<HostSessionReportRow>> reportsBySession,
  required int planTotal,
  required int childCount,
  required int maxSubagentElapsedMs,
  required SessionRuntimeMetric? overrideMetric,
  required DateTime now,
}) {
  if (overrideMetric != null) return overrideMetric;

  final List<DateTime> timestamps = <DateTime>[];
  int totalReports = 0;
  for (final HostSessionReportRow r in rootReports) {
    if (r.seq > 0) totalReports += 1;
    final DateTime? parsed = tryParseMissionDate(r.reportedAt);
    if (parsed != null) timestamps.add(parsed);
  }
  for (final String childId in childSessionIds) {
    final List<HostSessionReportRow> childReports =
        reportsBySession[childId] ?? const <HostSessionReportRow>[];
    for (final HostSessionReportRow r in childReports) {
      if (r.seq > 0) totalReports += 1;
      final DateTime? parsed = tryParseMissionDate(r.reportedAt);
      if (parsed != null) timestamps.add(parsed);
    }
  }
  final DateTime? observedAt = tryParseMissionDate(mirror?.observedAt);
  final DateTime? lastIdleAt = tryParseMissionDate(mirror?.lastIdleAt);
  if (observedAt != null) timestamps.add(observedAt);
  if (lastIdleAt != null) timestamps.add(lastIdleAt);

  Duration runtime = Duration(milliseconds: maxSubagentElapsedMs);
  if (timestamps.isNotEmpty) {
    timestamps.sort();
    final DateTime earliest = timestamps.first;
    final DateTime end =
        mirror?.activity == 'working' && now.isAfter(timestamps.last)
        ? now
        : timestamps.last;
    final Duration span = end.difference(earliest);
    if (span > runtime) runtime = span;
  }

  final int mirrorSeqSteps = mirror?.lastSeenSeq ?? 0;
  final int derivedSteps = totalReports + planTotal + childCount;
  final int stepCount = math.max(mirrorSeqSteps, derivedSteps);

  return SessionRuntimeMetric(runtime: runtime, stepCount: stepCount);
}

/// 归一化托管派活行的活动态。
String normalizeAssignmentActivity({
  required WorkerAssignmentRow row,
  required HostSessionMirrorRow? mirror,
  required MissionReviewState reviewState,
  required bool hasPendingAsk,
  int activeChildCount = 0,
  bool hasActiveSubagents = false,
}) {
  if (row.dispatchFailureCode != null ||
      row.latestReportState == ReportState.failed.wire ||
      row.activity == 'error') {
    return 'error';
  }
  if (reviewState == MissionReviewState.pendingReview ||
      reviewState == MissionReviewState.approved ||
      row.latestReportState == ReportState.completed.wire ||
      row.stopState == 'stopped' ||
      (mirror?.activity == 'idle' &&
          (mirror?.lastStopReason == 'human_completed' ||
              mirror?.lastStopReason == 'human_abort'))) {
    return 'idle';
  }
  if (hasPendingAsk ||
      row.latestReportState == ReportState.blocked.wire ||
      row.latestReportState == ReportState.waitingHuman.wire) {
    return 'waiting';
  }
  if (row.activity == 'working' ||
      row.stopState == 'running' ||
      mirror?.activity == 'working' ||
      activeChildCount > 0 ||
      hasActiveSubagents) {
    return 'working';
  }
  return 'idle';
}

/// 归一化桌面自开根会话的活动态。
String normalizeUnmanagedActivity({
  required HostSessionMirrorRow? mirror,
  required HostSessionReportRow? latestReport,
  required MissionReviewState reviewState,
  required bool hasPendingAsk,
  int activeChildCount = 0,
  bool hasActiveSubagents = false,
}) {
  if (mirror?.activity == 'idle' &&
      (mirror?.lastStopReason == 'human_completed' ||
          mirror?.lastStopReason == 'human_abort')) {
    return 'idle';
  }
  if (latestReport?.state == ReportState.failed.wire) return 'error';
  if (reviewState == MissionReviewState.pendingReview ||
      reviewState == MissionReviewState.approved) {
    return 'idle';
  }
  if (latestReport?.state == ReportState.completed.wire &&
      mirror?.activity != 'working') {
    return 'idle';
  }
  if (hasPendingAsk ||
      latestReport?.state == ReportState.blocked.wire ||
      latestReport?.state == ReportState.waitingHuman.wire) {
    return 'waiting';
  }
  if (mirror?.activity == 'working' ||
      activeChildCount > 0 ||
      hasActiveSubagents) {
    return 'working';
  }
  if (latestReport?.state == ReportState.progress.wire && mirror == null) {
    return 'working';
  }
  return 'idle';
}

/// 用宿主实时活跃态对账本地归一化活动态（契约 `08` §8.4.5 的权威对账）。
///
/// [hostRunning] 取宿主视图 `runningOf` 的原值，三态语义不许合并：
/// - `false`：宿主明确说这个会话已经不在跑——本地镜像与派活行落后于事实，
///   把「在跑」降级为 `idle`，绝不继续冒充运行态；是否算「有新交付」由报告
///   与验收态决定，不在这里冒充完成；
/// - `true`：宿主说在跑，本地判定原样保留（不在这里提级）；
/// - `null`：没观测到，保持原判定，不猜。
///
/// 返回的 `stopState` 只在「宿主说没在跑且本地还挂着 running」时清空：那一档
/// 正是本地派活行落后于事实的残留；`requested` / `stopped` 是用户与派活层的
/// 事实，不因宿主视图改变。
({String activity, String? stopState}) reconcileActivityWithHostView({
  required String activity,
  required String? stopState,
  required bool? hostRunning,
}) {
  if (activity != 'working' || hostRunning != false) {
    return (activity: activity, stopState: stopState);
  }
  return (
    activity: 'idle',
    stopState: stopState == 'running' ? null : stopState,
  );
}

/// 计算面向用户的一句话进度标签。
String computeMissionProgressLabel({
  required MissionReviewState reviewState,
  required String activity,
  required String? latestReportState,
  required String? stopState,
  required String? dispatchFailureCode,
  required bool hasPendingAsk,
  required int planDone,
  required int planTotal,
  int waitingActiveChildren = 0,
  bool waitingSubagents = false,
  bool isStoppedUnreported = false,
}) {
  if (dispatchFailureCode != null ||
      activity == 'error' ||
      latestReportState == ReportState.failed.wire) {
    return '出错';
  }
  if (hasPendingAsk || activity == 'waiting') return '等你拍板';
  if (isStoppedUnreported) return '已停下';
  if (reviewState == MissionReviewState.pendingReview) return '新交付';
  if (reviewState == MissionReviewState.reworkRequested &&
      activity == 'working') {
    return '修改中';
  }
  if (activity == 'working') {
    if (waitingActiveChildren > 0) {
      return '等待 $waitingActiveChildren 个子任务完成';
    }
    if (waitingSubagents) return '等待子代理完成';
    if (planTotal > 0) return '已完成 $planDone/$planTotal 步';
    return '进行中';
  }
  if (reviewState == MissionReviewState.approved ||
      latestReportState == ReportState.completed.wire) {
    return '已完成';
  }
  if (stopState == 'stopped') return '已停下';
  return '已结束';
}

DateTime? tryParseMissionDate(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  return DateTime.tryParse(raw.trim());
}

DateTime latestMissionDateTime(
  List<DateTime?> candidates, {
  required DateTime fallback,
}) {
  DateTime? best;
  for (final DateTime? dt in candidates) {
    if (dt == null) continue;
    if (best == null || dt.isAfter(best)) best = dt;
  }
  return best ?? fallback;
}

String firstNonEmptyText(
  List<String?> candidates, {
  String fallback = '',
}) {
  for (final String? value in candidates) {
    final String trimmed = (value ?? '').trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return fallback;
}
