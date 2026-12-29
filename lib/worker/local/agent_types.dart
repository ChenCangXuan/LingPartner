/// 手机 Worker 执行器的公共类型（契约 `02` §2.1.1、§2.3；`01` §1.1.4）。
///
/// 移植自 `C:\Projects\SymNex\lib\services\ai\agent\` 的 `agent_loop.dart` /
/// `tool_call_executor.dart` / `agent_tool.dart` 三份，**只取循环骨架与工具调度**：
/// 不取它的笔记生成管线、不取它的人格段、不取它的 `json_repair` 依赖。
///
/// 与 SymNex 的四处必要差异（都是契约要求，不是取舍）：
/// 1. 入口是 `LocalWorkerExecutor.run(AssignmentRequest) -> Future<Report>`（`02` 对外接口表）；
/// 2. 工具面是手机 38 个语义工具（`06` §6.3），不是它的笔记工具；
/// 3. 报告的出口是 `report_to_orchestrator` 的五态（`02` §2.5），不是自由文本；
/// 4. 模型通道复用壳侧 `RouterModelClient`（`lib/router/model_client.dart`），
///    **不新建第二条模型通道**——单一真源（`00` §0.5 I5）。
library;

import '../../router/model_request.dart' show ModelContentPart;
import '../report_tool.dart';

/// 派给手机 Worker 的一条活。
///
/// 字段与 `create_assignment` 的参数表对应（`02` §2.4.1），另加执行期需要的两个
/// 身份：`assignmentId`（伙伴库行 id）与 `sessionId`（DSH 会话 id）。
/// **两者不可混用**（`02` §2.4.3）：前者是后续 stop / inspect 的键，后者是 wire 身份。
class AssignmentRequest {
  const AssignmentRequest({
    required this.assignmentId,
    required this.sessionId,
    required this.title,
    required this.description,
    this.instructions,
    this.personaKey = '',
    this.maxRounds,
    this.deadline,
    this.userContentParts = const <ModelContentPart>[],
  });

  /// 伙伴库里的派活行 id。
  final String assignmentId;

  /// 壳侧为这条工作线生成的会话 id。
  final String sessionId;

  /// 这条工作线的短名（≤80 字符，`02` §2.4.1）。
  final String title;

  /// 要做什么、交付什么（≤600 字符，**不是报告**）。
  final String description;

  /// 具体指令正文，随首条消息投给 Worker。
  final String? instructions;

  /// 人格键。**执行器不读它**——Worker 不带人格（`02` §2.3）；
  /// 留字段只为让调用方把上下文一次交全，避免「归属靠猜」。
  final String personaKey;

  /// 可选 ReAct 轮数上限；为 null（默认）时不机械截断，由截止时刻与语义死循环断路器收敛。
  final int? maxRounds;

  /// 有界截止时刻。超过即中止本轮（`02` §2.13 的「超时不是成功」同源纪律）。
  final DateTime? deadline;

  /// 本轮随用户消息透传的多模态内容块（如手机端图片附件），供手机 Worker 视觉理解。
  final List<ModelContentPart> userContentParts;

  /// 投给模型的首条指令正文：`instructions` 优先，空则退回 `description`。
  String get promptText {
    final String body = (instructions ?? '').trim();
    return body.isEmpty ? description.trim() : body;
  }

  /// 参数是否合法（与 `CreateAssignmentRequest.validate` 同一口径，`02` §2.4.1）。
  List<String> validate() {
    final List<String> errors = <String>[];
    if (assignmentId.trim().isEmpty) errors.add('missing_assignment_id');
    if (sessionId.trim().isEmpty) errors.add('missing_session_id');
    if (title.trim().isEmpty) {
      errors.add('missing_title');
    } else if (title.length > 80) {
      errors.add('title_too_long:${title.length}>80');
    }
    if (description.trim().isEmpty) {
      errors.add('missing_description');
    } else if (description.length > 600) {
      errors.add('description_too_long:${description.length}>600');
    }
    if (maxRounds != null && maxRounds! < 1) errors.add('bad_max_rounds');
    return errors;
  }
}

/// 一次执行的结论（`LocalWorkerExecutor.run` 的返回值）。
///
/// 它**不是** `WorkerReport`：报告是「交给派活方的结论」，本类型还带执行期的
/// 事实（轮数、工具调用数、耗时、失败码），供壳侧诊断与 `WorkerOutputGuard` 判定。
/// 两者不合并的理由：`WorkerReport` 的三参数是闭集（`02` §2.5.1），
/// 往里塞诊断字段就是给报告契约开第四个参数。
class Report {
  const Report({
    required this.state,
    required this.summary,
    this.expectsReply = false,
    this.plan,
    this.next,
    this.blocker,
    this.rounds = 0,
    this.toolCallCount = 0,
    this.reportCalls = 0,
    this.elapsedMs = 0,
    this.failureCode,
    this.assignmentId = '',
    this.sessionId = '',
  });

  final ReportState state;
  final String summary;
  final bool expectsReply;

  /// 计划项 / 下一步 / 卡点（`02` §2.5.1 的三项可选扩展）。
  ///
  /// 本机 Worker 与宿主侧同源：这里原样带出去，落库由派活流程写进
  /// `host_session_reports`，掌控板与详情页因此两边看到同一份进度。
  final List<ReportPlanItem>? plan;
  final String? next;
  final String? blocker;

  /// 实际跑过的轮数。
  final int rounds;

  /// 本轮内工具调用次数（含报告工具本身）。
  final int toolCallCount;

  /// 报告工具被成功调用的次数。0 表示这一轮没有出口——由 `WorkerOutputGuard` 判失败。
  final int reportCalls;

  final int elapsedMs;

  /// 失败时的稳定码（`text_without_report` / `empty_turn` / `model_error:*` 等）。
  final String? failureCode;

  final String assignmentId;
  final String sessionId;

  bool get isTerminal => state.isTerminal;

  /// 转成报告契约的形状（`02` §2.5.1 的三参数闭集）。
  WorkerReport toWorkerReport() => WorkerReport(
    state: state,
    summary: summary,
    expectsReply: expectsReply,
    plan: plan,
    next: next,
    blocker: blocker,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'state': state.wire,
    'summary': summary,
    if (expectsReply) 'expects_reply': true,
    'rounds': rounds,
    'toolCallCount': toolCallCount,
    'reportCalls': reportCalls,
    'elapsedMs': elapsedMs,
    if (failureCode != null) 'failureCode': failureCode,
    if (assignmentId.isNotEmpty) 'assignmentId': assignmentId,
    if (sessionId.isNotEmpty) 'sessionId': sessionId,
  };

  /// 构造一条失败报告。
  static Report failure(
    String code, {
    required String summary,
    AssignmentRequest? request,
    int rounds = 0,
    int toolCallCount = 0,
    int reportCalls = 0,
    int elapsedMs = 0,
  }) => Report(
    state: ReportState.failed,
    summary: summary,
    rounds: rounds,
    toolCallCount: toolCallCount,
    reportCalls: reportCalls,
    elapsedMs: elapsedMs,
    failureCode: code,
    assignmentId: request?.assignmentId ?? '',
    sessionId: request?.sessionId ?? '',
  );
}

/// 中止信号（用户取消 / 截止时刻到）。
///
/// 与 SymNex 的同名类语义一致：只置位，不抛；循环在每个可中断点自查。
class AbortSignal {
  bool _aborted = false;

  bool get aborted => _aborted;

  void abort() => _aborted = true;
}

/// 一条工具结果消息（回填进模型上下文的那一条）。
class ToolResultMessage {
  const ToolResultMessage({
    required this.toolCallId,
    required this.toolName,
    required this.content,
    required this.isError,
  });

  final String toolCallId;
  final String toolName;
  final String content;
  final bool isError;
}

/// 一轮循环的停因（闭集）。
enum AgentStopReason {
  /// 模型不再调工具，本轮自然结束。
  completed,

  /// 报告工具成功调用（终态）。
  reported,

  /// 到轮数上限。
  maxRounds,

  /// 需要把手机交还用户（`handoff`）。
  awaitingUserInput,

  /// 被中止（用户取消）。
  aborted,

  /// 到截止时刻（`02` §2.4.5）。
  ///
  /// 与 [aborted] 分开：中止是**用户**叫停，截止是**上界**到了。两者都中止执行，
  /// 但落报告时停因不同（`aborted` / `deadline_exceeded`），运维要能分开数。
  deadlineExceeded,

  /// 模型通道或执行器出错。
  error;

  bool get isClean => this == completed || this == reported;
}

/// 执行期事件（给壳侧日志与界面步骤流用，不参与模型上下文）。
sealed class AgentEvent {
  const AgentEvent();
}

/// 一轮开始。
class AgentStartEvent extends AgentEvent {
  const AgentStartEvent({required this.channel});

  final String channel;
}

/// 某一轮开始。
class TurnStartEvent extends AgentEvent {
  const TurnStartEvent(this.round);

  final int round;
}

/// 某一轮结束。
class TurnEndEvent extends AgentEvent {
  const TurnEndEvent({
    required this.round,
    required this.toolCallCount,
    required this.hasReport,
  });

  final int round;
  final int toolCallCount;
  final bool hasReport;
}

/// 一次工具调用开始。
class ToolExecutionStartEvent extends AgentEvent {
  const ToolExecutionStartEvent({
    required this.toolCallId,
    required this.toolName,
    required this.arguments,
  });

  final String toolCallId;
  final String toolName;
  final Map<String, Object?> arguments;
}

/// 一次工具调用结束。
class ToolExecutionEndEvent extends AgentEvent {
  const ToolExecutionEndEvent({
    required this.toolCallId,
    required this.toolName,
    required this.isError,
    this.error,
  });

  final String toolCallId;
  final String toolName;
  final bool isError;
  final String? error;
}

/// 本轮结束。
class AgentEndEvent extends AgentEvent {
  const AgentEndEvent({
    required this.stopReason,
    required this.rounds,
    this.errorCode,
  });

  final AgentStopReason stopReason;
  final int rounds;
  final String? errorCode;
}

/// 执行期错误（只带稳定码，不带异常正文——`09` 证据纪律）。
class AgentErrorEvent extends AgentEvent {
  const AgentErrorEvent(this.code);

  final String code;
}
