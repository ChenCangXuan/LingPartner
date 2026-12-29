/// 计划对齐判定（契约 `08` §8.3.4；审计 A9-07，P0）。
///
/// ## 为什么必须有这个文件
///
/// `ObservationRuntime.applyAlignmentTransition`（`observation_runtime.dart`）
/// 的实现是**完整的**——它有状态机校验、拒绝日志、`insertAlignment` 落库。
/// 但它在 `lib/` 内**零调用**，于是 `plan_alignments` 表恒零行、
/// `deviating` 状态不可能出现、观察候选与 Router 队列全空。
///
/// ## 为什么判定不能交给模型
///
/// 契约 §8.3.4 原文：
///
/// > **拼图是离散采样点，不是完整视频。** 六帧代表六个时刻，中间的空隙
/// > **没有证据**：活动持续时长由 `obs_events` 的窗口事件与采样时间证明，
/// > **不由模型从拼图猜测**。
/// >
/// > **不做什么**：不得让模型输出「持续了 N 分钟」这类时长结论；
/// > 时长只由 `activity_segments.startAt/endAt` 与 `obs_events` 计算得出。
///
/// §8.5.2 进一步把「这个场景算不算在偏离计划」归模型，但那是**语义层**的
/// 「该不该打扰」判断，与「计划时间窗 vs 实际活动段」这个**数值层**判定
/// 是两件事。本文件只做后者：纯时间窗比对，不猜内容。
///
/// ## 判定的判据（全部可穷举、可测试）
///
/// 给定「计划时间窗 `[windowStart, windowEnd)`」与「该窗内的活动段集合」：
///
/// | 条件 | 结论 | 理由 |
/// |---|---|---|
/// | 有段覆盖窗内 ≥ [coveredRatioOnTrack] | `onTrack` | 用户确实在计划时段里做了事 |
/// | 有段覆盖但 < 该比例 | `deviating` | 做了，但主要在干别的 |
/// | 无段且窗已过 | `missed` | 窗结束了，什么都没发生 |
/// | 无段且窗未到 | `planned` | 还没到那个时段 |
/// | 窗已过且事后补做 | `recovered` | 由调用方给（需要跨窗信息，本文件不判） |
///
/// **不做**：不判 `behindSchedule` / `aheadDone` / `paused`——那三个需要
/// 「计划进度百分比」与「用户显式暂停」两个输入，本文件拿不到。
library;

import 'alignment_state.dart';
import 'segment_engine.dart';

/// 一次对齐判定的结论。
class AlignmentJudgment {
  const AlignmentJudgment({
    required this.state,
    required this.coveredRatio,
    required this.reason,
    required this.segmentIds,
    this.isInterleaved = false,
    this.offPlanSummary,
    this.offPlanLabel,
  });

  /// 判定出的状态。
  final AlignmentState state;

  /// 窗内被活动覆盖的比例（0.0–1.0）。
  ///
  /// **这是判定的唯一数值依据**，记进日志与 `evidence`，让「为什么判偏离」
  /// 可回溯。不给这个数就只能看到结论，无法反驳。
  final double coveredRatio;

  /// 稳定原因码（可记日志，不含用户内容）。
  final String reason;

  /// 参与判定的段 id（进 `plan_alignments.evidenceEventIds`）。
  final List<String> segmentIds;

  /// 本批主要活动是否处于多任务交替（交替时不改状态、不催促）。
  final bool isInterleaved;

  /// 发现语义偏离时对应的活动摘要与标签（供偏离候选与状态锚点使用）。
  final String? offPlanSummary;
  final String? offPlanLabel;

  bool get isDeviating => state == AlignmentState.deviating;
}

/// 判定器（纯函数，无 IO，可穷举测试）。
abstract final class AlignmentJudge {
  /// 「算作在轨」的最小覆盖比例。
  ///
  /// 0.6 的理由：一小时的计划时段里，用户做了 36 分钟相关的事、24 分钟被打断，
  /// 判「偏离」会天天误报，用户很快就不看这个功能了。0.6 是「多数时间在轨」。
  ///
  /// **这个数不是契约写死的**（契约只说「程序算」，没给阈值）。选值理由记在这里，
  /// 将来要调就改这一处。
  static const double coveredRatioOnTrack = 0.6;

  static bool _isSemanticAligned(ActivitySegment segment) {
    switch (segment.primaryLabel) {
      case SegmentLabel.focusedWork:
      case SegmentLabel.informationSeeking:
      case SegmentLabel.communication:
      case SegmentLabel.systemOps:
        return true;
      case SegmentLabel.entertainment:
      case SegmentLabel.transactions:
      case SegmentLabel.mixed:
      case SegmentLabel.unknown:
        return false;
    }
  }

  /// 判定一个计划窗。
  ///
  /// [segments] 是**已经按窗裁剪过**的段（调用方负责筛，本函数不做时间过滤
  /// 之外的事——那样「哪些段算进这个窗」只有一处实现）。
  static AlignmentJudgment judge({
    required DateTime windowStart,
    required DateTime windowEnd,
    required List<ActivitySegment> segments,
    required DateTime now,
    bool isPaused = false,
    AlignmentState? currentState,
  }) {
    // 用户显式暂停优先于一切：暂停期间不判偏离。
    if (isPaused) {
      return AlignmentJudgment(
        state: AlignmentState.paused,
        coveredRatio: 0,
        reason: 'user-paused',
        segmentIds: const <String>[],
      );
    }

    final Duration window = windowEnd.difference(windowStart);
    if (window <= Duration.zero) {
      // **非法窗口不猜**：返回 planned 而不是 deviating。
      // 判「偏离」需要证据，而一个零长度窗口给不出任何证据。
      return AlignmentJudgment(
        state: AlignmentState.planned,
        coveredRatio: 0,
        reason: 'invalid-window',
        segmentIds: const <String>[],
      );
    }

    final List<String> ids = <String>[for (final ActivitySegment s in segments) s.id];
    if (segments.isNotEmpty && segments.every((ActivitySegment s) => s.interleaved)) {
      return AlignmentJudgment(
        state: currentState ?? AlignmentState.planned,
        coveredRatio: 0,
        reason: 'interleaved-suppressed',
        segmentIds: ids,
        isInterleaved: true,
      );
    }

    final bool hasSemanticSegments = segments.any(
      (ActivitySegment s) =>
          !s.interleaved &&
          (s.labelSource != LabelSource.rule || s.primaryLabel != SegmentLabel.unknown),
    );
    final List<ActivitySegment> countedSegments = hasSemanticSegments
        ? <ActivitySegment>[
            for (final ActivitySegment s in segments)
              if (!s.interleaved && _isSemanticAligned(s)) s,
          ]
        : segments;

    // 算窗内被对齐活动覆盖的总时长。
    //
    // **合并重叠段**：同一时刻可能有多个段（多应用交替），直接相加会得到
    // >100% 的覆盖比例，那会让「在轨」判定永远成立。
    final List<_Span> spans = <_Span>[];
    for (final ActivitySegment s in countedSegments) {
      final DateTime start = s.startAt.isBefore(windowStart) ? windowStart : s.startAt;
      final DateTime end = s.endAt.isAfter(windowEnd) ? windowEnd : s.endAt;
      if (end.isAfter(start)) spans.add(_Span(start, end));
    }
    spans.sort((_Span a, _Span b) => a.start.compareTo(b.start));
    Duration covered = Duration.zero;
    DateTime? cursor;
    for (final _Span s in spans) {
      if (cursor == null || s.start.isAfter(cursor)) {
        covered += s.end.difference(s.start);
        cursor = s.end;
      } else if (s.end.isAfter(cursor)) {
        covered += s.end.difference(cursor);
        cursor = s.end;
      }
    }

    final double ratio = covered.inMilliseconds / window.inMilliseconds;
    String? offPlanLabel;
    if (hasSemanticSegments) {
      for (final ActivitySegment s in segments) {
        if (!s.interleaved && !_isSemanticAligned(s) && s.primaryLabel != SegmentLabel.unknown) {
          offPlanLabel = s.primaryLabel.wire;
          break;
        }
      }
    }

    AlignmentState coerceOffPlanState(AlignmentState fallback) {
      if (currentState == AlignmentState.planned) {
        return AlignmentState.behindSchedule;
      }
      if (currentState == AlignmentState.behindSchedule) {
        return now.isBefore(windowEnd)
            ? AlignmentState.behindSchedule
            : AlignmentState.missed;
      }
      return fallback;
    }

    // 正在进行且已经存在明确与计划无关的娱乐/分心段：按当前状态合法迁向偏离/滞后。
    if (offPlanLabel != null && now.isBefore(windowEnd) && ratio < coveredRatioOnTrack) {
      return AlignmentJudgment(
        state: coerceOffPlanState(AlignmentState.deviating),
        coveredRatio: ratio,
        reason: 'semantic-off-plan',
        segmentIds: ids,
        offPlanLabel: offPlanLabel,
      );
    }

    if (ratio >= coveredRatioOnTrack) {
      return AlignmentJudgment(
        state: currentState == AlignmentState.deviating
            ? AlignmentState.recovered
            : AlignmentState.onTrack,
        coveredRatio: ratio,
        reason: 'covered',
        segmentIds: ids,
      );
    }

    // 窗还没结束：没覆盖不算偏离（用户可能正准备做）。
    if (now.isBefore(windowEnd)) {
      return AlignmentJudgment(
        state: ratio > 0
            ? coerceOffPlanState(AlignmentState.deviating)
            : AlignmentState.planned,
        coveredRatio: ratio,
        reason: ratio > 0 ? 'partially-covered-in-progress' : 'window-not-due',
        segmentIds: ids,
        offPlanLabel: offPlanLabel,
      );
    }

    // 窗已结束且完全没有活动：missed。
    if (ratio == 0) {
      return AlignmentJudgment(
        state: AlignmentState.missed,
        coveredRatio: 0,
        reason: 'window-elapsed-no-activity',
        segmentIds: ids,
        offPlanLabel: offPlanLabel,
      );
    }

    // 窗已结束且有部分活动但不够：deviating / behindSchedule。
    return AlignmentJudgment(
      state: coerceOffPlanState(AlignmentState.deviating),
      coveredRatio: ratio,
      reason: 'window-elapsed-under-covered',
      segmentIds: ids,
      offPlanLabel: offPlanLabel,
    );
  }

  /// 从一个任务行读计划窗（返回 null = 该任务没有可判定的计划时段）。
  ///
  /// **不在这里读库**：本类保持纯函数，调用方给已取出的时间。
  /// 那样「判定」与「取数」的边界清楚，判定可以穷举测试。
  static bool hasJudgeableWindow(DateTime? plannedStart, DateTime? plannedEnd) =>
      plannedStart != null &&
      plannedEnd != null &&
      plannedEnd.isAfter(plannedStart);
}

class _Span {
  const _Span(this.start, this.end);
  final DateTime start;
  final DateTime end;
}

/// 一个可判定的计划窗（从任务行取出，只含判定需要的三项）。
///
/// **不带标题正文**：判定只需要时间，标题进观察库就是内容泄漏
/// （`AGENTS` §9：日志与观察库不出现用户正文）。
class PlannedWindow {
  const PlannedWindow({
    required this.taskIdRef,
    required this.start,
    required this.end,
    this.isPaused = false,
    this.planLabel,
  });

  final String taskIdRef;
  final DateTime start;
  final DateTime end;

  /// 用户是否显式暂停了该计划（暂停期间不判偏离）。
  final bool isPaused;

  /// 计划名称（仅内存传递供对话上下文使用，不写入观察表）。
  final String? planLabel;

  /// 该窗是否与给定区间有交集。
  bool overlaps(DateTime from, DateTime to) => start.isBefore(to) && end.isAfter(from);
}
