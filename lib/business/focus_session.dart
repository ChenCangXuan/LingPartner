/// 专注域（契约 `12` §12.5；验收 T10、T11）。
///
/// ## 两条判据（验收清单原文）
///
/// | # | 判据 |
/// |---|---|
/// | **T10** | 同一 sessionId 到点后二次触发结算为**空操作**（`settledAt` / `lastFocusSessionId` 守卫）；累计列不重复递增且**不超过预设时长**；进程重启后未结算行按 `deadline` 补结算一次；**结算不自动完成任务** |
/// | **T11** | 运行态**只在**伙伴域 `focus_sessions`（含 `state` / `settledAt` 列）；任务域**只有**累计三列；专注运行期间触达 item 挂起、结算后恢复投递（**不丢弃**） |
///
/// ## 为什么运行态与累计值必须分两个库
///
/// 契约原文：「运行态是『现在是否有一个闹钟在跑』（进程死了他要能恢复），
/// 累计值是『历史上专注了多久』（导出与统计要它）；两者的生命周期、
/// 恢复语义、消费方都不同，混一张表会让『清运行态』误伤统计。」
///
/// 这条在实现上的形式：
/// - `focus_sessions` 在 `dshpartner_partner`（**有 personaKey 维度**）；
/// - 累计三列 `focusSeconds` / `focusSessions` / `lastFocusSessionId` 在
///   `dshpartner_task` 的 `tasks` 表（**无 personaKey**，任务是全局实体）。
///
/// ## 结算幂等为什么是「条件更新」而不是「先查再写」
///
/// 契约：结算以 `focus_sessions.settledAt` 为标记，第二次触发是空操作。
/// 但「先查有没有 settledAt、再决定写」在两次并发结算之间会双写——
/// 而专注是**跨库两笔**（运行态在伙伴库、累计在任务库），没有跨库事务兜底。
///
/// 所以幂等做成**条件更新**：`UPDATE ... WHERE settled_at IS NULL`，
/// 只有真正把行从「未结算」翻成「已结算」的那一次才拿到 `rowsAffected=1`，
/// 其余一律 0。**拿到 1 才去加累计列**——这样「谁加累计」由库层的
/// 条件更新裁决，不靠调用方判断。
library;

/// 专注会话的运行状态（**四值闭集**，契约 §12.5 的 `state` 列）。
///
/// SymNex 用「`paused` 布尔 + 内存存活近似」表达，本工程落成显式列：
/// 「取消」与「暂停」是两种不同的处境，压成一个布尔会让「用户放弃了」
/// 与「用户先停一下」在统计里长得一样。
enum FocusSessionState {
  /// 正在计时。
  running('running'),

  /// 暂停中（`remainingMs` 非空）。
  paused('paused'),

  /// 已结算（`settledAt` 非空，终态）。
  settled('settled'),

  /// 已取消（**不累计**，终态）。
  cancelled('cancelled');

  const FocusSessionState(this.wire);

  final String wire;

  /// 是否终态（终态行不再参与「专注运行中」判定）。
  bool get isTerminal => this == settled || this == cancelled;

  /// 是否「专注正在运行」（**触达抑制的唯一判据**，§7.13.3）。
  ///
  /// `paused` 也算运行中：用户只是先停一下，不该趁这个空隙推消息。
  bool get blocksOutreach => this == running || this == paused;

  static FocusSessionState? tryParse(String? value) {
    for (final FocusSessionState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  static const List<String> allWires = <String>[
    'running',
    'paused',
    'settled',
    'cancelled',
  ];
}

/// 专注计时的纯规则（契约 §12.5 的「SymNex 专注计时语义」段，迁移不变）。
abstract final class FocusTimer {
  /// 可选时长（分钟，**闭集**）。
  static const List<int> presetMinutes = <int>[15, 25, 30, 60];

  /// 默认时长。
  static const int defaultMinutes = 25;

  /// 由开始时刻算出 deadline（**持久化基准**，不靠 Timer 次数累加）。
  ///
  /// 契约原文：「按**持久化 deadline** 计时，不靠 Timer 次数累加」。
  /// 理由：Timer 在后台会被系统节流甚至完全停掉，累加出来的时间与真实
  /// 流逝时间不符——用户回来会发现「25 分钟的番茄钟跑了 40 分钟」。
  static DateTime deadlineFrom(DateTime startedAt, int minutes) =>
      startedAt.add(Duration(minutes: minutes));

  /// 剩余时间：`deadline - now`，负数归零。
  ///
  /// 重启恢复时用它判断「是否已到点」：`remaining <= 0` 即应结算。
  static Duration remaining(DateTime deadline, DateTime now) {
    final Duration diff = deadline.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  /// 是否已到点。
  static bool isElapsed(DateTime deadline, DateTime now) =>
      !now.isBefore(deadline);

  /// 已过去的整秒数（**单次累计不超过预设时长**）。
  ///
  /// - 自然结束 → 恒等于 `plannedMinutes * 60`（不按实际流逝算：用户可能
  ///   在到点后过了一小时才回来，那不该算成「专注了 85 分钟」）；
  /// - 提前结束 → 按实际整秒，且不超过预设；
  /// - 负值归零（系统时间回拨不产生负累计）。
  static int settleSeconds(
    Duration elapsed, {
    required int plannedMinutes,
    bool completedNaturally = false,
  }) {
    final int planned = plannedMinutes * 60;
    if (completedNaturally) return planned;
    final int raw = elapsed.inMilliseconds ~/ 1000;
    if (raw <= 0) return 0;
    return raw < planned ? raw : planned;
  }

  /// 本次会话的幂等 id。
  ///
  /// 用「任务 id + 开始时刻毫秒」构造：同一会话的重复回调拿到同一 id，
  /// 新会话（哪怕是同一任务）必然不同。**这是 T10 幂等的第一道守卫**。
  static String sessionIdFor(int taskId, DateTime startedAt) =>
      'focus-$taskId-${startedAt.millisecondsSinceEpoch}';

  /// 时长是否合法（必须在预设闭集内）。
  static bool isPresetMinutes(int minutes) => presetMinutes.contains(minutes);
}

/// 一次结算的判定结果（**纯逻辑，不写库**）。
class FocusSettlement {
  const FocusSettlement({
    required this.shouldSettle,
    required this.seconds,
    required this.isNatural,
    this.reason,
  });

  final bool shouldSettle;

  /// 本次应累计的秒数（`shouldSettle` 为 false 时为 0）。
  final int seconds;

  /// 是否自然结束（到点）。
  final bool isNatural;

  final FocusSkipReason? reason;

  static const FocusSettlement none = FocusSettlement(
    shouldSettle: false,
    seconds: 0,
    isNatural: false,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'shouldSettle': shouldSettle,
    'seconds': seconds,
    'isNatural': isNatural,
    if (reason != null) 'reason': reason!.wire,
  };
}

/// 不结算的原因闭集（**稳定码**）。
enum FocusSkipReason {
  /// 已结算过（`settledAt` 非空）——幂等空操作。
  alreadySettled('already-settled'),

  /// 已取消（取消不累计）。
  cancelled('cancelled'),

  /// 任务行已不存在。
  taskMissing('task-missing'),

  /// 任务已 completed（终态任务不再累计）。
  taskTerminal('task-terminal'),

  /// 会话 id 与任务的 `lastFocusSessionId` 不符（不是同一次会话）。
  sessionMismatch('session-mismatch'),

  /// 未到点且用户没明确「提前结束并记录」（不结算，继续计时）。
  notDue('not-due'),

  /// 本次秒数为 0（不到 1 秒，累计上去没有意义）。
  zeroSeconds('zero-seconds');

  const FocusSkipReason(this.wire);

  final String wire;

  static const List<String> allWires = <String>[
    'already-settled',
    'cancelled',
    'task-missing',
    'task-terminal',
    'session-mismatch',
    'not-due',
    'zero-seconds',
  ];
}

/// 结算判定器（T10 的判据本体）。
///
/// **它不写库**：只回答「这一次该不该结算、结算多少秒」。
/// 写库（条件更新 + 累计递增）由 `FocusSessionStore` 做。
/// 分开的理由：判定可以穷举测试，而跨库两笔写入没法在单测里穷举。
abstract final class FocusSettlementPolicy {
  /// 判定一次结算请求。
  ///
  /// [now] 是**显式传入的**（与逻辑日同一纪律：不用真实时钟，
  /// 否则「补结算」与「实时结算」两条路径的判据会分叉）。
  ///
  /// 判定顺序（**不可换**）：
  /// 1. 已结算 → `already-settled`（幂等空操作，**最高优先级**：
  ///    已结算的会话无论任务后来怎样，都不该再动累计列）；
  /// 2. 已取消 → `cancelled`（取消不累计）；
  /// 3. 会话 id 不符 → `session-mismatch`（不是同一次会话）；
  /// 4. 任务不存在 → `task-missing`；
  /// 5. 任务终态 → `task-terminal`；
  /// 6. 未到点且非明确提前结束 → `not-due`；
  /// 7. 秒数为 0 → `zero-seconds`；
  /// 8. 否则结算。
  static FocusSettlement decide({
    required FocusSessionState state,
    required DateTime? settledAt,
    required String sessionId,
    required String? taskLastFocusSessionId,
    required bool taskExists,
    required String? taskStatus,
    required DateTime startedAt,
    required DateTime deadline,
    required int plannedMinutes,
    required DateTime now,
    bool explicitEarlyStop = false,
  }) {
    // 1. 已结算（或行上已有 settledAt）：幂等空操作。
    if (settledAt != null || state == FocusSessionState.settled) {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.alreadySettled,
      );
    }

    // 2. 已取消。
    if (state == FocusSessionState.cancelled) {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.cancelled,
      );
    }

    // 3. 会话 id 不符（任务的 lastFocusSessionId 指向另一次会话）。
    final String? last = taskLastFocusSessionId;
    if (last != null && last != sessionId) {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.sessionMismatch,
      );
    }

    // 4. 任务不存在。
    if (!taskExists) {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.taskMissing,
      );
    }

    // 5. 任务终态（**结算不自动完成任务，已完成的任务也不该被追加累计**）。
    final String? status = taskStatus;
    if (status == 'completed') {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.taskTerminal,
      );
    }

    final bool elapsed = FocusTimer.isElapsed(deadline, now);
    // 6. 未到点且不是明确提前结束。
    if (!elapsed && !explicitEarlyStop) {
      return const FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.notDue,
      );
    }

    // 7. 秒数。
    final Duration actual = elapsed
        ? Duration(minutes: plannedMinutes)
        : now.difference(startedAt);
    final int seconds = FocusTimer.settleSeconds(
      actual,
      plannedMinutes: plannedMinutes,
      completedNaturally: elapsed,
    );
    if (seconds <= 0) {
      return FocusSettlement(
        shouldSettle: false,
        seconds: 0,
        isNatural: elapsed,
        reason: FocusSkipReason.zeroSeconds,
      );
    }

    return FocusSettlement(
      shouldSettle: true,
      seconds: seconds,
      isNatural: elapsed,
    );
  }
}
