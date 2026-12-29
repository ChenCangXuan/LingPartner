part of 'report_ingest.dart';

/// 一次回收的结果（**一条报告事件一条**；会话级失败也占一条）。
class IngestResult {
  const IngestResult({
    required this.entryId,
    required this.code,
    this.assignmentId,
    this.ownerSessionId,
    this.reportHostId,
    this.reportPersonaKey,
    this.persisted = false,
    this.wokeRouter = false,
    this.askCreated,
    this.detail,
    this.reportedAt,
    this.reportState,
    this.summary,
    this.deliveryRef,
  });

  final String entryId;
  final String code;
  final String? assignmentId;
  final String? ownerSessionId;
  final String? reportHostId;
  final String? reportPersonaKey;
  final bool persisted;
  final bool wokeRouter;
  final String? askCreated;
  final String? detail;
  final DateTime? reportedAt;
  final String? reportState;
  final String? summary;

  /// 持久待投台账中的通知引用；不承载报告正文。
  final String? deliveryRef;

  IngestResult withDeliveryRef(String ref) => IngestResult(
    entryId: entryId,
    code: code,
    assignmentId: assignmentId,
    ownerSessionId: ownerSessionId,
    reportHostId: reportHostId,
    reportPersonaKey: reportPersonaKey,
    persisted: persisted,
    wokeRouter: wokeRouter,
    askCreated: askCreated,
    detail: detail,
    reportedAt: reportedAt,
    reportState: reportState,
    summary: summary,
    deliveryRef: ref,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'entry': entryId,
    'code': code,
    if (assignmentId != null) 'assignmentId': assignmentId,
    if (ownerSessionId != null) 'ownerSessionId': ownerSessionId,
    if (reportHostId != null) 'reportHostId': reportHostId,
    if (reportPersonaKey != null) 'reportPersonaKey': reportPersonaKey,
    'persisted': persisted,
    if (wokeRouter) 'wokeRouter': true,
    if (askCreated != null) 'askCreated': askCreated,
    if (detail != null) 'detail': detail,
    if (reportedAt != null) 'reportedAt': reportedAt!.toIso8601String(),
    if (reportState != null) 'reportState': reportState,
    if (summary != null) 'summary': summary,
  };

  @override
  String toString() => 'IngestResult($entryId, $code)';
}

/// 上一次报告留下的唤醒基线（**进程内内存状态，不持久化**）。
class ReportWakeState {
  const ReportWakeState({
    this.hadPlan = false,
    this.planSignature = '',
    this.blockerNonEmpty = false,
    this.lastDoneCount = 0,
    this.lastWakeAt,
    this.lastWakeSummaryHash = '',
  });

  final bool hadPlan;
  final String planSignature;
  final bool blockerNonEmpty;
  final int lastDoneCount;
  final DateTime? lastWakeAt;
  final String lastWakeSummaryHash;
}

/// 进度报告的唤醒策略（纯函数，契约 `02` §2.5.2 的四条拐点）。
abstract final class ReportWakePolicy {
  static const Duration defaultSyncInterval = Duration(minutes: 10);

  static String signatureOf(List<ReportPlanItem>? plan) {
    if (plan == null || plan.isEmpty) return '';
    final List<String> parts = <String>[
      for (final ReportPlanItem item in plan)
        '${item.id ?? ''}\u0001${item.text}\u0001${item.status}',
    ]..sort();
    return parts.join('\u0002');
  }

  static bool decide({
    required WorkerReport report,
    required ReportWakeState? previous,
    required DateTime now,
    required Duration syncInterval,
  }) {
    if (report.state != ReportState.progress) return true;
    if (report.expectsReply) return true;
    if (report.hasPlan && !(previous?.hadPlan ?? false)) return true;
    if (previous != null &&
        signatureOf(report.plan) != previous.planSignature) {
      return true;
    }
    final bool blockerNonEmpty = (report.blocker ?? '').isNotEmpty;
    if (blockerNonEmpty && !(previous?.blockerNonEmpty ?? false)) return true;
    if (report.doneCount > (previous?.lastDoneCount ?? 0)) {
      final String currentHash = reportSummaryHash(
        report.state.wire,
        report.summary,
      );
      if (previous != null &&
          previous.lastWakeSummaryHash.isNotEmpty &&
          currentHash == previous.lastWakeSummaryHash &&
          signatureOf(report.plan) == previous.planSignature) {
        return false;
      }
      final DateTime? lastWakeAt = previous?.lastWakeAt;
      if (lastWakeAt == null || now.difference(lastWakeAt) >= syncInterval) {
        return true;
      }
    }
    return false;
  }
}
