/// 掌控看板与任务列表的不可变视图模型（契约 `02`、`08` §8.19）。
library;

import 'package:flutter/foundation.dart' show immutable;

import '../work_query.dart' show WorkPageSnapshot;

import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../ui/partner/partner_context_anchor.dart'
    show PartnerContextAnchor, PartnerContextAnchorKind;
import '../deliverable_ingest_helper.dart'
    show partitionDeliverablesAndEngineering;
import '../models/workpad_proof_models.dart';
import '../report_tool.dart' show ReportPlanItem, ReportState;

/// 掌控卡片四色客观状态枚举（绿实心呼吸 / 琥珀空心环 / 语义红实心 / 青蓝实心）。
enum MissionObjectiveStatus {
  /// 进行中（绿实心呼吸）。
  running,

  /// 等你拍板（琥珀空心环）。
  awaitingUser,

  /// 出错 / 失败（语义红实心，必须在看板可见直至「重试」或「我知道了」）。
  failed,

  /// 新交付 / 有结论（青蓝实心）。
  deliveryReady,

  /// 已停下，未汇报（青蓝实心 +「已停下」标签，展示末句摘录供原地续跑）。
  stoppedUnreported,
}

/// 桌面自开会话的外部运行时长与步数观测（可选注入，用于实测指标或单测）。
@immutable
class SessionRuntimeMetric {
  const SessionRuntimeMetric({required this.runtime, required this.stepCount});

  final Duration runtime;
  final int stepCount;
}

/// 掌控看板与任务列表上的单条根事项聚合视图（折叠全部子会话与子代理）。
@immutable
class RootMissionItem {
  const RootMissionItem({
    required this.id,
    this.assignmentId,
    this.rootSessionId,
    required this.isRemote,
    required this.title,
    required this.summary,
    required this.activity,
    required this.workpad,
    required this.proof,
    required this.reviewState,
    required this.mutedOnBoard,
    this.linkedTaskId,
    required this.childSessionCount,
    required this.childPendingAskCount,
    required this.hasPendingAsk,
    required this.updatedAt,
    required this.progressLabel,
    this.lastActivityAt,
    this.hostId,
    this.stopState,
    this.latestReportState,
    this.dispatchFailureCode,
    this.reopenCount = 0,
    this.nextText,
    this.blockerText,
    this.planItems = const <ReportPlanItem>[],
    this.planDoneCount = 0,
    this.planTotalCount = 0,
    this.isStoppedUnreported = false,
    this.lastReplyExcerpt,
    this.latestReportSeq = 0,
    this.isRead = false,
    this.canonicalTargetSessionId,
    this.canonicalTargetTitle,
    this.isHandoffRerouted = false,
    this.presentedDeliverables = const <ProofItem>[],
    this.engineeringProofs = const <ProofItem>[],
  });

  /// 稳定唯一键（`assignment:<id>` 或 `session:<rootSessionId>`）。
  final String id;

  /// 若由手机伙伴派活表建账，则为 `worker_assignments.id`；桌面自开会话为 null。
  final String? assignmentId;

  /// 对应的根会话标识（本机派活为合成 `sessionId`，电脑端为 DSH 根会话 id）。
  final String? rootSessionId;

  /// true 表示电脑端远程事项，false 表示手机本机后台事项。
  final bool isRemote;

  /// 事项主标题。
  final String title;

  /// 面向用户的精炼摘要（白话结论、最新汇报或目标摘要）。
  final String summary;

  /// 归一化活动态：`working` / `waiting` / `idle` / `error`。
  final String activity;

  /// 活目标板快照（总目标、硬约束、已拍板决策）。
  final WorkpadSnapshot workpad;

  /// 合并后的交付成果凭证列表（最多 12 项）。
  final List<ProofItem> proof;

  /// 验收状态（`none` / `pendingReview` / `approved` / `reworkRequested`）。
  final MissionReviewState reviewState;

  /// 是否已被用户从掌控主看板隐藏（`muted_on_board`）。
  final bool mutedOnBoard;

  /// 弱关联的清单任务 id（可空，验收通过或轻任务直达完成时联动勾销）。
  final String? linkedTaskId;

  /// 折叠在其下的子会话与子代理总数。
  final int childSessionCount;

  /// 折叠子会话中当前待处理的阻塞提问/审批条数。
  final int childPendingAskCount;

  /// 根会话或任一折叠子会话当前是否存在待用户处理的阻塞提问/审批。
  final bool hasPendingAsk;

  /// 最近一次更新或汇报时刻。
  final DateTime updatedAt;

  /// 面向用户的一句话进度标签（如「已完成 2/4 步」「待验收」「进行中」）。
  final String progressLabel;

  /// 最近一次真实活动时刻（更新或汇报）；一个可依时刻都没有时为 null。
  ///
  /// [updatedAt] 在无时刻时会回落为快照生成时刻，只适合排序；界面要显示
  /// 「最近一次活动时间」时读这里，取不到就不显示，不拿「此刻」顶替。
  final DateTime? lastActivityAt;

  /// 目标电脑端标识（仅电脑事项非空）。
  final String? hostId;

  /// 派活行停止态（`running` / `requested` / `stopped`，自开会话为 null）。
  final String? stopState;

  /// 最新报告状态线值（`progress` / `completed` / `blocked` / `waiting-human` / `failed`）。
  final String? latestReportState;

  /// 链路态派发失败码（仅失败行非空）。
  final String? dispatchFailureCode;

  /// 打回返工重开次数。
  final int reopenCount;

  /// 最近一步「下一步」提示（可空）。
  final String? nextText;

  /// 最近一步「当前卡点」提示（可空）。
  final String? blockerText;

  /// 报告给的计划清单（逐项，闭集四态）；没报计划时为空表。
  ///
  /// 详情页「计划与卡点」段直接渲染这份，不再另造数据源；看板卡片只读
  /// [planDoneCount] / [planTotalCount] 两个计数。
  final List<ReportPlanItem> planItems;

  /// 计划已完成项数与总项数。
  final int planDoneCount;
  final int planTotalCount;

  /// 是否已收敛为「已停下，未汇报」终态（不标完成，供用户原地回复续跑）。
  final bool isStoppedUnreported;

  /// 停下未汇报时的模型最后回复摘录（供掌控卡片展示续跑语境）。
  final String? lastReplyExcerpt;

  /// 当前最新报告序号（供 `MissionAck` 双端已读水位线比对）。
  final int latestReportSeq;

  /// 是否已被掌控页 / 远控页 / 电脑端任一处已读或处置（独立于客观状态轴）。
  final bool isRead;

  /// 换壳解析后的最新目标根会话 id（供快车道直发电脑端）。
  final String? canonicalTargetSessionId;

  /// 最新目标根会话展示标题（用于输入框上方明确提示发送落点）。
  final String? canonicalTargetTitle;

  /// 当前是否已经历续跑换壳（用于输入框上方明确注明已切至新会话）。
  final bool isHandoffRerouted;

  /// 当轮面向用户的真交付物（0–4 项，图片/文档/页面/附件直挂卡片预览）。
  final List<ProofItem> presentedDeliverables;

  /// 底层工程明细凭证（`gate` / `commit` / `note`，下沉详情页底部默认折叠）。
  final List<ProofItem> engineeringProofs;

  /// 是否处于出错/失败态。
  bool get isFailed =>
      dispatchFailureCode != null ||
      activity == 'error' ||
      latestReportState == ReportState.failed.wire;

  /// 是否处于待用户查看新交付状态。
  bool get isPendingReview => reviewState == MissionReviewState.pendingReview;

  /// 是否已由用户确认完成。
  bool get isApproved => reviewState == MissionReviewState.approved;

  /// 是否处于续跑修改中。
  bool get isReworkRequested =>
      reviewState == MissionReviewState.reworkRequested;

  /// 当轮有效面向用户交付物（兼容旧单测直接传 `proof` 构造的情况）。
  List<ProofItem> get effectivePresentedDeliverables =>
      presentedDeliverables.isNotEmpty
      ? presentedDeliverables
      : partitionDeliverablesAndEngineering(proof).deliverables;

  /// 有效工程明细列表（兼容旧单测直接传 `proof` 构造的情况）。
  List<ProofItem> get effectiveEngineeringProofs => engineeringProofs.isNotEmpty
      ? engineeringProofs
      : partitionDeliverablesAndEngineering(proof).engineering;

  /// 客观状态四色点分类（与 [isRead] 独立正交）。
  MissionObjectiveStatus get objectiveStatus {
    if (isFailed) return MissionObjectiveStatus.failed;
    if (hasPendingAsk || activity == 'waiting') {
      return MissionObjectiveStatus.awaitingUser;
    }
    if (isStoppedUnreported) return MissionObjectiveStatus.stoppedUnreported;
    if (isPendingReview) return MissionObjectiveStatus.deliveryReady;
    if (isRunning) return MissionObjectiveStatus.running;
    return MissionObjectiveStatus.deliveryReady;
  }

  /// 是否仍处于终态（已完成、失败、出错或已停下）。
  bool get isTerminal {
    if (isPendingReview || isStoppedUnreported || isFailed) return true;
    if (latestReportState == ReportState.completed.wire ||
        latestReportState == ReportState.failed.wire) {
      return true;
    }
    if (stopState == 'stopped') return true;
    return activity == 'idle' && !hasPendingAsk;
  }

  /// 是否处于活跃推进中（正在运行、等待答复或已发起续跑且未落终态）。
  bool get isRunning {
    if (isPendingReview || isApproved || isStoppedUnreported || isFailed) {
      return false;
    }
    if (stopState == 'stopped') return false;
    if (latestReportState == ReportState.completed.wire ||
        latestReportState == ReportState.failed.wire) {
      return false;
    }
    if (activity == 'working' || activity == 'waiting') return true;
    if (stopState == 'running' || stopState == 'requested') return true;
    return false;
  }

  /// 构造「问伙伴」专用引用锚点（纯 `@[Quote]`，零预设追问词）。
  PartnerContextAnchor toContextAnchor() {
    final String targetId = assignmentId ?? rootSessionId ?? id;
    final String badge = isFailed
        ? '出错'
        : (isStoppedUnreported
              ? '已停下'
              : (isPendingReview ? '新交付' : (isRemote ? '电脑任务' : '手机任务')));
    final StringBuffer fallback = StringBuffer();
    if (workpad.hasMeaningfulObjective) {
      fallback.write('目标：${workpad.objective}');
    }
    if (summary.trim().isNotEmpty) {
      if (fallback.isNotEmpty) fallback.write('\n');
      fallback.write('进展：${summary.trim()}');
    }
    if (proof.isNotEmpty) {
      if (fallback.isNotEmpty) fallback.write('\n');
      fallback.write(
        '交付凭证：${proof.map((ProofItem p) => '${p.label}(${p.value})').join('、')}',
      );
    }
    return PartnerContextAnchor(
      kind: PartnerContextAnchorKind.mission,
      targetId: targetId,
      badgeLabel: badge,
      title: title,
      subtitle: progressLabel,
      fallbackSnapshot: fallback.isEmpty ? null : fallback.toString(),
    );
  }
}

/// 掌控看板全量快照（四类主分桶 + 隐藏桶）。
@immutable
class MissionBoardSnapshot {
  const MissionBoardSnapshot({
    this.work,
    this.stillAuthorized,
    this._needsYouAsks = const [],
    this._pendingReviewMissions = const [],
    this._runningMissions = const [],
    this._archivedOrDoneMissions = const [],
    this._mutedMissions = const [],
  });

  final bool Function()? stillAuthorized;
  bool get _visible => stillAuthorized?.call() ?? true;

  static const MissionBoardSnapshot empty = MissionBoardSnapshot();

  /// Replaces only the work-first projection and keeps the legacy sections
  /// unchanged. The cockpit uses this to keep one authoritative work source
  /// while compatibility cards continue to refresh from the board aggregator.
  MissionBoardSnapshot withWork(WorkPageSnapshot? nextWork) =>
      MissionBoardSnapshot(
        work: nextWork,
        stillAuthorized: stillAuthorized,
        needsYouAsks: _needsYouAsks,
        pendingReviewMissions: _pendingReviewMissions,
        runningMissions: _runningMissions,
        archivedOrDoneMissions: _archivedOrDoneMissions,
        mutedMissions: _mutedMissions,
      );

  /// Work summaries carry no legacy approval, completion or stop actions.
  final WorkPageSnapshot? work;

  /// 需要用户立即拍板或答复的阻塞项（含来自已隐藏会话的阻塞审批）。
  final List<HostAskEntry> _needsYouAsks;
  List<HostAskEntry> get needsYouAsks => _visible ? _needsYouAsks : const [];

  /// 已产出成果、等待用户确认完成或打回修改的根事项。
  final List<RootMissionItem> _pendingReviewMissions;
  List<RootMissionItem> get pendingReviewMissions =>
      _visible ? _pendingReviewMissions : const [];

  /// 正在推进中（或挂起等待答复）的根事项。
  final List<RootMissionItem> _runningMissions;
  List<RootMissionItem> get runningMissions =>
      _visible ? _runningMissions : const [];

  /// 已验收、已完成、已停止或出错的历史根事项。
  final List<RootMissionItem> _archivedOrDoneMissions;
  List<RootMissionItem> get archivedOrDoneMissions =>
      _visible ? _archivedOrDoneMissions : const [];

  /// 被用户标记为「不在看板显示」的根事项。
  final List<RootMissionItem> _mutedMissions;
  List<RootMissionItem> get mutedMissions =>
      _visible ? _mutedMissions : const [];

  /// 主看板可见的全部根事项（待验收 → 进行中 → 已完成/历史）。
  List<RootMissionItem> get allVisibleMissions =>
      List<RootMissionItem>.unmodifiable(<RootMissionItem>[
        ...pendingReviewMissions,
        ...runningMissions,
        ...archivedOrDoneMissions,
      ]);

  /// 含隐藏项在内的全部根事项。
  List<RootMissionItem> get allMissions =>
      List<RootMissionItem>.unmodifiable(<RootMissionItem>[
        ...pendingReviewMissions,
        ...runningMissions,
        ...archivedOrDoneMissions,
        ...mutedMissions,
      ]);

  /// 需要用户关注的条目总数（阻塞提问 + 待验收成果）。
  int get pendingCount => needsYouAsks.length + pendingReviewMissions.length;

  /// 主看板是否有任何可见内容。
  bool get isEmpty =>
      (work?.page().total ?? 0) == 0 &&
      needsYouAsks.isEmpty &&
      pendingReviewMissions.isEmpty &&
      runningMissions.isEmpty &&
      archivedOrDoneMissions.isEmpty;
}

/// 看板直操动作的统一返回结果。
@immutable
class MissionActionResult {
  const MissionActionResult({
    required this.ok,
    required this.outcome,
    this.message,
    this.linkedTaskUpdated = false,
  });

  final bool ok;
  final String outcome;
  final String? message;
  final bool linkedTaskUpdated;
}
