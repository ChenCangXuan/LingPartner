/// 三个库的 Drift 定义（契约 `05` §5.1.2、§5.9.1；D1/D2/D5/D10）。
///
/// **每个库一个类，各自 `schemaVersion`**：物理拆分是契约裁定，
/// 每个库的门禁版本号也要能独立 bump（换任务库 schema 不该让记录库的
/// bundle manifest 也跟着变）。
///
/// **发布后必须前向迁移**（契约 `09` §9.6.2：不允许破坏性迁移）：
/// `MigrationStrategy.onUpgrade` 走 `runForwardMigration`，在一个事务里
/// 保住存量行；只有开发期显式删库重装这一条例外。drift 本身不会替
/// onUpgrade 开事务，必须自己开。
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;

import 'db_migration.dart';
import 'db_names.dart';
import 'focus_tables.dart';
import 'usage_tables.dart';
import 'record_tables_v2.dart';
import 'reminder_tables.dart';
import 'task_tables_v2.dart';
import 'tables.dart';
import 'work_tables.dart';
import 'assignment_work_bindings.dart';
import 'writechain_tables.dart';
import 'obs_tables.dart';
import 'outreach_tables.dart';
import 'person_tables.dart';
import 'sqlite_binding.dart';

export 'sqlite_binding.dart' show ensureSqliteLibraryBinding;

part 'databases.g.dart';

/// 打开一个库文件的通用入口。
///
/// [file] 为 null 时开内存库（单测用）。**内存库也必须走同一条 schema 路径**，
/// 否则「测的 schema」与「跑的 schema」会分叉。
QueryExecutor openDbFile({File? file}) {
  ensureSqliteLibraryBinding();
  if (file == null) return NativeDatabase.memory();
  file.parent.createSync(recursive: true);
  // 子 isolate 通过 isolateSetup 先执行 ensureSqliteLibraryBinding()，解决 Windows
  // 环境下 PATH 优先加载旧版 sqlite3.dll 缺 sqlite3_initialize 符号的问题，
  // 同时避免文件库读写阻塞主 UI isolate 引发 ANR。
  return NativeDatabase.createInBackground(
    file,
    isolateSetup: ensureSqliteLibraryBinding,
  ).interceptWith(_RemoteErrorUnwrapInterceptor());
}

/// 把 `createInBackground` 跨 isolate 通信打包的 [DriftRemoteException] 还原成原始异常，
/// 确保业务层对 `SqliteException` / `StateError` / 迁移校验错误的识别与栈帧不被吞包。
class _RemoteErrorUnwrapInterceptor extends QueryInterceptor {
  _RemoteErrorUnwrapInterceptor();

  Future<T> _unwrap<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on DriftRemoteException catch (error, stack) {
      Object cause = error;
      StackTrace causeStack = stack;
      while (cause is DriftRemoteException) {
        causeStack = cause.remoteStackTrace ?? causeStack;
        cause = cause.remoteCause;
      }
      Error.throwWithStackTrace(cause, causeStack);
    }
  }

  @override
  Future<bool> ensureOpen(QueryExecutor executor, QueryExecutorUser user) =>
      _unwrap(() => executor.ensureOpen(user));

  @override
  Future<void> commitTransaction(TransactionExecutor inner) =>
      _unwrap(inner.send);

  @override
  Future<void> rollbackTransaction(TransactionExecutor inner) =>
      _unwrap(inner.rollback);

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) => _unwrap(() => executor.runBatched(statements));

  @override
  Future<void> runCustom(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _unwrap(() => executor.runCustom(statement, args));

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _unwrap(() => executor.runInsert(statement, args));

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _unwrap(() => executor.runDelete(statement, args));

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _unwrap(() => executor.runUpdate(statement, args));

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _unwrap(() => executor.runSelect(statement, args));
}

/// 统一配置四库的 SQLite 运行时 PRAGMA：
/// - `foreign_keys = ON`：引用完整性约束；
/// - `journal_mode = WAL` + `synchronous = NORMAL`：读写并发且避免每事务同步 fsync 卡顿；
/// - `busy_timeout = 5000` + `temp_store = MEMORY`：降低跨异步锁竞争抖动。
Future<void> _configureDatabasePragmas(GeneratedDatabase db) async {
  await db.customStatement('PRAGMA foreign_keys = ON');
  await db.customStatement('PRAGMA journal_mode = WAL');
  await db.customStatement('PRAGMA synchronous = NORMAL');
  await db.customStatement('PRAGMA busy_timeout = 5000');
  await db.customStatement('PRAGMA temp_store = MEMORY');
}

/// 任务域库。
///
/// **表定义在 `task_tables_v2.dart`**（契约 `12` §12.2.1 的完整列集 + 列类型）。
/// 包 02 的 `tables.dart` 里的 `Tasks` 是占位表（11 列、`status` 值集错、
/// 日期存 TEXT），已被替换——它的形态会让 §12.1 的「源码级迁移 UI」
/// 无法成立（100+ 处类型不匹配）。
@DriftDatabase(
  tables: <Type>[
    TaskLists,
    TaskListGroups,
    Tasks,
    TaskReminderOverrides,
    WriteLedgerTask,
    IdempotencyEntriesTask,
    ImportLedgerTask,
  ],
)
class TaskDatabase extends _$TaskDatabase {
  TaskDatabase(super.e, {this.migrationFaultHook});

  /// 迁移故障注入钩子，生产恒为 null，仅单测注入。
  final MigrationFaultHook? migrationFaultHook;

  @override
  int get schemaVersion => PartnerDb.task.schemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator m) async => m.createAll(),
    onUpgrade: (Migrator m, int from, int to) => runForwardMigration(
      this,
      m,
      from: from,
      to: to,
      tableNames: allTables.map((t) => t.actualTableName),
      faultHook: migrationFaultHook,
    ),
    beforeOpen: (OpeningDetails details) async {
      await _configureDatabasePragmas(this);
    },
  );
}

/// 记录域库。
///
/// **包 09 起用 `record_tables_v2.dart` 的真表**：`RecordsV2` / `RecordTypesV2` /
/// `FileLibraryEntriesV2`。旧的 `Records` / `RecordTypes` / `FileLibraryEntries`
/// （包 02 的占位）已移除——它们的列集缺 `kind`/`format`/`folderPath`/
/// `occurredAt`/`source`/`version` 六列，且日期存 TEXT，留着就是
/// 「表在、契约判据不成立」。
@DriftDatabase(
  tables: <Type>[
    RecordTypesV2,
    RecordsV2,
    Attachments,
    AttachmentRefs,
    FileLibraryEntriesV2,
    WriteLedgerRecords,
    ImportLedgerRecords,
  ],
)
class RecordsDatabase extends _$RecordsDatabase {
  RecordsDatabase(super.e, {this.migrationFaultHook});

  /// 迁移故障注入钩子，生产恒为 null，仅单测注入。
  final MigrationFaultHook? migrationFaultHook;

  @override
  int get schemaVersion => PartnerDb.records.schemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator m) async => m.createAll(),
    onUpgrade: (Migrator m, int from, int to) => runForwardMigration(
      this,
      m,
      from: from,
      to: to,
      tableNames: allTables.map((t) => t.actualTableName),
      faultHook: migrationFaultHook,
    ),
    beforeOpen: (OpeningDetails details) async {
      await _configureDatabasePragmas(this);
    },
  );
}

/// 伙伴域结构化半区库。
///
/// **包 05 起用 `writechain_tables.dart` 的真表**：`Plans` / `PlanStepsV2` /
/// `EngineActionsV2`。旧的 `Proposals` / `PlanSteps` / `EngineActions`
/// （包 02 的占位）已移除——它们的字段集缺 `operationId`、`disposition`、
/// `side_effect_started_at` 等契约硬要求，留着就是「表在、判据不成立」。
///
/// 批 W5-3 又删了 `EngineAttempts`：它记录「每次发起一行尝试」，但全仓没有
/// 任何读写方（尝试状态本来就写在 `EngineActionsV2.status` 与 `reason_code`
/// 上），留着只是一张永远为空的表。
@DriftDatabase(
  tables: <Type>[
    PartnerSessions,
    // 语义层：工作区登记（契约 `05` §5.1.6，2026-11-10 补）。
    PartnerWorkspaces,
    Plans,
    PlanStepsV2,
    EngineActionsV2,
    WriteLedgerPartner,
    SkillInstallations,
    WorkerAssignments,
    WorkerDeliveries,
    WorkerAsks,
    WorkerSteps,
    Outreach,
    OutreachEffects,
    ReminderOccurrences,
    FocusSessions,
    ImportLedgerPartner,
    // 远程会话缓存（契约 07 的 §7.3.3，M1-B1 补）。两表必须同库：
    // 内容写入与游标推进在同一个事务里，跨库事务不存在。
    SessionHistory,
    SessionCursor,
    // 报告回收持久游标（契约 `02` §2.5.8，M5 前置债 A·W3b 补）。与
    // `worker_assignments` 的报告写入同处一个库、同一个事务——跨库事务不存在。
    ReportCursors,
    // 人物表（契约 04 §4.6.1，M3 第一段补）。落伙伴域库而不是心智树：
    // 它是结构化事实源，要按 mention_count 排序、按名字唯一。与
    // `PartnerSessions` 同库的理由同样是事务——写人 + 记一条 mention 要
    // 一起成立，跨库事务不存在（09 §9.1.2）。
    PersonRelations,
    // 例行任务（契约 `06` §6.2.4、`02` §2.9，M6 补）。落本库的理由是事务：
    // 「推进下次触发时刻」与「记这次派活」要么都成、要么都不成，而跨库事务
    // 不存在（见 `tables.dart` 开头的 DDL 约束段）。
    Routines,
    // 承诺时刻登记（契约 `02` §2.12.4、`09` §9.1.2，批 D3 补）。落本库的
    // 理由同样是事务：承诺与同人格的其它结构化写要一起成立；更关键是它必须
    // 扛住进程被系统回收——内存 Map 一杀就没，而承诺的价值就是「过一会儿还在」。
    SpeakPromises,
    // 净差观察基线（契约 `09` §9.5.1–§9.5.3、`04` §4.3.7，批 G4 补）。落伙伴域
    // 而不是心智树：它按 personaKey 隔离，且必须与 journal 之外的状态同库——
    // 基线推进失败时不许留下「事件说变了、基线说没变」的两份事实。
    MemoryBaselines,
    // 宿主会话事实的只读镜像，供观察器与 `list_all_sessions` 统一视图读取。
    HostSessionMirror,
    // v1.3 四张新表（契约 `09` §9.1.2 v1.3 列清单）。全部落伙伴域、
    // 全部按 personaKey 隔离：报告总账、已说过台账、压缩状态、跨代桥——
    // 都是「进程被杀之后还得知道」的事实，缺一项就只能活一个进程周期。
    HostSessionReports,
    PartnerToldLedger,
    AcpCompressionStates,
    GenerationBridgeStates,
    TokenUsageDaily,
    WorkRoots,
    WorkRevisions,
    WorkReceipts,
    WorkFollowUps,
    WorkSessionLinks,
    AssignmentWorkBindings,
  ],
)
class PartnerDatabase extends _$PartnerDatabase {
  PartnerDatabase(super.e, {this.migrationFaultHook});

  /// 迁移故障注入钩子，生产恒为 null，仅单测注入。
  final MigrationFaultHook? migrationFaultHook;

  @override
  int get schemaVersion => PartnerDb.partner.schemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    // **新增表不需要在 onUpgrade 里额外重建**：`runForwardMigration`
    // 对「旧库没有这张表」走的是「快照跳过 → `createAll` 重建 → 无旧行
    // 可回插」，新增表天然被接住。这里只补手写索引，别再加建表语句。
    onCreate: (Migrator m) async {
      await m.createAll();
      await _createContinuityIndex();
      await _createWorkIndexes();
      await _createPartnerWorkspaceIndexes();
      await _createPersonIndexes();
      await _createWorkerStepIndexes();
      await _createRoutineIndexes();
      await _createV13Indexes();
      await _createBoundActionDeliveriesTable();
    },
    onUpgrade: (Migrator m, int from, int to) async {
      await runForwardMigration(
        this,
        m,
        from: from,
        to: to,
        tableNames: allTables.map((t) => t.actualTableName),
        allowedDroppedColumns: const <String, Set<String>>{
          'worker_assignments': <String>{
            'control_mode',
            'pause_reason',
            'last_managed_seq',
            'origin_source',
            'human_turn_settled_at',
          },
          'host_session_mirror': <String>{'adopted_assignment_id'},
        },
        afterCreateAll: () async {
          await _createContinuityIndex();
          await _createWorkIndexes();
          await _createPartnerWorkspaceIndexes();
          await _createPersonIndexes();
          await _createWorkerStepIndexes();
          await _createRoutineIndexes();
          await _createV13Indexes();
          await _createBoundActionDeliveriesTable();
        },
        afterRestore: () async {
          if (from < 15) await _backfillWorkspaceBackfillStates();
        },
        faultHook: migrationFaultHook,
      );
    },
    beforeOpen: (OpeningDetails details) async {
      await _configureDatabasePragmas(this);
    },
  );

  /// 语义层的两条唯一约束（契约 `05` §5.1.6）。
  ///
  /// **为什么必须手写 SQL**：Drift 的 `uniqueKeys` 表达不出「跨多列组合唯一」
  /// 且不能保证 `NOT NULL`（SQLite 的 `UNIQUE` 不约束 NULL，可空即等于没有
  /// 唯一性）。两条各防一类真缺陷：
  /// 1. 同伙伴下别名重复 → 伙伴说话时指代不明；
  /// 2. 同一引擎区被登记两次 → 选区出现两个等价候选，永远判歧义。
  Future<void> _createPartnerWorkspaceIndexes() async {
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_partner_workspaces_key '
      'ON partner_workspaces (persona_key, key)',
    );
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_partner_workspaces_engine '
      'ON partner_workspaces (persona_key, backend_kind, host_id, engine_workspace_id)',
    );
  }

  Future<void> _createWorkIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_due ON work_follow_ups '
      '(account_key, persona_key, claimant, due_micros, action_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_recent ON work_roots '
      '(account_key, persona_key, changed_micros DESC, work_id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_assignment_work_binding_live '
      'ON assignment_work_bindings '
      '(account_key, persona_key, provider, source_account, device, service, '
      'scope, revoked_at_micros)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_assignment_work_binding_assignment '
      'ON assignment_work_bindings (assignment_id, revoked_at_micros)',
    );
  }

  /// 契约 `05` §5.1.5 的唯一索引：`(persona_key, continuity_key)` 在
  /// `continuity_key IS NOT NULL` 时唯一（`02` §2.9.1 原文「硬约束在存储层」）。
  ///
  /// **为什么必须手写 SQL**：SQLite 的**部分**唯一索引（带 `WHERE`）无法用
  /// Drift 的表定义表达。而不加 `WHERE` 会把所有 `continuity_key IS NULL` 的行
  /// 也算成互相重复——那等于「全局只允许存在一条没有 key 的派活」，
  /// 与 §2.9.1「至多一个持有者」的语义完全相反。
  ///
  /// 同时补 `session_id` 的唯一索引：契约 §2.14.3 要求它是壳侧预生成的稳定身份，
  /// 两条 Worker 行指向同一个 DSH 会话是身份错乱。Drift 表达不出单列唯一，
  /// 与上一条同处手动建。
  Future<void> _createContinuityIndex() async {
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_worker_assignments_continuity '
      'ON worker_assignments (persona_key, continuity_key) '
      'WHERE continuity_key IS NOT NULL',
    );
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_worker_assignments_session '
      'ON worker_assignments (session_id)',
    );
    await _createOccurrenceIndex();
  }

  /// 契约 `12` §12.4.2 首句的存储层执行点：`occurrence_key` 唯一。
  ///
  /// **为什么必须唯一索引**：§12.4.2「每个任务在每个触发点只允许一条排程」
  /// 如果只有代码判据，绕过 service 直写库就能造出第二条——而那正是这类
  /// 缺陷的历史形态（旧工程 `task_alarms` 与通知双通道各记一份，同一任务响两次）。
  /// 唯一索引让第二条在 INSERT 时就被拒，**不依赖任何调用方记得去重**。
  ///
  /// 与上面两条同一处建：Drift 的表定义表达不出「单列唯一」。
  Future<void> _createOccurrenceIndex() async {
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_reminder_occurrences_key '
      'ON reminder_occurrences (occurrence_key)',
    );
    // 查询热路径：按触发时刻窗口取槽（求值器与仲裁器都这么读）。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_reminder_occurrences_trigger '
      'ON reminder_occurrences (trigger_at)',
    );
    // 对账热路径：某任务的全部 occurrence（唯一性对账按 task_id 查）。
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_reminder_occurrences_task '
      'ON reminder_occurrences (task_id) WHERE task_id IS NOT NULL',
    );
  }

  /// 人物表的三条索引（契约 `04` §4.6.1）。
  ///
  /// **第一条为什么必须手写 SQL**：`ux_person_alive_name` 是**部分**唯一索引
  /// （`WHERE status='active'`），Drift 的表定义表达不出 `WHERE`。而这条
  /// `WHERE` 是语义本身——它让 `merged` / `retracted` 的历史行与新的同名
  /// `active` 行共存。去掉它，「一个人被合并后又以原名重新出现」就写不进去。
  ///
  /// 后两条是读热路径：`ix_person_rank` 让第一级注入（按分数取 5–8 人）是
  /// 一次索引扫描；`ix_person_relation` 让「列出所有家人」不用全表扫。
  Future<void> _createPersonIndexes() async {
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS ux_person_alive_name '
      "ON person_relations (persona_key, name) WHERE status = 'active'",
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS ix_person_rank '
      'ON person_relations (persona_key, status, mention_count DESC, last_seen DESC)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS ix_person_relation '
      'ON person_relations (persona_key, status, relation)',
    );
  }

  /// `worker_steps` 的查询热路径索引（D53）：按 `(assignment_id, seq)` 取某条
  /// 工作线的全部步骤，seq 升序天然由索引覆盖，不必全表扫。
  ///
  /// `onCreate` 与 `onUpgrade` 的 `afterCreateAll` 两处都调：只在一处建会让
  /// 「新装库」或「升级库」其中一类缺索引。
  Future<void> _createWorkerStepIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS ix_worker_steps_assignment '
      'ON worker_steps (assignment_id, seq)',
    );
  }

  /// `routines` 的到点查询索引（M6）：调度器每个 tick 都要问「这个伙伴有
  /// 哪些行 `active = 1` 且 `next_occurrence_utc <= now`」，索引按
  /// `(active, next_occurrence_utc)` 排，让这次查询走一次范围扫描而不是
  /// 全表扫。
  ///
  /// **`active` 在前、时刻在后**：`active` 只有两值，但查询恒定带它，放前面
  /// 才能把「已取消的历史行」整段排除在扫描之外；反过来（时刻在前）历史行会
  /// 混在每一段时刻里，索引选择性几乎白给。
  ///
  /// `onCreate` 与 `onUpgrade` 的 `afterCreateAll` 两处都调：只在一处建会让
  /// 「新装库」或「升级库」其中一类缺索引。
  Future<void> _createRoutineIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS ix_routines_active_next '
      'ON routines (active, next_occurrence_utc)',
    );
  }

  /// v1.3 四张新表的索引（契约 `09` §9.1.2 v1.3 列清单）。
  ///
  /// **两条都是手写 SQL**：Drift 的表定义表达不出这两条索引——
  /// 一条是普通复合索引，一条是跨三列的**唯一**索引，Drift 的 `uniqueKeys`
  /// 只能表达单表约束，且 SQLite 的 `UNIQUE` 不约束 NULL。
  ///
  /// 1. `ix_host_session_reports_session` 建在 `(session_id, seq)` 上：
  ///    按会话取报告序列是读热路径，索引让这次查询走范围扫描。
  /// 2. `ux_partner_told` 建在 `(session_id, state, summary_hash)` 上：
  ///    同一条话在同一会话、同一种状态下只允许记一次——**不靠调用方记得去重**，
  ///    绕过 service 直写库也写不进第二行。重复写按覆盖处理而不是报错。
  ///
  /// `onCreate` 与 `onUpgrade` 的 `afterCreateAll` 两处都调：只在一处建会让
  /// 「新装库」或「升级库」其中一类缺索引。
  Future<void> _createV13Indexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS ix_host_session_reports_session '
      'ON host_session_reports (session_id, seq)',
    );
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS ux_partner_told '
      'ON partner_told_ledger (session_id, state, summary_hash)',
    );
  }

  /// 存量 `workspace_backfill_state` 回填（契约 `02` §2.4.7）。
  ///
  /// 两条 UPDATE 各自对应契约的半句：
  /// ① §2.4.7「历史行全落在 `'default'` 上」＋「`'default'` 不是任何真实
  ///    工作区的身份串」：命中 `'default'` 兜底桶的 `mapped` 行，只有登记表里
  ///    真的存在 `key='default'` 的区才算对得上，否则归 `legacy`；
  /// ② §2.4.7「`legacy`（对不上任何区，保留原值供追溯，**不参与复用**）」
  ///    与「历史行里的 `device_engine` 归入 `legacy`」：非 `'default'` 的
  ///    `mapped` 行，登记表里没有同 `key` 的区即归 `legacy`。
  ///
  /// 两条都只改状态列、**不动 `workspace_id`**（原值供追溯）；`WHERE` 里的
  /// `='mapped'` 把已是 `legacy` / `unresolved` 的行整批排除，重复执行幂等。
  /// 迁移期表刚由 `createAll()` 建好，这里用 raw SQL 而不走 Drift DSL。
  Future<void> _backfillWorkspaceBackfillStates() async {
    await customStatement(
      "UPDATE worker_assignments SET workspace_backfill_state='legacy' "
      "WHERE workspace_backfill_state='mapped' AND workspace_id='default' "
      "AND NOT EXISTS (SELECT 1 FROM partner_workspaces w WHERE w.key='default')",
    );
    await customStatement(
      "UPDATE worker_assignments SET workspace_backfill_state='legacy' "
      "WHERE workspace_backfill_state='mapped' AND workspace_id<>'default' "
      'AND NOT EXISTS (SELECT 1 FROM partner_workspaces w '
      'WHERE w.key = worker_assignments.workspace_id)',
    );
  }

  Future<void> _createBoundActionDeliveriesTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS bound_action_deliveries (
        action_id TEXT NOT NULL PRIMARY KEY,
        fingerprint TEXT NOT NULL,
        session_id TEXT NOT NULL,
        request_id TEXT NOT NULL,
        status TEXT NOT NULL,
        placement TEXT,
        source TEXT,
        created_at TEXT NOT NULL
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS bound_action_payloads (
        action_id TEXT NOT NULL PRIMARY KEY,
        session_id TEXT NOT NULL,
        text TEXT NOT NULL,
        mode TEXT NOT NULL,
        source TEXT,
        assignment_id TEXT,
        host_id TEXT,
        draft_revision TEXT,
        expected_turn_id TEXT,
        expected_revision TEXT,
        attachments TEXT NOT NULL,
        origin TEXT
      )
    ''');
  }
}

/// 四库共享的迁移策略说明（契约 `09` §9.6.2：不允许破坏性迁移）。
///
/// 真正的 `MigrationStrategy` 必须在每个库类里构造：它要引用该库生成的
/// `allTables` 与 `customStatement`，抽到顶层会编译失败。这里只描述形状。
///
/// 三条固定内容：
/// 1. onCreate → `Migrator.createAll`（首建），伙伴域另补手写索引。
/// 2. onUpgrade → `runForwardMigration`：整包在一个事务里，**只**给结构真的变了的表
///    建 TEMP 快照（旧列名集合与生成代码的列集合相等就整表跳过）→ 只删要重建的表
///    → 重建 → 每表一条 `INSERT ... SELECT` 回插 → 行数校验 → 收尾 `PRAGMA
///    foreign_key_check`；任一步抛错由事务整体 ROLLBACK 并如实 rethrow，不降级成删库。
/// 3. beforeOpen → `PRAGMA foreign_keys = ON`（SQLite 默认关闭外键；不开则引用完整性是空话）。
const String kRebuildStrategyDoc =
    'onCreate:createAll / onUpgrade:forward-preserving migration in a '
    'transaction (changed-tables-only temp snapshot -> recreate -> single '
    'INSERT SELECT reinsert -> row-count check -> foreign_key_check, '
    'rollback+rethrow on failure) / beforeOpen:PRAGMA foreign_keys=ON';

/// 库路径解析：把逻辑库映射到 App 私有目录下的真实文件。
///
/// [filesDir] 由调用方注入（生产传 `path_provider` 的 `getApplicationDocumentsDirectory`
/// 的父级；测试传临时目录），避免数据层直接依赖平台通道。
File dbFileFor(String filesDir, PartnerDb db) =>
    File(p.join(filesDir, db.relativePath));

/// 观察域数据库（契约 `08` §8.9.1；V31）。
///
/// **persona 中立**：六张表一律不带 `personaKey` —— 观察是「这台设备上
/// 发生了什么」的事实，不按人格分区。这与伙伴域（按 personaKey 隔离）
/// 是刻意不同的（§5.1.4）。
///
/// 六张表的结构定义在 `obs_tables.dart`，本类只做装配。
@DriftDatabase(
  tables: <Type>[
    ObsFrames,
    ObsBlobs,
    ObsEvents,
    ActivitySegments,
    PlanAlignments,
    PartnerVisualNotes,
    AppActivityMap,
  ],
)
class ObsDatabase extends _$ObsDatabase {
  ObsDatabase(super.e, {this.migrationFaultHook});

  /// 迁移故障注入钩子，生产恒为 null，仅单测注入。
  final MigrationFaultHook? migrationFaultHook;

  @override
  int get schemaVersion => PartnerDb.obs.schemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (Migrator m) async {
      await m.createAll();
    },
    onUpgrade: (Migrator m, int from, int to) => runForwardMigration(
      this,
      m,
      from: from,
      to: to,
      tableNames: allTables.map((t) => t.actualTableName),
      faultHook: migrationFaultHook,
    ),
    beforeOpen: (OpeningDetails details) async {
      await _configureDatabasePragmas(this);
    },
  );
}
