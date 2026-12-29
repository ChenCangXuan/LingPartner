/// `continuity_key` 三分支（契约 `02` §2.9；RW-9 的纯逻辑面）。
///
/// key 是「至多一个持有者」的别名：同一个伙伴下，一个 key 只能指向一个 Worker。
/// 它解决的问题是**同一方向的工作不要开第二条线**。
///
/// 硬约束在存储层：`(persona_key, continuity_key)` 上的**部分唯一索引**
/// （`continuity_key IS NOT NULL`）。本文件只做三分支判定与释放点穷举；
/// 索引由表定义承担（表定义待用户裁定，见 `docs/STATE.md` 包 04 债 #1）。
///
/// **释放点必须穷举**（§2.9.3）：stop 落账、archive、启动期收场 interrupted。
/// 三处漏一处，key 就会悬在一个已经死掉的会话上，之后所有「同一方向」的派活
/// 都会撞 `key-busy`。
library;

/// key 持有者的状态快照（只要判分支需要的那几列）。
class KeyHolderSnapshot {
  const KeyHolderSnapshot({
    required this.workerId,
    required this.sessionId,
    required this.activity,
    required this.stopState,
    required this.workspaceId,
  });

  final String workerId;
  final String sessionId;

  /// `working` / `idle` / `error`。
  final String activity;

  /// `running` / `requested` / `stopped`。
  final String stopState;

  /// 跨 workspace 的 key 持有直接报错，不做静默迁移（§2.9.2 末段）。
  final String workspaceId;

  /// 是否可复用（§2.9.2 第二行）：`idle` 且 `stop_state='running'`。
  bool get isReusable => activity == 'idle' && stopState == 'running';

  /// 是否还在跑 / 在停（不可抢）。
  bool get isBusy =>
      activity == 'working' || stopState == 'requested';
}

/// 三分支的判定结果。
enum ContinuityOutcome {
  /// 无持有者：正常新建。
  create('created'),

  /// 持有者 idle 且 running：复用（followup）。
  reuse('reused'),

  /// 持有者还在跑 / 在停：拒绝，可重试。
  keyBusy('key-busy'),

  /// 跨 workspace：直接报错。
  workspaceConflict('workspace-conflict');

  const ContinuityOutcome(this.wire);

  final String wire;
}

/// 一次判定结果。
class ContinuityDecision {
  const ContinuityDecision({
    required this.outcome,
    this.holder,
    this.retryable = false,
    this.message,
  });

  final ContinuityOutcome outcome;

  /// 复用时的持有者（create 时为 null）。
  final KeyHolderSnapshot? holder;

  /// `key-busy` / `workspace-conflict` 时可重试（前者是）。
  final bool retryable;

  final String? message;

  Map<String, Object?> toJson() => <String, Object?>{
    'outcome': outcome.wire,
    if (holder != null) 'sessionId': holder!.sessionId,
    if (retryable) 'retryable': true,
    if (message != null) 'message': message,
  };
}

/// `continuity_key` 三分支判定。**纯函数**。
abstract final class ContinuityKeyResolver {
  /// 判定。
  ///
  /// [holder] 是当前持有该 key 的 Worker 行（无持有者为 null）。
  /// [workspaceId] 是本次派活要用的 workspace。
  static ContinuityDecision resolve({
    required KeyHolderSnapshot? holder,
    required String workspaceId,
  }) {
    // 无持有者 → 正常新建。
    if (holder == null) {
      return const ContinuityDecision(outcome: ContinuityOutcome.create);
    }

    // 跨 workspace → 直接报错，不做静默迁移（§2.9.2 末段）。
    if (holder.workspaceId != workspaceId) {
      return ContinuityDecision(
        outcome: ContinuityOutcome.workspaceConflict,
        holder: holder,
        message:
            'continuity_key 属于另一个 workspace（holder=${holder.workspaceId}, '
            'request=$workspaceId）；不做静默迁移',
      );
    }

    // 持有者 idle 且 running → 复用（也要过并发准入，那是调用方的事）。
    if (holder.isReusable) {
      return ContinuityDecision(
        outcome: ContinuityOutcome.reuse,
        holder: holder,
      );
    }

    // 还在跑 / 在停 → key-busy，retryable。不得抢。
    return ContinuityDecision(
      outcome: ContinuityOutcome.keyBusy,
      holder: holder,
      retryable: true,
      message:
          'continuity_key 被运行中的 Worker 占着（activity=${holder.activity}, '
          'stop_state=${holder.stopState}）；retryable: true',
    );
  }
}

/// 释放点（§2.9.3）。**闭集三处，穷举即判据。**
enum KeyReleasePoint {
  /// stop 落账（§2.13.1 第 6 步：`continuity_key=NULL`）。
  stop('stop'),

  /// archive（§2.13.3 第 6 步：`continuity_key=NULL`）。
  archive('archive'),

  /// 启动期把 interrupted 的 Worker 收场（§2.14.3 第 5 步：
  /// 「置 `activity='error'`、清 `continuity_key`」）。
  startupReconcile('startup-reconcile');

  const KeyReleasePoint(this.wire);

  final String wire;

  /// 三处必须清空 key 的穷举清单（RW-9 的判据就是这个集合）。
  static const List<KeyReleasePoint> all = <KeyReleasePoint>[
    stop,
    archive,
    startupReconcile,
  ];

  /// 该时机的说明（供实现与测试对照）。
  String get requirement => switch (this) {
    stop => 'stop 落账：requested → stopped 的同一事务里 continuity_key = NULL',
    archive => 'archive 成功：写 archived_at 的同一事务里 continuity_key = NULL',
    startupReconcile =>
      '启动期：未收场的 working+running 置 error，同一事务里 continuity_key = NULL',
  };
}

/// 释放动作的审计记录（三处都写，供 RW-9 逐场景核对）。
class KeyReleaseRecord {
  const KeyReleaseRecord({
    required this.workerId,
    required this.continuityKey,
    required this.point,
    required this.at,
  });

  final String workerId;

  /// 被释放的 key（**记下来才能证明"释放的是哪一个"**）。
  final String continuityKey;

  final KeyReleasePoint point;
  final DateTime at;

  Map<String, Object?> toJson() => <String, Object?>{
    'workerId': workerId,
    'continuityKey': continuityKey,
    'point': point.wire,
    'at': at.toIso8601String(),
  };
}
