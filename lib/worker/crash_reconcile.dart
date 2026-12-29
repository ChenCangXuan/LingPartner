/// 崩溃对账（契约 `02` §2.14；RW-14 的纯逻辑面）。
///
/// **唯一判据**（§2.14.1）：
/// ```
/// side_effect_started_at IS NULL  →  retryable（可证明没发生，可重放）
/// side_effect_started_at NOT NULL →  needs-repair（可能已发生，冻结等人）
/// ```
///
/// 选这个判据而不是「超时没终态就算 unknown」的理由只有一句：
/// **「是否已开始」是持久化事实，「超时」是推断。事实比推断早，也比推断准。**
///
/// 三分支的顺序**必须先看 `side_effect_started_at`，再看会话痕迹**（§2.14.3）：
/// 反过来写就会在「会话已被 reset 删掉、但副作用已经发生」这一格上判错。
/// reset 会删 `root/.dsh/sessions`，但引擎里跑过的命令、改过的文件仍然存在——
/// 「记录没了」不等于「副作用没发生」。
library;

import 'execution_port.dart';

/// 一个待对账的 Worker 行（只要判分支需要的那几列）。
class ReconcileSubject {
  const ReconcileSubject({
    required this.workerId,
    required this.requestId,
    required this.activity,
    required this.stopState,
    this.sideEffectStartedAt,
    this.sessionExists = false,
    this.requestTraceFound = false,
    this.nativeLookup,
  });

  final String workerId;

  /// 壳侧预生成的投递幂等键（§2.14.3）。**重投必须复用同一个，不得改 id。**
  final String requestId;

  final String activity;
  final String stopState;

  /// **单调标记**（§2.14.1）：用 `COALESCE(side_effect_started_at, ?)` 写，
  /// 一旦写了不可回退。null 表示「可证明副作用没开始」。
  final DateTime? sideEffectStartedAt;

  /// 会话是否存在（影响 3a 能不能拿到唯一证据，**不影响能不能重投**）。
  final bool sessionExists;

  /// 事件流里是否有一条 `user/message` 的 `source.rpcId === requestId`。
  final bool requestTraceFound;

  /// 原生回合、队列、工具、子会话与外部回执的核对结论。
  final LookupVerdict? nativeLookup;
}

/// 对账结论（§2.14.2 的三分支 + 两个收场动作）。
enum ReconcileOutcome {
  /// 3a 唯一证据：会话存在且事件流里有该 requestId 的痕迹。
  /// **完成绑定，补记事实，不重投。**
  uniqueEvidence('unique-evidence'),

  /// 3b 已证明不存在：`side_effect_started_at IS NULL`。
  /// **允许重新投递（复用同一 requestId）。**
  provenNotHappened('proven-not-happened'),

  /// 3c 歧义：`side_effect_started_at NOT NULL` 且读不到该 requestId 的痕迹。
  /// **needs-repair，冻结，等人。**
  ambiguous('ambiguous'),

  /// 残留 `stop_state='requested'`，原生核对证明已经停妥。
  stopVerified('stop-verified'),

  /// 残留 `stop_state='requested'`，但无法证明已经停妥，继续冻结。
  stopUnverified('stop-unverified'),

  /// 原生核对仍看到回合、队列、工具或子会话在运行。
  stillActive('still-active'),

  /// 未收场的 `working + running`：置 `activity='error'`、清 `continuity_key`、
  /// 写 `interrupted` lifecycle notice + 对应 Admission（同事务）。
  interrupted('interrupted');

  const ReconcileOutcome(this.wire);

  final String wire;
}

/// 一次对账判定。
class ReconcileDecision {
  const ReconcileDecision({
    required this.workerId,
    required this.outcome,
    required this.reasonCode,
    required this.retryable,
    required this.freezeForHuman,
    this.note,
  });

  final String workerId;
  final ReconcileOutcome outcome;

  /// 稳定原因码（可 grep）。
  final String reasonCode;

  /// 是否允许自动重投。
  final bool retryable;

  /// 是否冻结等人（`needs-repair`）。
  final bool freezeForHuman;

  /// 给 lifecycle notice 用的一句话。
  ///
  /// 契约 §2.14.3 末段：**必须如实说「上次执行结论未确认，未被自动恢复」，
  /// 不得推断 turn 结局（不猜「第几轮结束的」）。**
  final String? note;

  Map<String, Object?> toJson() => <String, Object?>{
    'workerId': workerId,
    'outcome': outcome.wire,
    'reason': reasonCode,
    'retryable': retryable,
    'needsRepair': freezeForHuman,
    if (note != null) 'note': note,
  };
}

/// 对账器。**纯函数**。
abstract final class CrashReconciler {
  /// 对单行判定。
  ///
  /// 判定顺序（**不可换**）：
  /// 1. 残留 `stop_state='requested'` → 只认原生核对为已停，否则继续冻结；
  /// 2. 只有 `working + running` 才需要判三分支（其余状态不在对账范围）；
  /// 3. **先看 `sideEffectStartedAt`**，再看会话痕迹。
  static ReconcileDecision decide(ReconcileSubject subject) {
    // 1. 残留 requested：原生核对证明已停才收场，否则保留待核。
    if (subject.stopState == 'requested') {
      if (subject.nativeLookup == LookupVerdict.provenStopped) {
        return ReconcileDecision(
          workerId: subject.workerId,
          outcome: ReconcileOutcome.stopVerified,
          reasonCode: 'native_stop_verified',
          retryable: false,
          freezeForHuman: false,
          note: '原生回合、队列、工具与子会话均已停妥，已收场为 stopped',
        );
      }
      if (subject.nativeLookup == LookupVerdict.stillActive) {
        return ReconcileDecision(
          workerId: subject.workerId,
          outcome: ReconcileOutcome.stillActive,
          reasonCode: 'stop_requested_native_active',
          retryable: false,
          freezeForHuman: true,
          note: '停止仍在核实，原生执行尚未停下，保持冻结',
        );
      }
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.stopUnverified,
        reasonCode: 'stop_state_requested_unverified',
        retryable: false,
        freezeForHuman: true,
        note: '停止流程未落定且无法证明已停，保留待核，不得重发或重开',
      );
    }

    // 2. 只对 working + running 做三分支。
    if (subject.activity != 'working' || subject.stopState != 'running') {
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.interrupted,
        reasonCode: 'not_in_flight',
        retryable: false,
        freezeForHuman: false,
        note: '不在途，无需对账',
      );
    }

    final LookupVerdict native =
        subject.nativeLookup ?? LookupVerdict.provenStopped;
    if (native == LookupVerdict.stillActive) {
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.stillActive,
        reasonCode: 'native_still_active',
        retryable: false,
        freezeForHuman: true,
        note: '原生回合、队列、工具或子会话仍在运行，冻结等待核对',
      );
    }
    if (native == LookupVerdict.indeterminate) {
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.ambiguous,
        reasonCode: 'native_lookup_indeterminate',
        retryable: false,
        freezeForHuman: true,
        note: '无法确认原生执行是否停下，未被自动恢复',
      );
    }

    // 3a 唯一证据：会话存在 + 找到该 requestId 的痕迹 → 补绑定，不重投。
    if (subject.sessionExists && subject.requestTraceFound) {
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.uniqueEvidence,
        reasonCode: 'unique_evidence',
        retryable: false,
        freezeForHuman: false,
        note: '找到投递痕迹，已完成绑定，不重投',
      );
    }

    // 3b 已证明未发生：标记为空。
    //
    // **这一支的判据只看 sideEffectStartedAt，不看会话是否存在**（P0 裁定三）。
    if (subject.sideEffectStartedAt == null) {
      return ReconcileDecision(
        workerId: subject.workerId,
        outcome: ReconcileOutcome.provenNotHappened,
        reasonCode: 'side_effect_not_started',
        retryable: true,
        freezeForHuman: false,
        note: '副作用未开始，可复用同一 requestId 重投',
      );
    }

    // 3c 歧义：标记非空但读不到痕迹。
    return ReconcileDecision(
      workerId: subject.workerId,
      outcome: ReconcileOutcome.ambiguous,
      reasonCode: 'side_effect_started_without_trace',
      retryable: false,
      freezeForHuman: true,
      note: '上次执行结论未确认，未被自动恢复',
    );
  }

  /// 批量对账（启动期一次）。
  static List<ReconcileDecision> decideAll(
    Iterable<ReconcileSubject> subjects,
  ) => <ReconcileDecision>[
    for (final ReconcileSubject subject in subjects) decide(subject),
  ];
}

/// `needs-repair` 的三条出口（§2.14.4）。
///
/// 这是**闭集**：`needs-repair` 的行只有这三种去处，没有第四种。
abstract final class NeedsRepairRules {
  /// 出口一：呈现给人（进 Human 待办，`needs-repair` 优先级最高）。
  static const String humanTodo = 'human-todo';

  /// 出口二：**模型侧不可操作**。
  ///
  /// Router 的工具**不能**把它标成完成。尝试即报错。
  /// 返回 null 表示允许；非 null 是稳定拒绝码。
  static String? denyModelResolution(String workerId) =>
      'needs_repair_not_model_resolvable:$workerId';

  /// 出口三：重放硬闸。
  ///
  /// 带 `reconciliationRequired` 的事件**永不被自动 replay**。
  static bool isAutoReplayAllowed({required bool reconciliationRequired}) =>
      !reconciliationRequired;
}

/// 单调标记的写入语义（§2.14.1）。
///
/// **`COALESCE(side_effect_started_at, ?)`**：一旦写了不可回退。
/// 这条不能靠调用方自觉——它必须是这一个函数，所有写入口都经它。
abstract final class SideEffectMarker {
  /// 计算「应该写成什么」。已存在时返回原值（**不回退**）。
  static DateTime? nextValue({
    required DateTime? existing,
    required DateTime candidate,
  }) => existing ?? candidate;

  /// 判据：是否已开始。
  static bool started(DateTime? marker) => marker != null;
}
