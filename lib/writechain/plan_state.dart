/// 计划与步骤的状态机（契约 `06` §6.1.4；W1、W9）。
///
/// **计划与步骤用不同状态集，禁止把步骤 `failed` 当成未定义的计划状态。**
/// 这条不是排版讲究：两级状态回答两个不同问题——「这件事走到哪了」（计划）与
/// 「这一步能不能再试」（步骤）。合并成一个枚举，就再也分不清
/// 「某一步重试中」与「整个计划失败了」。
///
/// 三处闭集都在这里，且都有可执行判据：
/// 1. 计划十态（含三个「不该再执行」的终止态）；
/// 2. 步骤五态（`claimed` 必带代次）；
/// 3. 清理规则（非终态 30 天 `abandoned`、终态 90 天）。
library;

/// 计划状态（§6.1.4 表）。
///
/// 十态里五个是终态（`completed` / `failed` / `cancelled` / `superseded` /
/// `abandoned` / `orphaned` 里除前两个之外的语义要分清——见各值注释）。
enum PlanStatus {
  /// 已冻结待确认。可 `confirmed`/`cancelled`/`superseded`/`abandoned`/`orphaned`。
  proposed('proposed', isTerminal: false),

  /// 已授权待认领。
  confirmed('confirmed', isTerminal: false),

  /// 有步骤认领或执行中。**取消只终止未执行步。**
  executing('executing', isTerminal: false),

  /// 已有 `committed`，且仍有 `pending`/可重试失败步。
  /// 续办可回 `executing`，全部完成进 `completed`，不可重试阻断进 `failed`。
  partial('partial', isTerminal: false),

  /// 所有应执行步 `committed`，合法 `skipped` 步均有原因。
  completed('completed', isTerminal: true),

  /// 不可重试失败阻断剩余步骤；**已 `committed` 事实不反向删除**。
  failed('failed', isTerminal: true),

  /// 用户取消。只终止未执行意图。
  cancelled('cancelled', isTerminal: true),

  /// 被新提案替代。
  superseded('superseded', isTerminal: true),

  /// 来源会话删除或放弃。只终止未执行意图。
  abandoned('abandoned', isTerminal: true),

  /// 业务对象已清空或来源不可对账；**永不反向改写业务事实**。
  orphaned('orphaned', isTerminal: true);

  const PlanStatus(this.wire, {required this.isTerminal});

  final String wire;

  /// 是否是终态（终态保留 90 天，非终态 30 天无推进标 abandoned）。
  final bool isTerminal;

  /// 该状态下是否允许继续执行步骤。
  ///
  /// `proposed` 未授权、终态不该再动——两者都不许。
  bool get allowsStepExecution =>
      this == PlanStatus.confirmed ||
      this == PlanStatus.executing ||
      this == PlanStatus.partial;

  static PlanStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final PlanStatus s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 步骤状态（§6.1.4 五态闭集）。
enum StepStatus {
  pending('pending'),
  claimed('claimed'),
  committed('committed'),
  failed('failed'),
  skipped('skipped');

  const StepStatus(this.wire);

  final String wire;

  /// 是否还可以被认领/重试。
  bool get isRunnable => this == StepStatus.pending;

  /// 是否已产生业务事实（`committed` 的事实不反向删除）。
  bool get isFact => this == StepStatus.committed;

  static StepStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final StepStatus s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 计划状态迁移的判定。**纯函数**。
abstract final class PlanTransitions {
  /// 允许的迁移（闭集）。
  ///
  /// 刻意**不**允许 `proposed → executing`：未经确认不得执行。
  /// 也刻意**不**允许任何终态回到非终态：终态回退会让「已 committed 的事实」
  /// 与「计划状态」脱节。
  static const Map<PlanStatus, Set<PlanStatus>> allowed =
      <PlanStatus, Set<PlanStatus>>{
        PlanStatus.proposed: <PlanStatus>{
          PlanStatus.confirmed,
          PlanStatus.cancelled,
          PlanStatus.superseded,
          PlanStatus.abandoned,
          PlanStatus.orphaned,
        },
        PlanStatus.confirmed: <PlanStatus>{
          PlanStatus.executing,
          PlanStatus.cancelled,
          PlanStatus.superseded,
          PlanStatus.abandoned,
          PlanStatus.orphaned,
        },
        PlanStatus.executing: <PlanStatus>{
          PlanStatus.completed,
          PlanStatus.partial,
          PlanStatus.failed,
          PlanStatus.cancelled,
          PlanStatus.abandoned,
          PlanStatus.orphaned,
        },
        PlanStatus.partial: <PlanStatus>{
          // 续办可回 executing。
          PlanStatus.executing,
          PlanStatus.completed,
          PlanStatus.failed,
          PlanStatus.cancelled,
          PlanStatus.abandoned,
          PlanStatus.orphaned,
        },
        // 终态：不再有任何出口。
        PlanStatus.completed: <PlanStatus>{},
        PlanStatus.failed: <PlanStatus>{},
        PlanStatus.cancelled: <PlanStatus>{},
        PlanStatus.superseded: <PlanStatus>{},
        PlanStatus.abandoned: <PlanStatus>{},
        PlanStatus.orphaned: <PlanStatus>{},
      };

  /// 返回 null 表示允许；否则返回稳定拒绝码。
  static String? check(PlanStatus from, PlanStatus to) {
    if (from == to) return null; // 幂等
    if (allowed[from]!.contains(to)) return null;
    return 'plan_transition_denied:${from.wire}->${to.wire}';
  }

  /// 步骤在计划某状态下能否提交。
  ///
  /// 契约 §6.1.4 末段：「步骤提交前必须重读计划状态；计划已
  /// `cancelled`/`superseded`/`abandoned` 时，未提交事务不提交，
  /// 已提交事务按真实回执保留，不反向删除」。
  static String? checkStepCommit({
    required PlanStatus planStatus,
    required StepStatus stepStatus,
  }) {
    if (planStatus.isTerminal) {
      return 'plan_terminal_no_commit:${planStatus.wire}';
    }
    if (!planStatus.allowsStepExecution) {
      return 'plan_not_executable:${planStatus.wire}';
    }
    if (stepStatus.isFact) return null; // 已 committed：保留，不重算
    if (stepStatus == StepStatus.skipped) return null;
    return null;
  }
}

/// 清理规则（§6.1.4 末段）。
abstract final class PlanRetention {
  /// 非终态计划连续多少天无推进 → 标 `abandoned`。
  static const int idleDaysBeforeAbandon = 30;

  /// 终态计划保留多少天。
  static const int terminalRetentionDays = 90;

  /// 判定是否该标 abandoned。
  static bool shouldAbandon({
    required PlanStatus status,
    required Duration sinceLastProgress,
  }) =>
      !status.isTerminal &&
      sinceLastProgress.inDays >= idleDaysBeforeAbandon;

  /// 判定是否该清理（终态超保留期）。
  static bool shouldPurge({
    required PlanStatus status,
    required Duration sinceSettled,
  }) =>
      status.isTerminal && sinceSettled.inDays >= terminalRetentionDays;

  /// 「abandoned 不得自动执行」——这条是清理规则与执行规则的分界。
  static bool mayAutoExecute(PlanStatus status) => status.allowsStepExecution;
}
