/// 专注结算的落库实现（契约 `12` §12.5；验收 T10、T11）。
///
/// ## 跨库两笔怎么写（这是本文件的核心难题）
///
/// 契约原文：「结算动作 = 运行态行写终态 + 任务域累计列递增 + 结算回执，
/// **跨库两笔按 `05` §5.7.2 逐步提交、以运行态行的事务为准**」。
///
/// 也就是说：
/// 1. **先在伙伴库**把 `focus_sessions` 从「未结算」翻成「已结算」——
///    这一步是**条件更新**（`WHERE settled_at IS NULL`）；
/// 2. **只有拿到 `rowsAffected == 1`** 的那一次，才去任务库加累计列。
///
/// ## 为什么幂等必须落在条件更新上
///
/// 「先查 settledAt、再决定写」在两次并发结算之间会双写——而跨库没有
/// 事务兜底，双写就是**累计列被加了两次**（用户看到「专注了 50 分钟」
/// 而实际只有 25）。条件更新让库层裁决「谁是那一次」：
/// 只有把行从 NULL 翻成非 NULL 的那次拿到 1，其余拿到 0。
///
/// ## 反向不一致怎么处置（必须显式）
///
/// 运行态已 settled 但任务库加累计失败（进程被杀、任务行被删）——
/// 这时**不回滚运行态**：契约说「以运行态行的事务为准」。
/// 代价是「这次专注没进累计」；收益是「绝不会重复累计」。
/// 两害相权，重复累计更糟（它不可自动发现，而漏一次可以从账本补）。
library;

import 'package:drift/drift.dart';

import '../../business/focus_session.dart';
import '../../core/logging/app_logger.dart';
import '../db/databases.dart';
import '../db/focus_tables.dart';
import '../db/task_tables_v2.dart';

/// 一次结算的落库结果（**如实回报**）。
class FocusSettleResult {
  const FocusSettleResult({
    required this.settled,
    required this.seconds,
    required this.isNatural,
    this.reason,
    this.taskUpdated = false,
    this.errorKind,
  });

  /// 本次是否真的完成了结算（**拿到条件更新的那一次**）。
  final bool settled;

  /// 累计的秒数（未结算为 0）。
  final int seconds;

  /// 是否自然结束。
  final bool isNatural;

  /// 不结算的原因（`settled=false` 时非空）。
  final FocusSkipReason? reason;

  /// 任务域累计列是否也更新成功。
  ///
  /// **与 [settled] 分开**：`settled=true` 但 `taskUpdated=false` 是
  /// 「运行态翻了、累计没加」的反向不一致，必须让调用方看见。
  final bool taskUpdated;

  /// 异常类型名（不含正文）。
  final String? errorKind;

  String get code => reason?.wire ?? 'settled';

  Map<String, Object?> toJson() => <String, Object?>{
    'settled': settled,
    'code': code,
    'seconds': seconds,
    'isNatural': isNatural,
    'taskUpdated': taskUpdated,
    if (errorKind != null) 'errorKind': errorKind,
  };
}

/// 专注运行态仓储（**唯一写入口**）。
class FocusSessionStore {
  FocusSessionStore({
    required this.partnerDatabase,
    required this.taskDatabase,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PartnerDatabase partnerDatabase;
  final TaskDatabase taskDatabase;

  final DateTime Function() _clock;

  /// 开一次专注（写入运行态行）。
  ///
  /// [sessionId] 由 `FocusTimer.sessionIdFor(taskId, startedAt)` 构造——
  /// **不在这里生成**：构造规则是契约的一部分，散落两处会漂移。
  ///
  /// ## 返回值的两个拒绝码（不抛）
  ///
  /// | 码 | 场景 |
  /// |---|---|
  /// | `already-running` | 同一时刻已有别的专注在跑（§12.5「同一时刻只有一个」） |
  /// | `duplicate-session` | 同一个 sessionId 重复 start（用户连点两次） |
  ///
  /// 两者都不是错误，是**幂等/互斥的正常结局**。区分开是因为用户看到的
  /// 提示不同：前者是「先结束现在这段」，后者什么都不该发生。
  Future<String> startOrReject({
    required String sessionId,
    required int taskId,
    required int plannedMinutes,
    required DateTime startedAt,
    required String personaKey,
  }) async {
    final FocusSessionRow? active = await activeSession();
    if (active != null) {
      return active.sessionId == sessionId ? 'duplicate-session' : 'already-running';
    }
    final bool ok = await start(
      sessionId: sessionId,
      taskId: taskId,
      plannedMinutes: plannedMinutes,
      startedAt: startedAt,
      personaKey: personaKey,
    );
    return ok ? 'ok' : 'duplicate-session';
  }

  /// 开一次专注（写入运行态行）。
  ///
  /// **它不做互斥判定**：调用方要「同一时刻只有一个」的语义时用
  /// [startOrReject]（那一条会先查活跃会话）。
  Future<bool> start({
    required String sessionId,
    required int taskId,
    required int plannedMinutes,
    required DateTime startedAt,
    required String personaKey,
  }) async {
    final DateTime deadline =
        FocusTimer.deadlineFrom(startedAt, plannedMinutes);
    final int now = _clock().millisecondsSinceEpoch;
    try {
      await partnerDatabase.into(partnerDatabase.focusSessions).insert(
        FocusSessionsCompanion.insert(
          sessionId: sessionId,
          taskId: taskId,
          plannedMinutes: plannedMinutes,
          startedAt: startedAt.millisecondsSinceEpoch,
          deadlineAt: deadline.millisecondsSinceEpoch,
          state: FocusSessionState.running.wire,
          personaKey: personaKey,
          updatedAt: now,
        ),
      );
      return true;
    } catch (error) {
      // 撞主键 = 同一会话重复 start（用户连点两次）。这不是错误，
      // 而是幂等：同一个 sessionId 的第二次 start 什么都不该发生。
      return false;
    }
  }

  /// 暂停：只改 `state` 与 `remainingMs`，**不动 deadline**。
  ///
  /// 契约：「暂停只改 remainingMs」。不动 deadline 的理由——恢复时
  /// 要按「剩余毫秒」重新算 deadline，若原地改 deadline，恢复逻辑就
  /// 得区分「暂停中改过的」与「没改过的」，那是两份状态。
  Future<bool> pause(String sessionId) async {
    final DateTime now = _clock();
    final FocusSessionRow? row = await _read(sessionId);
    if (row == null || row.state != FocusSessionState.running.wire) return false;
    final int remaining = FocusTimer.remaining(
      DateTime.fromMillisecondsSinceEpoch(row.deadlineAt),
      now,
    ).inMilliseconds;
    await (partnerDatabase.update(partnerDatabase.focusSessions)
          ..where((FocusSessions t) => t.sessionId.equals(sessionId)))
        .write(
      FocusSessionsCompanion(
        state: Value<String>(FocusSessionState.paused.wire),
        remainingMs: Value<int?>(remaining),
        updatedAt: Value<int>(now.millisecondsSinceEpoch),
      ),
    );
    return true;
  }

  /// 恢复：按 `remainingMs` 重算 deadline（**不累加流逝时间**）。
  Future<bool> resume(String sessionId) async {
    final FocusSessionRow? row = await _read(sessionId);
    if (row == null || row.state != FocusSessionState.paused.wire) return false;
    final int? remaining = row.remainingMs;
    if (remaining == null) return false;
    final DateTime now = _clock();
    await (partnerDatabase.update(partnerDatabase.focusSessions)
          ..where((FocusSessions t) => t.sessionId.equals(sessionId)))
        .write(
      FocusSessionsCompanion(
        state: Value<String>(FocusSessionState.running.wire),
        deadlineAt: Value<int>(now.millisecondsSinceEpoch + remaining),
        remainingMs: const Value<int?>(null),
        updatedAt: Value<int>(now.millisecondsSinceEpoch),
      ),
    );
    return true;
  }

  /// 取消（**不累计**，终态）。
  Future<bool> cancel(String sessionId) async {
    final FocusSessionRow? row = await _read(sessionId);
    if (row == null || row.state == FocusSessionState.settled.wire) return false;
    await (partnerDatabase.update(partnerDatabase.focusSessions)
          ..where((FocusSessions t) => t.sessionId.equals(sessionId)))
        .write(
      FocusSessionsCompanion(
        state: Value<String>(FocusSessionState.cancelled.wire),
        updatedAt: Value<int>(_clock().millisecondsSinceEpoch),
      ),
    );
    return true;
  }

  /// **结算**（T10 的核心）。
  ///
  /// 三步，顺序不可换：
  /// 1. 读运行态行与任务行 → 交 `FocusSettlementPolicy.decide` 判定；
  /// 2. **条件更新**运行态行（`WHERE settled_at IS NULL`），拿到 1 才算赢；
  /// 3. 赢了才去任务库递增累计三列。
  ///
  /// [explicitEarlyStop] 为 true 表示用户明确「提前结束并记录」
  /// （契约 §12.5：提前结束按实际整秒）。
  Future<FocusSettleResult> settle(
    String sessionId, {
    bool explicitEarlyStop = false,
  }) async {
    final DateTime now = _clock();
    final FocusSessionRow? row = await _read(sessionId);
    if (row == null) {
      return const FocusSettleResult(
        settled: false,
        seconds: 0,
        isNatural: false,
        reason: FocusSkipReason.alreadySettled,
      );
    }

    final TaskRow? task = await (taskDatabase.select(taskDatabase.tasks)
          ..where((Tasks t) => t.id.equals(row.taskId)))
        .getSingleOrNull();

    final FocusSettlement decision = FocusSettlementPolicy.decide(
      state: FocusSessionState.tryParse(row.state) ??
          FocusSessionState.running,
      settledAt: row.settledAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.settledAt!),
      sessionId: sessionId,
      taskLastFocusSessionId: task?.lastFocusSessionId,
      taskExists: task != null,
      taskStatus: task?.status,
      startedAt: DateTime.fromMillisecondsSinceEpoch(row.startedAt),
      deadline: DateTime.fromMillisecondsSinceEpoch(row.deadlineAt),
      plannedMinutes: row.plannedMinutes,
      now: now,
      explicitEarlyStop: explicitEarlyStop,
    );

    if (!decision.shouldSettle) {
      return FocusSettleResult(
        settled: false,
        seconds: 0,
        isNatural: decision.isNatural,
        reason: decision.reason,
      );
    }

    // ---- 步骤 2：条件更新（幂等的执行点）----
    int affected;
    try {
      affected =
          await (partnerDatabase.update(partnerDatabase.focusSessions)
                ..where(
                  (FocusSessions t) =>
                      t.sessionId.equals(sessionId) & t.settledAt.isNull(),
                ))
              .write(
        FocusSessionsCompanion(
          state: Value<String>(FocusSessionState.settled.wire),
          settledAt: Value<int?>(now.millisecondsSinceEpoch),
          remainingMs: const Value<int?>(null),
          updatedAt: Value<int>(now.millisecondsSinceEpoch),
        ),
      );
    } catch (error) {
      return FocusSettleResult(
        settled: false,
        seconds: 0,
        isNatural: decision.isNatural,
        reason: FocusSkipReason.alreadySettled,
        errorKind: error.runtimeType.toString(),
      );
    }

    // **没抢到那一次**：别人已经结算过了。空操作，不动累计列。
    if (affected == 0) {
      return FocusSettleResult(
        settled: false,
        seconds: 0,
        isNatural: decision.isNatural,
        reason: FocusSkipReason.alreadySettled,
      );
    }

    // ---- 步骤 3：任务域累计（只有抢到的那一次才走）----
    bool taskUpdated = false;
    String? errorKind;
    if (task != null) {
      try {
        await (taskDatabase.update(taskDatabase.tasks)
              ..where((Tasks t) => t.id.equals(row.taskId)))
            .write(
          TasksCompanion(
            // **单次累计不超过预设时长**由 decision.seconds 保证
            // （`FocusTimer.settleSeconds` 已封顶）。
            focusSeconds: Value<int>(task.focusSeconds + decision.seconds),
            focusSessions: Value<int>(task.focusSessions + 1),
            lastFocusSessionId: Value<String?>(sessionId),
            updatedAt: Value<DateTime>(now),
          ),
        );
        taskUpdated = true;
      } catch (error) {
        // **不回滚运行态**：契约「以运行态行的事务为准」。
        // 代价是漏一次累计，收益是绝不重复累计。
        errorKind = error.runtimeType.toString();
      }
    }

    // ---- 缺口可见：`taskUpdated: false` 必须留下一条日志（P8 缺陷 12）----
    //
    // ## 为什么不做跨库事务
    //
    // 运行态在 `dshpartner_partner`、累计列在 `dshpartner_task`——**两个物理库
    // 文件**，SQLite 的 ATTACH 事务跨库时无法保证崩溃一致性（且两者不在同一
    // 连接上）。契约 `05` §5.7.2 的裁定就是「逐步提交、以运行态行的事务为准」。
    //
    // ## 为什么不抛也不重试
    //
    // 回滚运行态 = 把「漏一次累计」换成「同一次专注可被重复结算」，
    // 后者不可自动发现（累计被加两次），前者可以从账本补。所以只让缺口
    // **可见**：一条 app 日志，带稳定码与会话/任务 id。
    //
    // ## 只记稳定码与 id
    //
    // 不记任务标题、不记异常原文（`AGENTS` §9；契约 `13` §13.5 L1）。
    if (task != null && !taskUpdated) {
      AppLogger.instance.w(
        'focus 结算跨库缺口 code=focus-task-accumulate-missing '
        'sessionId=$sessionId taskId=${row.taskId} seconds=${decision.seconds} '
        'errorKind=${errorKind ?? 'unknown'}',
        tag: LogTag.db,
      );
    }

    return FocusSettleResult(
      settled: true,
      seconds: decision.seconds,
      isNatural: decision.isNatural,
      taskUpdated: taskUpdated,
      errorKind: errorKind,
    );
  }

  /// 进程重启后的**补结算**（T10 的另一半判据）。
  ///
  /// 契约：「进程被杀/重启按 deadline 恢复，到点只结算一次」。
  ///
  /// 扫全部 `running` / `paused` 且 `deadlineAt <= now` 的行，逐条走同一条
  /// `settle` 路径——**不是另写一套补算逻辑**：两条路径分叉必然导致
  /// 「重启后算出来的秒数」与「实时算出来的」不一致。
  ///
  /// `paused` 的行**不补结算**：暂停中 deadline 是旧的（恢复时才重算），
  /// 用它判到点会把「暂停了三天」当成「到点」。
  Future<List<FocusSettleResult>> settleElapsedOnStartup() async {
    final DateTime now = _clock();
    final List<FocusSessionRow> rows =
        await (partnerDatabase.select(partnerDatabase.focusSessions)
              ..where(
                (FocusSessions t) =>
                    t.state.equals(FocusSessionState.running.wire) &
                    t.settledAt.isNull() &
                    t.deadlineAt.isSmallerOrEqualValue(
                      now.millisecondsSinceEpoch,
                    ),
              ))
            .get();
    final List<FocusSettleResult> out = <FocusSettleResult>[];
    for (final FocusSessionRow row in rows) {
      out.add(await settle(row.sessionId));
    }
    return out;
  }

  /// 当前是否有专注在跑（**触达抑制的唯一判据**，§7.13.3）。
  ///
  /// `paused` 也算：用户只是先停一下，不该趁这个空隙推消息。
  Future<bool> hasActiveFocus() async {
    final List<FocusSessionRow> rows =
        await (partnerDatabase.select(partnerDatabase.focusSessions)
              ..where(
                (FocusSessions t) =>
                    t.state.equals(FocusSessionState.running.wire) |
                    t.state.equals(FocusSessionState.paused.wire),
              ))
            .get();
    return rows.isNotEmpty;
  }

  /// 读一行运行态。
  Future<FocusSessionRow?> _read(String sessionId) =>
      (partnerDatabase.select(partnerDatabase.focusSessions)
            ..where((FocusSessions t) => t.sessionId.equals(sessionId)))
          .getSingleOrNull();

  /// 公开读一行（详情页要按 sessionId 展示当前会话）。
  Future<FocusSessionRow?> readSession(String sessionId) => _read(sessionId);

  /// 当前**唯一**的活跃会话（`running` 或 `paused`）。
  ///
  /// 「同一时刻只有一个专注」是 §12.5 的语义（`FocusController` 的
  /// `otherActive` 判据）：两个并行计时会让「累计了多少分钟」无从回答。
  /// 若库里意外存在多行（手工写入/旧数据），取 `startedAt` 最新的一条，
  /// **不静默合并**——合并会把两次专注算成一次。
  Future<FocusSessionRow?> activeSession() async {
    final List<FocusSessionRow> rows =
        await (partnerDatabase.select(partnerDatabase.focusSessions)
              ..where(
                (FocusSessions t) =>
                    t.state.equals(FocusSessionState.running.wire) |
                    t.state.equals(FocusSessionState.paused.wire),
              )
              ..orderBy(<OrderingTerm Function(FocusSessions)>[
                (FocusSessions t) => OrderingTerm.desc(t.startedAt),
              ])
              ..limit(1))
            .get();
    return rows.isEmpty ? null : rows.first;
  }

  /// 某任务最近一次会话（供详情页判断「这条任务正在专注」）。
  Future<FocusSessionRow?> activeSessionForTask(int taskId) async {
    final FocusSessionRow? active = await activeSession();
    if (active == null) return null;
    return active.taskId == taskId ? active : null;
  }
}
