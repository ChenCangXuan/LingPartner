/// Worker 派活三表的真实落库实现（契约 `05` §5.1.5、`02` §2.6/§2.7/§2.9/§2.13/§2.14）。
///
/// **这是「三写同事务」的唯一落点**（`02` §2.6.4）：报告进库时，
/// Worker 行最新报告字段、投递行、ask 行必须在**一个事务**里写完。
/// DeepSeekBot 的事务标签是 `['assignments','source-event','bot-inbox']`——
/// 我们对应的三张表就是这三个。
///
/// 三条纪律在这份实现里：
/// 1. **`side_effect_started_at` 单调**（§2.14.1）：用 `COALESCE` 写，
///    代码层用 [SideEffectMarker.nextValue] 再挡一次（双保险，因为
///    这个标记一旦回退，崩溃对账就永远判错）。
/// 2. **`continuity_key` 的释放点穷举**（§2.9.3）：stop / archive / 启动对账
///    三处都在本文件里，没有第四处，也不允许别处直接 UPDATE 这一列。
/// 3. **`requestId` 重投复用**（§2.14.3）：同一 assignment 下同 requestId
///    不插入第二行，而是更新原行（这是 DSH 侧判重的本地镜像）。
library;

import 'dart:async';

import 'package:drift/drift.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../worker/assignment_store_port.dart';
import '../../worker/continuity_key.dart';
import '../../worker/crash_reconcile.dart';
import '../../worker/execution_port.dart';
import '../../worker/models/workpad_proof_models.dart';
import '../../worker/report_tool.dart';
import '../../worker/worker_step.dart' show WorkerStepSink, kMaxWorkerSteps;
import '../db/databases.dart';
import 'host_session_mirror_store.dart';
import '../db/tables.dart';

/// 阶段 5 链路态失败码闭集（契约 `02` §2.4.1/§2.4.2、`00` §0.5 I9）。
///
/// **出处**：
/// - `02` §2.4.1：「当前没有任何活跃连接时不建工作线行、也不排进队列等它上线，
///   按阶段 5 的失败形态落 `activity='error'` + `dispatch_failure_code='host-unreachable'`」；
/// - `02` §2.4.2：「投递失败把该行 `activity` 置 error、`dispatch_failure_code` 写稳定码
///   （host-unreachable 等）、`continuity_key` 保持不动」；
/// - `00` §0.5 I9：远程不可达必须如实呈现，不许继续显示 `working`。
///
/// **闭集**：只有这两个码。链路态失败**不进 outcome 闭集**（`00` §0.5 I9），
/// 只落在 `worker_assignments.dispatch_failure_code` 这一列上。
const String kDispatchFailureHostUnreachable = 'host-unreachable';

/// 投递失败（宿主可达但投递本身失败）时的稳定码（契约 `02` §2.4.2）。
const String kDispatchFailureDeliveryFailed = 'delivery-failed';

/// 全部链路态失败码。写库前必须查这张表（未登记的码一律拒绝写）。
const Set<String> kAssignmentDispatchFailureCodes = <String>{
  kDispatchFailureHostUnreachable,
  kDispatchFailureDeliveryFailed,
};

/// 待办性质闭集（D52）：`worker_asks.kind` 的两值，与表级 CHECK 一致。
///
/// 与 `worker_assignments.kind`（`local`/`remote` 工作线类型）同名不同义：
/// 这里记的是「这条待办是审批还是澄清提问」，别混。
const String kAskKindApproval = 'approval';
const String kAskKindQuestion = 'question';

/// 只按报告状态判待办性质：等人决策的 `waitingHuman` 记 `approval`，
/// 其余一律 `question`。**禁止用 summary 文本猜**——文本是给用户看的，
/// 不是分类依据。
String askKindOf(ReportState state) =>
    state == ReportState.waitingHuman ? kAskKindApproval : kAskKindQuestion;

/// 一次报告写库的结果。
class ReportWriteResult {
  const ReportWriteResult({
    required this.persisted,
    required this.askCreated,
    required this.askResolved,
    required this.wokeRouter,
    this.error,
    this.lastProcessedSeq,
    this.reviewState = MissionReviewState.none,
    this.autoCompleteLinkedTaskId,
  });

  final bool persisted;

  /// 本次新建的 ask id（`expects_reply=true` 时非空）。
  final String? askCreated;

  /// 本次因终态报告被清掉的 ask 数量。
  final int askResolved;

  /// 是否应立刻叫醒 Router（§2.6.4 步 4）。
  final bool wokeRouter;

  final String? error;

  /// 本次报告写库后该会话的新游标值（契约 `02` §2.5.8）。
  ///
  /// 只在 `recordReport` 同时给了 `reportSessionId` 与 `reportSeq` 时非空；
  /// 既有调用点不传这两个参数，此处恒为 null，行为不变。
  final int? lastProcessedSeq;

  /// 报告落库后的验收态（智能分流产出，见 `shouldEnterPendingReview`）。
  final MissionReviewState reviewState;

  /// 轻任务直达完成且绑定了 `linkedTaskId` 时回传，供上游自动勾销对应清单任务。
  final String? autoCompleteLinkedTaskId;

  Map<String, Object?> toJson() => <String, Object?>{
    'persisted': persisted,
    'wokeRouter': wokeRouter,
    'askCreated': askCreated,
    'askResolved': askResolved,
    'reviewState': reviewState.wireValue,
    if (autoCompleteLinkedTaskId != null)
      'autoCompleteLinkedTaskId': autoCompleteLinkedTaskId,
    if (error != null) 'error': error,
  };
}

/// Worker 派活三表的仓储。
class WorkerAssignmentStore implements AssignmentStorePort, WorkerStepSink {
  WorkerAssignmentStore({required this.db, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;
  static int _idSequence = 0;
  final PartnerDatabase db;
  final DateTime Function() _clock;

  /// 按数据库实例共享的工作线写事件流（广播）。
  ///
  /// 生产里 `ReportIngest`、`WorkerAssignmentPort`、启动对账各自持有新的
  /// `WorkerAssignmentStore(db: layer.partnerDatabase)` 实例；若每实例独建流，
  /// 回收侧写完终态 `setActivity('idle')` 时端口侧 `waitUntil` 收不到帧、必然
  /// 干等到超时。按 [PartnerDatabase] 用 [Expando] 共享同一广播流：同库跨实例
  /// 毫秒级唤醒，不同测试内存库仍完全隔离且随库 GC 自动释放。
  static final Expando<StreamController<void>> _dbChanges =
      Expando<StreamController<void>>('worker_assignment_changes');

  StreamController<void> get _changes =>
      _dbChanges[db] ??= StreamController<void>.broadcast();

  /// 工作线行的写事件流。
  ///
  /// 契约 02 的 §2.11 里「whenIdle 不存在」的缺口由「事件流 + 兜底超时」补齐：
  /// 事件负责及时唤醒，超时负责在事件丢失时给出确定答案。
  Stream<void> get changes => _changes.stream;

  /// 发一帧变更事件。
  ///
  /// 只在**写成功之后**调用：失败或早退路径若也发，等待方会白查一遍库。
  /// 不提供 close：本库由 PartnerDatabase 管生命周期，测试用内存库，
  /// 关流反而会让复用同一 store 的用例收到 StateError。
  void _emitChange({
    String assignmentId = '',
    String activity = '',
    String? stopState,
  }) {
    if (!_changes.isClosed) _changes.add(null);
    PartnerDomainEventBus.shared.emit(
      WorklineUpdatedEvent(
        assignmentId: assignmentId,
        activity: activity,
        stopState: stopState,
        occurredAt: _clock(),
      ),
    );
  }

  String _iso(DateTime at) => at.toIso8601String();

  // ---------------------------------------------------------------------------
  // AssignmentStorePort（`create_assignment` 用）
  // ---------------------------------------------------------------------------

  @override
  Future<KeyHolderSnapshot?> findKeyHolder({
    required String personaKey,
    required String continuityKey,
  }) async {
    final List<WorkerAssignmentRow> rows =
        await (db.select(db.workerAssignments)..where(
              (t) =>
                  t.personaKey.equals(personaKey) &
                  t.continuityKey.equals(continuityKey),
            ))
            .get();
    if (rows.isEmpty) return null;
    final WorkerAssignmentRow row = rows.first;
    return KeyHolderSnapshot(
      workerId: row.id,
      sessionId: row.sessionId,
      activity: row.activity,
      stopState: row.stopState,
      workspaceId: row.workspaceId,
    );
  }

  @override
  Future<String> insertWorkerRow({
    required String personaKey,
    required String sessionId,
    required String title,
    required String description,
    required String? continuityKey,

    /// 派活方的**伙伴会话** id（契约 `05` §5.1.5 的 `origin_session_id`）。
    ///
    /// **可空是语义要求，不是省事**：`02` §2.7 允许从后台/定时任务派活，
    /// 那时没有「会话」这个发起方。落库的是三级回落**最终解析出的那个**。
    String? originSessionId,

    /// **引擎工作区身份串**（契约 `02` §2.7.1）。
    ///
    /// 非空 → 写实值，`workspace_backfill_state='mapped'`（新行天然已映射）。
    /// 为 null → 写 `'default'` 并标 `unresolved`：如实记录「这条派活没落进区」，
    /// 而不是让缺省值冒充正常值。`'default'` 在两条后端都合法却指不同目录
    /// （内置 = rootfs 空目录，远程 = 宿主进程 cwd），放平会让两个区串味。
    String? workspaceId,

    /// 工作线类型（契约 `02` §2.3）：`remote` 缺省，`local` 是手机 Worker。
    ///
    /// **由端口层显式传入**，服务层（`AssignmentService`）不认这一列——
    /// 它只判准入与连续性，不判「活在哪里跑」。
    String kind = 'remote',

    /// 派活时请求的模型 id（契约 `02` §2.4.4 第一级）。
    ///
    /// **可空是语义**：null = 这次派活没请求模型（第三级「跟随会话默认」），
    /// 落库即 NULL，与「请求了但没生效」的 0 严格分开。
    ///
    /// 生效与否**不在这里判**：真生效要等会话建好、`session/selectModel`
    /// 走完才知道，那时再写 [setModelOutcome]。本方法只记「请求了什么」。
    String? modelRequested,

    /// 派活时请求的推理档位 id（契约 `02` §2.4.4）。
    ///
    /// **只在同时给了 `modelRequested` 时才可能有值**：档位是模型选择的附属
    /// 项，离开具体模型没有意义。null = 这次派活没请求档位。
    ///
    /// 与 [modelRequested] 同理由本方法记「请求了什么」，生效与否留给
    /// [setModelOutcome] 的 `effortApplied`。
    String? effortRequested,
  }) async {
    final String now = _iso(_clock());
    final String id = 'wa-${_clock().microsecondsSinceEpoch}-${++_idSequence}';
    final bool hasWorkspace =
        workspaceId != null && workspaceId.trim().isNotEmpty;
    await db
        .into(db.workerAssignments)
        .insert(
          WorkerAssignmentsCompanion.insert(
            id: id,
            personaKey: personaKey,
            sessionId: sessionId,
            title: title,
            description: description,
            continuityKey: Value(continuityKey),
            originSessionId: Value(originSessionId),
            workspaceId: Value(hasWorkspace ? workspaceId : 'default'),
            workspaceBackfillState: Value(
              hasWorkspace ? 'mapped' : 'unresolved',
            ),
            kind: Value(kind),
            modelRequested: Value(modelRequested),
            effortRequested: Value(effortRequested),
            activity: 'working',
            createdAt: now,
            updatedAt: now,
          ),
        );
    // **返回行 id，不是 sessionId**：这两个是不同的身份（`05` §5.1.5），
    // 调用方要的是 `assignments.id` 才能后续 stop/inspect/archive。
    // 首版返回了 sessionId，导致所有后续调用都 `not-found`——这是集成测试
    // 才咬出来的（单元测试都在同一个假 store 里，分不出两者的差别）。
    _emitChange();
    return id;
  }

  // ---------------------------------------------------------------------------
  // 投递（`02` §2.8、§2.14.3）
  // ---------------------------------------------------------------------------

  /// 记录一次投递。**同一 (assignmentId, requestId) 不插第二行，改为更新**
  /// ——这是 DSH 侧 `hasPromptRequest` 判重的本地镜像（§2.14.3）。
  Future<void> recordDelivery({
    required String id,
    required String assignmentId,
    required String requestId,
    required String intent,
    required String deliveryMode,
    required bool degraded,
    required String outcome,
    String? errorKind,
    DateTime? sideEffectStartedAt,
    bool markSideEffectStarted = true,
  }) async {
    final List<WorkerDeliveryRow> existing =
        await (db.select(db.workerDeliveries)..where(
              (t) =>
                  t.assignmentId.equals(assignmentId) &
                  t.requestId.equals(requestId),
            ))
            .get();

    if (existing.isEmpty) {
      await db.into(db.workerDeliveries).insert(
        WorkerDeliveriesCompanion.insert(
          id: id,
          assignmentId: assignmentId,
          requestId: requestId,
          intent: intent,
          deliveryMode: deliveryMode,
          degraded: Value(degraded),
          outcome: outcome,
          errorKind: Value(errorKind),
          sideEffectStartedAt: Value(
            markSideEffectStarted && sideEffectStartedAt != null
                ? _iso(sideEffectStartedAt)
                : null,
          ),
          createdAt: _iso(_clock()),
        ),
      );
      _emitChange();
      return;
    }

    // 已存在：只更新结果与单调标记，**不改 id、不改 requestId、不改 intent**。
    final WorkerDeliveryRow old = existing.first;
    final DateTime? oldMarker = old.sideEffectStartedAt == null
        ? null
        : DateTime.tryParse(old.sideEffectStartedAt!);
    final DateTime? merged = markSideEffectStarted
        ? SideEffectMarker.nextValue(
            existing: oldMarker,
            candidate: sideEffectStartedAt ?? _clock(),
          )
        : oldMarker;
    await (db.update(db.workerDeliveries)..where((t) => t.id.equals(old.id)))
        .write(
          WorkerDeliveriesCompanion(
            outcome: Value(outcome),
            degraded: Value(old.degraded || degraded),
            errorKind: Value(errorKind),
            sideEffectStartedAt: Value(merged == null ? null : _iso(merged)),
          ),
        );
    _emitChange();
  }

  /// 打副作用标记（`02` §2.14.1 的单调写）。
  Future<void> markSideEffectStarted({
    required String assignmentId,
    required String requestId,
    DateTime? at,
  }) async {
    final List<WorkerDeliveryRow> rows =
        await (db.select(db.workerDeliveries)..where(
              (t) =>
                  t.assignmentId.equals(assignmentId) &
                  t.requestId.equals(requestId),
            ))
            .get();
    if (rows.isEmpty) return;
    final WorkerDeliveryRow row = rows.first;
    final DateTime? oldMarker = row.sideEffectStartedAt == null
        ? null
        : DateTime.tryParse(row.sideEffectStartedAt!);
    final DateTime merged =
        SideEffectMarker.nextValue(
          existing: oldMarker,
          candidate: at ?? _clock(),
        ) ??
        (at ?? _clock());
    await (db.update(
      db.workerDeliveries,
    )..where((t) => t.id.equals(row.id))).write(
      WorkerDeliveriesCompanion(sideEffectStartedAt: Value(_iso(merged))),
    );
    _emitChange();
  }

  // ---------------------------------------------------------------------------
  // 报告三写同事务（`02` §2.6.4；RW-6）
  // ---------------------------------------------------------------------------

  /// 读某会话已处理到的最后一条 `tool/call` 的 `seq`（契约 `02` §2.5.8）。
  ///
  /// 无行返回 null：启动期回扫据此按 `last_processed_seq + 1` 取起点。
  Future<int?> lastProcessedReportSeq(String sessionId) async {
    final List<ReportCursorRow> rows = await (db.select(
      db.reportCursors,
    )..where((t) => t.sessionId.equals(sessionId))).get();
    if (rows.isEmpty) return null;
    return rows.single.lastProcessedSeq;
  }

  /// 写一条报告。**四件事在一个事务里**：
  /// 1. 更新 Worker 行的最新报告字段（`state` / `summary` / `at`）；
  /// 2. 记录投递结果（若给了 requestId）；
  /// 3. 按 §2.6.5 处置 ask（终态清全部、`expects_reply` 新建、progress 不清）；
  /// 4. 推进 `report_cursor`（仅当给了 reportSessionId + reportSeq，§2.5.8）。
  ///
  /// 返回 [ReportWriteResult]，其中 `wokeRouter` 决定 §2.6.4 步 4。
  Future<ReportWriteResult> recordReport({
    required String assignmentId,
    required WorkerReport report,
    String? deliveryId,
    String? requestId,
    String? deliveryMode,
    String? reportSessionId,
    int? reportSeq,
    bool explicitlyRequestedReview = false,
  }) async {
    return db.transaction(() async {
      final String now = _iso(_clock());

      // ---- 1. 更新 Worker 行 ----
      final WorkerAssignmentRow? row = await (db.select(
        db.workerAssignments,
      )..where((t) => t.id.equals(assignmentId))).getSingleOrNull();
      if (row == null) {
        return const ReportWriteResult(
          persisted: false,
          askCreated: null,
          askResolved: 0,
          wokeRouter: false,
          error: 'assignment_not_found',
        );
      }

      // 终态唯一性（§2.6.2）：已报过终态时拒绝再报。
      final String? rejection = TerminalReportGuard.check(
        report,
        alreadyTerminal:
            row.latestReportState != null &&
            ReportState.tryParse(row.latestReportState!)?.isTerminal == true,
      );
      if (rejection != null) {
        return ReportWriteResult(
          persisted: false,
          askCreated: null,
          askResolved: 0,
          wokeRouter: false,
          error: rejection,
        );
      }

      // 合并活目标板、交付凭证与智能验收分流（v31）。
      final WorkpadSnapshot? nextWorkpad = report.hasWorkpadUpdate
          ? report.applyWorkpadTo(
              WorkpadSnapshot.fromJsonStringOrEmpty(row.workpadJson),
            )
          : null;
      final List<ProofItem> existingProof = ProofItem.decodeListJson(
        row.proofJson,
      );
      final List<ProofItem> mergedProof;
      final bool proofChanged;
      if (report.proof == null) {
        mergedProof = existingProof;
        proofChanged = false;
      } else if (report.proof!.isEmpty) {
        mergedProof = const <ProofItem>[];
        proofChanged = true;
      } else {
        mergedProof = ProofItem.mergeProofItems(existingProof, report.proof!);
        proofChanged = true;
      }

      final MissionReviewState currentReviewState =
          MissionReviewState.tryParse(row.reviewState) ??
          MissionReviewState.none;
      MissionReviewState effectiveReviewState = currentReviewState;
      bool reviewStateChanged = false;
      if (report.state == ReportState.completed) {
        final bool enterReview = shouldEnterPendingReview(
          isRemote: row.kind != 'local',
          needsReviewFlag: report.needsReview ?? false,
          proof: mergedProof,
          explicitlyRequestedReview: explicitlyRequestedReview,
        );
        effectiveReviewState = enterReview
            ? MissionReviewState.pendingReview
            : MissionReviewState.none;
        reviewStateChanged = true;
      }
      final String? linkedTask = row.linkedTaskId?.trim();
      final String? autoCompleteLinkedTaskId =
          report.state == ReportState.completed &&
              effectiveReviewState == MissionReviewState.none &&
              linkedTask != null &&
              linkedTask.isNotEmpty
          ? linkedTask
          : null;

      // 终态报告（completed / failed）是这条线的结束点：与派发失败、stop 一样
      // 在同一事务内停下工作线并释放 key，避免 key 悬在已结束的会话上（统一
      // 终态收口裁定；契约 02 §2.6.2 终态定义、§2.10.3 收口）。非终态报告只
      // 更新报告字段，工作线继续保持原样。
      final bool terminal = report.state.isTerminal;
      final bool closeTerminal = terminal && row.stopState != 'requested';
      await (db.update(
        db.workerAssignments,
      )..where((t) => t.id.equals(assignmentId))).write(
        WorkerAssignmentsCompanion(
          latestReportState: Value(report.state.wire),
          latestReportSummary: Value(report.summary),
          latestReportAt: Value(now),
          updatedAt: Value(now),
          workpadJson: nextWorkpad != null
              ? Value<String>(nextWorkpad.toJsonString())
              : const Value<String>.absent(),
          proofJson: proofChanged
              ? Value<String>(ProofItem.encodeListJson(mergedProof))
              : const Value<String>.absent(),
          reviewState: reviewStateChanged
              ? Value<String>(effectiveReviewState.wireValue)
              : const Value<String>.absent(),
          activity: closeTerminal
              ? Value(report.state == ReportState.completed ? 'idle' : 'error')
              : const Value<String>.absent(),
          stopState: closeTerminal
              ? const Value('stopped')
              : const Value<String>.absent(),
          continuityKey: closeTerminal
              ? const Value<String?>(null)
              : const Value<String?>.absent(),
        ),
      );

      // ---- 2. 记录投递（可选）----
      if (requestId != null && deliveryId != null) {
        final List<WorkerDeliveryRow> existing =
            await (db.select(db.workerDeliveries)..where(
                  (t) =>
                      t.assignmentId.equals(assignmentId) &
                      t.requestId.equals(requestId),
                ))
                .get();
        if (existing.isEmpty) {
          await db
              .into(db.workerDeliveries)
              .insert(
                WorkerDeliveriesCompanion.insert(
                  id: deliveryId,
                  assignmentId: assignmentId,
                  requestId: requestId,
                  intent: 'next-step',
                  deliveryMode: deliveryMode ?? 'queue',
                  degraded: const Value(false),
                  outcome: 'accepted',
                  createdAt: now,
                ),
              );
        }
      }

      // ---- 3. ask 处置（§2.6.5）----
      //
      // **顺序必须是「先清、后建」**，且分两种情况清：
      // - 本次是终态 → 清掉全部旧 ask（resolution='terminal-report'）；
      // - 本次 expects_reply → 清掉全部旧 ask（resolution='superseded'）。
      //
      // 第一版写成「终态清 → 再建新 ask」，于是 `blocked`+`expects_reply=true`
      // 这条**最常见**的组合会被自己的清理逻辑立刻抹掉：它既是终态（要清）
      // 又要建 ask（要留）。测试 `终态报告清掉全部未解决 ask` 与
      // `新的 expects_reply 覆盖旧 ask` 一起把它咬出来了。
      //
      // 正确的语义：清的是**旧的**，本次要建的那条属于「新的」。
      int resolved = 0;
      if (report.clearsOpenAsk || report.createsOpenAsk) {
        final List<WorkerAskRow> open =
            await (db.select(db.workerAsks)..where(
                  (t) =>
                      t.assignmentId.equals(assignmentId) &
                      t.resolvedAt.isNull(),
                ))
                .get();
        resolved = open.length;
        if (resolved > 0) {
          await (db.update(db.workerAsks)..where(
                (t) =>
                    t.assignmentId.equals(assignmentId) & t.resolvedAt.isNull(),
              ))
              .write(
                WorkerAsksCompanion(
                  resolvedAt: Value(now),
                  // 同一份报告既是终态又要问问题时，把旧 ask 记成
                  // `terminal-report`——因为真正的原因是「这一轮结束了」，
                  // 而不是「被另一个问题顶替」。
                  resolution: Value(
                    report.clearsOpenAsk ? 'terminal-report' : 'superseded',
                  ),
                ),
              );
        }
      }

      String? askCreated;
      if (report.createsOpenAsk) {
        askCreated = 'ask-${_clock().microsecondsSinceEpoch}';
        await db
            .into(db.workerAsks)
            .insert(
              WorkerAsksCompanion.insert(
                id: askCreated,
                assignmentId: assignmentId,
                deliveryId: Value(deliveryId),
                summary: report.summary,
                kind: Value(askKindOf(report.state)),
                createdAt: now,
              ),
            );
      }

      // ---- 4. 报告回收游标（§2.5.8）----
      // 与上面三写同处这个事务：内容落库了但游标没推，进程在两者之间被杀就
      // 会重复回扫这一段；游标推了但内容没落库，那段历史就永远读不到。
      //
      // 只增不减：存在时用 MAX(存量, 本次)，乱序/重投的旧 seq 不能把回扫起点
      // 往回拉。两个参数都为空时整段跳过——既有调用点完全不碰这张表。
      int? lastProcessedSeq;
      if (reportSessionId != null && reportSeq != null) {
        await db.customStatement(
          'INSERT INTO report_cursor '
          '(session_id, last_processed_seq, updated_at) VALUES (?, ?, ?) '
          'ON CONFLICT(session_id) DO UPDATE SET '
          'last_processed_seq = MAX('
          'report_cursor.last_processed_seq, excluded.last_processed_seq), '
          'updated_at = excluded.updated_at',
          <Object?>[reportSessionId, reportSeq, now],
        );
        final List<ReportCursorRow> cursorRows = await (db.select(
          db.reportCursors,
        )..where((t) => t.sessionId.equals(reportSessionId))).get();
        lastProcessedSeq = cursorRows.single.lastProcessedSeq;
      }

      _emitChange();
      return ReportWriteResult(
        persisted: true,
        askCreated: askCreated,
        askResolved: resolved,
        wokeRouter: report.wakesRouter,
        lastProcessedSeq: lastProcessedSeq,
        reviewState: effectiveReviewState,
        autoCompleteLinkedTaskId: autoCompleteLinkedTaskId,
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 停止与归档（`02` §2.13；三处 key 释放点里的两处）
  // ---------------------------------------------------------------------------

  /// stop 的第 3 步：关准入（`running → requested`）。
  ///
  /// **必须是最早的持久化动作**（§2.13.2）：先取消会让 pending inbox 里的消息
  /// 在新 turn 被处理，那正是「stop 决策之后还干了活」。
  Future<bool> closeAdmission(String assignmentId) async {
    final int changed =
        await (db.update(db.workerAssignments)..where(
              (t) => t.id.equals(assignmentId) & t.stopState.equals('running'),
            ))
            .write(
              WorkerAssignmentsCompanion(
                stopState: const Value('requested'),
                updatedAt: Value(_iso(_clock())),
              ),
            );
    if (changed == 1) _emitChange();
    return changed == 1;
  }

  /// stop 的第 6 步：CAS 置终态 + 同事务清 key 与 ask。
  ///
  /// 返回是否成功（`changes === 1` 才算，§2.13.1）。
  Future<bool> commitStopped(String assignmentId) async {
    return db.transaction(() async {
      final String now = _iso(_clock());
      final int changed =
          await (db.update(db.workerAssignments)..where(
                (t) =>
                    t.id.equals(assignmentId) & t.stopState.equals('requested'),
              ))
              .write(
                WorkerAssignmentsCompanion(
                  stopState: const Value('stopped'),
                  activity: const Value('idle'),
                  continuityKey: const Value(null),
                  updatedAt: Value(now),
                ),
              );
      if (changed != 1) return false;
      // 清 open ask（§2.13.1 第 6 步）。
      await (db.update(db.workerAsks)..where(
            (t) => t.assignmentId.equals(assignmentId) & t.resolvedAt.isNull(),
          ))
          .write(
            WorkerAsksCompanion(
              resolvedAt: Value(now),
              resolution: const Value('manual'),
            ),
          );
      _emitChange();
      return true;
    });
  }

  /// 第 5 步超时或投递未知：关闭准入并保留待核，**不是当成功**。
  Future<void> markStopUncertain(String assignmentId) async {
    await freezeForStopVerification(assignmentId);
  }

  /// 冻结后续写入，保留连续性键和未决问题，等待原生核对或迟到回执。
  Future<bool> freezeForStopVerification(String assignmentId) async {
    final bool changed = await db.transaction(() async {
      final WorkerAssignmentRow? row = await findById(assignmentId);
      if (row == null || row.stopState == 'stopped') return false;
      final String now = _iso(_clock());
      final int updated =
          await (db.update(db.workerAssignments)..where(
                (t) =>
                    t.id.equals(assignmentId) &
                    t.stopState.equals(row.stopState),
              ))
              .write(
                WorkerAssignmentsCompanion(
                  activity: const Value('error'),
                  stopState: const Value('requested'),
                  updatedAt: Value(now),
                ),
              );
      return updated == 1;
    });
    if (changed) {
      _emitChange(
        assignmentId: assignmentId,
        activity: 'error',
        stopState: 'requested',
      );
    }
    return changed;
  }

  /// 归档成功后写入归档时刻并释放连续性键。
  Future<void> commitArchived(String assignmentId) async {
    final String now = _iso(_clock());
    await (db.update(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).write(
      WorkerAssignmentsCompanion(
        archivedAt: Value(now),
        continuityKey: const Value(null),
        updatedAt: Value(now),
      ),
    );
    _emitChange();
  }

  /// 删除一条工作线行（测试与清理路径用）。
  Future<void> deleteAssignment(String id) async {
    await (db.delete(db.workerAssignments)..where((t) => t.id.equals(id))).go();
    _emitChange();
  }

  /// 启动期对账：在途与停止待核行都必须经原生核对后再收场。
  Future<List<ReconcileDecision>> reconcileOnStartup({
    required String personaKey,
    required Future<bool> Function(String assignmentId) sessionExists,
    required Future<bool> Function(String requestId) requestTraceFound,
    ExecutionPort? execution,
  }) async {
    final List<WorkerAssignmentRow> rows =
        await (db.select(db.workerAssignments)..where(
              (t) =>
                  t.personaKey.equals(personaKey) &
                  t.kind.equals('remote') &
                  ((t.activity.equals('working') &
                          t.stopState.equals('running')) |
                      t.stopState.equals('requested')),
            ))
            .get();

    final List<ReconcileDecision> decisions = <ReconcileDecision>[];
    for (final WorkerAssignmentRow row in rows) {
      final List<WorkerDeliveryRow> deliveries = await (db.select(
        db.workerDeliveries,
      )..where((t) => t.assignmentId.equals(row.id))).get();
      final WorkerDeliveryRow? last = deliveries.isEmpty
          ? null
          : (List<WorkerDeliveryRow>.of(deliveries)..sort(
                  (WorkerDeliveryRow a, WorkerDeliveryRow b) =>
                      b.createdAt.compareTo(a.createdAt),
                ))
                .first;
      final LookupResult native = await _lookupFor(execution, row, deliveries);

      final ReconcileDecision decision = CrashReconciler.decide(
        ReconcileSubject(
          workerId: row.id,
          requestId: last?.requestId ?? '',
          activity: row.activity,
          stopState: row.stopState,
          sideEffectStartedAt: last?.sideEffectStartedAt == null
              ? null
              : DateTime.tryParse(last!.sideEffectStartedAt!),
          sessionExists: await sessionExists(row.id),
          requestTraceFound:
              native.requestTraceFound ||
              (last == null ? false : await requestTraceFound(last.requestId)),
          nativeLookup: native.verdict,
        ),
      );
      decisions.add(decision);

      switch (decision.outcome) {
        case ReconcileOutcome.stopVerified:
          await commitStopped(row.id);
          break;
        case ReconcileOutcome.stopUnverified:
        case ReconcileOutcome.stillActive:
        case ReconcileOutcome.ambiguous:
          await freezeForStopVerification(row.id);
          break;
        case ReconcileOutcome.interrupted:
          await (db.update(
            db.workerAssignments,
          )..where((t) => t.id.equals(row.id))).write(
            WorkerAssignmentsCompanion(
              activity: const Value('error'),
              continuityKey: const Value(null),
              updatedAt: Value(_iso(_clock())),
            ),
          );
          break;
        case ReconcileOutcome.uniqueEvidence:
        case ReconcileOutcome.provenNotHappened:
          break;
      }
    }

    // ---- 存量修复：原生核对通过后才收口 ----
    final DateTime nowDt = _clock();
    final String nowIso = _iso(nowDt);
    final String staleBefore = _iso(
      nowDt.subtract(const Duration(minutes: 10)),
    );
    final List<WorkerAssignmentRow> legacyRows =
        await (db.select(db.workerAssignments)..where(
              (t) =>
                  t.personaKey.equals(personaKey) &
                  t.kind.equals('remote') &
                  ((t.stopState.equals('running') &
                          (t.latestReportState.equals('completed') |
                              t.latestReportState.equals('failed') |
                              (t.activity.equals('error') &
                                  t.dispatchFailureCode.isNotNull()))) |
                      (t.dispatchFailureCode.isNotNull() &
                          t.archivedAt.isNull() &
                          t.updatedAt.isSmallerThanValue(staleBefore))),
            ))
            .get();

    for (final WorkerAssignmentRow row in legacyRows) {
      final List<WorkerDeliveryRow> deliveries = await (db.select(
        db.workerDeliveries,
      )..where((t) => t.assignmentId.equals(row.id))).get();
      final bool uncertainDelivery = deliveries.any(
        (WorkerDeliveryRow d) => d.outcome == 'accept-uncertain',
      );
      final LookupResult native = await _lookupFor(execution, row, deliveries);
      final ReportState? reportState = ReportState.tryParse(
        row.latestReportState,
      );
      final bool neverCreated =
          row.hostId == null &&
          row.dispatchFailureCode == kDispatchFailureHostUnreachable;

      if (row.stopState == 'running' &&
          (reportState == ReportState.completed ||
              reportState == ReportState.failed ||
              row.dispatchFailureCode != null)) {
        if (!uncertainDelivery && (neverCreated || native.provenStopped)) {
          await (db.update(
            db.workerAssignments,
          )..where((t) => t.id.equals(row.id))).write(
            WorkerAssignmentsCompanion(
              activity: Value(
                reportState == ReportState.completed ? 'idle' : 'error',
              ),
              stopState: const Value('stopped'),
              continuityKey: const Value<String?>(null),
              updatedAt: Value(nowIso),
            ),
          );
        } else {
          await freezeForStopVerification(row.id);
        }
        continue;
      }

      if (row.dispatchFailureCode != null &&
          row.archivedAt == null &&
          row.updatedAt.compareTo(staleBefore) < 0 &&
          !uncertainDelivery) {
        bool exists = true;
        try {
          exists = await sessionExists(row.id);
        } catch (_) {
          exists = true;
        }
        if (!exists && native.provenStopped) {
          await (db.update(db.workerAssignments)
                ..where((t) => t.id.equals(row.id)))
              .write(WorkerAssignmentsCompanion(archivedAt: Value(nowIso)));
        }
      }
    }
    _emitChange();
    return decisions;
  }

  Future<LookupResult> _lookupFor(
    ExecutionPort? execution,
    WorkerAssignmentRow row,
    List<WorkerDeliveryRow> deliveries,
  ) async {
    if (execution == null) {
      return const LookupResult.indeterminate('execution-lookup-unavailable');
    }
    final String rawHandoff = row.handedOffToSessionId?.trim() ?? '';
    final bool hasSeparateHandoff =
        rawHandoff.isNotEmpty && rawHandoff != row.sessionId;
    if (hasSeparateHandoff && !await ownsHandoffSession(row)) {
      return const LookupResult.indeterminate('handoff-ownership-unverified');
    }
    try {
      return await execution.lookup(
        ActionKey(
          assignmentId: row.id,
          sessionId: row.sessionId,
          handoffSessionId: hasSeparateHandoff ? rawHandoff : null,
          requestIds: <String>[
            for (final WorkerDeliveryRow d in deliveries) d.requestId,
          ],
          hasUncertainDelivery: deliveries.any(
            (WorkerDeliveryRow d) => d.outcome == 'accept-uncertain',
          ),
        ),
      );
    } catch (_) {
      return const LookupResult.indeterminate('execution-lookup-failed');
    }
  }

  /// 读一行（诊断与测试用）。
  Future<WorkerAssignmentRow?> findById(String id) => (db.select(
    db.workerAssignments,
  )..where((t) => t.id.equals(id))).getSingleOrNull();

  /// 该人格名下**是否还有在跑的工作线**（D46 沉默兜底的判据）。
  ///
  /// 口径：`personaKey` & `activity='working'` & `stop_state='running'`。
  ///
  /// **刻意不看 `kind`**：契约 `02` §2.12.4 写的是「有 `activity='working'` 的
  /// 工作线」，没限定远程还是本地。本地 Worker 在跑且久未开口，恰好也是一类
  /// 「看起来卡住」的场景，兜底不该漏掉它。
  ///
  /// **与 [reconcileOnStartup] 的差别是有意的**：那个方法要拿 `session_id` 去问
  /// 宿主「这个会话还在吗」，本地行在宿主上根本不存在，所以它必须只看远程；
  /// 这里是「有没有人在干活」，与执行位置无关。
  ///
  /// 不看 `stop_state='running'` 不行：已经停下的行仍算「在跑」，兜底永远不会停。
  ///
  /// **只读**：不写 `activity`、不写 `stop_state`，看门狗不许判工作线死活。
  Future<bool> hasWorkingForPersona(String personaKey) async {
    final WorkerAssignmentRow? row =
        await (db.select(db.workerAssignments)
              ..where(
                (t) =>
                    t.personaKey.equals(personaKey) &
                    t.activity.equals('working') &
                    t.stopState.equals('running'),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  /// 当前**正在干活**的会话 id 集合（报告回收的调度优先级输入）。
  ///
  /// 口径：`activity='working'` 且 `stop_state='running'`，与
  /// [hasWorkingForPersona] 一致。报告回收每拍要决定「先看谁」，逐个会话
  /// 反查一行在 1799 个在册会话上是 1799 次查询；一次查全表再在内存里比对
  /// 便宜得多，也不产生任何网络请求。
  Future<Set<String>> workingSessionIds() async {
    final List<WorkerAssignmentRow> rows =
        await (db.select(db.workerAssignments)..where(
              (t) =>
                  t.activity.equals('working') & t.stopState.equals('running'),
            ))
            .get();
    return <String>{
      for (final WorkerAssignmentRow row in rows)
        if (row.sessionId.trim().isNotEmpty) row.sessionId,
    };
  }

  /// 按 **Worker 的 DSH 会话 id** 读一行（报告回收的定位入口，§2.6.4）。
  ///
  /// 归属由壳侧按 `worker_assignments.session_id` 判，不依赖信封自带符号，所以
  /// **只做精确匹配**，查不到返回 null 交给调用方决定「留着等下一次」。按「只有
  /// 一条在跑」猜会让 A 的报告记到 B 头上且不报错，不采用。该列在
  /// `databases.dart` 的 `onCreate` 里建了唯一索引，真出现两条同会话是身份错乱，
  /// `getSingleOrNull` 会抛——那是对的，不该静默取第一条。
  Future<WorkerAssignmentRow?> findBySessionId(String sessionId) => (db.select(
    db.workerAssignments,
  )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();

  /// 交接字段只是历史线索。目标会话必须仍由同一条工作线直接占用，才能
  /// 作为该工作线的壳参与取消与核对；占用方不同、没有占用方或查询失败都
  /// 不能由字段本身推出归属。
  Future<bool> ownsHandoffSession(WorkerAssignmentRow row) async {
    final String target = row.handedOffToSessionId?.trim() ?? '';
    if (target.isEmpty || target == row.sessionId) return true;
    try {
      final WorkerAssignmentRow? owner = await findBySessionId(target);
      return owner?.id == row.id && owner?.sessionId == target;
    } catch (_) {
      return false;
    }
  }

  /// 按会话 id 或已交接目标会话 id 查找工作线行（供 0 秒审批快轨与换壳兜底查根）。
  Future<WorkerAssignmentRow?> findBySessionOrHandedOff(
    String sessionId,
  ) async {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return null;
    final List<WorkerAssignmentRow> rows =
        await (db.select(db.workerAssignments)
              ..where(
                (t) =>
                    t.sessionId.equals(sid) |
                    t.handedOffToSessionId.equals(sid),
              )
              ..orderBy(<OrderClauseGenerator<WorkerAssignments>>[
                (WorkerAssignments t) => OrderingTerm.desc(t.updatedAt),
              ])
              ..limit(1))
            .get();
    return rows.isEmpty ? null : rows.first;
  }

  /// 换壳交接（`continuation_handoff`）单事务原子过户：
  ///
  /// 1. 持久化 `host_session_mirror.handed_off_to_session_id = newSessionId`；
  /// 2. 将未归档的 `worker_assignments` 行的 `session_id` 由 [oldSessionId] 过户至
  ///    [newSessionId]（同步更新 `handed_off_to_session_id`，遇唯一索引冲突安全跳过）；
  /// 3. 为 [newSessionId] 幂等初始化 `report_cursor`（从 0 起步，绝不把旧会话高 seq
  ///    复制过来吞掉新壳早期报告）。
  ///
  /// 幂等：重复对同一对 `(oldSessionId, newSessionId)` 调用返回 `false` 不报错。
  Future<bool> migrateSessionOnHandoff({
    required String oldSessionId,
    required String newSessionId,
    String? hostId,
  }) async {
    final String oldId = oldSessionId.trim();
    final String newId = newSessionId.trim();
    if (oldId.isEmpty || newId.isEmpty || oldId == newId) return false;

    final String nowIso = _iso(_clock());
    final WorkerAssignmentRow? migrated = await db.transaction(() async {
      // 1. 在镜像表持久化线性换壳边（不经过 upsertMirror 以保持镜像唯一写入方边界）。
      final mirrors = HostSessionMirrorStore(db: db, clock: _clock);
      if (hostId != null &&
          (!await mirrors.ownsSession(oldId, hostId) ||
              !await mirrors.ownsSession(newId, hostId))) {
        return null;
      }
      final existingMirror = await mirrors.mirrorOf(oldId);
      if (existingMirror == null) {
        await db
            .into(db.hostSessionMirror)
            .insert(
              HostSessionMirrorCompanion.insert(
                sessionId: oldId,
                hostId: hostId ?? '',
                title: '',
                workspaceId: '',
                activity: 'idle',
                lastSeenSeq: 0,
                observedAt: nowIso,
                handedOffToSessionId: Value<String?>(newId),
              ),
              mode: InsertMode.insertOrIgnore,
            );
      } else if (existingMirror.handedOffToSessionId != newId) {
        await (db.update(
          db.hostSessionMirror,
        )..where((t) => t.sessionId.equals(oldId))).write(
          HostSessionMirrorCompanion(
            handedOffToSessionId: Value<String?>(newId),
          ),
        );
      }

      // 2. 查未归档的活跃派活行；已过户或不存在时幂等退出。
      final WorkerAssignmentRow? row =
          await (db.select(db.workerAssignments)
                ..where(
                  (t) => t.sessionId.equals(oldId) & t.archivedAt.isNull(),
                )
                ..limit(1))
              .getSingleOrNull();
      if (row == null) return null;

      // 唯一索引冲突守卫：若已有另一条工作线占用 newId，只记交接指向不破坏唯一约束。
      final occupied = await findBySessionId(newId);
      if (occupied != null && occupied.id != row.id) {
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(row.id))).write(
          WorkerAssignmentsCompanion(
            handedOffToSessionId: Value<String?>(newId),
            updatedAt: Value<String>(nowIso),
          ),
        );
        return null;
      }

      await (db.update(
        db.workerAssignments,
      )..where((t) => t.id.equals(row.id))).write(
        WorkerAssignmentsCompanion(
          sessionId: Value<String>(newId),
          handedOffToSessionId: Value<String?>(newId),
          updatedAt: Value<String>(nowIso),
        ),
      );

      // 3. 为新壳初始化报告游标（从 0 起步，避免遗漏新会话首批报告）。
      await db
          .into(db.reportCursors)
          .insert(
            ReportCursorsCompanion.insert(
              sessionId: newId,
              lastProcessedSeq: const Value<int>(0),
              updatedAt: nowIso,
            ),
            mode: InsertMode.insertOrIgnore,
          );
      return row;
    });

    if (migrated == null) return false;
    _emitChange(
      assignmentId: migrated.id,
      activity: migrated.activity,
      stopState: migrated.stopState,
    );
    return true;
  }

  /// 列出全部人格下的派活行（供跨双端根事项聚合器使用）。
  Future<List<WorkerAssignmentRow>> listAll({
    bool includeArchived = false,
    String? kind,
  }) async {
    final List<WorkerAssignmentRow> rows = await db
        .select(db.workerAssignments)
        .get();
    final List<WorkerAssignmentRow> visible = kind == null
        ? rows
        : rows.where((WorkerAssignmentRow r) => r.kind == kind).toList();
    final List<WorkerAssignmentRow> out = includeArchived
        ? visible
        : visible
              .where((WorkerAssignmentRow r) => r.archivedAt == null)
              .toList();
    out.sort((WorkerAssignmentRow a, WorkerAssignmentRow b) {
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return b.id.compareTo(a.id);
    });
    return out;
  }

  /// 列该 persona 的全部派活（`list_assignments` 的数据源，§2.2.3）。
  ///
  /// [includeArchived] 为 false 时过滤掉 `archived_at` 非空的行——
  /// 归档「只影响默认可见性，不影响事实查询」（§2.13.4），所以是过滤而不是删除。
  /// [kind] 为 null 时给全部类型（列表页用），给值时只给该类型。
  Future<List<WorkerAssignmentRow>> listForPersona(
    String personaKey, {
    bool includeArchived = false,
    String? kind,
  }) async {
    final List<WorkerAssignmentRow> rows = await (db.select(
      db.workerAssignments,
    )..where((t) => t.personaKey.equals(personaKey))).get();
    final List<WorkerAssignmentRow> visible = kind == null
        ? rows
        : rows.where((WorkerAssignmentRow r) => r.kind == kind).toList();
    final List<WorkerAssignmentRow> out = includeArchived
        ? visible
        : visible
              .where((WorkerAssignmentRow r) => r.archivedAt == null)
              .toList();
    // 稳定顺序：最近更新在前，同时间按 id 倒序（确定性）。
    out.sort((WorkerAssignmentRow a, WorkerAssignmentRow b) {
      final int byTime = b.updatedAt.compareTo(a.updatedAt);
      if (byTime != 0) return byTime;
      return b.id.compareTo(a.id);
    });
    return out;
  }

  /// 设工作线类型（契约 `02` §2.3）。
  ///
  /// **为什么端口层要单独写一次**：`kind` 是端口层的判定（活在哪里跑），
  /// 服务层的 `CreateAssignmentRequest` 不带它（改服务层会牵动不在本波白名单
  /// 的文件）。两步之间只隔一次读写，且 `insertWorkerRow` 的默认值是 `remote`——
  /// 中间态被读到也只是「暂时显示成远程」，不会冒充成功。
  Future<void> setKind(String assignmentId, String kind) async {
    final String now = _iso(_clock());
    await (db.update(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).write(
      WorkerAssignmentsCompanion(kind: Value(kind), updatedAt: Value(now)),
    );
    _emitChange();
  }

  /// 设执行投影（`working`/`idle`/`error`），并推进 `updated_at`。
  ///
  /// **本地执行的收尾必须写这一笔**：手机 Worker 在壳内跑完，没有 DSH 事件流
  /// 会替它把 `activity` 改成 `idle`。不写，工作线永久停在 `working`，
  /// 界面会把它显示成「进行中」直到超时——那是假的。
  Future<void> setActivity(String assignmentId, String activity) async {
    final String now = _iso(_clock());
    await (db.update(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).write(
      WorkerAssignmentsCompanion(
        activity: Value(activity),
        updatedAt: Value(now),
      ),
    );
    _emitChange();
  }

  /// 该 assignment 下的未解决 ask（§2.6.5 的「重启后还在」判据）。
  Future<List<WorkerAskRow>> openAsks(String assignmentId) =>
      (db.select(db.workerAsks)..where(
            (t) => t.assignmentId.equals(assignmentId) & t.resolvedAt.isNull(),
          ))
          .get();

  /// 该 assignment 下某一种性质的未解决 ask（D52）。
  Future<List<WorkerAskRow>> openAsksOfKind(String assignmentId, String kind) =>
      (db.select(db.workerAsks)..where(
            (t) =>
                t.assignmentId.equals(assignmentId) &
                t.resolvedAt.isNull() &
                t.kind.equals(kind),
          ))
          .get();

  /// 该 assignment 下的全部步骤，按 seq 升序（D53）。
  Future<List<WorkerStepDataRow>> stepsOf(String assignmentId) =>
      (db.select(db.workerSteps)
            ..where((t) => t.assignmentId.equals(assignmentId))
            ..orderBy(<OrderClauseGenerator<WorkerSteps>>[
              (WorkerSteps t) => OrderingTerm.asc(t.seq),
            ]))
          .get();

  /// 写一步执行日志（D53）。`seq` 越界直接拒，不抛。
  ///
  /// `insertOnConflictUpdate` 按复合主键 `(assignment_id, seq)` 覆盖同一行：
  /// `ToolExecutionEndEvent` 的更新不会让行数增加。
  ///
  /// **步骤即存活证据**（裁定「步骤即证据」）：落步骤的**同一个事务**里推进该
  /// 行的 `updated_at`。不新增列——`updated_at` 本来就是沉默提醒基线与
  /// `stale` 判据的读源，执行器在跑时它必须持续前进，停住后不再前进。
  /// 只推进 `updated_at`，不动 `activity` / `stop_state`：步骤只证明「还活着」，
  /// 不证明「还在跑」之外的任何状态迁移。
  @override
  Future<bool> appendStep({
    required String assignmentId,
    required int seq,
    required String group,
    required String title,
    required DateTime at,
    String? detail,
    bool ok = true,
  }) async {
    if (seq < 0 || seq >= kMaxWorkerSteps) return false;
    final DateTime now = _clock();
    final int rows = await db.transaction(() async {
      final int inserted = await db
          .into(db.workerSteps)
          .insertOnConflictUpdate(
            WorkerStepsCompanion.insert(
              assignmentId: assignmentId,
              seq: seq,
              group: group,
              title: title,
              at: at,
              detail: Value(detail),
              ok: Value(ok),
            ),
          );
      if (inserted <= 0) return inserted;
      // 同事务推进：行不存在时 UPDATE 命中 0 行，不影响步骤本身写入成功
      // （对账可能已经把行收走，步骤仍要落下来供事后追查）。
      await (db.update(db.workerAssignments)
            ..where((t) => t.id.equals(assignmentId)))
          .write(WorkerAssignmentsCompanion(updatedAt: Value(_iso(now))));
      return inserted;
    });
    if (rows > 0) _emitChange();
    return rows > 0;
  }

  /// 写白话正文（D55）。写前 trim，空串落 null；未命中返回 false，不抛。
  Future<bool> setPlainSummary(String assignmentId, String text) async {
    final String trimmed = text.trim();
    final int changed =
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(assignmentId))).write(
          WorkerAssignmentsCompanion(
            plainSummary: Value(trimmed.isEmpty ? null : trimmed),
          ),
        );
    if (changed > 0) _emitChange();
    return changed > 0;
  }

  /// 该 assignment 下的全部投递（`02` §2.14.3 的「按每次投递判」）。
  Future<List<WorkerDeliveryRow>> deliveriesOf(String assignmentId) =>
      (db.select(
        db.workerDeliveries,
      )..where((t) => t.assignmentId.equals(assignmentId))).get();

  // ---------------------------------------------------------------------------
  // 宿主身份与阶段 5 链路态失败（契约 `02` §2.4.1、§2.4.2）
  // ---------------------------------------------------------------------------

  /// 按**引擎工作区身份串**查工作区登记行（契约 `05` §5.1.6）。
  ///
  /// **为什么同库直接查**：伙伴库同库，跨库连接不存在，登记表与工作线行
  /// 必须能在一个事务里对读（`05` §5.1.5 的同事务纪律）。
  ///
  /// `'default'` 不是合法区身份串（见 `tables.dart` 的 `workspaceId` 注释），
  /// 查它只会查空 → 返回空列表（= 没有登记行）。
  Future<List<PartnerWorkspaceRow>> findWorkspaceRowsByEngineId(
    String personaKey,
    String engineWorkspaceId,
  ) async {
    final String id = engineWorkspaceId.trim();
    if (id.isEmpty || id == 'default') {
      return const <PartnerWorkspaceRow>[];
    }
    return (db.select(db.partnerWorkspaces)..where(
          (t) =>
              t.personaKey.equals(personaKey) & t.engineWorkspaceId.equals(id),
        ))
        .get();
  }

  /// 落**派活目标宿主**（契约 `02` §2.4.1 的三处之一）。
  ///
  /// **为什么单独一次写**：派活服务层（`lib/worker/assignment_service.dart`）
  /// 不认宿主，宿主身份是端口层的事；写成两笔（同事务内）会让「行已建、宿主未记」
  /// 的中间态落库。
  Future<void> setAssignmentHost(String assignmentId, String host) async {
    final String now = _iso(_clock());
    await (db.update(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).write(
      WorkerAssignmentsCompanion(hostId: Value(host), updatedAt: Value(now)),
    );
    _emitChange();
  }

  /// 落**模型是否真生效**（契约 `02` §2.4.4 第一级）。
  ///
  /// **只写 `model_applied`，不碰 `model_requested`**：请求是建行那一刻的事实，
  /// 事后不该被改写。**必须区分 0 与 NULL**：`applied: false` 写 0（读侧要如实
  /// 看到「降级了」），NULL 只表示「没请求」或「还没落定」——把没生效写成 NULL
  /// 等于把静默降级藏起来。
  ///
  /// 推理档位是附属项且**一次调用可能只成一半**：宿主接受了模型却回退档位时，
  /// `applied: true` + `effortApplied: false` 必须能同时表达，所以档位不跟着
  /// 模型走、由调用方显式传；`null` = 没请求档位（落 NULL，不会被误读成失败），
  /// 给了 true/false 才写 1/0。
  @override
  Future<void> setModelOutcome(
    String assignmentId, {
    required bool applied,
    bool? effortApplied,
  }) async {
    final String now = _iso(_clock());
    await (db.update(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).write(
      WorkerAssignmentsCompanion(
        modelApplied: Value(applied ? 1 : 0),
        effortApplied: Value(
          effortApplied == null ? null : (effortApplied ? 1 : 0),
        ),
        updatedAt: Value(now),
      ),
    );
    _emitChange();
  }

  /// 阶段 5 失败落库：**`activity` 置 error + 写失败码 + 停线并释放 key**
  /// （契约 `02` §2.4.2、统一终态收口裁定）。
  ///
  /// **派发失败即这条线结束了**：key 若还悬在死会话上，下一次续用会撞上一具
  /// 已经不会吐报告的壳，工作线再也不能被唤醒；所以在同一事务内把
  /// `stop_state` 置 stopped、`continuity_key` 清空。此前「key 保持不动」的
  /// 注释是旧三处释放点描述的滞后残留，已随收口裁定一并废弃。
  ///
  /// 只对仍在途（`stop_state=running`）的行生效：已经 stopped 的行一个字段
  /// 都不改并返回 false，避免把后来的 stop / 终态报告结果覆盖回去。
  ///
  /// **未登记的码一律拒写**（抛 `ArgumentError`）：失败码是闭集，闭集外的码
  /// 说明有人绕过了契约，宁可炸掉也不要写一个读侧不认识的码进去。
  Future<bool> markDispatchFailed(String assignmentId, String code) async {
    if (!kAssignmentDispatchFailureCodes.contains(code)) {
      throw ArgumentError('未登记的链路态失败码: $code');
    }
    final String now = _iso(_clock());
    final int changes = await db.transaction(() async {
      return (db.update(db.workerAssignments)..where(
            (t) => t.id.equals(assignmentId) & t.stopState.equals('running'),
          ))
          .write(
            WorkerAssignmentsCompanion(
              activity: Value('error'),
              dispatchFailureCode: Value(code),
              stopState: Value('stopped'),
              continuityKey: const Value<String?>(null),
              updatedAt: Value(now),
            ),
          );
    });
    if (changes > 0) _emitChange();
    return changes == 1;
  }

  /// 无终态报告的远程会话收工收敛：把仍在途的行收敛成已停（宿主发现会话
  /// 空闲且没有新终态报告时调用）。
  ///
  /// CAS 条件 `activity=working AND stop_state=running AND latest_report_state
  /// IS NULL`：
  /// - **有终态报告的行不许被无报告收敛覆盖**——报告已经定稿，它的
  ///   activity / stop_state / key 由 [recordReport] 按报告状态写定，这里
  ///   再写一遍只会把 completed 的 idle 或 failed 的 error 冲成统一的 idle。
  /// - 已经 stopped 的行不重写，保持原有结束原因。
  /// - 不命中时整行一个字段都不动，返回 false。
  Future<bool> markConvergedWithoutReport(String assignmentId) async {
    final String now = _iso(_clock());
    final int changes = await db.transaction(() async {
      return (db.update(db.workerAssignments)..where(
            (t) =>
                t.id.equals(assignmentId) &
                t.activity.equals('working') &
                t.stopState.equals('running') &
                (t.latestReportState.isNull() |
                    t.latestReportState.equals('progress')),
          ))
          .write(
            WorkerAssignmentsCompanion(
              activity: Value('idle'),
              stopState: Value('stopped'),
              continuityKey: const Value<String?>(null),
              updatedAt: Value(now),
            ),
          );
    });
    if (changes > 0) _emitChange();
    return changes == 1;
  }

  /// 更新派活行的活目标板、结构化成果凭证与建议验收态（PartnerDatabase v31）。
  Future<bool> updateWorkpadAndProof({
    required String assignmentId,
    WorkpadSnapshot? workpad,
    List<ProofItem>? incomingProof,
    MissionReviewState? reviewState,
  }) async {
    final WorkerAssignmentRow? existing = await (db.select(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).getSingleOrNull();
    if (existing == null) return false;
    final List<ProofItem> mergedProof = incomingProof == null
        ? ProofItem.decodeListJson(existing.proofJson)
        : ProofItem.mergeProofItems(
            ProofItem.decodeListJson(existing.proofJson),
            incomingProof,
          );
    final int changes =
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(assignmentId))).write(
          WorkerAssignmentsCompanion(
            workpadJson: workpad != null
                ? Value<String>(workpad.toJsonString())
                : const Value<String>.absent(),
            proofJson: incomingProof != null
                ? Value<String>(ProofItem.encodeListJson(mergedProof))
                : const Value<String>.absent(),
            reviewState: reviewState != null
                ? Value<String>(reviewState.wireValue)
                : const Value<String>.absent(),
            updatedAt: Value<String>(_iso(_clock())),
          ),
        );
    if (changes > 0) _emitChange();
    return changes == 1;
  }

  /// 更新派活行的验收态（确认完成 / 打回返工）。
  Future<bool> setReviewState(
    String assignmentId,
    MissionReviewState state, {
    bool incrementReopen = false,
  }) async {
    final WorkerAssignmentRow? existing = await (db.select(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).getSingleOrNull();
    if (existing == null) return false;
    final int changes =
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(assignmentId))).write(
          WorkerAssignmentsCompanion(
            reviewState: Value<String>(state.wireValue),
            reopenCount: incrementReopen
                ? Value<int>(existing.reopenCount + 1)
                : const Value<int>.absent(),
            updatedAt: Value<String>(_iso(_clock())),
          ),
        );
    if (changes > 0) _emitChange();
    return changes == 1;
  }

  /// 设置单卡是否从「掌控」看板隐藏（`muted_on_board`）。
  Future<bool> setMutedOnBoard(String assignmentId, bool muted) async {
    final int changes =
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(assignmentId))).write(
          WorkerAssignmentsCompanion(
            mutedOnBoard: Value<int>(muted ? 1 : 0),
            updatedAt: Value<String>(_iso(_clock())),
          ),
        );
    if (changes > 0) _emitChange();
    return changes == 1;
  }

  /// 绑定或更新派活关联的清单任务 ID（弱关联，供验收通过自动勾销）。
  Future<bool> setLinkedTaskId(String assignmentId, String? taskId) async {
    final int changes =
        await (db.update(
          db.workerAssignments,
        )..where((t) => t.id.equals(assignmentId))).write(
          WorkerAssignmentsCompanion(
            linkedTaskId: Value<String?>(taskId),
            updatedAt: Value<String>(_iso(_clock())),
          ),
        );
    if (changes > 0) _emitChange();
    return changes == 1;
  }
}
