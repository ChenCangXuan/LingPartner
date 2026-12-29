part of 'host_ask_bridge.dart';

/// 一条宿主请求的来源绑定。
///
/// [bridge] 指向收下它的桥实例，[connection] 指向当时的活动客户端，
/// [hostId] / [accountScope] 来自已登录连接，[capturedAt] 是本机首次收下
/// 请求的时刻，[epoch] 随桥重新绑定递增。
/// 这些值只在进程内用于拒绝旧源、旧桥和旧连接，不进入协议或数据库。
final class HostAskOrigin {
  const HostAskOrigin({
    required this.bridge,
    required this.connection,
    required this.hostId,
    required this.accountScope,
    required this.capturedAt,
    required this.epoch,
  });

  final Object bridge;
  final Object? connection;
  final String hostId;
  final String accountScope;
  final DateTime capturedAt;
  final int epoch;
}

/// 入桥时生成的应答核验凭据。
///
/// 桥在收到请求时立即调用绑定器；到真正回投前再调用 [verify]。实现必须在
/// 异步核对结束后复查连接、账号与工作状态，任何等待期间的变化都返回 false。
abstract interface class HostAskResponseBinding {
  Future<bool> verify();
}

/// 为一条新收下的宿主请求建立可复查的应答绑定。
typedef HostAskRequestBinder =
    HostAskResponseBinding Function(HostAskRequest request);

final class _DeniedHostAskResponseBinding implements HostAskResponseBinding {
  const _DeniedHostAskResponseBinding();

  @override
  Future<bool> verify() async => false;
}

/// 回答的一条内容：问题 id + 选中的选项标签（+ 自填文本）。
class HostAskAnswer {
  const HostAskAnswer({
    required this.questionId,
    this.selected = const <String>[],
    this.custom,
  });

  final String questionId;
  final List<String> selected;
  final String? custom;
}

extension _HostAskRequestIdentity on HostAskBridge {
  bool _sameRequest(HostAskRequest a, HostAskRequest b) {
    if (a.eventId != b.eventId ||
        a.sessionId != b.sessionId ||
        a.kind != b.kind ||
        a.toolName != b.toolName ||
        a.reason != b.reason ||
        a.questions.length != b.questions.length) {
      return false;
    }
    final HostAskOrigin? ao = a.origin;
    final HostAskOrigin? bo = b.origin;
    if (ao == null || bo == null) {
      if (ao != bo) return false;
    } else if (!identical(ao.bridge, bo.bridge) ||
        ao.epoch != bo.epoch ||
        !identical(ao.connection, bo.connection) ||
        ao.hostId != bo.hostId ||
        ao.accountScope != bo.accountScope) {
      return false;
    }
    for (int i = 0; i < a.questions.length; i++) {
      final HostAskQuestion aq = a.questions[i];
      final HostAskQuestion bq = b.questions[i];
      if (aq.id != bq.id ||
          aq.question != bq.question ||
          aq.header != bq.header ||
          aq.detail != bq.detail ||
          aq.multiSelect != bq.multiSelect ||
          aq.intentKind != bq.intentKind ||
          aq.options.length != bq.options.length) {
        return false;
      }
      for (int j = 0; j < aq.options.length; j++) {
        if (aq.options[j].label != bq.options[j].label ||
            aq.options[j].description != bq.options[j].description) {
          return false;
        }
      }
    }
    return true;
  }
}

/// 宿主发来的待答请求只有两类（审批 / 提问）。
///
/// 这不是第二套审批类型：它只是「事件从哪个 waterfall 来」的判别式，层级与
/// 呈现面分别由 [HostAskRequest.layer] / [HostAskRequest.surface] 给出。
enum HostAskKind {
  /// `approval/request`：一次敏感工具调用等你批准。
  approval('approval'),

  /// `user-questions/request`：宿主侧 agent 的澄清提问。
  question('question');

  const HostAskKind(this.wire);

  final String wire;
}

/// 提问卡片上的一个选项（宿主原文只做透传，措辞由伙伴侧卡片重写）。
class HostAskOption {
  const HostAskOption({required this.label, this.description});

  final String label;
  final String? description;
}

/// 提问卡片上的一个问题。
class HostAskQuestion {
  const HostAskQuestion({
    required this.id,
    required this.question,
    this.header,
    this.detail,
    this.options = const <HostAskOption>[],
    this.multiSelect = false,
    this.intentKind,
  });

  final String id;
  final String question;
  final String? header;
  final String? detail;
  final List<HostAskOption> options;
  final bool multiSelect;

  /// 提问意图类别（原始事件 `intent.kind`，如 `plan-review`）。
  ///
  /// 伙伴代答的风险判定要看它：执行审批永远不许代答，而提问是否高危
  /// 还会结合题干判断。这里只做中立透传，不解释语义。
  final String? intentKind;
}

/// 一条待答请求的中立视图（不含宿主原始协议帧）。
class HostAskRequest {
  const HostAskRequest({
    required this.eventId,
    required this.sessionId,
    required this.kind,
    required this.receivedAt,
    this.toolName,
    this.reason,
    this.questions = const <HostAskQuestion>[],
    this.origin,
  });

  /// 幂等键：宿主重投同一请求时该值不变（waterfall 语义）。
  final String eventId;
  final String sessionId;
  final HostAskKind kind;
  final DateTime receivedAt;

  /// 执行审批才有：这次要跑的工具名。
  final String? toolName;

  /// 执行审批才有：宿主给的批准理由（可能为空）。
  final String? reason;

  /// 澄清提问才有：问题列表（可多个）。
  final List<HostAskQuestion> questions;

  /// 生产桥收下这条请求时的连接与桥来源；测试构造可为空。
  final HostAskOrigin? origin;

  /// 审批层级（复用 `lib/writechain/approval_layers.dart` 的三层闭集）。
  ApprovalLayer get layer => switch (kind) {
    HostAskKind.approval => ApprovalLayer.executionApproval,
    HostAskKind.question => ApprovalLayer.clarification,
  };

  /// 呈现面（复用 `lib/writechain/approval_router.dart` 的一一映射）。
  ApprovalSurface get surface => ApprovalRouter.surfaceFor(layer);

  /// 伙伴口吻的一句话（**不搬运宿主原文格式**，也不声称已执行）。
  String get summary => switch (kind) {
    HostAskKind.approval => '这次要跑 ${toolName ?? '一个工具'}，需要你批准',
    HostAskKind.question =>
      questions.isEmpty ? '有个问题要问你' : questions.first.question,
  };
}

/// 一条待答请求的处置状态。
enum HostAskStatus {
  /// 宿主还在等你的回答。
  pending('pending'),

  /// 已经答过（本次回投已得到宿主成功契约）。
  answered('answered'),

  /// 已提交，但提交期间出现取消事件，缺少最终确认。
  submitted('submitted'),

  /// 这条已经失效：宿主撤回、别处答了、或轮次被取消。
  ///
  /// 桥在取消事件到达时就把这张直接出集（见 [HostAskBridge.entries] 的说明），
  /// 界面上基本看不到「失效卡」，所以这个值主要出现在预览样例与历史断言里。
  expired('expired');

  const HostAskStatus(this.wire);

  final String wire;
}

/// 卡片条目：请求 + 状态 + 用户答了什么（只用于回显，不进报告链）。
class HostAskEntry {
  const HostAskEntry({
    required this.request,
    this.status = HostAskStatus.pending,
    this.answeredLabel,
  });

  final HostAskRequest request;
  final HostAskStatus status;

  /// 用户答了什么（审批是「允许一次」/「拒绝」，提问是选项标签或自填）。
  final String? answeredLabel;

  /// 还等着用户点的那种状态。
  bool get isPending => status == HostAskStatus.pending;

  HostAskEntry copyWith({HostAskStatus? status, String? answeredLabel}) =>
      HostAskEntry(
        request: request,
        status: status ?? this.status,
        answeredLabel: answeredLabel ?? this.answeredLabel,
      );
}

/// 提问意图类别的中立透传：原始 `intent.kind` 不是字符串就不认。
String? _intentKindOf(UserQuestion q) {
  final Object? kind = q.intent?['kind'];
  return kind is String && kind.isNotEmpty ? kind : null;
}

/// 回投器：把一次作答送回宿主。
///
/// 生产实现是 [DshHostAskResponder]（转 `DshClient`）；测试与「未连宿主」
/// 场景注入别的实现即可，桥本身不认识 `DshClient`。`Future<void>` 正常完成
/// 是唯一成功契约；业务拒绝或无法确认必须抛错，不能靠返回值约定。
typedef HostAskResponder = Future<void> Function(
  HostAskRequest request,
  ApprovalDecision? decision,
  List<HostAskAnswer> answers,
);

/// 一次桥内提交的实际结果。
enum HostAskSubmitResult {
  /// 请求已不待答、已有提交在途、连接已更换或桥已销毁，本次没有发送。
  ignored,

  /// 已发出提交，但期间收到取消事件，缺少最终确认。
  submitted,

  /// 已按成功契约完成本次回投。
  answered,
}

/// 把回答转成 `DshClient.respondApproval` / `answerQuestion` 的回投器。
class DshHostAskResponder {
  const DshHostAskResponder(this.client);

  final DshClient client;

  Future<void> call(
    HostAskRequest request,
    ApprovalDecision? decision,
    List<HostAskAnswer> answers,
  ) {
    return switch (request.kind) {
      HostAskKind.approval => client.respondApproval(
        ApprovalRequest(
          eventId: request.eventId,
          sessionId: request.sessionId,
          toolName: request.toolName ?? 'tool',
          reason: request.reason,
        ),
        decision ?? ApprovalDecision.reject,
      ),
      HostAskKind.question => client.answerQuestion(
        UserQuestionRequest(
          eventId: request.eventId,
          sessionId: request.sessionId,
          questions: <UserQuestion>[
            for (final HostAskQuestion q in request.questions)
              UserQuestion(
                id: q.id,
                question: q.question,
                header: q.header,
                detail: q.detail,
                multiSelect: q.multiSelect,
              ),
          ],
        ),
        <QuestionAnswer>[
          for (final HostAskAnswer a in answers)
            QuestionAnswer(
              a.questionId,
              selected: a.selected,
              custom: a.custom,
            ),
        ],
      ),
    };
  }
}

/// 便捷工厂：按 `DshClient` 建桥。
///
/// [clientProvider] 返回 null（还没连上宿主）时返回 null——调用方据此
/// 「不建桥、不造卡」，界面不崩。
HostAskBridge? hostAskBridgeFor({
  required DshClient? Function() clientProvider,
  DateTime Function()? clock,
  void Function(String eventId, String answerSummary)? onAnswered,
}) {
  final DshClient? client = clientProvider();
  if (client == null) return null;
  return HostAskBridge(
    events: client.hostEvents,
    responder: DshHostAskResponder(client).call,
    pendingSeed: () => client.mux.pendingRequests,
    clock: clock,
    onAnswered: onAnswered,
  );
}
