/// 两级状态与聚合（契约 `02` §2.12；RW-12）。
///
/// 两级状态**不得合并**（§2.12.5）：
/// - Session 级（Worker 真实进度）：`thinking`/`working`/`waiting`/`blocked`/`done`；
/// - 聚合级（伙伴对外呈现）：`idle`/`thinking`/`working`/`waiting`/`blocked`。
///
/// 聚合规则是**秩表取最大值**，不是可配置的优先级系统（§2.12.2）：
/// `idle(0) < thinking(1) < working(2) < waiting(3) < blocked(4)`。
///
/// `done` 是**事件**不是状态（§2.12.3）：聚合时折回 `idle`。理由一句话——
/// 持续状态必须有下一次事件才能离开，`done` 没有下一次事件。
///
/// Worker 行上有两个独立字段（§2.12.5）：`activity`（执行投影：`working`/`idle`/`error`）
/// 与 `latest_report_state`（语义报告：五态）。合成一个 `AssignmentStatus` 会出现
/// 「执行说完成、报告说失败」的二义性，故本文件分成两个类型。
library;

/// Session 级五态。
enum SessionState {
  thinking('thinking', 1),
  working('working', 2),
  waiting('waiting', 3),
  blocked('blocked', 4),
  done('done', 0);

  const SessionState(this.wire, this.rank);

  final String wire;

  /// 秩表（§2.12.2）。`done` 的秩按折回 `idle` 后的 0 记。
  final int rank;

  static SessionState? tryParse(Object? value) {
    if (value is! String) return null;
    for (final SessionState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 聚合级五态。**没有 `done`。**
enum AggregateState {
  idle('idle', 0),
  thinking('thinking', 1),
  working('working', 2),
  waiting('waiting', 3),
  blocked('blocked', 4);

  const AggregateState(this.wire, this.rank);

  final String wire;
  final int rank;

  static AggregateState? tryParse(Object? value) {
    if (value is! String) return null;
    for (final AggregateState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  static AggregateState fromRank(int rank) {
    for (final AggregateState s in values) {
      if (s.rank == rank) return s;
    }
    return AggregateState.idle;
  }
}

/// Worker 行的执行投影（§2.12.5 的 `activity`，三值闭集）。
enum WorkerActivity {
  working('working'),
  idle('idle'),
  error('error');

  const WorkerActivity(this.wire);

  final String wire;
}

/// 一个参与聚合的会话快照。
class SessionSnapshot {
  const SessionSnapshot({
    required this.sessionId,
    required this.state,
    required this.latestReportState,
    this.isAlive = true,
  });

  final String sessionId;

  /// Session 级五态（DSH 事件流 + 活体存活推导）。
  final SessionState state;

  /// 语义报告：Worker 自己说的（`completed`/`blocked`/`waiting-human`/`failed`/`progress`）。
  /// **与 [state] 分列，不合并**。
  final String? latestReportState;

  /// 存活查询结果（壳侧有滞后，§2.12.4）。
  final bool isAlive;
}

/// 聚合器。**纯函数**。
abstract final class StateProjection {
  /// 聚合：`candidate = (state == done) ? idle : state`，再取秩最大值，初值 idle。
  ///
  /// [sessions] 为空时返回 `idle`（不是 `thinking`：没有活干就是闲着）。
  static AggregateState aggregate(Iterable<SessionSnapshot> sessions) {
    int maxRank = AggregateState.idle.rank;
    for (final SessionSnapshot session in sessions) {
      final SessionState effective = _effective(session);
      if (effective.rank > maxRank) maxRank = effective.rank;
    }
    return AggregateState.fromRank(maxRank);
  }

  /// 存活否决（§2.12.4 末段）：重放事件流得到 `thinking`/`working`，但存活查询说
  /// 这个会话不在跑，必须降为 `done`。否则强杀后永远显示「在忙」。
  static SessionState _effective(SessionSnapshot session) {
    final SessionState state = session.state;
    if (!session.isAlive && state != SessionState.done) {
      return SessionState.done;
    }
    return state;
  }

  /// 单个会话的显现状态（供 UI 行）。
  static SessionState effectiveState(SessionSnapshot session) =>
      _effective(session);

  /// 执行投影（`activity` 列）的推导：由 Session 级状态映射到三值。
  ///
  /// `done` → `idle`；`blocked` → `error`（失败或缺条件）；其余 → `working`。
  /// **它绝不读 [SessionSnapshot.latestReportState]**：两个字段分列。
  static WorkerActivity activityOf(SessionSnapshot session) {
    return switch (_effective(session)) {
      SessionState.done => WorkerActivity.idle,
      SessionState.blocked => WorkerActivity.error,
      SessionState.thinking || SessionState.working || SessionState.waiting =>
        WorkerActivity.working,
    };
  }

  /// 判定某个聚合态是否「在忙」（供呈现裁剪与触达仲裁用）。
  static bool isBusy(AggregateState state) =>
      state == AggregateState.thinking ||
      state == AggregateState.working ||
      state == AggregateState.waiting;

  /// `done` 折回 `idle` 的单点判据（测试直接断言这条）。
  static AggregateState foldDone(SessionState state) => switch (state) {
    SessionState.done => AggregateState.idle,
    SessionState.thinking => AggregateState.thinking,
    SessionState.working => AggregateState.working,
    SessionState.waiting => AggregateState.waiting,
    SessionState.blocked => AggregateState.blocked,
  };
}
