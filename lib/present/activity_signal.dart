/// 情景域与聚合活动（SPEC 第 4 章 §1.4 的数据类型部分）。
///
/// ## 这一层为什么先落
///
/// `SceneId` / `AggregatedActivity` / `ActivitySignal` 是**跨模块共享的数据契约**：
///
/// | 消费方 | 拿它做什么 |
/// |---|---|
/// | `ActivityAggregator` | 产出 |
/// | `SceneCatalog` | 按情景取候选动作 |
/// | `StatusCopy` | 按情景 + 工具名出文案 |
/// | `ActionScheduler` | 按情景决定播哪条 |
///
/// 四个模块各自定义一遍 `SceneId` 就等于四份真源——所以它们必须在**一个文件**里，
/// 谁改都得改这里。
///
/// ## 为什么 `SceneId` 是 11 值而 `PresentationState` 是 8 值（两套域，不合并）
///
/// `SceneId` 回答「此刻整体在干什么」（含 `replying` / `completed` 这类
/// 与呈现态无关的细分）；`PresentationState` 回答「原生浮层该显示哪张图」。
/// 合并会让「一个回复播完了」这种事件被迫挤进呈现状态机，而呈现状态机是
/// 原生侧的状态，不该由 Dart 的事件流驱动迁移。
///
/// 二者的唯一桥梁是 `ActionScheduler.onPresentationState`（SPEC §2.3.6，MAJ-5）。
library;

/// 情景标识：**10 个真实情景 + `unknown` 初值**。
///
/// `unknown` 不是情景（SPEC §3「另有 `unknown`（聚合器初值，只出现在启动瞬间）」）：
/// 它只在 `_latest` 未初始化时出现，任何真实信号到达后就不会再回到它。
enum SceneId {
  unknown('unknown'),
  idle('idle'),
  drowsy('drowsy'),
  listening('listening'),
  thinking('thinking'),
  replying('replying'),
  working('working'),
  waitingApproval('waiting-approval'),
  waitingQuestion('waiting-question'),
  completed('completed'),
  error('error');

  const SceneId(this.wire);

  /// 对外（日志、协议）用的稳定字符串。**不含中文**——日志纪律只允许稳定码。
  final String wire;

  /// 是否是需要用户动手的「阻塞态」。
  ///
  /// 用途：`SwitchClassifier` 判定 MAJ-1（工作/思考 → 等审批|等回答）时，
  /// 目标态属于这一档；`SceneCatalog` 也用它解释「为什么这两个情景候选可以重叠」。
  bool get awaitsUser =>
      this == waitingApproval || this == waitingQuestion || this == error;

  /// 是否是「忙」态（有实体在干活）。
  ///
  /// `completed` **不算忙**：它是余晖窗口，不是活动。
  bool get isBusy =>
      this == working || this == thinking || this == replying;
}

/// 聚合后的活动：调度器与 UI 共同的输入。
///
/// ## 两个字段的分工（SPEC G6：文字实时、动作滞后）
///
/// - [sceneId] 决定**播哪条动作**，变化只在 `boundary()` 被消费；
/// - [statusText] 决定**显示哪行字**，每次变都立即上屏。
///
/// 所以 `AggregatedActivity` 是**不可变值对象**，UI 直接读最新值即可，
/// 不需要订阅「文字变化」的独立流。
class AggregatedActivity {
  const AggregatedActivity({
    required this.sceneId,
    required this.statusText,
    this.focusWorkerId,
    this.at,
  });

  /// 当前情景。
  final SceneId sceneId;

  /// 一行中文（`StatusCopy` 产出）。`null` = 没有可说的，整行不渲染。
  final String? statusText;

  /// `working` 档下的焦点 Worker；其它档恒 `null`。
  final String? focusWorkerId;

  /// 这次聚合发生的时刻（诊断用；不参与任何决策）。
  final DateTime? at;

  /// 启动瞬间的初值。
  static const AggregatedActivity initial = AggregatedActivity(
    sceneId: SceneId.unknown,
    statusText: null,
  );

  /// 判等：**只比会改变动作/文案的字段**。
  ///
  /// `at` 不参与——否则每次重算都是「变了」，`aggregated` 流会变成 1Hz 心跳。
  ///
  /// **注意**：`statusText` 参与判等，但 `aggregated` 流**不因它变化而 emit**
  /// （见 `ActivityAggregator` 的「同级不换」）。两者不矛盾：判等用于
  /// 「这个值是否与上一条完全相同」的短路，emit 条件另有一套。
  @override
  bool operator ==(Object other) =>
      other is AggregatedActivity &&
      other.sceneId == sceneId &&
      other.statusText == statusText &&
      other.focusWorkerId == focusWorkerId;

  @override
  int get hashCode => Object.hash(sceneId, statusText, focusWorkerId);

  @override
  String toString() =>
      'AggregatedActivity(${sceneId.wire}, focus=$focusWorkerId, '
      'text=${statusText == null ? '-' : '"$statusText"'})';
}

/// 事件到聚合器的唯一中间表示。纯数据。
///
/// ## 为什么不直接吃 `DshEvent`
///
/// 它有 40 多个子类且随上游增加。直接吃等于「上游加一个事件类，聚合器就要改」。
/// 转译在本类的构造侧（`ActivityTap`）完成一次，聚合器永远只看这 19 种 kind。
///
/// ## 为什么带 `seq`
///
/// 重连后先发快照再发新事件，同一 `seq` 可能因 resync 再来一次。
/// 用 `(sessionId, seq, kind)` 去重，重复的直接丢——**否则一次重连会让
/// 「工具在跑」的计数翻倍**。
enum ActivitySignalKind {
  // Worker 会话流
  workerToolCall,
  workerToolResult,
  workerTurnStarted,
  workerTurnEnded,
  workerSessionGone,
  workerSnapshot,
  // 会话级
  approvalAsked,
  approvalClosed,
  questionAsked,
  questionClosed,
  sessionError,
  sessionStatus,
  // host 流
  sessionAdded,
  sessionActivity,
  hostReady,
  // Router 埋点
  routerTurnStarted,
  routerDelta,
  routerTurnSettled,
  // 输入 / 时钟 / 能力 / 表情 / 手势
  voiceCaptureChanged,
  idleTick,
  engineAvailability,
  emotionRequested,
  userGesture,
}

/// 一条转译后的事件。
class ActivitySignal {
  const ActivitySignal({
    required this.kind,
    required this.at,
    this.workerId,
    this.sessionId,
    this.workerTitle,
    this.toolName,
    this.callId,
    this.reportState,
    this.errorCode,
    this.seq,
    this.deltaChars,
    this.flag,
    this.emotionId,
  });

  final ActivitySignalKind kind;

  /// 事件发生时刻。**由调用方给**，聚合器不自起时钟
  /// （`clock` 只在「多久没动」这类判定里用，见 `ActivityAggregator`）。
  final DateTime at;

  /// Worker 侧必填；Router 侧全空。
  final String? workerId;
  final String? sessionId;
  final String? workerTitle;
  final String? toolName;

  /// 工具调用的幂等键。`call` / `result` 按它对配对——
  /// **这是「工具在跑」的唯一判据**（不是 `reportState`）。
  final String? callId;

  /// `ReportState` 的 wire 值（`working` / `blocked` / `completed` / `failed` / `idle`）。
  final String? reportState;

  final String? errorCode;

  /// `SessionLogEvent.seq`，与 [sessionId] 一起用于同会话去重。
  final int? seq;

  /// `routerDelta` 的增量字符数（用于「有没有说过话」的判定，不读正文）。
  final int? deltaChars;

  /// `sessionStatus` 的 running / `voiceCaptureChanged` 的 active。
  final bool? flag;

  /// `emotionRequested` 的动作 id（来自 `[[emo:<id>]]`）。
  final String? emotionId;

  /// 去重键。`null` 表示这条信号不参与去重（没有 `(sessionId, seq)` 的都不参与）。
  ///
  /// 为什么不把 `callId` 放进键：同一次调用会有 `call` 与 `result` 两条信号，
  /// 它们 `seq` 不同；把 `callId` 掺进去会让「result 被当成重复丢掉」。
  String? get dedupeKey =>
      sessionId != null && seq != null ? '$sessionId#$seq#${kind.name}' : null;

  @override
  String toString() =>
      'ActivitySignal(${kind.name}${workerId == null ? '' : ' w=$workerId'}'
      '${toolName == null ? '' : ' tool=$toolName'}'
      '${callId == null ? '' : ' call=$callId'})';
}
