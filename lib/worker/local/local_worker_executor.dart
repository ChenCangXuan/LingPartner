/// 手机 Worker 执行器入口（契约 `01` §1.1.4 的接口表、`02` §2.3、`02` §2.5）。
///
/// ## 入口只有这一个
///
/// `01` §1.1.4 把 `LocalWorkerExecutor.run(AssignmentRequest) -> Future<Report>`
/// 写成对外接口；`02` §2.3 说手机 Worker 是「壳内 Dart agent loop，只调 App 工具
/// API，无执行环境」。两句话合起来的意思：**手机侧没有第二条执行路径**，模型
/// 能做的只有本注册表里的 38 个工具 + 报告工具（`00` §0.5 I7）。
///
/// ## 本类不装配依赖
///
/// 载体、规则库、账号库都由调用方传进来（`lib/main.dart` 或测试）。执行器自己
/// new 一个 `PhoneCarrier`，就会在测试里悄悄连上真机通道，而那种失败表现为
/// 「测试超时」，不是「你写错了」。
///
/// ## 收尾三道判定
///
/// 1. 模型报了终态 → `Report(state)` 原样返回。
/// 2. 模型没报但有自由文本 → `WorkerOutputGuard` 判 `text_without_report`，
///    折成 `failed` 且 `failureCode` 带码（`02` §2.5.6）。
/// 3. 模型连话都没说 → `empty_turn`。
///
/// 三种都**不抛**：报告是交付物，抛异常等于让上游收到一个空回复。
library;

import 'dart:async';

import '../../core/config/router_settings.dart';
import '../../router/model_client.dart';
import '../../router/process_model_client.dart';
import '../report_tool.dart';
import '../worker_prompt.dart';
import 'agent_loop.dart';
import 'agent_types.dart';
import 'local_tool.dart';
import 'report_local_tool.dart';

/// 端口层 `stopMode` 的取值：执行器侧被中止时对外暴露。
///
/// 执行器内部用 [AgentStopReason.aborted] 记停因，端口层不认识这个枚举，
/// 读到本常量即把这次派活如实报成「用户取消」。为什么单独给一个值：
/// 本地工作线此前只有 `local-state-only`（只关准入、不打断执行），有了取消
/// 令牌后要能区分「循环真的中止了」与「仅置停但执行仍在收尾」。
const String kLocalAbortedStopMode = 'local-aborted';

/// 一次派活的执行结果与过程指标。
///
/// [Report] 已经是契约形状（`02` §2.5）；这里只多带循环侧的计数，供报告落库
/// 与证据复核用——它们不进 `Report.toJson()` 的契约字段。
class LocalWorkerRun {
  const LocalWorkerRun({
    required this.report,
    required this.stopReason,
    required this.events,
  });

  final Report report;
  final AgentStopReason stopReason;

  /// 循环事件（`02` §2.5.4 的会话事件流）。调用方可选择转发或丢弃。
  final List<AgentEvent> events;

  /// 端口层 `stopMode`：只有被中止才给值，其余停因一律 null。
  ///
  /// 返回常量而不是直接暴露 [AgentStopReason]，是为了让端口层不必认识
  /// 执行器枚举；null 表示「这次不是取消」，别让它被当成某种 stopMode 上透。
  String? get stopMode =>
      stopReason == AgentStopReason.aborted ? kLocalAbortedStopMode : null;
}

/// 手机 Worker 执行器。
class LocalWorkerExecutor {
  LocalWorkerExecutor({
    required this.tools,
    this.modelClient,
    this.settings,
    this.promptBuilder = const WorkerPromptBuilder(),
    this.toolExecution = ToolExecutionMode.parallel,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// 工具清单：38 个语义工具 + 报告工具。**报告工具由本类自己补上**，
  /// 调用方只交注册表（`PhoneToolRegistry.tools`）。
  final List<LocalTool> tools;

  /// 模型通道。为空时走 [ProcessModelClient]（壳侧进程级缓存）。
  final RouterModelClient? modelClient;

  /// 读模型配置用。为空且 [modelClient] 也为空时，执行器直接回 `failed`。
  final RouterSettings? settings;

  final WorkerPromptBuilder promptBuilder;
  final ToolExecutionMode toolExecution;
  final DateTime Function() _clock;

  /// 跑一次派活（`01` §1.1.4 的对外签名）。
  Future<Report> run(AssignmentRequest request) async =>
      (await runDetailed(request)).report;

  /// 同 [run]，但把循环事件与停因也带出来（证据与调试用）。
  ///
  /// [onEvent] 在事件发生的**当下**回调（不是事后从 [LocalWorkerRun.events] 里读）。
  /// 取证要的是分段耗时——建连多久、首次工具调用多久、判失败多久——只有当场
  /// 打时间戳才拿得到；事后读列表时所有事件的时刻都已经过去了。
  ///
  /// [signal] 原样透传给循环，执行器不自己造令牌：取消时机只有上层知道
  /// （用户点停 / 端口层判定），这里只负责把中止停因如实带出来。
  Future<LocalWorkerRun> runDetailed(
    AssignmentRequest request, {
    void Function(AgentEvent event)? onEvent,
    AbortSignal? signal,
  }) async {
    final DateTime startedAt = _clock();
    final List<AgentEvent> events = <AgentEvent>[];

    final List<String> problems = request.validate();
    if (problems.isNotEmpty) {
      return LocalWorkerRun(
        report: Report.failure(
          'bad_assignment',
          summary: '派活参数不合法：${problems.join('、')}',
          request: request,
        ),
        stopReason: AgentStopReason.error,
        events: events,
      );
    }

    final RouterModelClient? client = await _resolveClient();
    if (client == null) {
      return LocalWorkerRun(
        report: Report.failure(
          ProcessModelClient.kUnavailableCode,
          summary: '模型通道不可用：先到设置页配置模型服务与 API Key。',
          request: request,
          elapsedMs: _clock().difference(startedAt).inMilliseconds,
        ),
        stopReason: AgentStopReason.error,
        events: events,
      );
    }

    WorkerReport? lastReport;
    final LocalTool reportTool = buildReportTool(
      onReport: (WorkerReport report) => lastReport = report,
    );
    // 报告工具排在最后：模型先看业务工具，最后看到「怎么交付」。
    final List<LocalTool> allTools = <LocalTool>[...tools, reportTool];

    final String systemPrompt = promptBuilder.build();
    final LocalAgentLoop loop = LocalAgentLoop(client: client);
    final List<ModelContentPart> initialParts =
        request.userContentParts.isEmpty
            ? const <ModelContentPart>[]
            : <ModelContentPart>[
                if (request.promptText.isNotEmpty)
                  ModelContentPart.text(request.promptText),
                ...request.userContentParts,
              ];
    final AgentLoopResult result = await loop.run(
      <ModelMessage>[
        ModelMessage.user(request.promptText, parts: initialParts),
      ],
      config: AgentLoopConfig(
        systemPrompt: systemPrompt,
        tools: allTools,
        maxRounds: request.maxRounds,
        toolExecution: toolExecution,
        // 截止时刻是**执行器的时钟**判的，所以把同一个 clock 交下去：
        // 两处各取一次 `DateTime.now` 会在测试注入假时钟时对不上。
        deadline: request.deadline,
        clock: _clock,
      ),
      signal: signal,
      onEvent: (AgentEvent event) async {
        events.add(event);
        onEvent?.call(event);
      },
    );

    final int elapsedMs = _clock().difference(startedAt).inMilliseconds;
    final WorkerReport? report = result.lastReport ?? lastReport;
    final String? guardCode = WorkerOutputGuard.check(
      reportCalls: result.reportCalls,
      freeText: result.lastFreeText,
    );

    return LocalWorkerRun(
      report: _toReport(
        request: request,
        result: result,
        report: report,
        guardCode: guardCode,
        elapsedMs: elapsedMs,
      ),
      stopReason: result.stopReason,
      events: events,
    );
  }

  /// 把循环结果折成契约报告（`02` §2.5、§2.5.6）。
  Report _toReport({
    required AssignmentRequest request,
    required AgentLoopResult result,
    required WorkerReport? report,
    required String? guardCode,
    required int elapsedMs,
  }) {
    if (report != null && guardCode == null) {
      return Report(
        state: report.state,
        summary: report.summary,
        expectsReply: report.expectsReply,
        plan: report.plan,
        next: report.next,
        blocker: report.blocker,
        rounds: result.rounds,
        toolCallCount: result.toolCallCount,
        reportCalls: result.reportCalls,
        elapsedMs: elapsedMs,
        assignmentId: request.assignmentId,
        sessionId: request.sessionId,
      );
    }

    // 没有可用的报告：按 `02` §2.5.6 如实降级（I8「降级要如实」）。
    //
    // 停因优先于出口纪律：`WorkerOutputGuard` 判的是「这一轮说完了却没报告」，
    // 只在循环正常收尾（completed）时才成立。撞轮数上限、被中止、模型通道出错时，
    // 真正的信息是停因本身——报 `empty_turn` 会把「轮数不够」误诊成「模型什么都没说」。
    final String code = result.stopReason == AgentStopReason.completed
        ? (guardCode ?? _stopCode(result))
        : _stopCode(result);
    return Report.failure(
      code,
      summary: _failureSummary(code, result),
      request: request,
      rounds: result.rounds,
      toolCallCount: result.toolCallCount,
      reportCalls: result.reportCalls,
      elapsedMs: elapsedMs,
    );
  }

  static String _stopCode(AgentLoopResult result) {
    final String? errorCode = result.errorCode;
    if (errorCode != null && errorCode.isNotEmpty) return errorCode;
    return switch (result.stopReason) {
      AgentStopReason.maxRounds => 'max_rounds',
      AgentStopReason.deadlineExceeded => 'deadline_exceeded',
      AgentStopReason.aborted => 'aborted',
      AgentStopReason.awaitingUserInput => 'awaiting_user_input',
      AgentStopReason.error => 'agent_error',
      AgentStopReason.completed => 'missing_report',
      AgentStopReason.reported => 'missing_report',
    };
  }

  static String _failureSummary(String code, AgentLoopResult result) {
    return switch (code) {
      'text_without_report' =>
        '本轮给出了结论但没有调用 report_to_orchestrator，按契约不算交付。'
            '下一轮请直接用报告工具交付。',
      'empty_turn' => '本轮没有任何输出（既没有工具调用也没有文本）。',
      'max_rounds' => '达到轮数上限（${result.rounds} 轮）仍未给出结论。',
      'deadline_exceeded' =>
        '已到截止时刻，执行在第 ${result.rounds} 轮前中止。'
            '需要继续请重新派活（可带上新的截止时刻）。',
      'aborted' => '本轮被取消。',
      'awaiting_user_input' => '工具声明了本轮终结，但没有给出终态报告。',
      _ => '执行未产出报告（停因 ${result.stopReason.name}，码 $code）。',
    };
  }

  Future<RouterModelClient?> _resolveClient() async {
    final RouterModelClient? injected = modelClient;
    if (injected != null) return injected;
    final RouterSettings? settings = this.settings;
    if (settings == null) return null;
    return ProcessModelClient.ensure(settings);
  }
}
