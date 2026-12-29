/// 提案存储与两阶段闸门（契约 `06` §6.1.1–§6.1.3、§6.3；W1）。
///
/// **提案是唯一写入口的入口。** 它的职责只有三件：
/// 1. 冻结：把步骤转成 `payloadHash`，落 `plans` + `plan_steps_v2`（状态 `proposed`）；
/// 2. 确认：两阶段闸门的第二段（`proposed → confirmed`）；
/// 3. 认领与提交：执行器按 `operationId` 原子认领、按代次写回。
///
/// 三条硬纪律：
/// - **确认后不可改 payload**（§6.1.2）。改需求 = 新提案 + `supersede` 旧提案。
/// - **认领带代次**：每次启动/恢复产生新的 `engineBootId`，每次认领产生单调
///   递增代次。写回以 `planId + stepIndex + claimedBy + 预期状态` 为条件。
/// - **已 committed 的步骤只回放结果**，不重放副作用。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import 'engine_ledger.dart';
import 'payload_hash.dart';
import 'plan_state.dart';
import 'precheck.dart';

/// 一次冻结的结果。
class FreezeResult {
  const FreezeResult({
    required this.planId,
    required this.payloadHash,
    required this.stepCount,
  });

  final String planId;
  final String payloadHash;
  final int stepCount;
}

/// 一个「需人工 resolve」的计划（`plansNeedingHuman()` 的元素）。
class PlanNeedsHuman {
  const PlanNeedsHuman({required this.planId, required this.actions});

  final String planId;

  /// 阻塞该计划的 `unknown` 引擎动作（`needsHuman == true`）。
  final List<EngineActionSnapshot> actions;

  /// 给人看的一句（**不含正文**）。
  String get reason => '有 ${actions.length} 个引擎动作没有结论，需要你确认';
}

/// 一次认领的结果。
class ClaimResult {
  const ClaimResult.claimed({
    required this.planId,
    required this.stepIndex,
    required this.operationId,
    required this.claimedBy,
    required this.specJson,
  }) : granted = true,
       reason = null;

  const ClaimResult.denied({required this.planId, this.stepIndex, this.reason})
    : granted = false,
      operationId = null,
      claimedBy = null,
      specJson = null;

  final bool granted;
  final String planId;
  final int? stepIndex;
  final String? operationId;
  final String? claimedBy;
  final String? specJson;

  /// 拒绝原因（`claim_lost` / `plan_not_executable` / `no_pending_step` /
  /// `payload_hash_changed`）。
  final String? reason;
}

/// 提案存储。**唯一权威实现**（§6.1.1：禁止为 Worker 另建一套）。
class ProposalStore {
  ProposalStore({
    required this.db,
    DateTime Function()? clock,
    String Function()? idFactory,
  }) : _clock = clock ?? DateTime.now,
       _idFactory =
           idFactory ??
           (() => 'plan-${DateTime.now().microsecondsSinceEpoch}');

  final PartnerDatabase db;
  final DateTime Function() _clock;
  final String Function() _idFactory;

  String _iso(DateTime at) => at.toIso8601String();

  /// 冻结一份提案（§6.1.1）。
  ///
  /// **`planId` 与 `stepIndex` 由这里铸**，不接受外部指定（§6.2.4 四字段纪律）。
  /// 落库后状态为 `proposed`——**还不是授权，只是待确认**。
  Future<FreezeResult> freeze({
    required String personaKey,
    required String sessionId,
    required List<FrozenStep> steps,
    String contractVersion = 'v2',
    String? clientTurnId,
  }) async {
    if (steps.isEmpty) {
      throw ArgumentError('提案不能没有步骤');
    }
    final String planId = _idFactory();
    final String hash = PayloadHash.of(steps);
    final String now = _iso(_clock());

    await db.transaction(() async {
      await db.into(db.plans).insert(
        PlansCompanion.insert(
          id: planId,
          personaKey: personaKey,
          sessionId: sessionId,
          status: PlanStatus.proposed.wire,
          contractVersion: contractVersion,
          payloadHash: hash,
          clientTurnId: Value(clientTurnId),
          createdAt: now,
          updatedAt: now,
        ),
      );
      for (final FrozenStep step in steps) {
        await db.into(db.planStepsV2).insert(
          PlanStepsV2Companion.insert(
            planId: planId,
            stepIndex: step.stepIndex,
            operationId: step.operationId(planId),
            domain: step.domain,
            module: step.module,
            operation: step.operation,
            payloadJson: CanonicalJson.encode(step.payload),
            baseVersion: Value(step.baseVersion),
            status: StepStatus.pending.wire,
            createdAt: now,
            updatedAt: now,
          ),
        );
      }
    });

    return FreezeResult(
      planId: planId,
      payloadHash: hash,
      stepCount: steps.length,
    );
  }

  /// 两阶段闸门的第二段：确认（§6.3）。
  ///
  /// **`proposed → confirmed` 才产生执行授权。** 返回 false 表示状态已被
  /// 别处改动（CAS 未命中），调用方不得当成成功。
  ///
  /// ## 预校验在这里跑（契约 §6.1.2）
  ///
  /// 契约原文（`06:89`）：「所有步骤在确认前完成类型注册、字段、枚举、格式、
  /// 路径、版本和引用校验。」以及 `06:99`（v2 修订）：「当提案含 engine 步骤时，
  /// 预校验多一步——**产物引用必须已存在且可读**。壳在冻结时读一次产物算
  /// `contentHash`，读不出来就不得进入确认。」
  ///
  /// **为什么校验放在确认而不是冻结**：冻结只是「记下要做什么」，
  /// 确认才是「授权去做」。用户点确认那一刻，产物必须还在、还能读——
  /// 否则他确认的是 A，执行时会读到 B。
  ///
  /// [jailRoot] 为 null 时跳过产物校验（调用方没有工作区上下文时的诚实降级：
  /// **不做**校验比假装校验过要好，但调用方必须知道这一点）。
  Future<bool> confirm(String planId, {String? jailRoot}) async {
    if (jailRoot != null) {
      final PrecheckResult check = await _precheckPlan(planId, jailRoot);
      if (!check.ok) {
        // **不静默失败**：调用方拿到 false 只能知道「没确认成功」，
        // 不知道为什么。把原因记进日志由 `proposal_store` 的调用方负责，
        // 这里保证的是「不合格的提案绝不进 confirmed」。
        return false;
      }
    }
    return _transition(
      planId,
      from: PlanStatus.proposed,
      to: PlanStatus.confirmed,
    );
  }

  /// 把某计划的步骤读出来跑一次预校验。
  ///
  /// **排序在内存里做**（不写 `orderBy`）：Drift 的 `orderBy` 参数类型是
  /// `OrderClauseGenerator`，为一个「读回来排序」的用途去适配它没有收益；
  /// 步骤数是个位数，内存排序更直白且不依赖生成代码的形态。
  Future<PrecheckResult> _precheckPlan(String planId, String jailRoot) async {
    final List<PlanStepV2Row> rows = await (db.select(db.planStepsV2)
          ..where((t) => t.planId.equals(planId)))
        .get();
    rows.sort(
      (PlanStepV2Row a, PlanStepV2Row b) => a.stepIndex.compareTo(b.stepIndex),
    );

    final List<FrozenStep> steps = <FrozenStep>[];
    for (final PlanStepV2Row row in rows) {
      final Map<String, Object?>? payload = CanonicalJson.decode(row.payloadJson);
      steps.add(
        FrozenStep(
          stepIndex: row.stepIndex,
          domain: row.domain,
          module: row.module,
          operation: row.operation,
          payload: payload ?? const <String, Object?>{},
          baseVersion: row.baseVersion,
        ),
      );
    }
    return Precheck.run(steps: steps, jailRoot: jailRoot);
  }

  /// 取消（只终止未执行意图，已 committed 的事实保留）。
  Future<bool> cancel(String planId, {String? reason}) => _transition(
    planId,
    from: PlanStatus.proposed,
    to: PlanStatus.cancelled,
  );

  /// 被新提案替代（§6.1.2：用户改需求 = 新提案 + supersede 旧提案）。
  Future<bool> supersede(String planId) =>
      _transition(planId, from: PlanStatus.proposed, to: PlanStatus.superseded);

  Future<bool> _transition(
    String planId, {
    required PlanStatus from,
    required PlanStatus to,
  }) async {
    final String? denial = PlanTransitions.check(from, to);
    if (denial != null) return false;
    final int changed =
        await (db.update(db.plans)
              ..where((t) => t.id.equals(planId) & t.status.equals(from.wire)))
            .write(
              PlansCompanion(
                status: Value(to.wire),
                updatedAt: Value(_iso(_clock())),
                settledAt: Value(to.isTerminal ? _iso(_clock()) : null),
              ),
            );
    return changed == 1;
  }

  /// 原子认领下一个 `pending` 步骤（§6.1.3）。
  ///
  /// [executorGeneration] 形如 `boot-7#gen-3`：**不是可复用的进程名**，
  /// 每次启动/恢复都换 `engineBootId`，每次认领递增代次。
  ///
  /// 认领前**必须重读计划状态**并核 `payloadHash`——计划已不是 `confirmed`/
  /// `executing`/`partial` 时不认领（§6.1.4 末段）。
  Future<ClaimResult> claimNext({
    required String planId,
    required String executorGeneration,
    Duration lease = const Duration(minutes: 5),
    String? expectedPayloadHash,
  }) async {
    return db.transaction(() async {
      final PlanRow? plan = await (db.select(
        db.plans,
      )..where((t) => t.id.equals(planId))).getSingleOrNull();
      if (plan == null) {
        return ClaimResult.denied(planId: planId, reason: 'plan_not_found');
      }
      final PlanStatus? status = PlanStatus.tryParse(plan.status);
      if (status == null || !status.allowsStepExecution) {
        return ClaimResult.denied(
          planId: planId,
          reason: 'plan_not_executable:${plan.status}',
        );
      }
      // hash 变了 = 确认的不是当前这份，不得执行（§6.1.2「确认后不可改 payload」）。
      if (expectedPayloadHash != null &&
          expectedPayloadHash != plan.payloadHash) {
        return ClaimResult.denied(
          planId: planId,
          reason: 'payload_hash_changed',
        );
      }

      final List<PlanStepV2Row> pending = await (db.select(db.planStepsV2)
            ..where(
              (t) => t.planId.equals(planId) & t.status.equals('pending'),
            )
            ..orderBy(<OrderingTerm Function($PlanStepsV2Table)>[
              (t) => OrderingTerm.asc(t.stepIndex),
            ]))
          .get();
      if (pending.isEmpty) {
        return ClaimResult.denied(planId: planId, reason: 'no_pending_step');
      }

      final PlanStepV2Row step = pending.first;
      final String now = _iso(_clock());
      final int changed =
          await (db.update(db.planStepsV2)
                ..where(
                  (t) =>
                      t.planId.equals(planId) &
                      t.stepIndex.equals(step.stepIndex) &
                      t.status.equals('pending'),
                ))
              .write(
                PlanStepsV2Companion(
                  status: const Value('claimed'),
                  claimedBy: Value(executorGeneration),
                  claimExpiresAt: Value(_iso(_clock().add(lease))),
                  updatedAt: Value(now),
                ),
              );
      if (changed != 1) {
        // 并发抢同一行：CAS 未命中。
        return ClaimResult.denied(
          planId: planId,
          stepIndex: step.stepIndex,
          reason: 'claim_lost',
        );
      }
      // 计划进 executing（若还在 confirmed）。
      await (db.update(db.plans)
            ..where((t) => t.id.equals(planId) & t.status.equals('confirmed')))
          .write(
            PlansCompanion(
              status: const Value('executing'),
              updatedAt: Value(now),
            ),
          );
      return ClaimResult.claimed(
        planId: planId,
        stepIndex: step.stepIndex,
        operationId: step.operationId,
        claimedBy: executorGeneration,
        specJson: step.payloadJson,
      );
    });
  }

  /// 提交一步（§6.1.3：写回以四元组为条件）。
  ///
  /// **`claim_lost` 不是失败也不是成功**——旧执行器在回收后不得覆盖新代次。
  /// 返回 null 表示成功，非 null 是稳定原因码。
  Future<String?> commitStep({
    required String planId,
    required int stepIndex,
    required String claimedBy,
    String? readBackHash,
    List<String> recordIds = const <String>[],
  }) async {
    return db.transaction(() async {
      final String now = _iso(_clock());
      final int changed =
          await (db.update(db.planStepsV2)
                ..where(
                  (t) =>
                      t.planId.equals(planId) &
                      t.stepIndex.equals(stepIndex) &
                      t.claimedBy.equals(claimedBy) &
                      t.status.equals('claimed'),
                ))
              .write(
                PlanStepsV2Companion(
                  status: const Value('committed'),
                  updatedAt: Value(now),
                  claimExpiresAt: const Value(null),
                ),
              );
      if (changed != 1) return 'claim_lost';

      // 域账本（伙伴域那份；任务/记录域由各自域的 saver 在自己的库里写）。
      // 这里只写 partner 域的账本行，**不跨库**（§6.1.3 v2 修订）。
      await db.into(db.writeLedgerPartner).insertOnConflictUpdate(
        WriteLedgerPartnerCompanion.insert(
          operationId: 'plan:$planId:$stepIndex',
          status: 'committed',
          recordIdsJson: CanonicalJson.encode(recordIds),
          readBackHash: Value(readBackHash),
          at: now,
        ),
      );
      await _refreshPlanStatus(planId);
      return null;
    });
  }

  /// 标记一步失败。
  Future<String?> failStep({
    required String planId,
    required int stepIndex,
    required String claimedBy,
    required String code,
    bool retryable = false,
  }) async {
    return db.transaction(() async {
      final String now = _iso(_clock());
      final int changed =
          await (db.update(db.planStepsV2)
                ..where(
                  (t) =>
                      t.planId.equals(planId) &
                      t.stepIndex.equals(stepIndex) &
                      t.claimedBy.equals(claimedBy) &
                      t.status.equals('claimed'),
                ))
              .write(
                PlanStepsV2Companion(
                  status: const Value('failed'),
                  failCode: Value(code),
                  updatedAt: Value(now),
                ),
              );
      if (changed != 1) return 'claim_lost';
      if (!retryable) {
        await (db.update(db.plans)..where((t) => t.id.equals(planId))).write(
          PlansCompanion(
            status: const Value('failed'),
            updatedAt: Value(now),
            settledAt: Value(now),
          ),
        );
      } else {
        await _refreshPlanStatus(planId);
      }
      return null;
    });
  }

  /// 按步骤实况刷新计划状态（§6.1.4：partial / completed / failed）。
  ///
  /// ## 判定终态前**先看引擎账本**（P8 §6.1 缺陷 3）
  ///
  /// 只看 `plan_steps_v2.status` 会漏掉一件真事：一步在 steps 表里可以是
  /// `failed`，而它的引擎动作账本行是 `unknown`（已发起、无终态帧）。
  /// 那种行**只能人工 resolve**（§6.6.4：`unknown` 在用户 resolve 之前不得
  /// 被任何自动路径改写）。若这里直接判 `completed`，`unknown` 就被终态
  /// 吞掉、并永久冻结——用户再也看不到「还有一件事没结论」。
  ///
  /// 所以顺序改成：**先查 `unknown && disposition IS NULL`，有则不判终态**，
  /// 落到 `partial`（非终态、仍可被看见），并把「需人工」暴露给
  /// [plansNeedingHuman] / [planNeedsHuman] 两个查询入口。
  Future<void> _refreshPlanStatus(String planId) async {
    final List<PlanStepV2Row> steps = await (db.select(
      db.planStepsV2,
    )..where((t) => t.planId.equals(planId))).get();
    final int committed =
        steps.where((PlanStepV2Row s) => s.status == 'committed').length;
    final bool anyPending = steps.any(
      (PlanStepV2Row s) => s.status == 'pending' || s.status == 'claimed',
    );
    final String now = _iso(_clock());

    // ---- 前置：未处置的 `unknown` 引擎动作挡住终态 ----
    //
    // `EngineActionSnapshot.needsHuman` 是这条判定的**唯一**表述
    // （`engine_ledger.dart`）：`unknown` 且 `disposition == null`。
    final List<EngineActionSnapshot> blocking = await _unresolvedUnknownActions(
      planId,
    );
    if (blocking.isNotEmpty) {
      await (db.update(db.plans)..where((t) => t.id.equals(planId))).write(
        PlansCompanion(
          status: const Value('partial'),
          updatedAt: Value(now),
          // **不写 settledAt**：它不是终态，清理任务不得按 90 天回收它。
          settledAt: const Value(null),
        ),
      );
      return;
    }

    if (!anyPending) {
      await (db.update(db.plans)..where((t) => t.id.equals(planId))).write(
        PlansCompanion(
          status: Value(
            committed == steps.length
                ? PlanStatus.completed.wire
                : PlanStatus.failed.wire,
          ),
          updatedAt: Value(now),
          settledAt: Value(now),
        ),
      );
      return;
    }
    if (committed > 0) {
      await (db.update(db.plans)..where((t) => t.id.equals(planId))).write(
        PlansCompanion(
          status: const Value('partial'),
          updatedAt: Value(now),
        ),
      );
    }
  }

  /// 某计划下尚未处置的 `unknown` 引擎动作（`needsHuman` 的生产消费点）。
  Future<List<EngineActionSnapshot>> _unresolvedUnknownActions(
    String planId,
  ) async {
    final EngineActionLedger ledger = EngineActionLedger(
      db: db,
      clock: _clock,
    );
    final List<EngineActionSnapshot> snapshots = await ledger
        .unresolvedUnknowns(planId);
    // **显式消费 `needsHuman`**：不是「查出来就都算」，而是按那一条判据筛。
    return snapshots.where((EngineActionSnapshot s) => s.needsHuman).toList();
  }

  /// 查询入口 1：该计划是否卡在「需人工 resolve」。
  ///
  /// 返回非空即表示有 `unknown` 引擎动作等待用户处置（UI 用它显示
  /// 「需要你确认」状态位；空表示没有待人工项）。
  Future<List<EngineActionSnapshot>> planNeedsHuman(String planId) =>
      _unresolvedUnknownActions(planId);

  /// 查询入口 2：全库范围内「需人工」的计划（带阻塞项，供列表页展示）。
  Future<List<PlanNeedsHuman>> plansNeedingHuman() async {
    final EngineActionLedger ledger = EngineActionLedger(
      db: db,
      clock: _clock,
    );
    final List<EngineActionSnapshot> all = await ledger.allUnresolvedUnknowns();
    final Map<String, List<EngineActionSnapshot>> byPlan =
        <String, List<EngineActionSnapshot>>{};
    for (final EngineActionSnapshot action in all) {
      if (!action.needsHuman) continue;
      final String planId = _planIdOf(action.operationId);
      byPlan.putIfAbsent(planId, () => <EngineActionSnapshot>[]).add(action);
    }
    return <PlanNeedsHuman>[
      for (final MapEntry<String, List<EngineActionSnapshot>> e
          in byPlan.entries)
        PlanNeedsHuman(planId: e.key, actions: e.value),
    ];
  }

  /// `plan:<planId>:<stepIndex>` → `planId`（步骤下标可能含 `:` 之外的字符，
  /// 所以按前两段切，不按 `split(':')` 取第一段）。
  static String _planIdOf(String operationId) {
    if (!operationId.startsWith('plan:')) return operationId;
    final String rest = operationId.substring('plan:'.length);
    final int sep = rest.lastIndexOf(':');
    return sep <= 0 ? rest : rest.substring(0, sep);
  }

  /// 读某伙伴会话下仍处于 `proposed`（待用户确认）的提案，按创建时间升序。
  Future<List<PlanRow>> pendingPlansForSession({
    required String personaKey,
    required String sessionId,
  }) async {
    final List<PlanRow> rows =
        await (db.select(db.plans)..where(
              (t) =>
                  t.personaKey.equals(personaKey) &
                  t.sessionId.equals(sessionId) &
                  t.status.equals(PlanStatus.proposed.wire),
            ))
            .get();
    rows.sort((PlanRow a, PlanRow b) => a.createdAt.compareTo(b.createdAt));
    return rows;
  }

  /// 读计划（诊断与测试）。
  Future<PlanRow?> findPlan(String planId) =>
      (db.select(db.plans)..where((t) => t.id.equals(planId))).getSingleOrNull();

  /// 读步骤。
  Future<List<PlanStepV2Row>> stepsOf(String planId) =>
      (db.select(db.planStepsV2)
            ..where((t) => t.planId.equals(planId))
            ..orderBy(<OrderingTerm Function($PlanStepsV2Table)>[
              (t) => OrderingTerm.asc(t.stepIndex),
            ]))
          .get();
}
