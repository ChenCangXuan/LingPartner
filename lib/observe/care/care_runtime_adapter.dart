/// 观察运行时与主动关怀协调器之间的薄适配：只把活动段标签翻译成识别事实。
///
/// 是否计时、冷却、过期与展示一律交给协调器；这里不做「该不该开口」判断。
library;

import '../alignment_judge.dart' show PlannedWindow;
import '../observation_segment_inbox.dart' show ObservationSegmentInbox;
import '../segment_engine.dart';
import 'care_coordinator.dart';
import 'care_models.dart';

/// 把一条活动段转成一条关怀识别事实。
///
/// 标签语义沿用观察层的既有约定：专注/查资料/沟通/系统操作视为与计划相关，
/// 娱乐/消费视为明确无关，混合与未知是断点，交错活动按混合处理。
CareActivitySample careSampleFromSegment(ActivitySegment segment) {
  final CareRelation relation;
  if (segment.interleaved) {
    relation = CareRelation.mixed;
  } else {
    switch (segment.primaryLabel) {
      case SegmentLabel.focusedWork:
      case SegmentLabel.informationSeeking:
      case SegmentLabel.communication:
      case SegmentLabel.systemOps:
        relation = CareRelation.related;
      case SegmentLabel.entertainment:
      case SegmentLabel.transactions:
        relation = CareRelation.unrelated;
      case SegmentLabel.mixed:
        relation = CareRelation.mixed;
      case SegmentLabel.unknown:
        relation = CareRelation.unknown;
    }
  }
  return CareActivitySample(
    evidenceId:
        'seg:${segment.id}:${segment.startAt.millisecondsSinceEpoch}:'
        '${segment.endAt.millisecondsSinceEpoch}',
    startAt: segment.startAt,
    endAt: segment.endAt,
    relation: relation,
    activityLabel: segment.primaryLabel.wire,
    confidence: segment.confidenceMilli / 1000,
  );
}

/// 同步全部计划窗（窗口指纹变化即递增版本并作废旧候选）。
void syncCareWindows(
  CareCoordinator care,
  List<PlannedWindow> windows,
  DateTime now,
) {
  for (final PlannedWindow window in windows) {
    care.syncWindow(
      CareWindowSpec(
        occurrenceId: window.taskIdRef,
        start: window.start,
        end: window.end,
        planLabel: window.planLabel,
        goalKey: window.planLabel ?? window.taskIdRef,
        isPaused: window.isPaused,
      ),
      now: now,
    );
  }
}

/// 把本轮切出的活动段记入关怀台账（乱序与重复由台账幂等处理）。
void recordCareSegments(
  CareCoordinator care,
  List<ActivitySegment> segments,
  DateTime now,
) {
  for (final ActivitySegment segment in segments) {
    care.recordActivity(careSampleFromSegment(segment), now: now);
  }
}

/// 结算一个计划窗；新候选写入收件箱，返回是否入队成功。
bool offerSettledCare({
  required CareCoordinator care,
  required ObservationSegmentInbox inbox,
  required PlannedWindow window,
  required DateTime now,
  required int deviationMinutes,
  String? latestVisualSummary,
  String? fallbackActivityLabel,
}) {
  final CareSettlement settlement = care.settle(window.taskIdRef, now: now);
  final CareEpisodeRecord? prepared = settlement.newlyPrepared
      ? settlement.observe?.episode
      : null;
  if (prepared == null) return false;
  return inbox.offerPlanDeviation(
    taskIdRef: window.taskIdRef,
    planLabel: window.planLabel,
    windowStart: window.start,
    windowEnd: window.end,
    observedAt: now,
    activityLabel: prepared.activityLabel ?? fallbackActivityLabel ?? 'unknown',
    deviationMinutes: deviationMinutes,
    activitySummary: latestVisualSummary,
    decisionId: prepared.decisionId,
    planVersion: prepared.planVersion,
  );
}
