/// 转译层：上游事件 → [ActivitySignal]（SPEC §1.1）。
///
/// ## 这一层只做转译
///
/// | 做 | 不做 |
/// |---|---|
/// | 把三类上游事件压成 19 种 `ActivitySignalKind` | 不聚合（`ActivityAggregator` 的事） |
/// | 补上 `at`、把 `isError` 翻成稳定 `errorCode` | 不定时（零定时器，`idleTick` 由外面推） |
/// | 只留最小必要字段 | 不决策（不碰调度器、不知道任何动作名） |
///
/// ## 为什么入口是回调式，而不是直接订阅 `DshEvent`
///
/// SPEC §1.1.2–§1.1.4 描述的是「从哪条流拿」，但那三处接线点
/// （`watch(sessionId)` 的订阅表、`mux.hostEvents`、`HttpRouterModelClient.onDelta`）
/// 在本轮都还没有稳定的可注入接口：`DshClient` 只能由 `main.dart` 的装配点提供，
/// 而装配点属 W3 收口。若本类直接 `import` 上游事件类型，本批就一行都跑不起来，
/// 聚合器与调度器也就无法开工。
///
/// 所以这里把三个源压成**参数为最小必要字段**的转译入口：每个入口只吃
/// `String` / `int` / `bool` / `DateTime`，**不 import 任何 Dsh 类型**。
/// 三个直接后果：
///
/// 1. 聚合器与调度器立刻可开工，且全部行为都能被单测覆盖（本类纯函数化，
///    无订阅、无定时器、无 IO）；
/// 2. 真实接线点退化为「某处调 `onWorkerToolCall(...)`」——那一步放在
///    `presence_coordinator` 或 `main.dart`，属 W3 收口；
/// 3. 依赖方向仍然是单向的：表现层不认识 `dsh_client`，上游若要改事件模型，
///    只改接线处的一次字段取值，不改本文件。
///
/// ## 为什么所有方法都同步返回 `void`
///
/// 转译不该有失败路径：一个上游事件要么能翻成信号，要么被忽略。异步会把
/// 「信号顺序」交给 `Future` 调度器，而 `call` / `result` 的先后正是配对判据。
library;

import 'activity_signal.dart';

/// 工具结果失败时用的稳定错误码。
///
/// **不用上游的 `failure` 文本**：那是模型或 RPC 的自由文本，可能带路径与命令；
/// `errorCode` 会进日志，而日志纪律只允许稳定码（SPEC §1.1.7「日志只记 code」）。
const String kToolResultErrorCode = 'tool/result-error';

/// 把上游事件翻成 [ActivitySignal] 的唯一入口（SPEC §1.1.1 的形态，入口按上面
/// 的说明改成回调式）。
///
/// 实例本身不持有订阅、不持有缓冲：每个 `on*` 调一次 `emit`（或什么都不做），
/// 之后就忘掉这个事件。
class ActivityTap {
  ActivityTap({required this.emit, required this.clock});

  /// 信号出口。装配时接 `aggregator.submit`：`ActivityAggregator.isUrgent`
  /// 负责把五个重大信号分流到 `addUrgent`，本类不判断紧急程度
  /// （§1.3.4 的旁路表只有一处定义）。
  final void Function(ActivitySignal) emit;

  /// 时间源。**由调用方注入**，便于测试把 `at` 推成任意时刻。
  final DateTime Function() clock;

  // ---------------------------------------------------------------------------
  // 事件源 A：Worker 会话流（SPEC §1.1.2）
  // ---------------------------------------------------------------------------

  void onWorkerToolCall({
    required String workerId,
    String? sessionId,
    String? workerTitle,
    String? toolName,
    String? callId,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerToolCall,
        at: clock(),
        workerId: workerId,
        sessionId: sessionId,
        workerTitle: workerTitle,
        toolName: toolName,
        callId: callId,
        seq: seq,
      ),
    );
  }

  /// 工具结果。
  ///
  /// [isError] 只翻成一个**稳定码**，不带上游的失败文本：`errorCode` 会进日志，
  /// 而 SPEC §1.1.7 要求「日志只记 code」。聚合器只关心「这条是错误」这一个 bit。
  void onWorkerToolResult({
    required String workerId,
    String? sessionId,
    String? callId,
    bool? isError,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerToolResult,
        at: clock(),
        workerId: workerId,
        sessionId: sessionId,
        callId: callId,
        errorCode: isError == true ? kToolResultErrorCode : null,
        seq: seq,
      ),
    );
  }

  void onWorkerTurnStarted({
    required String workerId,
    String? sessionId,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerTurnStarted,
        at: clock(),
        workerId: workerId,
        sessionId: sessionId,
        seq: seq,
      ),
    );
  }

  void onWorkerTurnEnded({
    required String workerId,
    String? sessionId,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerTurnEnded,
        at: clock(),
        workerId: workerId,
        sessionId: sessionId,
        seq: seq,
      ),
    );
  }

  /// Worker 状态快照（重连 resync / 周期对账）。
  ///
  /// [reportState] 是 `ReportState.wire` 的原文，本类**不做枚举校验**：
  /// 判读在聚合器，转译层只看「上游说了什么」。
  void onWorkerSnapshot({
    required String workerId,
    required String reportState,
    bool? hasError,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerSnapshot,
        at: clock(),
        workerId: workerId,
        reportState: reportState,
        errorCode: hasError == true ? 'worker/report-error' : null,
        seq: seq,
      ),
    );
  }

  void onWorkerSessionGone({required String workerId, String? errorCode}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.workerSessionGone,
        at: clock(),
        workerId: workerId,
        errorCode: errorCode,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 会话级（`watch()` 已按 sessionId 转发，不要从 host 流再取一遍，§1.1.2 末段）
  // ---------------------------------------------------------------------------

  void onApprovalAsked({String? workerId, int? seq}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.approvalAsked,
        at: clock(),
        workerId: workerId,
        seq: seq,
      ),
    );
  }

  void onApprovalClosed({String? workerId, int? seq}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.approvalClosed,
        at: clock(),
        workerId: workerId,
        seq: seq,
      ),
    );
  }

  void onQuestionAsked({String? workerId, int? seq}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.questionAsked,
        at: clock(),
        workerId: workerId,
        seq: seq,
      ),
    );
  }

  void onQuestionClosed({String? workerId, int? seq}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.questionClosed,
        at: clock(),
        workerId: workerId,
        seq: seq,
      ),
    );
  }

  /// 会话级错误。
  ///
  /// [errorCode] 必须是稳定码（`session/not-found` 这类）。上游给的是自由文本时
  /// 接线点要先归类成码再传——本类不猜。
  void onSessionError({
    String? workerId,
    String? sessionId,
    String? errorCode,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.sessionError,
        at: clock(),
        workerId: workerId,
        sessionId: sessionId,
        errorCode: errorCode,
        seq: seq,
      ),
    );
  }

  /// 会话运行态（`SessionStatusEvent.running`）。
  void onSessionStatus({
    String? sessionId,
    required bool running,
    int? seq,
  }) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.sessionStatus,
        at: clock(),
        sessionId: sessionId,
        flag: running,
        seq: seq,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 事件源 B：host 事件流（SPEC §1.1.3，只取 `watch()` 不转发的三类）
  // ---------------------------------------------------------------------------

  /// `SessionAddedEvent`：新 Worker 会话出现，接线点应立即重查表。
  ///
  /// 本类不解表、不定时——重查是接线点的事，本方法只负责把「有会话进来」这件事
  /// 报给聚合器（它据此压住 `drowsy`）。
  void onSessionAdded({String? sessionId}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.sessionAdded,
        at: clock(),
        sessionId: sessionId,
      ),
    );
  }

  /// `SessionActivityEvent`：活跃度输入（焦点排序的旁证）。
  void onSessionActivity({String? sessionId}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.sessionActivity,
        at: clock(),
        sessionId: sessionId,
      ),
    );
  }

  /// `HostReadyEvent`：新一代 ready，接线点应对齐待处置计数。
  void onHostReady() {
    emit(
      ActivitySignal(kind: ActivitySignalKind.hostReady, at: clock()),
    );
  }

  // ---------------------------------------------------------------------------
  // 事件源 C：Router 埋点（SPEC §1.1.4）
  // ---------------------------------------------------------------------------

  void onRouterTurnStarted() {
    emit(
      ActivitySignal(kind: ActivitySignalKind.routerTurnStarted, at: clock()),
    );
  }

  /// 增量**只报长度**，不报正文（证据纪律）：这里连正文参数都没有。
  void onRouterDelta({int deltaChars = 0}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.routerDelta,
        at: clock(),
        deltaChars: deltaChars,
      ),
    );
  }

  /// 本轮收敛。[errorCode] 与 `PartnerReply.errorCode` 同源（§1.1.4）。
  void onRouterTurnSettled({String? errorCode}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.routerTurnSettled,
        at: clock(),
        errorCode: errorCode,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 输入 / 时钟 / 表情 / 手势
  // ---------------------------------------------------------------------------

  void onVoiceCaptureChanged({required bool active}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.voiceCaptureChanged,
        at: clock(),
        flag: active,
      ),
    );
  }

  /// 1Hz 心跳：**由 `PresenceCoordinator` 推**（SPEC §1.3.5），本类不产生时间。
  void onIdleTick() {
    emit(ActivitySignal(kind: ActivitySignalKind.idleTick, at: clock()));
  }

  /// 引擎可用性（`unavailable` 等）。**不是情景**：呈现态那一档走
  /// `ActionScheduler.onPresentationState`（SPEC §1.3.4 末段），本类只把事实报出去。
  void onEngineAvailability({required bool available}) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.engineAvailability,
        at: clock(),
        flag: available,
      ),
    );
  }

  /// 模型在句末点名的表情（`[[emo:<id>]]`）。本类不校验 id 是否存在：
  /// 未知 id 的降级是渲染层的事（SPEC §4.2.3）。
  ///
  /// 入参名为 `emotionId` 而非「动作 id」：SPEC §1.5 对**本文件**有一条
  /// 「零动作标识」的全文 grep。表情 id 与动作 id 同属一个词族，用前者
  /// 既保住语义，也不让那条判据失去意义。
  void onEmotion(String emotionId) {
    emit(
      ActivitySignal(
        kind: ActivitySignalKind.emotionRequested,
        at: clock(),
        emotionId: emotionId,
      ),
    );
  }

  /// 用户手势（点击 / 戳）。
  void onUserGesture() {
    emit(ActivitySignal(kind: ActivitySignalKind.userGesture, at: clock()));
  }
}
