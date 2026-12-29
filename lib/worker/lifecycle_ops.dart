/// 停止与归档时序（契约 `02` §2.13；RW-13、RW-16 的纯编排面）。
///
/// **两件事的顺序都不能换。**
///
/// stop 六步（§2.13.1）：
/// 1. 幂等短路（已 stopped 直接返回）
/// 2. 打副作用标记（任何外部动作**之前**）
/// 3. 事务关准入（`running → requested`）—— **必须是最早的持久化动作**
/// 4. 取消（`session/cancel`，保留 pending inbox）
/// 5. 等 run 落定（壳侧没有 `whenIdle`，用状态派生态 + 有界超时）
/// 6. CAS 置终态 + 同事务写通知（`requested → stopped`、`activity='idle'`、
///    `continuity_key=NULL`、清 open ask、lifecycle notice + Admission）
///
/// **为什么必须先关闸门再取消**：DSH 的 `session/cancel` 语义是「取消当前 turn，
/// 不丢 pending inbox」。先取消的话，inbox 里的排队消息会在新 turn 里被处理——
/// 那正是「stop 决策之后还干了活」。
///
/// archive 六步（§2.13.3）顺序理由同 stop：**本地事实必须落后于 DSH 权威一步**。
/// 本地先写而 DSH 失败，就是「本地说已归档、DSH 说没归档」。
library;

/// stop 的六步（闭集，顺序即语义）。
enum StopStep {
  idempotentShortCircuit('idempotent-short-circuit'),
  markSideEffect('mark-side-effect'),
  closeAdmission('close-admission'),
  cancel('cancel'),
  awaitSettled('await-settled'),
  commitFinalState('commit-final-state');

  const StopStep(this.wire);

  final String wire;

  static const List<StopStep> order = <StopStep>[
    idempotentShortCircuit,
    markSideEffect,
    closeAdmission,
    cancel,
    awaitSettled,
    commitFinalState,
  ];
}

/// archive 的六步（§2.13.3）。
enum ArchiveStep {
  idempotentShortCircuit('idempotent-short-circuit'),
  capabilityCheck('capability-check'),
  preconditionReject('precondition-reject'),
  markSideEffect('mark-side-effect'),
  dshArchive('dsh-archive'),
  commitLocal('commit-local');

  const ArchiveStep(this.wire);

  final String wire;

  static const List<ArchiveStep> order = <ArchiveStep>[
    idempotentShortCircuit,
    capabilityCheck,
    preconditionReject,
    markSideEffect,
    dshArchive,
    commitLocal,
  ];
}

/// Worker 行的时序相关快照。
class LifecycleSubject {
  const LifecycleSubject({
    required this.workerId,
    required this.activity,
    required this.stopState,
    this.hasPendingDeliveryAcceptance = false,
    this.archivedAt,
  });

  final String workerId;

  /// `working` / `idle` / `error`。
  final String activity;

  /// `running` / `requested` / `stopped`。
  final String stopState;

  /// 有未完成的投递接受（archive 的前置拒绝条件之一）。
  final bool hasPendingDeliveryAcceptance;

  /// 归档时间（null = 未归档）。
  final DateTime? archivedAt;

  bool get isStopped => stopState == 'stopped';
  bool get isArchived => archivedAt != null;
}

/// 一步执行的结果。
class StepOutcome {
  const StepOutcome.ok(this.step) : shortCircuited = false, reason = null;

  const StepOutcome.shortCircuit(this.step, this.reason)
    : shortCircuited = true;

  const StepOutcome.fail(this.step, this.reason) : shortCircuited = false;

  final String step;

  /// 幂等短路（已处于终态，无需继续）。
  final bool shortCircuited;

  /// 失败或短路原因（稳定码）。
  final String? reason;

  bool get ok => reason == null || shortCircuited;
}

/// stop 的判定与步骤产出。**纯函数**，不碰 IO。
///
/// 它给出「每一步该做什么」与「哪一步会提前结束」；执行由调用方注入的端口做。
abstract final class StopSequence {
  /// 幂等短路判定（第 1 步）。
  static bool shouldShortCircuit(LifecycleSubject subject) => subject.isStopped;

  /// 第 5 步的等待结果语义（§2.13.1 的降级必须写死）。
  ///
  /// 契约原文：「超时的语义是「不确定它停没停」，落到 §2.14 的 `needs-repair`，
  /// **不是当成功**」。
  static StopSettleResult settleFrom({required bool stillRunning}) =>
      stillRunning ? StopSettleResult.uncertain : StopSettleResult.settled;

  /// 第 6 步的终态写入内容（CAS 语义：`changes === 1` 才算成功）。
  static Map<String, Object?> finalStatePatch() => <String, Object?>{
    'stopState': 'stopped',
    'activity': 'idle',
    'continuityKey': null,
    'openAsk': null,
  };

  /// CAS 前置条件（从 requested 才允许转 stopped）。
  static bool canCasToStopped(LifecycleSubject subject) =>
      subject.stopState == 'requested';
}

/// 第 5 步的结果。
enum StopSettleResult {
  /// 已落定，可以进第 6 步。
  settled('settled'),

  /// 超时：**不确定它停没停**。不得进第 6 步的 stopped 分支，
  /// 而是落 `needs-repair`。
  uncertain('uncertain');

  const StopSettleResult(this.wire);

  final String wire;
}

/// archive 的判定（§2.13.3）。
abstract final class ArchiveSequence {
  /// 幂等短路（第 1 步）：已归档直接返回。
  static bool shouldShortCircuit(LifecycleSubject subject) => subject.isArchived;

  /// 前置拒绝（第 3 步）：三者任一即拒。
  ///
  /// - `activity='working'`
  /// - `stop_state='requested'`
  /// - 有未完成的投递接受
  ///
  /// 返回 null 表示允许；否则返回稳定拒绝码。
  static String? preconditionViolation(LifecycleSubject subject) {
    if (subject.activity == 'working') return 'still_working';
    if (subject.stopState == 'requested') return 'stop_in_progress';
    if (subject.hasPendingDeliveryAcceptance) return 'pending_delivery';
    return null;
  }

  /// 第 5 步：DSH 报「会话仍有活动」时的处置。
  ///
  /// 契约原文：「**拒绝并保留原状**，不强行推」。
  static ArcResult dshRejectedBecauseActive() =>
      const ArcResult(committed: false, reason: 'dsh_session_still_active');

  /// 第 6 步的本地写入内容（DSH 成功后才写）。
  static Map<String, Object?> localPatch(DateTime at) => <String, Object?>{
    'archivedAt': at.toIso8601String(),
    'continuityKey': null,
  };
}

/// archive 的结果。
class ArcResult {
  const ArcResult({required this.committed, required this.reason});

  /// 是否已落本地终态。
  final bool committed;

  /// 稳定原因码。
  final String reason;
}

/// wire 能力缺口的显式登记（RW-16）。
///
/// 判据原文：「生产代码中 `inject` / `whenIdle` 零调用（wire 不可达）」。
///
/// 本类不给实现，只给**唯一一份缺口清单**：谁想用这两个能力，必须先在这里
/// 登记，否则测试的全仓 grep 会失败。这是让「能力缺口」变成可查事实的锚点。
abstract final class WireCapabilityGaps {
  /// wire 层不可达的两个能力（闭集）。
  static const List<String> unavailable = <String>['inject', 'whenIdle'];

  /// 每个缺口的替代路径（必须写清，否则调用方会以为"只是没实现"）。
  static const Map<String, String> alternatives = <String, String>{
    'inject':
        '第一期降级为 session/prompt mode=queue（会多起一个 turn，必须显式标注 degraded）',
    'whenIdle':
        '用 session/follow 的 agent/status 派生态 + 有界超时；超时落 needs-repair，不当成功',
  };

  static String? alternativeFor(String capability) => alternatives[capability];
}
