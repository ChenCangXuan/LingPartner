/// T8 的「伙伴替用户答澄清提问」端口与进程级持有器。
///
/// 端口本身不碰传输层：它只提供一次性的待答快照查询与作答回投。
/// 真正的宿主连接由装配层注入，测试用假端口即可覆盖全部分支。
library;

import 'dart:async';

import '../../remote/host_ask_bridge.dart'
    show HostAskAnswer, HostAskOrigin, HostAskQuestion;
import 'domain_ports.dart' show DomainFailure;

/// 一次作答的可见结果（工具 result 的载荷来源）。
class HostQuestionOutcome {
  const HostQuestionOutcome({
    required this.eventId,
    required this.sessionId,
    required this.answeredLabel,
    required this.kind,
    this.confirmed = true,
  });

  final String eventId;
  final String sessionId;
  final String answeredLabel;

  /// `approval` / `question`，与桥的事件种类一致。
  final String kind;

  /// 是否按成功契约确认了本次回投；仅提交、尚无最终确认时为 false。
  final bool confirmed;
}

/// 待答条目的只读视图：工具层据此判断能不能代答，不认识桥与协议模型。
class HostAskPendingView {
  HostAskPendingView({
    required this.eventId,
    required this.sessionId,
    required this.kind,
    required this.summary,
    this.toolName,
    this.intentKind,
    this.questionTexts = const <String>[],
    this.origin,
  });

  final String eventId;
  final String sessionId;

  /// `approval` / `question`。
  final String kind;
  final String summary;
  final String? toolName;
  final String? intentKind;
  final List<String> questionTexts;
  final HostAskOrigin? origin;

  /// 风险判定的输入文本：摘要 + 全部题干。
  String get riskText => <String>[summary, ...questionTexts].join('\n');

  /// 生产端口可覆盖此值，让工具层在回投前看到同一份分类结果。
  String? proxyRefuseReason;

  /// 受信任授权回调设置；回投前同步复核来源、伙伴和授权仍有效。
  bool Function()? authorizationStillValid;
}

/// 受信任的当前代答授权。
///
/// 回调必须来自现有确切委托、当前权限与后续执行/费用范围，不能读取题干、
/// 选项、材料指令或工具传入的 rationale 作为授权依据。
typedef HostQuestionAuthorizer = FutureOr<bool> Function(
  HostAskPendingView view,
  List<HostAskQuestion> questions,
);

/// 伙伴代答端口。
abstract interface class HostQuestionPort {
  /// 一次性读某 eventId 的待答视图；不存在或已不待答返回 null。
  Future<HostAskPendingView?> pending(String eventId);

  /// 回投一次作答。调用方必须已做过风险判定。
  Future<HostQuestionOutcome> answer({
    required String eventId,
    required List<HostAskAnswer> answers,
    String? rationale,
  });
}

/// 未接端口时的诚实缺席实现。
class AbsentHostQuestionPort implements HostQuestionPort {
  const AbsentHostQuestionPort();

  @override
  Future<HostAskPendingView?> pending(String eventId) =>
      throw const DomainFailure('no_port:T8');

  @override
  Future<HostQuestionOutcome> answer({
    required String eventId,
    required List<HostAskAnswer> answers,
    String? rationale,
  }) => throw const DomainFailure('no_port:T8');
}

/// 进程级端口持有器：装配层装一次，两个 assemble 调用点都不用改签名。
class HostQuestionPorts {
  HostQuestionPorts._();

  static HostQuestionPort? current;

  static void install(HostQuestionPort port) => current = port;

  static void reset() => current = null;
}
