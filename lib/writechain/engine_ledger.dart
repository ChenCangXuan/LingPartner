/// 引擎账本的状态机（契约 `06` §6.6.3、§6.6.4、§6.7.3；W3、W7、W9）。
///
/// **五态闭集 + `disposition` 处置列 + 单调标记。** 三件事各管一个问题：
/// - `status` 回答「副作用处在哪一步」；
/// - `disposition` 回答「这一行怎么收场」；
/// - `side_effect_started_at` 回答「到底发没发起」——**它是唯一持久化事实**。
///
/// 把它们混在一起就会重演 C11 那个缺陷：崩溃时无合法取值，实现只能在
/// 「静默重试（重复副作用）」与「永久卡住」之间二选一。
library;

import 'package:drift/drift.dart';

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';

/// 停滞检测的三个阈值与三条判据**已搬到 `stall_detector.dart`**。
///
/// 契约 `06` §6.8 的落点一栏点名 `lib/writechain/stall_detector.dart`，
/// 而实现原本长在这里——契约点名的文件不存在、逻辑在别处，是「落点缺失」
/// 的典型形态。搬走后本文件 `export` 它，因此既有 `import 'engine_ledger.dart'`
/// 的调用方与 `test/writechain/engine_ledger_test.dart` **一行不用改**，
/// 而全仓只有一份实现。
export 'stall_detector.dart';

/// `engine_actions.status` 五态（§6.6.3）。
enum EngineStatus {
  /// **未发起**（`side_effect_started_at IS NULL`，可证明无副作用）。允许的下一步：发起。
  pending('pending'),

  /// 已发起，有活动帧。等待。
  running('running'),

  /// 终态帧到达且产物校验通过。可推进后续步骤。
  committed('committed'),

  /// 执行有明确失败结论（终态帧失败），或可证明未发起即作废。
  failed('failed'),

  /// **已发起但无终态帧**（崩溃/断连/reset 中断），也可能根本没发起。
  ///
  /// **只允许用户显式重试或人工核对，不得自动续办。**
  unknown('unknown');

  const EngineStatus(this.wire);

  final String wire;

  static EngineStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final EngineStatus s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 处置列（§6.6.3 的两值闭集）。
///
/// **不占 `status` 的位**：两者语义差别是实质的——`cancelled` 是确定没发生、
/// 可随计划清理；`abandoned` 是可能发生了但不再追、必须留证据——但它们是
/// 「怎么收场」，不是「副作用处在哪一步」。
enum Disposition {
  /// 可证明未发起即作废。前置：`side_effect_started_at IS NULL` 且
  /// `status IN ('pending','failed')`。
  cancelled('cancelled'),

  /// 已发起，用户显式放弃追查。前置：`side_effect_started_at IS NOT NULL`
  /// 且 `status = 'unknown'`。
  abandoned('abandoned');

  const Disposition(this.wire);

  final String wire;

  static Disposition? tryParse(Object? value) {
    if (value is! String) return null;
    for (final Disposition d in values) {
      if (d.wire == value) return d;
    }
    return null;
  }
}

/// `disposition = cancelled` 必带的稳定原因码（§6.6.4 新增 2）。
abstract final class CancelReason {
  static const String userCancelled = 'user-cancelled';
  static const String superseded = 'superseded';
  static const String hashMismatch = 'hash-mismatch';
  static const String versionConflict = 'version-conflict';
  static const String grantRevoked = 'grant-revoked';

  static const List<String> all = <String>[
    userCancelled,
    superseded,
    hashMismatch,
    versionConflict,
    grantRevoked,
  ];
}

/// Human resolve 的三选一（§6.6.4 新增 3）。
enum ResolveKind {
  /// ① 已生效：`status` 记 `committed`，补业务事实（人工确认后写）。
  confirmedSuccess('confirmed-success'),

  /// ② 重试：同一 operationId，`status` 回 `pending`，**新 attempt_no**。
  retry('retry'),

  /// ③ 放弃：`status` 留 `unknown`，`disposition` 记 `abandoned`。
  abandon('abandon');

  const ResolveKind(this.wire);

  final String wire;
}

/// 一条引擎动作的对账相关快照。
class EngineActionSnapshot {
  const EngineActionSnapshot({
    required this.operationId,
    required this.status,
    this.disposition,
    this.reasonCode,
    this.sideEffectStartedAt,
    this.resolveKind,
    this.attemptCount = 0,
  });

  final String operationId;
  final EngineStatus status;
  final Disposition? disposition;
  final String? reasonCode;

  /// **单调标记**：null 表示可证明未发起。
  final DateTime? sideEffectStartedAt;

  final ResolveKind? resolveKind;
  final int attemptCount;

  bool get sideEffectStarted => sideEffectStartedAt != null;

  /// 是否需要人工处理（`unknown` 且未处置）。
  bool get needsHuman => status == EngineStatus.unknown && disposition == null;
}

/// 状态迁移与前置条件判定。**纯函数**。
abstract final class EngineLedgerRules {
  /// 允许的 `status` 迁移。
  ///
  /// **`unknown` 的唯一出口是人工 resolve**（§6.6.4 硬约束：
  /// 「`unknown` 行在用户 resolve 之前不得被任何自动路径改写」）。
  /// 因此这里**没有** `unknown → *` 的自动迁移；`resolve` 走单独方法。
  static const Map<EngineStatus, Set<EngineStatus>> autoTransitions =
      <EngineStatus, Set<EngineStatus>>{
        EngineStatus.pending: <EngineStatus>{
          EngineStatus.running,
          EngineStatus.failed,
        },
        EngineStatus.running: <EngineStatus>{
          EngineStatus.committed,
          EngineStatus.failed,
          EngineStatus.unknown,
        },
        // 终态：自动路径不再动它。
        EngineStatus.committed: <EngineStatus>{},
        EngineStatus.failed: <EngineStatus>{},
        EngineStatus.unknown: <EngineStatus>{},
      };

  /// 自动迁移判定（不含人工 resolve）。
  static String? checkAutoTransition(
    EngineStatus from,
    EngineStatus to, {
    required bool sideEffectStarted,
  }) {
    if (from == to) return null;
    // `pending → running` 必须真的已发起：这是唯一能证明「running」的依据。
    if (to == EngineStatus.running && !sideEffectStarted) {
      return 'running_without_side_effect';
    }
    if (autoTransitions[from]!.contains(to)) return null;
    if (from == EngineStatus.unknown) {
      return 'unknown_requires_human_resolve';
    }
    return 'engine_transition_denied:${from.wire}->${to.wire}';
  }

  /// 写入 `disposition` 的前置校验（与 DB 的 CHECK 双重保险）。
  ///
  /// 返回 null 表示允许；否则是稳定拒绝码。**代码层与 CHECK 层都要有**：
  /// CHECK 保证「无论谁写都拦得住」，代码层保证「模型看到的是可读原因」。
  static String? checkDisposition({
    required Disposition disposition,
    required EngineStatus status,
    required bool sideEffectStarted,
    required String? reasonCode,
  }) {
    if (disposition == Disposition.cancelled) {
      if (sideEffectStarted) return 'cancel_after_side_effect_started';
      if (status != EngineStatus.pending && status != EngineStatus.failed) {
        return 'cancel_requires_pending_or_failed:${status.wire}';
      }
      if (reasonCode == null || reasonCode.isEmpty) {
        return 'cancel_requires_reason_code';
      }
      if (!CancelReason.all.contains(reasonCode)) {
        return 'cancel_unknown_reason:$reasonCode';
      }
      return null;
    }
    // abandoned
    if (!sideEffectStarted) return 'abandon_without_side_effect';
    if (status != EngineStatus.unknown) {
      return 'abandon_requires_unknown:${status.wire}';
    }
    return null;
  }

  /// 人工 resolve 的判定（§6.6.4 新增 3）。
  static ResolveResult resolve({
    required EngineActionSnapshot action,
    required ResolveKind kind,
  }) {
    // 只有 `unknown` 且未处置的行需要且允许 resolve。
    if (action.status != EngineStatus.unknown) {
      return const ResolveResult.denied('resolve_requires_unknown');
    }
    if (action.disposition != null) {
      return const ResolveResult.denied('already_disposed');
    }
    return switch (kind) {
      // ① 已生效：转 committed（补业务事实由调用方在同一事务里做）。
      ResolveKind.confirmedSuccess => const ResolveResult(
        allowed: true,
        nextStatus: EngineStatus.committed,
        needsNewAttempt: false,
      ),
      // ② 重试：回 pending，**新 attempt_no**，复用同一 requestId。
      ResolveKind.retry => const ResolveResult(
        allowed: true,
        nextStatus: EngineStatus.pending,
        needsNewAttempt: true,
      ),
      // ③ 放弃：status 留 unknown，disposition 记 abandoned。
      ResolveKind.abandon => const ResolveResult(
        allowed: true,
        nextStatus: EngineStatus.unknown,
        nextDisposition: Disposition.abandoned,
        needsNewAttempt: false,
      ),
    };
  }

  /// 单调标记的写入值：已存在则保持（`COALESCE` 语义）。
  static DateTime? nextSideEffectMarker({
    required DateTime? existing,
    required DateTime candidate,
  }) => existing ?? candidate;
}

/// resolve 的判定结果。
class ResolveResult {
  const ResolveResult({
    required this.allowed,
    this.nextStatus,
    this.nextDisposition,
    this.needsNewAttempt = false,
    this.denialCode,
  });

  const ResolveResult.denied(String this.denialCode)
    : allowed = false,
      nextStatus = null,
      nextDisposition = null,
      needsNewAttempt = false;

  final bool allowed;
  final EngineStatus? nextStatus;
  final Disposition? nextDisposition;

  /// 是否要新开一次 attempt（选②重试时为 true）。
  final bool needsNewAttempt;

  final String? denialCode;
}

/// 对账结论（§6.7.3 的 `side_effect_started_at` 判据；与 `02` §2.14 同源）。
enum ReconcileVerdict {
  /// 可证明未发生 → `retryable`，可重放。
  retryable('retryable'),

  /// 可能已发生 → `needs-repair`，冻结等人。
  needsRepair('needs-repair');

  const ReconcileVerdict(this.wire);

  final String wire;
}

/// 启动期对账（§6.7）。
abstract final class EngineReconciler {
  /// 唯一判据。
  ///
  /// ```
  /// side_effect_started_at IS NULL  → retryable（可证明没发生，可重放）
  /// side_effect_started_at NOT NULL → needs-repair（可能已发生，冻结等人）
  /// ```
  ///
  /// 选它而不是「超时没终态就算 unknown」的理由只有一句：
  /// **「是否已开始」是持久化事实，「超时」是推断。事实比推断早，也比推断准。**
  static ReconcileVerdict verdictFor({required bool sideEffectStarted}) =>
      sideEffectStarted
      ? ReconcileVerdict.needsRepair
      : ReconcileVerdict.retryable;

  /// 启动期把 `running` 行推进到什么状态。
  ///
  /// `running` 说明已发起过（有活动帧），但崩溃后没有终态帧——按 §6.6.3
  /// 的定义这是 `unknown`，**不是 `failed`**，更不是自动重试。
  static EngineStatus statusAfterCrash(EngineStatus current) =>
      current == EngineStatus.running ? EngineStatus.unknown : current;

  /// 是否允许自动续办（§6.7.5「恢复不 resume」）。
  static bool mayAutoResume(EngineActionSnapshot action) {
    // 已 committed 的只回放结果；未发起过的（pending 且无标记）可续办；
    // 其余（running→unknown、failed、unknown）一律不许。
    if (action.status == EngineStatus.committed) return false;
    if (action.status == EngineStatus.pending && !action.sideEffectStarted) {
      return true;
    }
    return false;
  }
}

// -----------------------------------------------------------------------------
// 账本写入面（P8 §6.1 缺陷 2：表在、零写入点）
// -----------------------------------------------------------------------------

/// 一帧的两种形态。
///
/// **`engine_actions` 只能在终态帧后写入**（`AGENTS` §7）。所以写入面必须先
/// 分清「这是一帧活动」还是「这是一帧终态」——判错的后果是账本里出现
/// 「看起来有结论、其实还在跑」的行，对账器会据此放行自动续办。
enum EngineFrameKind {
  /// 活动帧（`running`）：说明在跑，**不产生账本行**。
  activity('activity'),

  /// 终态帧：唯一允许写账本的一类。
  terminal('terminal');

  const EngineFrameKind(this.wire);

  final String wire;
}

/// 一帧引擎运行的可持久化投影（由 engine 步执行体提供）。
///
/// **本类不判断「该不该写」**：那是 [EngineActionLedger.record] 的事。
/// `AGENTS` §7 的「未 committed 的在途步骤不可自动重发」由写入面的两条
/// 规则保证：非终态帧不写、终态帧不得携带非终态 status。
class EngineStepFrame {
  const EngineStepFrame({
    required this.planId,
    required this.stepIndex,
    required this.kind,
    required this.status,
    this.clientTurnId,
    this.requestId,
    this.dshSessionId,
    this.engineTarget,
    this.sideEffectStartedAt,
    this.artifactRef,
    this.contentHash,
    this.disposition,
    this.reasonCode,
  });

  final String planId;
  final int stepIndex;
  final EngineFrameKind kind;

  /// 五态之一。终态帧只允许 `committed` / `failed` / `unknown`。
  final EngineStatus status;

  final String? clientTurnId;
  final String? requestId;
  final String? dshSessionId;

  /// 终端 id / 工具调用 id（发起后才有的那一项，§6.6.2）。
  final String? engineTarget;

  /// **单调标记**：null 表示可证明未发起。
  final DateTime? sideEffectStartedAt;

  final String? artifactRef;
  final String? contentHash;
  final Disposition? disposition;
  final String? reasonCode;

  bool get isTerminal => kind == EngineFrameKind.terminal;

  /// 契约里的域内幂等键（与 `FrozenStep.operationId` 同格式）。
  String get operationId => 'plan:$planId:$stepIndex';

  /// 终态帧携带的 status 是否真的是「终态」（`AGENTS` §7 的硬约束）。
  bool get carriesTerminalStatus =>
      status == EngineStatus.committed ||
      status == EngineStatus.failed ||
      status == EngineStatus.unknown;

  /// 补/换字段（写链在落账本前用它补齐产物引用，不改判定字段）。
  EngineStepFrame copyWith({
    String? artifactRef,
    String? contentHash,
    String? engineTarget,
    DateTime? sideEffectStartedAt,
    String? clientTurnId,
    String? requestId,
    String? dshSessionId,
  }) => EngineStepFrame(
    planId: planId,
    stepIndex: stepIndex,
    kind: kind,
    status: status,
    clientTurnId: clientTurnId ?? this.clientTurnId,
    requestId: requestId ?? this.requestId,
    dshSessionId: dshSessionId ?? this.dshSessionId,
    engineTarget: engineTarget ?? this.engineTarget,
    sideEffectStartedAt: sideEffectStartedAt ?? this.sideEffectStartedAt,
    artifactRef: artifactRef ?? this.artifactRef,
    contentHash: contentHash ?? this.contentHash,
    disposition: disposition,
    reasonCode: reasonCode,
  );
}

/// 一次账本写入的结果（**不抛**，返回稳定码——与域提交器同一纪律）。
class EngineLedgerWrite {
  const EngineLedgerWrite.written(this.operationId)
    : code = null,
      written = true;

  const EngineLedgerWrite.rejected(this.code)
    : operationId = null,
      written = false;

  final bool written;
  final String? operationId;

  /// 拒绝时的稳定码：`not_terminal_frame` /
  /// `terminal_frame_with_nonterminal_status` / `ledger_write_failed` /
  /// `cancel_after_side_effect_started` 等（含 `EngineLedgerRules` 的判定码）。
  final String? code;

  @override
  String toString() =>
      'EngineLedgerWrite(written=$written, code=$code, operationId=$operationId)';
}

/// `engine_actions` 的**唯一写入面**。
///
/// ## 为什么写入面长在 `engine_ledger.dart`
///
/// 契约 `06` §6.6.3 的落点就是本文件；表定义在 `writechain_tables.dart`。
/// 写入逻辑放到别处（例如写链里直接 `insert`）会让「什么算终态」这条判定
/// 散落成两份——P8 缺陷 2 的成因正是「表在、判定在、写入面不存在」。
///
/// ## 三条写入规则（都可执行）
///
/// 1. **非终态帧不写**（返回 `not_terminal_frame`）：这是 `AGENTS` §7
///    「`engine_actions` 只能在终态帧后写入」的执行形式。
/// 2. **终态帧不得携带非终态 status**（`pending` / `running` → 拒绝）：
///    「终态帧说还在跑」是自相矛盾的一帧，写进去就等于给对账器一个假结论。
/// 3. **`side_effect_started_at` 单调**：已存在则保持（`COALESCE` 语义），
///    绝不回退成 null——「是否已发起」是唯一持久化事实（§6.7.3）。
///
/// ## 本类不做什么
///
/// - 不发起、不重试、不推进 `plan_steps_v2`（那是写链的事）；
/// - 不自动把 `unknown` 改回任何状态（§6.6.4：只能人工 resolve）。
class EngineActionLedger {
  EngineActionLedger({required this.db, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final PartnerDatabase db;
  final DateTime Function() _clock;

  /// 写一帧。**只有终态帧会落行。**
  Future<EngineLedgerWrite> record(EngineStepFrame frame) async {
    if (!frame.isTerminal) {
      return const EngineLedgerWrite.rejected('not_terminal_frame');
    }
    if (!frame.carriesTerminalStatus) {
      return const EngineLedgerWrite.rejected(
        'terminal_frame_with_nonterminal_status',
      );
    }
    final Disposition? disposition = frame.disposition;

    final String operationId = frame.operationId;
    final String now = _clock().toIso8601String();
    String? markerText;
    String? rejectionCode;
    Disposition? storedDisposition;
    String? storedReasonCode = frame.reasonCode;
    try {
      await db.transaction(() async {
        final EngineActionV2Row? existing = await (db.select(
          db.engineActionsV2,
        )..where((t) => t.operationId.equals(operationId))).getSingleOrNull();
        if (existing != null) {
          final EngineStatus? current = EngineStatus.tryParse(existing.status);
          if (current != null && current != frame.status) {
            final String? denial = EngineLedgerRules.checkAutoTransition(
              current,
              frame.status,
              sideEffectStarted:
                  existing.sideEffectStartedAt != null ||
                  frame.sideEffectStartedAt != null,
            );
            if (denial != null) {
              rejectionCode = denial;
              return;
            }
          }
          if (existing.disposition != null) {
            if (disposition != null &&
                existing.disposition != disposition.wire) {
              rejectionCode = 'disposition_already_recorded';
              return;
            }
            storedDisposition = Disposition.tryParse(existing.disposition);
            storedReasonCode = existing.reasonCode;
          } else {
            if (disposition != null) {
              final String? denial = EngineLedgerRules.checkDisposition(
                disposition: disposition,
                status: frame.status,
                sideEffectStarted:
                    existing.sideEffectStartedAt != null ||
                    frame.sideEffectStartedAt != null,
                reasonCode: frame.reasonCode,
              );
              if (denial != null) {
                rejectionCode = denial;
                return;
              }
            }
            storedDisposition = disposition;
            storedReasonCode = frame.reasonCode;
          }
        } else if (disposition != null) {
          final String? denial = EngineLedgerRules.checkDisposition(
            disposition: disposition,
            status: frame.status,
            sideEffectStarted: frame.sideEffectStartedAt != null,
            reasonCode: frame.reasonCode,
          );
          if (denial != null) {
            rejectionCode = denial;
            return;
          }
          storedDisposition = disposition;
          storedReasonCode = frame.reasonCode;
        }
        // **单调标记**：已有值保持（`COALESCE` 语义），绝不因这一帧没带就抹掉。
        //
        // `committed` 必须有值：提交成功即证明副作用发起过（§6.7.3 的
        // 「是否已开始」是持久化事实）。`failed` / `unknown` 允许为 null
        // ——「可证明未发起就失败」与「可能没发起」都是合法事实。
        markerText =
            existing?.sideEffectStartedAt ??
            frame.sideEffectStartedAt?.toIso8601String() ??
            (frame.status == EngineStatus.committed ? now : null);
        await db
            .into(db.engineActionsV2)
            .insertOnConflictUpdate(
              EngineActionsV2Companion.insert(
                id: existing?.id ?? operationId,
                operationId: operationId,
                planId: frame.planId,
                stepIndex: frame.stepIndex,
                clientTurnId: Value<String?>(frame.clientTurnId),
                requestId: Value<String?>(frame.requestId),
                dshSessionId: Value<String?>(frame.dshSessionId),
                engineTarget: Value<String?>(frame.engineTarget),
                status: frame.status.wire,
                disposition: Value<String?>(storedDisposition?.wire),
                reasonCode: Value<String?>(storedReasonCode),
                sideEffectStartedAt: Value<String?>(markerText),
                artifactRef: Value<String?>(
                  existing?.artifactRef ?? frame.artifactRef,
                ),
                contentHash: Value<String?>(
                  existing?.contentHash ?? frame.contentHash,
                ),
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
              ),
            );
      });
    } on Object catch (error) {
      return EngineLedgerWrite.rejected(
        'ledger_write_failed:${error.runtimeType}',
      );
    }
    if (rejectionCode != null) {
      return EngineLedgerWrite.rejected(rejectionCode!);
    }
    // ---- 审计第二输入：`日志/engine-actions-<date>.log`（P8 缺陷 9）----
    //
    // **必须在账本行落库之后**：这份日志是 `伙伴/audit/engine_actions.yaml`
    // 的时间序视图（§10.2.6「与 engine_actions.yaml 同源，不新增事实」）。
    // 写在事务里会出现「日志说有、库里没有」——那正是「第二输入」最坏的形态。
    //
    // 字段只取账本已有的列（不新增事实），且不含产物内容与路径。
    AppLogger.instance.audit(
      AuditLogChannel.engineActions,
      'action',
      <String, String>{
        'operationId': operationId,
        'planId': frame.planId,
        'stepIndex': '${frame.stepIndex}',
        'status': frame.status.wire,
        if (storedDisposition != null) 'disposition': storedDisposition!.wire,
        if (storedReasonCode != null) 'reasonCode': storedReasonCode!,
        if (markerText != null) 'sideEffectStartedAt': markerText!,
      },
      at: _clock(),
    );
    return EngineLedgerWrite.written(operationId);
  }

  /// 某计划下**尚未处置的 `unknown`** 动作（供 `NeedsHuman` 消费点用）。
  Future<List<EngineActionSnapshot>> unresolvedUnknowns(String planId) async {
    final List<EngineActionV2Row> rows = await (db.select(db.engineActionsV2)
          ..where(
            (t) =>
                t.planId.equals(planId) &
                t.status.equals(EngineStatus.unknown.wire),
          ))
        .get();
    return <EngineActionSnapshot>[
      for (final EngineActionV2Row row in rows)
        if (row.disposition == null) _snapshotOf(row),
    ];
  }

  /// 全库范围内「需要人工 resolve」的动作（UI/查询入口的唯一数据源）。
  Future<List<EngineActionSnapshot>> allUnresolvedUnknowns() async {
    final List<EngineActionV2Row> rows = await (db.select(db.engineActionsV2)
          ..where(
            (t) =>
                t.status.equals(EngineStatus.unknown.wire) &
                t.disposition.isNull(),
          ))
        .get();
    return <EngineActionSnapshot>[for (final EngineActionV2Row row in rows) _snapshotOf(row)];
  }

  static EngineActionSnapshot _snapshotOf(EngineActionV2Row row) =>
      EngineActionSnapshot(
        operationId: row.operationId,
        status: EngineStatus.tryParse(row.status) ?? EngineStatus.unknown,
        disposition: Disposition.tryParse(row.disposition),
        reasonCode: row.reasonCode,
        sideEffectStartedAt: row.sideEffectStartedAt == null
            ? null
            : DateTime.tryParse(row.sideEffectStartedAt!),
        resolveKind: null,
        attemptCount: 0,
      );
}
