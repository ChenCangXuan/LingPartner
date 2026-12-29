part of 'report_inbox_feed.dart';

/// 把手机本地 Worker 的终态报告或失败事件投递进共享注意力收件箱。
bool _deliverLocalReport({
  required String assignmentId,
  required String sessionId,
  required String title,
  required ReportState state,
  required String summary,
  required DateTime at,
  AttentionInbox? inbox,
}) {
  if (!state.wakesRouter) return false;
  final String body = summary.trim();
  final String head = body.startsWith('派发到电脑端失败')
      ? '电脑工作线 $assignmentId（$title）派发失败'
      : '手机工作线 $assignmentId（$title）报告已到（终态）';
  final String text = ReportInboxDigest.build(
    head: head,
    stateLabel: ReportInboxDigest.stateLabel(state.wire),
    body: body,
    sourceLabel: null,
    reportedAt: at,
    fact: DigestFact(
      summary: body,
      state: state.wire,
      originKey: 'local-report-$assignmentId-${at.microsecondsSinceEpoch}',
    ),
  );
  return (inbox ?? AttentionInbox.instance).offer(
    AttentionItem(
      id: 'local-report-$assignmentId-${at.microsecondsSinceEpoch}',
      kind: AttentionKind.workerReportTerminal,
      text: text,
      reportState: state.wire,
      arrivedAt: at,
      sourceSessionId: sessionId,
      reportSummary: body,
    ),
  );
}
