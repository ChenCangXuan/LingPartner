/// 写链表结构（契约 `06` §6.1.5、§6.6；W1、W3、W9）。
///
/// **三层各管一件事，不合并**（§6.6.1）：
/// - 协调状态：`plans` / `plan_steps`（在 `dshpartner_partner`）；
/// - 引擎事实：`engine_actions`（在 `dshpartner_partner`）；
/// - 业务事实：`write_ledger_*`（在**各域自己的库**里，与业务行同事务）。
///
/// 三者的用途不同，不得互相顶替：业务事实回答「库里有什么」，引擎事实回答
/// 「外面发生了什么」，协调状态回答「这件事走到哪了」。用协调状态冒充业务事实，
/// 就是「本地说已完成、库里没行」那类对账灾难的来源。
library;

import 'package:drift/drift.dart';

/// 计划（契约 `06` §6.1.4 的八态）。
///
/// 状态集与步骤状态集**不同**，禁止把步骤 `failed` 当成未定义的计划状态。
@DataClassName('PlanRow')
class Plans extends Table {
  TextColumn get id => text()();
  TextColumn get personaKey => text()();

  /// 来源会话（Router 的会话，不是 Worker 的）。
  TextColumn get sessionId => text()();

  /// `proposed` / `confirmed` / `executing` / `partial` / `completed` /
  /// `failed` / `cancelled` / `superseded` / `abandoned` / `orphaned`。
  TextColumn get status => text()();

  /// 契约版本（冻结时写入；跨版本重解释禁止）。
  TextColumn get contractVersion => text()();

  /// `payloadHash` 覆盖步骤数组、解析后引用、默认值与 baseVersion，
  /// **不含 planId / 时间戳**（§6.1.1）。键排序、无空白紧凑 JSON。
  TextColumn get payloadHash => text()();

  /// 来源轮次（Router 一轮的 function-calling 循环标识）。
  TextColumn get clientTurnId => text().nullable()();

  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  /// 终态时间（清理任务按它算 90 天，§6.1.4）。
  TextColumn get settledAt => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 计划步骤（契约 `06` §6.1.4 的五态 + `claimed` 带代次）。
@DataClassName('PlanStepV2Row')
class PlanStepsV2 extends Table {
  TextColumn get planId => text()();
  IntColumn get stepIndex => integer()();

  /// `plan:<planId>:<stepIndex>`——**域账本直接用它**，换会话续办不得改变。
  TextColumn get operationId => text()();

  /// 域：`task` / `records` / `partner` / `engine`。
  ///
  /// 注意 `engine` 在这里是「步骤种类」而不是第四个业务域：engine 步骤的业务
  /// 写入仍然落在某个业务域里（§6.1.5）。
  TextColumn get domain => text()();

  TextColumn get module => text()();
  TextColumn get operation => text()();

  /// 冻结后的规范化 payload（含解析后引用与 baseVersion）。
  TextColumn get payloadJson => text()();

  /// 更新步的基线版本（创建步为空）。
  IntColumn get baseVersion => integer().nullable()();

  /// `pending` / `claimed` / `committed` / `failed` / `skipped`（**五态闭集**）。
  TextColumn get status => text()();

  /// `claimed` 时为本次认领的 executorGeneration。
  ///
  /// **不是可复用的进程名**：每次启动/恢复产生新的 `engineBootId`，每次认领
  /// 产生单调递增代次（§6.1.3）。
  TextColumn get claimedBy => text().nullable()();

  /// 认领租约到期时间（同代内只能按租约超时回收）。
  TextColumn get claimExpiresAt => text().nullable()();

  /// 不可重试失败的原因码（`retryable=false` 的 `failed` 推动计划 failed）。
  TextColumn get failCode => text().nullable()();

  /// 新提案携带的 `carriedForward` 旧 operationId（逗号分隔，空为 null）。
  TextColumn get carriedFrom => text().nullable()();

  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{planId, stepIndex};
}

/// 引擎动作账本（契约 `06` §6.6.3、§6.6.4）。
///
/// **两层：意图行 + 尝试证据。** 意图行在**发起前**写（与冻结步骤同一次提交），
/// 尝试行在**发起那一刻**写；业务行只能在 `committed` 时写。
///
/// 这样 v1 那条「只能终态后写」的原意（业务事实不许提前落）被完整保留，
/// 而「是否已发起」这个判据被补上了——它就是 `side_effect_started_at`，
/// **单调、不可回退**。
@DataClassName('EngineActionV2Row')
class EngineActionsV2 extends Table {
  TextColumn get id => text()();

  /// `plan:<planId>:<stepIndex>`。
  TextColumn get operationId => text()();

  TextColumn get planId => text()();
  IntColumn get stepIndex => integer()();

  /// 五元组里的三个可持久化项（§6.6.2）。
  TextColumn get clientTurnId => text().nullable()();
  TextColumn get requestId => text().nullable()();
  TextColumn get dshSessionId => text().nullable()();

  /// 五元组里的 `engineTarget`（终端 id / 工具调用 id）。
  ///
  /// **它在发起后才产生，所以崩溃时无法复原**——这是契约明文承认的限制
  /// （§6.6.2 表）。它缺失只导致「无法精确回查」，不导致「无法判断是否已发起」。
  TextColumn get engineTarget => text().nullable()();

  /// **五态闭集**：`pending` / `running` / `committed` / `failed` / `unknown`。
  ///
  /// `retryable` / `needs-repair` 是对账层判定词，`cancelled` / `abandoned`
  /// 是 [disposition] 的取值——**三者都不是 status 的取值**（§6.6.3）。
  TextColumn get status => text()();

  /// 处置列（可空，闭集两值）：`cancelled` / `abandoned`。
  ///
  /// CHECK 约束在 `databases.dart` 里手写（Drift 表达不出跨列 CHECK）：
  /// - `cancelled` 要求 `side_effect_started_at IS NULL` 且 `status IN ('pending','failed')`；
  /// - `abandoned` 要求 `side_effect_started_at IS NOT NULL` 且 `status = 'unknown'`。
  ///
  /// 这条 CHECK 是「disposition 不掩盖不确定性」的唯一保障：不可能存在
  /// 「确定未发起却标 abandoned」的行，也不可能存在「可能已发起却标 cancelled」的行。
  TextColumn get disposition => text().nullable()();

  /// `cancelled` 必带的稳定原因码：`user-cancelled` / `superseded` /
  /// `hash-mismatch` / `version-conflict` / `grant-revoked`（§6.6.4 新增 2）。
  TextColumn get reasonCode => text().nullable()();

  /// **单调标记**：`COALESCE(side_effect_started_at, ?)` 写，一旦写入不可回退。
  /// 它是「是否已发起」的唯一持久化判据（§6.7.3）。
  TextColumn get sideEffectStartedAt => text().nullable()();

  /// 产物引用 + 内容哈希（§6.2.3：事实只能建立在这两列上）。
  TextColumn get artifactRef => text().nullable()();
  TextColumn get contentHash => text().nullable()();

  /// Human resolve 三列（§6.6.4 新增 3）。`unknown` 行在 resolve 前不得被
  /// 任何自动路径改写。
  TextColumn get resolvedBy => text().nullable()();
  TextColumn get resolvedAt => text().nullable()();

  /// `confirmed-success` / `retry` / `abandon`（三选一语义）。
  TextColumn get resolveKind => text().nullable()();

  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  /// `disposition` 的跨列 CHECK（契约 `06` §6.6.3 的「唯一保障」）。
  ///
  /// 两条规则必须同时成立：
  /// - `cancelled` 要求 `side_effect_started_at IS NULL` **且**
  ///   `status IN ('pending','failed')`——「可证明未发起即作废」；
  /// - `abandoned` 要求 `side_effect_started_at IS NOT NULL` **且**
  ///   `status = 'unknown'`——「可能已发起、不再追，必须留证据」。
  ///
  /// 有了这条 CHECK，就不可能存在「确定未发起却标 abandoned」或
  /// 「可能已发起却标 cancelled」的行。若把两者塞回 `status` 当第六、第七个值，
  /// 对账器就只能靠读枚举名猜语义，而不是靠 `side_effect_started_at` 这个
  /// 持久化事实。
  @override
  List<String> get customConstraints => <String>[
    'CHECK ('
    'disposition IS NULL OR '
    "(disposition = 'cancelled' AND side_effect_started_at IS NULL "
    "AND status IN ('pending', 'failed')) OR "
    "(disposition = 'abandoned' AND side_effect_started_at IS NOT NULL "
    "AND status = 'unknown')"
    ')',
    // `status` 的五态闭集也落成 CHECK：闭集靠文档记不住，靠约束才拦得住。
    "CHECK (status IN ('pending', 'running', 'committed', 'failed', 'unknown'))",
    // `cancelled` 必须带原因码（§6.6.4 新增 2）。
    "CHECK (disposition IS NULL OR disposition = 'abandoned' OR reason_code IS NOT NULL)",
  ];
}

/// 域账本基类（契约 `06` §6.1.5）。
///
/// **每个域一份独立表类**（与 `IdempotencyEntriesBase` 同理）：Drift 按
/// 「表类 × 库」生成伙伴代码，同一类出现在两个库里会生成同名 manager，
/// 直接编译失败。
///
/// 账本行必须与**该域业务行**在同一次事务里提交；跨域只承诺顺序与可恢复，
/// 不承诺同时成功（§6.1.3 的 v2 修订）。
@DataClassName('WriteLedgerEntryRow')
class WriteLedgerEntriesBase extends Table {
  /// `plan:<planId>:<stepIndex>`。
  TextColumn get operationId => text()();

  /// `pending` / `committed` / `failed`（本表只关心这三种；`unknown` 是
  /// engine 层的事，域账本不需要它）。
  TextColumn get status => text()();

  /// 真实记录 ID 的 JSON 数组（批量回执必须包含**全部**真实 ID 与占位映射，
  /// 重放返回同一映射）。
  TextColumn get recordIdsJson => text()();

  /// 占位映射（批内 taskRef → 真实 id）的 JSON。
  TextColumn get placeholderMapJson => text().nullable()();

  /// 读回快照的 sha256（证明「写完之后读回来是同一份」）。
  TextColumn get readBackHash => text().nullable()();

  TextColumn get at => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{operationId};
}

/// 任务域账本（在 `dshpartner_task.db`）。
@DataClassName('WriteLedgerTaskRow')
class WriteLedgerTask extends WriteLedgerEntriesBase {}

/// 记录域账本（在 `dshpartner_records.db`）。
@DataClassName('WriteLedgerRecordsRow')
class WriteLedgerRecords extends WriteLedgerEntriesBase {}

/// 伙伴域账本（在 `dshpartner_partner.db`）。
@DataClassName('WriteLedgerPartnerRow')
class WriteLedgerPartner extends WriteLedgerEntriesBase {}
