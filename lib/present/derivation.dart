/// 呈现状态推导（契约 `07` §7.5.6；S6）。
///
/// **三个推导输入源**：伙伴会话状态、DSH `$events`、提醒排程。
///
/// `$events` 是 host 级推流，**不重放**（`dsh_client` 原文
/// 「Nothing is replayed across sockets」）。三条规则必须实现，否则槽位会撒谎：
/// 1. **按 `dshSessionId` 过滤**——host 级流覆盖该 Host 下所有会话，
///    后台 goal/schedule/子 agent 一跑，伙伴就进 `working`；
/// 2. **断线重建**——重连后先查 `SessionSummary.running` 与 `pendingRequests`
///    重建快照，**不等事件**（`executing` 是一次性 emit，不在 pending 里）；
/// 3. **陈旧上界冻结到具体值**。
library;

import 'presentation_state.dart';

/// 一张待重建的快照来源（§7.5.6 逐槽可恢复性表）。
class DerivationInputs {
  const DerivationInputs({
    required this.now,
    this.routerThinking = false,
    this.streaming = false,
    this.workerWorking = false,
    this.pendingApprovalCount = 0,
    this.pendingQuestionCount = 0,
    this.workerBlocked = false,
    this.voiceCaptureActive = false,
    this.engineAvailability = 'ready',
    this.unavailableReason,
    this.connectionHealthy = true,
    this.reconnectPending = false,
    this.lastSnapshotAge,
    this.pendingDecisions = const <PendingDecision>[],
  });

  final DateTime now;

  /// Router 正在生成回复（模型往返在飞）。
  final bool routerThinking;

  /// 正在逐字输出（`turn.delta` 有界合并命令驱动，**不是第九个状态**）。
  final bool streaming;

  /// 有 Worker 在跑（执行投影 `activity=working`）。
  final bool workerWorking;

  /// 待审批数（`ApprovalRequest` 未处置）。
  final int pendingApprovalCount;

  /// 待回答提问数（`UserQuestionRequest` 未处置）。
  final int pendingQuestionCount;

  /// 逐条待答项（`02` §2.5.9：同一时刻可能有多张卡，按到达顺序）。
  ///
  /// 元素是 `PendingDecision` 这类中立最小载体——**不是宿主事件对象**：
  /// `lib/present` 不依赖 `lib/remote`，宿主事件由装配层映射成这里的三元
  /// 组（`id` / `kind` / `summary`）。计数仍由上面两个整数表达，本列表只
  /// 补「是哪几条」，不参与状态推导的优先级判断。
  final List<PendingDecision> pendingDecisions;

  /// Worker 已 blocked（失败或缺条件）。
  final bool workerBlocked;

  /// 语音采集端已确认正在接收声音。
  final bool voiceCaptureActive;

  /// `ready` / `starting` / `unavailable`。
  final String engineAvailability;

  /// `unavailable` 时的 reason wire 值。
  final String? unavailableReason;

  /// 模型通道是否可达。
  final bool connectionHealthy;

  /// 是否处于断线重连中（此时要按 §7.5.6 规则 2 重建，不等事件）。
  final bool reconnectPending;

  /// 上一张快照距今多久（用于陈旧判定）。
  final Duration? lastSnapshotAge;

  bool get hasPendingUserDecisions =>
      pendingApprovalCount > 0 || pendingQuestionCount > 0;
}

/// 一条待用户处置的请求（中立最小载体，`02` §2.5.9）。
///
/// **为什么不用宿主事件类型**：`lib/present` 至今不依赖 `lib/remote`
/// 也不依赖 `package:dsh_client`。宿主事件（`ApprovalRequestedEvent` /
/// `UserQuestionRequestedEvent`）由装配层（`lib/ui` 的会话页）转成这个
/// 三元组，推导层只关心「有几条、分别是哪几条、给用户看什么话」。
class PendingDecision {
  const PendingDecision({required this.id, required this.kind, required this.summary});

  /// 幂等键（宿主事件的 `eventId`）。
  final String id;

  /// `approval` / `question`（宿主事件的两类，不是审批三层闭集）。
  final String kind;

  /// 给用户看的一句话（伙伴口吻，不搬运宿主原文格式）。
  final String summary;
}

/// 推导结果。
class DerivationResult {
  const DerivationResult({
    required this.state,
    this.reason,
    this.streaming = false,
    this.explanation,
  });

  final PresentationState state;

  /// `unavailable` 时的 reason。
  final UnavailableReason? reason;

  final bool streaming;

  /// 给日志与诊断的一句话（**不含用户正文**）。
  final String? explanation;
}

/// 推导器。**纯函数**：所有输入显式给。
abstract final class PresentationDeriver {
  /// 推导当前呈现状态。
  ///
  /// 优先级（严格按 §7.5.3）：
  /// 1. `unavailable`（引擎类）——最高，描述「业务槽位不可信」；
  /// 2. `waking`（重连中）；
  /// 3. `blocked`（失败或缺条件）；
  /// 4. `waiting`（等用户：审批/提问/确认）；
  /// 5. 工作、生成、实际语音采集，按此顺序判断；
  /// 6. 没有活动时，依据网络状态显示不可用或空闲。
  ///
  /// **`unavailable`（网络类）不是最高优先级**：网络不可达时伙伴仍在场
  /// （本地能力全正常，`06` §6.11.1），它只在「准备显示」时压过业务态，
  /// 因为那时确实连不上。但引擎类 `unavailable` 是真的没得用。
  static DerivationResult derive(DerivationInputs inputs) {
    // ---- 1. 引擎类 unavailable ----
    final UnavailableReason? engineReason = _engineReason(inputs);
    if (engineReason != null) {
      return DerivationResult(
        state: PresentationState.unavailable,
        reason: engineReason,
        explanation: 'engine-unavailable:${engineReason.wire}',
      );
    }

    // ---- 2. waking（重连中；原生先渲染「唤醒中」） ----
    if (inputs.reconnectPending ||
        inputs.engineAvailability == 'starting') {
      return DerivationResult(
        state: PresentationState.waking,
        explanation: inputs.reconnectPending ? 'reconnect-pending' : 'engine-waking',
      );
    }

    // ---- 3. blocked（失败或缺条件） ----
    if (inputs.workerBlocked) {
      return const DerivationResult(
        state: PresentationState.blocked,
        explanation: 'worker-blocked',
      );
    }

    // ---- 4. waiting（等用户处置） ----
    //
    // **两类分开说**（契约 `02` §2.5.9 与 D47 遗留第二项）：等批准与等回答
    // 是两件不同的事，用户要做的动作也不同（一个点「允许/不允许」，一个
    // 是回答问题）。这里只换 explanation 的措辞，**不加字段**、也不改计数
    // 口径——计数仍是真源，清单仍不参与判定（下方两条用例守着这一点）。
    if (inputs.hasPendingUserDecisions) {
      final String wire = inputs.pendingApprovalCount > 0
          ? 'pending-user-approval'
          : 'pending-user-question';
      return DerivationResult(
        state: PresentationState.waiting,
        explanation: wire,
      );
    }

    // ---- 5. working（有 Worker 在跑） ----
    if (inputs.workerWorking) {
      return DerivationResult(
        state: PresentationState.working,
        streaming: inputs.streaming,
        explanation: 'worker-working',
      );
    }

    // ---- 6. thinking（Router 正在生成） ----
    if (inputs.routerThinking) {
      return DerivationResult(
        state: PresentationState.thinking,
        streaming: inputs.streaming,
        explanation: 'router-thinking',
      );
    }

    // 语音只在实际采集期间生效，不遮住待确认、工作或回复。
    if (inputs.voiceCaptureActive) {
      return const DerivationResult(
        state: PresentationState.listening,
        explanation: 'voice-capture-active',
      );
    }

    // ---- 8. 网络类 unavailable：在「无事可做」时才呈现 ----
    //
    // 这是刻意的取舍：网络不可达不压制「有活干」的呈现（那会让用户以为
    // 任务没在跑），只在闲聊态提示「现在连不上」。
    if (!inputs.connectionHealthy) {
      return const DerivationResult(
        state: PresentationState.unavailable,
        reason: UnavailableReason.networkUnreachable,
        explanation: 'network-unreachable',
      );
    }

    return const DerivationResult(
      state: PresentationState.idle,
      explanation: 'no-activity',
    );
  }

  /// 引擎类 reason（只认两个：重建失败、存储损坏）。
  static UnavailableReason? _engineReason(DerivationInputs inputs) {
    if (inputs.engineAvailability != 'unavailable') return null;
    final UnavailableReason? reason = UnavailableReason.tryParse(
      inputs.unavailableReason,
    );
    if (reason == UnavailableReason.engineRebuildFailed ||
        reason == UnavailableReason.engineStoreCorrupt) {
      return reason;
    }
    return null;
  }

  /// `$events` 的过滤判据（§7.5.6 规则 1）。
  ///
  /// **必须按 `dshSessionId` 过滤**：host 级流覆盖该 Host 下所有会话，
  /// 不过滤会让后台 goal/schedule/子 agent 一跑，伙伴就进 `working`。
  static bool shouldConsumeEvent({
    required String eventSessionId,
    required Set<String> ourSessionIds,
  }) => ourSessionIds.contains(eventSessionId);

  /// 断线重建的槽位恢复（§7.5.6 规则 2 + 逐槽可恢复性表）。
  ///
  /// **重连后先查 `SessionSummary.running` 与 `pendingRequests` 重建，
  /// 不等事件**——`executing` 是一次性 emit，不在 pending 里。
  static DerivationInputs rebuildAfterReconnect({
    required DateTime now,
    required bool sessionRunning,
    required int pendingRequests,
    required bool engineReady,
  }) => DerivationInputs(
    now: now,
    // 断线重建时**不能**假设 routerThinking——那是瞬时事件，
    // 重连后只能靠 sessionRunning 判断「有没有活在跑」。
    routerThinking: false,
    workerWorking: sessionRunning,
    pendingApprovalCount: pendingRequests,
    engineAvailability: engineReady ? 'ready' : 'unavailable',
    // 重连完成后连接视为健康（否则又会立刻推导成 network_unreachable）。
    connectionHealthy: true,
    reconnectPending: false,
  );
}

/// 呈现事件的上报（§7.5.2 / §7.5.6）。
///
/// 这些事件写进 `pet_events`，供诊断与 `stale` 判据。
enum PresentationEventKind {
  /// 状态变化。
  stateChanged('state-changed'),

  /// 陈旧（超上界未刷新）。
  stale('stale'),

  /// 可见性实际变化（窗口事件）。
  actualChanged('actual-changed'),

  /// 唤醒中（原生先渲染）。
  waking('waking');

  const PresentationEventKind(this.wire);

  final String wire;
}

/// 一条呈现事件。
class PresentationEvent {
  const PresentationEvent({
    required this.kind,
    required this.generation,
    required this.at,
    this.detail,
  });

  final PresentationEventKind kind;
  final int generation;
  final DateTime at;

  /// 结构化细节（**不含用户正文**）。
  final Map<String, Object?>? detail;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.wire,
    'generation': generation,
    'at': at.toIso8601String(),
    if (detail != null) 'detail': detail,
  };
}

/// 快照生成的守卫（`generation` 单调）。
///
/// **渲染器丢弃旧 generation**——这是跨进程下发的唯一防乱序手段。
class GenerationGuard {
  GenerationGuard({int initial = 0}) : _current = initial;

  int _current;

  int get current => _current;

  /// 生成新快照。返回新 generation。
  int next() => ++_current;

  /// 渲染器侧：该 generation 是否比已渲染的新。
  bool shouldRender(int incoming) => incoming > _current;

  /// 应用（渲染器侧）。
  void apply(int incoming) {
    if (shouldRender(incoming)) _current = incoming;
  }

  /// 从持久化恢复（崩溃重启后）。
  void restore(int persisted) {
    if (persisted > _current) _current = persisted;
  }
}
