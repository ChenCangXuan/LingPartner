part of 'report_inbox_feed.dart';

extension _ReportInboxOfferOps on ReportInboxFeed {
  /// 把一条已落库结果翻成带人格与来源身份的注意力条目。
  bool _offerReport({
    required IngestResult result,
    required _Pending pending,
    required String? reportState,
    required bool terminal,
    required bool urgent,
    required String? sourceLabel,
  }) {
    final String? assignmentId = result.assignmentId;
    final String head = assignmentId == null
        ? '工作线报告已到'
        : '工作线 $assignmentId 报告已到（${terminal ? '终态' : '进度'}）';
    final String text = ReportInboxDigest.build(
      head: head,
      stateLabel: ReportInboxDigest.stateLabel(reportState),
      body: result.summary,
      sourceLabel: sourceLabel,
      reportedAt: result.reportedAt,
      fact: DigestFact(
        summary: result.summary ?? '',
        state: reportState ?? '',
        originKey: result.entryId,
        askCreated: (result.askCreated ?? '').trim().isNotEmpty,
      ),
    );
    return inbox.offer(
      AttentionItem(
        id: result.entryId,
        kind: terminal
            ? AttentionKind.workerReportTerminal
            : AttentionKind.workerReportProgress,
        text: text,
        reportHostId: result.reportHostId,
        personaKey: personaKey,
        reportState: reportState,
        arrivedAt: pending.arrivedAt,
        urgent: urgent,
        sourceSessionId: result.ownerSessionId,
        reportSummary: result.summary,
        onSettled: _settleCallbackFor(result),
      ),
    );
  }
}
