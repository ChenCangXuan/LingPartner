/// T8 伙伴代答的风险分类与端口实现。
///
/// 工具层和端口层共用同一份逐题分类；授权只接受受信任回调，且在真正回投
/// 前重新核对题目、全部答案和当前授权，失败时绝不调用回投器。
library;

import '../../remote/host_ask_bridge.dart'
    show HostAskAnswer, HostAskEntry, HostAskQuestion, HostAskSubmitResult;
import 'domain_ports.dart' show DomainFailure;
import 'host_question_intent.dart' show HostQuestionProxyPlan, planForEntry;
import 'host_question_ports.dart'
    show
        HostAskPendingView,
        HostQuestionAuthorizer,
        HostQuestionOutcome,
        HostQuestionPort;

/// 伙伴不许替用户答的高危词（闭集，命中任一即拒）。
///
/// 这里说的是「钱、不可逆、对外」三类后果；命中即拒，不做语义解释。
const List<String> kHighRiskQuestionWords = <String>[
  '资金',
  '转账',
  '付款',
  '支付',
  '汇款',
  '删除',
  '清空',
  '格式化',
  '对外发送',
  '发布',
  '推送',
  '上传',
  '不可逆',
  '覆盖',
  '卸载',
];

/// 题干是否命中高危词。纯函数，便于表驱动单测。
bool isHighRiskQuestion(String text) {
  for (final String word in kHighRiskQuestionWords) {
    if (text.contains(word)) return true;
  }
  return false;
}

/// 这条待答是否允许伙伴代答。
bool canProxy(HostAskPendingView view) =>
    refuseReason(view) == null && view.proxyRefuseReason == null;

/// 不允许代答时给工具的稳定码；允许时返回 null。
String? refuseReason(HostAskPendingView view) {
  if (view.kind == 'approval') return 'forbidden:execution_approval';
  if (isHighRiskQuestion(view.riskText)) return 'forbidden:high_risk_question';
  return null;
}

/// 把桥的待答条目收敛成工具可读的只读视图。
HostAskPendingView? pendingViewOf(List<HostAskEntry> entries, String eventId) {
  for (final HostAskEntry entry in entries) {
    if (entry.request.eventId != eventId || !entry.isPending) continue;
    String? resolvedIntent;
    for (final HostAskQuestion q in entry.request.questions) {
      if (q.intentKind != null && q.intentKind!.isNotEmpty) {
        resolvedIntent = q.intentKind;
        break;
      }
    }
    return HostAskPendingView(
      eventId: entry.request.eventId,
      sessionId: entry.request.sessionId,
      kind: entry.request.kind.wire,
      summary: entry.request.summary,
      toolName: entry.request.toolName,
      intentKind: resolvedIntent,
      origin: entry.request.origin,
      questionTexts: <String>[
        for (final HostAskQuestion q in entry.request.questions) q.question,
      ],
    );
  }
  return null;
}

/// 端口的生产实现：快照查条目、受信任授权、校验答案后回投。
class HostQuestionPortImpl implements HostQuestionPort {
  HostQuestionPortImpl({
    required this.snapshot,
    this.responder,
    this.submitter,
    this.authorize,
  }) : assert(responder != null || submitter != null);

  /// 一次性取当前待答条目（由装配层从协调层取，不在这里建订阅）。
  final List<HostAskEntry> Function() snapshot;

  /// 兼容既有装配与测试的 `Future<void>` 成功契约回投口。
  final Future<void> Function(
    String eventId,
    List<HostAskAnswer> answers,
    String? answeredLabel,
  )?
  responder;

  /// 生产装配用的结果回投口；与 [responder] 二选一。
  final Future<HostAskSubmitResult> Function(
    String eventId,
    HostAskEntry expectedEntry,
    List<HostAskAnswer> answers,
    String? answeredLabel,
  )?
  submitter;

  /// 当前确切委托与权限、后续执行和费用范围的可信来源；空即未授权。
  final HostQuestionAuthorizer? authorize;

  @override
  Future<HostAskPendingView?> pending(String eventId) async {
    final List<HostAskEntry> entries = snapshot();
    final HostAskPendingView? view = pendingViewOf(entries, eventId);
    if (view == null) return null;
    final HostAskEntry? entry = _entryFor(entries, eventId);
    if (entry == null) return null;
    final HostQuestionProxyPlan plan = planForEntry(view, entry);
    view.proxyRefuseReason = await _refusalReason(view, plan);
    return view;
  }

  @override
  Future<HostQuestionOutcome> answer({
    required String eventId,
    required List<HostAskAnswer> answers,
    String? rationale,
  }) async {
    final List<HostAskEntry> entries = snapshot();
    final HostAskEntry? entry = _entryFor(entries, eventId);
    if (entry == null) throw const DomainFailure('not_found');
    final HostAskPendingView? view = pendingViewOf(entries, eventId);
    if (view == null) throw const DomainFailure('not_found');
    final HostQuestionProxyPlan plan = planForEntry(view, entry);
    final String? reason = await _refusalReason(view, plan);
    if (reason != null) throw DomainFailure(reason);
    final String? answerError = plan.validateAnswers(answers);
    if (answerError != null) throw DomainFailure(answerError);
    if (!_samePending(entry, view)) {
      throw const DomainFailure('not_pending');
    }
    final List<HostAskAnswer> accepted = plan.orderedAnswers(answers);
    final String answeredLabel = _answeredLabelOf(accepted);

    bool confirmed = true;
    if (submitter != null) {
      final HostAskSubmitResult result = await submitter!(
        eventId,
        entry,
        accepted,
        answeredLabel,
      );
      if (result == HostAskSubmitResult.ignored) {
        throw const DomainFailure('not_pending');
      }
      confirmed = result == HostAskSubmitResult.answered;
    } else {
      await responder!(eventId, accepted, answeredLabel);
    }
    return HostQuestionOutcome(
      eventId: eventId,
      sessionId: view.sessionId,
      answeredLabel: answeredLabel,
      kind: view.kind,
      confirmed: confirmed,
    );
  }

  Future<String?> _refusalReason(
    HostAskPendingView view,
    HostQuestionProxyPlan plan,
  ) async {
    final String? hardReason = refuseReason(view);
    if (hardReason != null) return hardReason;
    if (!plan.canProxy) return plan.reason ?? 'forbidden:no_clear_answer_basis';
    final HostQuestionAuthorizer? authority = authorize;
    if (authority == null) return 'forbidden:no_current_delegation';
    try {
      final bool allowed = await authority(view, <HostAskQuestion>[
        for (final item in plan.subquestions) item.question,
      ]);
      if (!allowed || view.authorizationStillValid?.call() == false) {
        return 'forbidden:no_current_delegation';
      }
      return null;
    } on Object {
      return 'forbidden:no_current_delegation';
    }
  }

  bool _samePending(HostAskEntry expected, HostAskPendingView view) {
    final List<HostAskEntry> entries = snapshot();
    final HostAskEntry? current = _entryFor(entries, view.eventId);
    if (!identical(current, expected)) return false;
    return view.authorizationStillValid?.call() != false;
  }

  static HostAskEntry? _entryFor(List<HostAskEntry> entries, String eventId) {
    for (final HostAskEntry entry in entries) {
      if (entry.request.eventId == eventId && entry.isPending) return entry;
    }
    return null;
  }
}

/// 选项标签 + 自填文本拼成一句可回显的作答。
String _answeredLabelOf(List<HostAskAnswer> answers) {
  final List<String> labels = <String>[];
  for (final HostAskAnswer answer in answers) {
    labels.addAll(answer.selected);
    if (answer.custom != null && answer.custom!.trim().isNotEmpty) {
      labels.add(answer.custom!.trim());
    }
  }
  return labels.isEmpty ? '已作答' : labels.join('、');
}
