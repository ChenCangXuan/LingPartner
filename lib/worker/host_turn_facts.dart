/// 同轮事实：观察端与回收端共用的唯一一份「这一轮到底发生了什么」。
///
/// 观察器在 turn/start、turn/end、工具调用、审批与交付事件上把素材攒进
/// [ObserverTurnTrace]，收口时压成不可变的 [HostTurnFacts]；空闲核查、报告回收链
/// 与观察兜底只读这份事实，不再各自拿停止时刻、报告到达时刻或上一轮残留去推。
///
/// ## 三条硬口径
///
/// - **缺证据就是未知，不是零**：缺起点、缺终点、终点早于起点一律给 null，
///   绝不折算成 `Duration.zero` 去套短轮特例。
/// - **所有结束方式都收口**：completed / error / blocked / max-tokens /
///   interrupted / 人工叫停都写同一种事实，`_facts` 不留上一轮的残留。
/// - **报告自身不算干活**：报告工具调用单独计 [HostTurnFacts.reportOnlyCalls]，
///   业务工具才计 [HostTurnFacts.businessToolCalls]；判据全在 [HostTurnFactsRule]。
library;

import '../router/attention_inbox.dart';
import 'host_session_observer_utils.dart' show observerClipBody, observerStampOf;
import '../router/event_batch.dart' show AttentionKind;
import 'report_tool.dart' show ReportState;

/// 一轮的观察素材（进程内内存，不落盘、不跨轮复用）。
class ObserverTurnTrace {
  ObserverTurnTrace({
    required this.turn,
    required this.startSeq,
    this.startedAt,
  });

  /// 轮次号（宿主给的 turn 计数）。
  final int turn;

  /// turn/start 的真实事件序号；0 = 这一轮没见到起点。
  final int startSeq;

  /// turn/start 的事件时间；缺了它就不做时长判定。
  final DateTime? startedAt;

  /// 这一轮里除报告工具之外的工具调用次数（含无法归类的嵌套调用）。
  int toolCalls = 0;

  /// 这一轮里报告工具自身的调用次数（不算业务工具）。
  int reportCalls = 0;

  /// 这一轮已经通过报告工具报过终态（completed / failed）。
  bool sawTerminalReport = false;

  /// 这一轮出现过 deliverables/presented（有交付物）。
  bool delivered = false;

  /// 这一轮出现过 approval/asked（有待处理请求）。
  bool approvalAsked = false;

  /// 这一轮出现过 approval/decided（用户亲自批过）。
  bool approvalDecided = false;

  /// 最后一条非空助手文本（原样保留，收口时再裁）。
  String? lastAssistantText;

  /// 这一轮里认不出归属的事件条数（命名空间不认识，见
  /// [ObserverEventEvidence.knownNamespaces]）。
  ///
  /// **它不是零**意味着「有没有交付 / 有没有待审批」这两件事本进程判不了：
  /// 这些事实靠事件类型置旗，类型认不出来时旗恒假——若照旧按旗判，就会把
  /// 「可能交了东西」的一轮当成纯短轮静默掉。
  int unclassifiedEvents = 0;
}

/// 事件证据的可信边界。
///
/// 观察端只对已知命名空间里的事件做归类；认不出的命名空间（宿主改名、新事件）
/// 一律记 [ObserverTurnTrace.unclassifiedEvents]，判据随后拒绝「纯短轮」。
/// 方向是多投一条，而不是把可能有交付的一轮静默掉。
abstract final class ObserverEventEvidence {
  /// 本进程认得的日志事件命名空间（前缀，含斜杠）。
  ///
  /// 取自仓内实际事件样本：`tool/*`、`session/*`、`settings/*`、`subagent/*`、
  /// `user/*`、`turn/*`、`inbox/*`，以及单独归类的 `approval/*`、
  /// `deliverables/*`（这两族在观察器里各自置旗）。
  static const List<String> knownNamespaces = <String>[
    'approval/',
    'deliverables/',
    'inbox/',
    'session/',
    'settings/',
    'subagent/',
    'tool/',
    'turn/',
    'user/',
  ];

  /// 这条事件的命名空间认得吗。
  static bool isKnown(String type) {
    for (final String prefix in knownNamespaces) {
      if (type.startsWith(prefix)) return true;
    }
    return false;
  }
}

/// 会话收口后留存的同轮事实（进程内内存，有界 FIFO）。
class HostTurnFacts {
  const HostTurnFacts({
    required this.hostId,
    required this.sessionId,
    required this.turn,
    required this.startSeq,
    required this.endSeq,
    required this.startedAt,
    required this.endedAt,
    required this.endKind,
    required this.businessToolCalls,
    required this.reportOnlyCalls,
    required this.sawTerminalReport,
    required this.delivered,
    this.unclassifiedEvents = 0,
    required this.approvalAsked,
    required this.approvalDecided,
    required this.lastReplyText,
  });

  final String hostId;
  final String sessionId;
  final int turn;

  /// turn/start 的真实序号；0 = 起点未知。
  final int startSeq;

  /// turn/end 的真实序号；0 = 还没收口。
  final int endSeq;

  final DateTime? startedAt;
  final DateTime? endedAt;

  /// turn/end 的 kind 原值（completed / error / blocked / human_abort …）。
  final String endKind;

  final int businessToolCalls;
  final int reportOnlyCalls;
  final bool sawTerminalReport;
  final bool delivered;
  final bool approvalAsked;

  /// 这一轮里命名空间认不出的事件条数（>0 即「交付/审批」两项事实不可信）。
  final int unclassifiedEvents;
  final bool approvalDecided;
  final String? lastReplyText;

  /// 从本轮素材收口成不可变事实（观察器唯一入口：所有结束方式都走这里）。
  factory HostTurnFacts.fromTrace({
    required ObserverTurnTrace trace,
    required String hostId,
    required String sessionId,
    required int endSeq,
    required DateTime endedAt,
    required String endKind,
  }) => HostTurnFacts(
    hostId: hostId,
    sessionId: sessionId,
    turn: trace.turn,
    startSeq: trace.startSeq,
    endSeq: endSeq,
    startedAt: trace.startedAt,
    endedAt: endedAt,
    endKind: endKind,
    businessToolCalls: trace.toolCalls,
    reportOnlyCalls: trace.reportCalls,
    sawTerminalReport: trace.sawTerminalReport,
    delivered: trace.delivered,
    approvalAsked: trace.approvalAsked,
    approvalDecided: trace.approvalDecided,
    lastReplyText: trace.lastAssistantText,
    unclassifiedEvents: trace.unclassifiedEvents,
  );

  bool get settled => endSeq > 0;

  bool get endedNormally => endKind == 'completed';

  bool get hasTrustedSpan =>
      settled && startSeq > 0 && startedAt != null && endedAt != null;

  /// 可信时长：缺起点、缺终点或终点早于起点一律 null（未知），**绝不当作零**。
  Duration? get trustedElapsed {
    if (!hasTrustedSpan) return null;
    final Duration d = endedAt!.difference(startedAt!);
    return d.isNegative ? null : d;
  }

  /// 事件序号是否落在这一轮里；起点未知时一律 false（不许跨轮取用）。
  bool containsSeq(int seq) =>
      startSeq > 0 && seq > startSeq && (!settled || seq <= endSeq);

  /// 同轮身份（诊断与幂等键用，不含正文）。
  String get identity => '$hostId#$sessionId#$turn#$startSeq-$endSeq';
}

/// 同轮事实上的唯一判据。
abstract final class HostTurnFactsRule {
  /// 纯短轮上限：严格小于 30 秒才算。
  static const Duration shortRoundLimit = Duration(seconds: 30);

  /// 这一轮是不是「纯短轮」。
  ///
  /// 六个条件缺一不可：已收口、正常结束、有可信时长且严格短于上限、
  /// 没有业务工具、没有交付、没有待处理请求。报告自身（[HostTurnFacts.reportOnlyCalls]）
  /// 不算业务工具；无法归类的嵌套调用算业务工具。任一条不成立都**不是**短轮，
  /// 证据不足按未知处理，继续既有分流。
  static bool isPureShortRound(HostTurnFacts facts, {String? reportState}) {
    if (reportState != null && reportState != ReportState.completed.wire) {
      return false;
    }
    if (!facts.settled || !facts.endedNormally) return false;
    final Duration? elapsed = facts.trustedElapsed;
    if (elapsed == null) return false;
    if (elapsed >= shortRoundLimit) return false;
    if (facts.businessToolCalls != 0) return false;
    // 交付与审批这两项靠事件类型置旗：这一轮里有认不出命名空间的事件时，
    // 旗恒假并不代表「没交付、没待审批」，只是没看懂——按未知处理，不判短轮。
    if (facts.unclassifiedEvents > 0) return false;
    if (facts.delivered || facts.approvalAsked) return false;
    return true;
  }
}

/// 完成事实的成文与投递：观察器只负责凑齐输入与收件箱。
///
/// 投摘要层（observationSegment），不叫醒 Router——这条事实的价值是让收件箱
/// 不断档，不是抢占对话。
bool offerCompletionFact({
  required AttentionInbox inbox,
  required HostTurnFacts facts,
  required String sessionId,
  required String title,
  required DateTime at,
  int limit = 600,
}) {
  final String head = '会话《$title》这一轮做完了（${observerStampOf(at)}）';
  final String? body = observerClipBody(
    facts.lastReplyText,
    limit - head.length - 1,
  );
  final String text = body == null ? '$head，没有留下文字说明。' : '$head：$body';
  return inbox.offerText(
    id: 'completion-fact-$sessionId-${facts.endSeq}',
    kind: AttentionKind.observationSegment,
    text: text,
    arrivedAt: at,
  );
}

/// 空闲核查项的投递（契约 02 §2.12.1；仅经收件箱投递，不直接构造注意力项）。
///
/// 放在本文件是为了给观察器腾出棘轮余量：它没有第二个生产调用者。
bool hostSessionIdleCheckOffer({
  required AttentionInbox inbox,
  required String id,
  required String text,
  required DateTime arrivedAt,
  String? reportState,
}) {
  return inbox.offerText(
    id: id,
    kind: AttentionKind.observationSegment,
    text: text,
    reportState: reportState,
    arrivedAt: arrivedAt,
    urgent: true,
  );
}
