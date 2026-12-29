/// 三域 Drift 表定义（契约 `05` §5.1.2、§5.1.3、§5.7、§5.9.1；D 组）。
///
/// **一个库一个文件，四个库四个类**：物理拆分是契约裁定（§5.1.4 的三项正交属性），
/// 不是为了代码整齐。任务/记录两库跨 persona 共享（C2），伙伴库按 personaKey 隔离，
/// 观察库 persona 中立且**本包不建表**（持有进程待定，§5.1.4）。
///
/// 三条 schema 纪律（§5.9.1）：
/// 1. 开发期删库重建合法，**不写迁移器**；`schemaVersion` 只服务 manifest 与门禁。
/// 2. 换 schema = 改表定义 + bump 版本 + 删库重装。
/// 3. 库名统一 `dshpartner_*`（D1）。
library;

import 'package:drift/drift.dart';

/// 域内幂等账本（三域各自一份，不同库）。
///
/// 为什么每个库都要有：域内「账本与业务行同事务」（§5.7.2）要求账本和它保护的行
/// 在同一个库里——跨库事务不存在。
@DataClassName('IdempotencyEntryRow')
class IdempotencyEntriesBase extends Table {
  /// 幂等键（业务侧生成，稳定）。
  TextColumn get key => text()();

  /// 该键对应的业务行 ID（回查用）。
  TextColumn get resultId => text()();

  /// 写入时间（ISO8601）。
  TextColumn get at => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{key};
}

// ---------------------------------------------------------------------------
// 任务域（dshpartner_task.db）
// ---------------------------------------------------------------------------

/// 任务清单的顶层分组。
/// 任务清单（组下的清单，可嵌套由 [parentId] 表达）。
/// 任务。
///
/// **表上无 persona_key**（D5）：任务是全局实体，跨伙伴跨对话可读写（C2）。
/// 加一个 persona 列会立刻把它变成"按伙伴隔离"，那与 C2 直接冲突。
/// 任务（契约 `12` §12.2.1 的完整列集）。
///
/// ## 三层组织
///
/// 顶层清单 `task_lists` → 清单内分组 `task_list_groups`（**仅对根任务生效**）
/// → `parentTaskId` + `siblingOrder` 的多级父子嵌套（防环，§12.3）。
///
/// **清单唯一真源是 `listId`**：不用 `folderPath` / `taskGroup` 文本双轨
/// （§12.2.1 原文）。任务没有标签、没有依赖边。
///
/// ## 状态闭集（§12.2.1，2026-11-05 修订：**二值**）
///
/// `pending` / `completed` **两值**。
/// **不是** `todo`/`doing`/`done`/`cancelled`/`dropped`：
/// - `todo`/`doing` 是看板分栏概念，不是任务状态；
/// - `cancelled`/`dropped` 都不是状态：不想做了就是**删除**（软删
///   `deletedAt`，可撤销），不是第三种进度；
/// - 「进行中」由 `plannedStart`/`plannedEnd` 与 `focusSeconds` 表达，
///   「做到哪一步」由 `checklist` 表达。
///
/// ## 时间语义（§12.2.2）
///
/// 持续时间**由 `plannedStart`/`plannedEnd` 推导，不单列**。
/// 「仅日期」表示全天任务（00:00 起始按全天处理，接受该损失）。
///
/// ## 不回归列
///
/// 任务表上**不留任何提醒列**（时刻、提前量、关闭全由
/// `task_reminders` 覆盖表表达，关闭 = `mode=off`）。
/// 也不加标签列、依赖边列（§12.2.7 禁令）。
/// 任务提醒的覆盖（用户对自动提醒的手工调整）。
// ---------------------------------------------------------------------------
// 记录域（dshpartner_records.db）
// ---------------------------------------------------------------------------

/// 记录类型（schemaJson 定义字段）。
@DataClassName('RecordTypeRow')
class RecordTypes extends Table {
  TextColumn get typeKey => text()();

  /// 类型的 JSON Schema（版本化的字段定义）。
  TextColumn get schemaJson => text()();
  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{typeKey};
}

/// 记录（公共脊柱）。
///
/// **无 persona_key**（D5）：记录是全局实体（C2）。
@DataClassName('RecordRow')
class Records extends Table {
  TextColumn get id => text()();
  TextColumn get typeKey => text()();
  TextColumn get title => text()();
  TextColumn get bodyMd => text().withDefault(const Constant(''))();

  /// 类型化字段（按 record_types.schemaJson）。
  TextColumn get fieldsJson => text().withDefault(const Constant('{}'))();

  /// 正文的 sha256（去重与往返校验用，契约 §10.2.3）。
  TextColumn get contentSha256 => text()();
  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();
  TextColumn get deletedAt => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 附件（文件资产的元数据）。
@DataClassName('AttachmentRow')
class Attachments extends Table {
  TextColumn get id => text()();

  /// 相对 App 私有目录的路径（不进 rootfs，C1）。
  TextColumn get storagePath => text()();
  TextColumn get mimeType => text().withDefault(const Constant(''))();
  IntColumn get bytes => integer().withDefault(const Constant(0))();
  TextColumn get sha256 => text()();
  TextColumn get createdAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 记录与附件的引用关系（多对多）。
@DataClassName('AttachmentRefRow')
class AttachmentRefs extends Table {
  TextColumn get recordId => text()();
  TextColumn get attachmentId => text()();

  @override
  Set<Column<Object>> get primaryKey =>
      <Column<Object>>{recordId, attachmentId};
}

/// 资料库条目（热层索引，不是文件本体）。
@DataClassName('FileLibraryEntryRow')
class FileLibraryEntries extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();
  TextColumn get storagePath => text()();
  TextColumn get sha256 => text()();
  IntColumn get bytes => integer().withDefault(const Constant(0))();
  TextColumn get tagsJson => text().withDefault(const Constant('[]'))();
  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

// ---------------------------------------------------------------------------
// 伙伴域结构化半区（dshpartner_partner.db）
// ---------------------------------------------------------------------------

/// 统一会话索引。
///
/// 伙伴域按 personaKey 隔离（§5.1.4）。会话索引属于伙伴域，因此有 personaKey。
@DataClassName('PartnerSessionRow')
class PartnerSessions extends Table {
  TextColumn get id => text()();
  TextColumn get personaKey => text()();
  TextColumn get title => text().withDefault(const Constant(''))();

  /// 引擎侧 sessionId（仅当该会话曾派给 DSH 执行时非空）。
  TextColumn get engineSessionId => text().nullable()();
  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();
  TextColumn get archivedAt => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// `session_history.origin` 的取值闭集（契约 `04` §4.7.9）。
///
/// 为什么要这个类：列本身是 `TEXT`，Dart 侧没有类型约束，闭集只由建表语句的
/// `CHECK` 兜住。把字面量集中一处，写入侧就不会散出拼错的来源串——拼错的串
/// 在 SQLite 层会被 `CHECK` 拒绝，但拒绝只发生在运行时且信息晦涩。
abstract final class SessionHistoryOrigin {
  /// 远程宿主会话的日志事件（`SessionLogEvent` 四元组）。
  static const String remote = 'remote';

  /// 伙伴侧主对话与自建会话的条目（`SessionEntry`）。
  static const String partner = 'partner';

  /// 全部合法取值，与建表语句的 `CHECK` 子句逐项一致。
  static const List<String> all = <String>[remote, partner];
}

/// 会话历史：远程会话缓存与伙伴对话条目的共同落地表（契约 `07` §7.3.3、
/// `04` §4.7.9）。
///
/// **为什么在伙伴域**：这是「会话」的本地镜像，与会话索引同域同库，
/// 一次事务就能同时推进游标与内容；跨库事务不存在（见 `tables.dart`
/// 顶部关于 DDL 约束的说明），拆到别的库就只能靠补偿逻辑。
///
/// 幂等靠主键 `(sessionId, seq)`：重连后服务端仍会重发尾部窗口，
/// 重复 seq 走覆盖写，不会长出第二份。
///
/// ## 两类来源为什么必须显式标、不能靠形状嗅探
///
/// 同一张表里有两类条目：远程宿主会话的引擎事件（`origin = 'remote'`），
/// 与伙伴侧对话条目（`origin = 'partner'`）。两者载荷都是 JSON 对象，
/// **形状高度相似**，靠「有没有 `role`」「有没有 `data`」这类特征去猜来源，
/// 必然在边界样本上判错（远程事件恰好带 role、伙伴条目恰好缺 data）。
/// 判错的代价不对称：把远程事件当成伙伴对话的备份，等于让
/// `BackupPort.hasFullCopy` 对一段**本地并不存在完整副本**的区间回 `true`，
/// 折叠随后把原件摘要掉——用户真正说过的话永久丢失。
///
/// 所以来源是**写入时声明的既成事实**：远程缓存写 `remote`，伙伴会话落库写
/// `partner`，第三个值由建表语句的 `CHECK` 挡在 SQLite 层。读侧只看 `origin`。
///
/// 注意 `sessionId` 是两套身份：`partner` 行用伙伴侧会话 id（主对话固定
/// `partner-main`），`remote` 行用宿主引擎会话 id。两者禁止互相填，
/// 因为它们指向的不是同一个对象（`04` §4.7.9）。
@DataClassName('SessionHistoryRow')
class SessionHistory extends Table {
  TextColumn get sessionId => text()();
  IntColumn get seq => integer()();

  /// 来源标记，闭集见 [SessionHistoryOrigin]（`remote` / `partner`）。
  ///
  /// 无默认值是有意的：每个写者都必须自己声明来源，靠默认值会让新写者
  /// 静默继承错误归属。
  TextColumn get origin => text()();

  /// 载荷编码按 [origin] 分派：
  ///
  /// - `remote` 行是 `SessionLogEvent` 四元组的 JSON（`seq` / `time` /
  ///   `type` / `data`），回读时用 `SessionLogEvent.fromJson` 复原，不自造
  ///   事件模型；
  /// - `partner` 行是 `SessionEntry` 的 JSON（`seq` / `role` / `text` /
  ///   `kind` / `lineage` / `shadowedTokenCount`）。
  TextColumn get payload => text()();
  DateTimeColumn get updatedAt => dateTime()();

  /// 来源闭集在 SQLite 层强制。
  ///
  /// 约束必须写在这个**被 `@DriftDatabase` 直接注册的表类**上：写在基类里，
  /// 生成器会静默丢弃（见 [ImportLedgerBase] 旁的教训），Dart 侧看不出来，
  /// 只有查 `sqlite_master` 才发现少了 `CHECK`。
  @override
  List<String> get customConstraints => const <String>[
        "CHECK (origin IN ('remote', 'partner'))",
      ];

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId, seq};
}

/// 远程会话续接游标（契约 `07` §7.3.3）。
///
/// 只存「已经落到 [SessionHistory] 的最大 seq」，**与内容写入同事务**：
/// 先写内容再单独写游标，进程在两步之间被杀就会得到一个指向空洞的游标，
/// 下次开流从空洞之后续接，那段历史永远不会回来。
@DataClassName('SessionCursorRow')
class SessionCursor extends Table {
  TextColumn get sessionId => text()();
  IntColumn get lastSeq => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId};
}

/// 报告回收持久游标（契约 `02` §2.5.8）。
///
/// 契约原文：「伙伴库里存一行 `report_cursor(session_id, last_processed_seq)`，
/// 与报告记录在**同一个事务**里推进」；回扫起点是 `last_processed_seq + 1`，
/// 「幂等仍按 `callId` 去重；游标只增不减」。
///
/// ## 为什么一张表只存一个会话一行
///
/// 游标记的是「这个会话的 `tool/call` 事件流已经处理到哪一条 `seq`」，是按会话
/// 单调推进的**一个刻度**，不是每条报告一行日志。每会话一个 `session_id` 主键，
/// 写侧配合 `MAX`，重复投递或乱序到达的报告都只会把同一个刻度往前推：不会长出
/// 第二行、不会把回扫起点劈成两段，也不会让两条并发报告各记各的进度。
///
/// ## 为什么游标只增不减
///
/// 会话历史的 `seq` 只单向增长，回扫起点取自 `last_processed_seq + 1`。一旦允许
/// 回退（例如后到的旧报告把游标改小），下一段回扫会把已处理过的 `callId` 再读
/// 一遍——即使有 `callId` 幂等兜底，也会把「已追平」误判成「还有积压」，与
/// §2.5.8「单次最多 5 页、未追平才记 `report_backlog`」直接冲突。写侧因此用
/// `MAX(last_processed_seq, 本次 seq)`，存储层不给任何回退入口。
///
/// 表名按契约写单数 `report_cursor`（Drift 按类名默认生成复数）。
@DataClassName('ReportCursorRow')
class ReportCursors extends Table {
  TextColumn get sessionId => text()();

  /// 已处理的最后一条 `tool/call` 的 `seq`；无行时按 0 起算。
  IntColumn get lastProcessedSeq => integer().withDefault(const Constant(0))();

  /// 最后一次推进游标的时刻（ISO8601）。
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId};

  @override
  String get tableName => 'report_cursor';
}

/// 语义层：工作区登记（契约 `05` §5.1.6）。
///
/// **伙伴要知道「哪个区负责什么」，才能在派活前选对区。** 本表是唯一
/// 必须人写的一层：`duty` 与 `triggers` 由人填，其余由引擎回填或事务写。
///
/// ## 三态分离（照引擎既有设计，不新造）
///
/// | 列 | 是什么 | 可变性 |
/// |---|---|---|
/// | [engineWorkspaceId] | 引擎身份串 | 不可变，**所有寻址按它** |
/// | [path] | 磁盘目录 | 创建后不可变 |
/// | [key] | 人起的区短名 | 可改，**不参与寻址** |
///
/// ## 为什么 `backendKind` + `hostId` 现在就进唯一键
///
/// 只有一台宿主时它近乎免费；等第二台宿主出现再补则极贵——引擎侧 ID 各宿主
/// 独立生成，裸列会静默合流，而两条后端的 cwd 语义不同（`09` §9.8.6 约束 3）。
@DataClassName('PartnerWorkspaceRow')
class PartnerWorkspaces extends Table {
  TextColumn get id => text()();

  /// 归属伙伴（契约 `05` §5.7.1 按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 伙伴口语用的区短名。**不参与寻址**，只给人看与给人说。
  TextColumn get key => text()();

  /// `remote_host` / `device_engine`。两条后端的 cwd 语义不同。
  TextColumn get backendKind => text()();

  /// 宿主标识。单宿主时填常量（近乎免费的保险，见类注释）。
  TextColumn get hostId => text()();

  /// 引擎身份串（`workspace/create` 回填）。**所有寻址按它**。
  TextColumn get engineWorkspaceId => text()();

  /// 磁盘目录（引擎回填，创建后不可变）。
  TextColumn get path => text()();

  /// 一句话职责。**人写**——这是伙伴选区的主要依据。
  TextColumn get duty => text()();

  /// 逗号分隔的触发词。**一列，不建标签表**（`ACCEPTANCE.md` N1）。
  TextColumn get triggers => text().withDefault(const Constant(''))();

  /// 该伙伴的默认区（每伙伴至多一个）。0/1。
  IntColumn get isDefault => integer().withDefault(const Constant(0))();

  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}




/// 技能安装审计（E 组）。
@DataClassName('SkillInstallationRow')
class SkillInstallations extends Table {
  TextColumn get id => text()();
  TextColumn get personaKey => text()();
  TextColumn get skillName => text()();
  TextColumn get version => text()();

  /// `installed` / `unmanaged` / `failed` / `removed`。
  TextColumn get status => text()();
  TextColumn get at => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// Worker 派活主行（契约 `05` §5.1.5、`02` §2.7/§2.9/§2.12/§2.13）。
///
/// **这张表在契约里长期只被引用、从未被定义**（2026-11-02 补齐 §5.1.5）。
/// 它是「派活」这件事的唯一事实来源：一条 Worker 行 = 一次派活的完整实体
/// （状态、报告、continuity_key + 对应 DSH session）。
///
/// 两列刻意分列（§2.12.5）：`activity` 是执行投影（DSH 派生的事实），
/// `latestReportState` 是语义报告（Worker 自己说的）。合成一个字段会出现
/// 「执行说完成、报告说失败」的二义性，且无法判断该信谁。
@DataClassName('WorkerAssignmentRow')
class WorkerAssignments extends Table {
  TextColumn get id => text()();
  TextColumn get personaKey => text()();

  /// 壳侧预生成的会话身份（§2.14.3）。`session/create` 带它。
  ///
  /// **唯一**：两条 Worker 行指向同一个 DSH 会话是身份错乱，不是「两条活干一件事」。
  /// Drift 的 `uniqueKeys` 表达不出「单列唯一」，所以由 `databases.dart` 的
  /// `onCreate` 补一个唯一索引——与 `continuity_key` 的部分唯一索引同一处建。
  TextColumn get sessionId => text()();

  /// ≤80 字符（§2.7.1）。
  TextColumn get title => text()();

  /// ≤600 字符（§2.7.1）。**不是报告**。
  TextColumn get description => text()();

  /// 续用同一个 Worker 的别名（§2.9）。**部分唯一索引**见 `databases.dart`。
  TextColumn get continuityKey => text().nullable()();

  /// 跨 workspace 的 key 持有直接报错，不做静默迁移（§2.9.2）。
  ///
  /// **存的是引擎工作区身份串（`engine_workspace_id`）**，不是目录路径、也不是
  /// 人起的区名（`02` §2.7.1「值空间唯一」）。三处必须同一字符串：
  /// 工具入参 → 连续性判读 → 本列。请求侧传区名、落库存身份串会让任何
  /// `continuity_key` 复用判 `workspaceConflict` 并抛错（`ContinuityKeyResolver`）。
  ///
  /// 兜底值 `'default'` **只是列默认值，不是合法区身份**：引擎里不存在 id 为
  /// `'default'` 的工作区。新建行必须写真实身份串；历史行按
  /// [workspaceBackfillState] 标注回填状态。
  TextColumn get workspaceId =>
      text().withDefault(const Constant('default'))();

  /// 存量行 workspace 回填状态（2026-11-10 立）。
  ///
  /// 闭集三值，与 `workspaceId` 配合使用：
  /// | 值 | 含义 | 连续性复用 |
  /// |---|---|---|
  /// | `mapped` | 已回填真实身份串 | 参与 |
  /// | `legacy` | 对不上任何区，保留 `'default'` 供追溯 | **不参与** |
  /// | `unresolved` | 无法判定（会话 cwd 已不可考） | **不参与** |
  ///
  /// 新增行的默认值是 `mapped`（写入时即带真实身份串）。
  /// 为什么必须标而不能"静默放平"：`'default'` 在两条后端都合法却指不同目录
  /// （内置 = rootfs 空目录，远程 = 宿主进程 cwd），放平会让两个区串味。
  TextColumn get workspaceBackfillState =>
      text().withDefault(const Constant('mapped'))();

  /// 派活目标宿主（契约 `02` §2.4.1）。
  ///
  /// **三处必须同一台宿主**：工具入参 `host`、本列、目标工作区登记行
  /// `partner_workspaces.host_id`。任一处不同即返回 `host_workspace_mismatch`，
  /// 不静默改选。
  ///
  /// **可空是历史事实**：迁移前落下的行一律为 NULL（= 未记录宿主），读侧据此
  /// 判定「历史行为」，不得据此推断宿主身份。存量行不回填。
  TextColumn get hostId => text().nullable()();

  /// 阶段 5 链路态失败码（契约 `02` §2.4.2、`00` §0.5 I9）。
  ///
  /// 闭集见 `worker_assignment_store.dart` 的失败码常量（`host-unreachable`、
  /// `delivery-failed` 等）。链路态失败**不进 outcome**，只落在这里。
  ///
  /// **可空是历史事实**：未发生过链路态失败的行一律为 NULL。
  TextColumn get dispatchFailureCode => text().nullable()();

  /// 工作线类型（契约 `02` §2.3、§2.4.1 的 `kind`）。
  ///
  /// 闭集两值：
  /// | 值 | 是谁 | 执行在哪 |
  /// |---|---|---|
  /// | `remote` | 远程 Worker | 宿主上的 DSH 会话，`session_id` 是那边真实会话 |
  /// | `local` | 手机 Worker | 壳内 `PhoneWorkerRuntime`，`session_id` 是壳侧身份 |
  ///
  /// **为什么必须入库**：启动期对账要拿 `session_id` 去问宿主「这个会话存在吗」，
  /// 本地行在宿主上根本不存在，扫进去必然被判 `interrupted` 并置 `error`——
  /// 一条真跑完的本地活会在下次启动时变成「崩溃中断」。
  ///
  /// 默认值 `remote` 是**存量行的事实**：D15 接线前只可能派出远程 Worker。
  TextColumn get kind => text().withDefault(const Constant('remote'))();

  /// `working` / `idle` / `error`（§2.12.5 三值闭集）。
  TextColumn get activity => text()();

  /// 五态报告（§2.12.5）。**与 [activity] 分列，不合并。**
  TextColumn get latestReportState => text().nullable()();
  TextColumn get latestReportSummary => text().nullable()();

  /// 白话正文（D55）。可空：没有落库通道时详情页如实留空，不补编。
  TextColumn get plainSummary => text().nullable()();
  TextColumn get latestReportAt => text().nullable()();

  /// `running` / `requested` / `stopped`（§2.13.1）。
  TextColumn get stopState =>
      text().withDefault(const Constant('running'))();

  /// 派活方的**伙伴会话** id（契约 `05` §5.1.5，2026-11-08 补）。
  ///
  /// ## 与 [sessionId] 的区别（两个不同的身份，不得合并）
  ///
  /// | 列 | 是谁 |
  /// |---|---|
  /// | [sessionId] | **被派活的那个 Worker 自己的** DSH 会话 |
  /// | [originSessionId] | **发起派活的那个伙伴会话** |
  ///
  /// ## 为什么必须入库
  ///
  /// `02` §2.14.3 的崩溃对账与 RW-21/22/24 的「报告归属」都要回答
  /// 「这条 Worker 是被哪个会话派出去的」。补这一列之前，那个事实只存在于
  /// 进程内存（`PartnerSessionRegistry` 的三级回落），**重启即丢**——
  /// 表现是「重启后 Worker 还在跑、但报告不知道该归给谁」，且没有任何报错。
  ///
  /// ## 为什么可空
  ///
  /// `02` §2.7 允许从后台/定时任务派活，那时没有「会话」这个发起方。
  /// 落库的是三级回落**最终解析出的那个**（显式 → 轮次内 → 主对话），
  /// 一个都解析不到才是 null。
  TextColumn get originSessionId => text().nullable()();

  TextColumn get createdAt => text()();
  TextColumn get updatedAt => text()();

  /// 归档时间（null = 未归档，§2.13.3）。
  TextColumn get archivedAt => text().nullable()();

  /// 派活时请求的模型 id（契约 `02` §2.4.4 三级选模策略第一级，2026-11-19 立）。
  ///
  /// **存的是请求，不是结果**：用户传了什么就记什么，NULL 表示这次派活根本没
  /// 请求模型（走第三级「跟随会话默认」）。为什么必须入库：`model` 此前只是
  /// 工具入参，投递完就没人记得住，事后无法回答「这条活当初是按哪个模型起的」。
  TextColumn get modelRequested => text().nullable()();

  /// 请求的模型**真生效没有**（`02` §2.4.4）。
  ///
  /// 闭集三态，**0 与 NULL 必须能分开**：
  /// | 值 | 含义 |
  /// |---|---|
  /// | `1` | `session/selectModel` 已接受，且返回的 `selected.model` 与请求一致 |
  /// | `0` | 请求了但没生效（目录查不到 / 同名多个 / 目录读不到 / selectModel 抛错 / 返回值与请求不一致） |
  /// | NULL | 没请求模型；或请求了但投递尚未落定（异步投递还没跑完） |
  ///
  /// 为什么必须分三态而不是两态：把「没请求」写成 0 会让 `inspect_assignment`
  /// 读起来像「请求了但失败」，用户会以为模型接线坏了；把「没生效」写成 NULL
  /// 则等于把静默降级藏起来——这正是本列要暴露的事实。
  IntColumn get modelApplied => integer().nullable()();

  /// 派活时请求的推理档位 id（契约 `02` §2.4.4，2026-11-19 立）。
  ///
  /// **档位是模型选择的附属项，不是第二级策略**：只在同时给了 `model` 时才
  /// 可能有值——档位离开具体模型没有意义（同一串 id 在不同模型上含义不同）。
  /// NULL 表示这次派活没请求档位。
  TextColumn get effortRequested => text().nullable()();

  /// 请求的档位**真生效没有**（`02` §2.4.4）。
  ///
  /// 与 [modelApplied] **同形但分开记**，三态语义：
  /// | 值 | 含义 |
  /// |---|---|
  /// | `1` | `session/selectModel` 返回的 `selected.reasoningEffort` 与请求一致 |
  /// | `0` | 请求了但没生效（档位不在目录清单里不发请求 / 宿主回退成别的档 / 抛错） |
  /// | NULL | 没请求档位；或请求了但投递尚未落定 |
  ///
  /// **为什么不能与模型合成一个布尔**：一次调用可能只成一半——宿主接受了模型
  /// 却把档位回退成别的。合成一个布尔就等于允许「档位没生效」被模型生效掩盖。
  IntColumn get effortApplied => integer().nullable()();

  /// 交接后接管的新会话 id（`continuation_handoff`）。
  ///
  /// 供 `HostSessionObserver` 与 `Watchdog` 识别已交接走的旧会话，防止重复告警。
  TextColumn get handedOffToSessionId => text().nullable()();

  /// 活目标板快照（JSON 文本，默认空串；2.0 v31 扩列）。
  ///
  /// 存 `WorkpadSnapshot`（`objective` / `constraints` / `decisions`），
  /// 供掌控看板、详情页与「带事项引用找伙伴聊」实时装配器读取。
  TextColumn get workpadJson => text().withDefault(const Constant(''))();

  /// 结构化成果凭证列表（JSON 数组文本，默认 `'[]'`；2.0 v31 扩列）。
  ///
  /// 存 `ProofItem` 列表（上限 `kMaxProofItems`），按 `(kind, value)` 幂等更新。
  TextColumn get proofJson => text().withDefault(const Constant('[]'))();

  /// 掌控看板验收状态（默认 `'none'`；2.0 v31 扩列）。
  ///
  /// 闭集见 `MissionReviewState`（`none` / `pending_review` / `approved` /
  /// `rework_requested`）；存量历史行默认 `'none'` 不惊扰旧数据。
  TextColumn get reviewState => text().withDefault(const Constant('none'))();

  /// 是否已在掌控看板单卡静音隐藏（0/1，默认 0；2.0 v31 扩列）。
  IntColumn get mutedOnBoard => integer().withDefault(const Constant(0))();

  /// 终态重开或打回修改累计次数（默认 0；2.0 v31 扩列）。
  IntColumn get reopenCount => integer().withDefault(const Constant(0))();

  /// 可选弱关联的任务库待办 id（可空；2.0 v31 扩列）。
  ///
  /// 保持 `dshpartner_task.db` 跨人格中立（C2），由伙伴侧单向记录并在确认完成时
  /// 联动勾销关联待办。
  TextColumn get linkedTaskId => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 宿主会话事实的只读镜像。
///
/// 供全会话观察器同步宿主上的会话标题、血缘、子代理摘要与停止原因，以及
/// `list_all_sessions` 统一视图补全信息。
@DataClassName('HostSessionMirrorRow')
class HostSessionMirror extends Table {
  /// 宿主引擎会话 id（主键，与 `worker_assignments.session_id` 同一身份空间）。
  TextColumn get sessionId => text()();

  /// 宿主标识（契约 `02` §2.4.1 三处宿主身份之一）。
  TextColumn get hostId => text()();

  /// 会话标题，宿主原样，只读。
  TextColumn get title => text()();

  /// 会话所在工作区身份串。
  TextColumn get workspaceId => text()();

  /// 派生该会话的父会话 id；NULL 表示不是由派活派生的会话。
  TextColumn get dispatchedParentId => text().nullable()();

  /// 宿主上报的活动态（`working` / `idle` / `error`）。
  TextColumn get activity => text()();

  /// 已观测到的最后一条事件序号。
  IntColumn get lastSeenSeq => integer()();

  /// 最近一次观测时刻（ISO8601）。
  TextColumn get observedAt => text()();

  /// 血缘根会话 id（契约 `09` §9.1.2 v1.3 扩列）；NULL 表示尚未观测到根。
  ///
  /// **为什么要有**：派发子会话与子代理都会各自建会话，光有 [dispatchedParentId]
  /// 只能看一层；根会话 id 落库后才能回答「这一串会话归根到底属于谁」，否则跨代汇总与「整串收口」都无从判定。
  TextColumn get rootSessionId => text().nullable()();

  /// 血缘深度（整数，默认 0；契约 `09` §9.1.2 v1.3 扩列）。
  ///
  /// 0 表示没有父会话的顶层会话，1 表示派发子会话，更深逐层加一。默认 0 是**存量行的事实还原**：迁移前的镜像行没有层级概念。
  IntColumn get hierarchyDepth => integer().withDefault(const Constant(0))();

  /// 子代理聚合摘要（JSON 文本，可空；契约 `09` §9.1.2 v1.3 扩列）。
  ///
  /// **只存摘要，不存原文**：会话历史原文另有真源（`session_history`），这里存的是「这一串子代理干完了什么」的聚合结论。
  TextColumn get subagentSummaryJson => text().nullable()();

  /// 最后一次停止原因（闭集七值，契约 `09` §9.1.2 v1.3 扩列）。
  ///
  /// 闭集：`completed` / `error` / `human_abort` / `waiting_children` /
  /// `waiting_subagents` / `continuity_retrying` / `idle`。
  ///
  /// **必须区分 `waiting_children` 与 `waiting_subagents`**：前者等的是派发
  /// 子会话，后者等的是子代理；混成一档会让「还在等」与「卡住了」不可分。
  ///
  /// **本列不用表级 CHECK 兜底，改由写侧校验**：宿主镜像表是迁移路径上的
  /// 老表，列一旦被 CHECK 点名，SQLite 就不允许再 `DROP COLUMN`（迁移测试
  /// 正是要靠这一句把旧表退回 24 版），而 CHECK 又只能在建表时写进去——
  /// 两者不可兼得时以「迁移可退回」优先，闭集由写侧挡住。
  TextColumn get lastStopReason => text().nullable()();

  /// 最后一次进入空闲态的时刻（ISO8601，可空；契约 `09` §9.1.2 v1.3 扩列）。
  ///
  /// 用来回答「这条会话安静了多久」——静默时长判定不能靠 `observed_at`，那是观测时刻，不是真正闲下来的时刻。
  TextColumn get lastIdleAt => text().nullable()();

  /// 换壳交接后的继任会话 id（`continuation_handoff`，PartnerDatabase v32 扩列）。
  ///
  /// 记录线性前后代交接边（`R1 -> R2`），与 [dispatchedParentId] 父子派发边严格分离，
  /// 供观察器、审批快轨与掌控看板折叠整条换壳链并做单卡归并。
  TextColumn get handedOffToSessionId => text().nullable()();

  /// 是否子代理会话（0/1，默认 0；PartnerDatabase v33 扩列）。真源是协议 `origin`，
  /// 读侧与 `origin` 取或；0 只表示「未判定」，不是「确定不是子代理」。
  IntColumn get isSubagent => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{sessionId};
}

/// 宿主会话报告总账（契约 `09` §9.1.2 v1.3 四张新表之一）。
///
/// **为什么必须有这张表**：报告此前只走会话事件流、不落库（`02` §2.5.5），
/// 壳进程被杀之后「报告回没回来」这件事就无从查起——表现是「伙伴突然不吭声了」，
/// 却没有任何一条记录能证明是报告没送到。总账落库后，报告是否到达、到达的是哪一条、
/// 有没有被回插，都有据可查。
///
/// **主键是 `call_id`**：一次调用一个报告，重放同一报告不会变成两行。
///
/// **`assignment_id` 必须可空**：没有工作线行的电脑会话与独立子会话报告
/// 也要落在这里——这正是解除「无工作线即跳过」那条硬判断的落点。
@DataClassName('HostSessionReportRow')
class HostSessionReports extends Table {
  /// 调用 id（宿主侧唯一，主键）。
  TextColumn get callId => text()();

  /// 报告所属会话 id。
  TextColumn get sessionId => text()();

  /// 血缘根会话 id；可空（尚未观测到根）。
  TextColumn get rootSessionId => text().nullable()();

  /// 直接父会话 id；可空（顶层会话没有父）。
  TextColumn get parentSessionId => text().nullable()();

  /// 血缘深度（整数，默认 0）。
  IntColumn get hierarchyDepth => integer().withDefault(const Constant(0))();

  /// 归属伙伴（伙伴域按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 对应工作线 id；**可空**——无工作线的会话报告也落这里。
  TextColumn get assignmentId => text().nullable()();

  /// 报告状态（闭集，由写侧保证）。
  TextColumn get state => text()();

  /// 报告摘要正文。
  TextColumn get summary => text()();

  /// 摘要哈希（复读抑制与去重的比对键）。
  TextColumn get summaryHash => text()();

  /// 是否期待回音（整数，默认 0）。
  IntColumn get expectsReply => integer().withDefault(const Constant(0))();

  /// 计划载荷（JSON 文本，可空）。
  TextColumn get planJson => text().nullable()();

  /// 下一轮要说的话（可空）。
  TextColumn get nextText => text().nullable()();

  /// 阻塞说明（可空）。
  TextColumn get blocker => text().nullable()();

  /// 宿主事件序号，与 `report_cursor.last_processed_seq` 同一值空间。
  IntColumn get seq => integer()();

  /// 事件流里的上报时刻（ISO8601）——**取事件流时间，不取模型自报**。
  TextColumn get reportedAt => text()();

  /// 落库时刻（ISO8601）。
  TextColumn get ingestedAt => text()();

  /// 结构化成果凭证列表（JSON 数组文本，默认 `'[]'`；2.0 v31 扩列）。
  TextColumn get proofJson => text().withDefault(const Constant('[]'))();

  /// 宿主报告是否建议进入待验收（0/1，默认 0；2.0 v31 扩列）。
  IntColumn get needsReview => integer().withDefault(const Constant(0))();

  /// 掌控看板验收状态（默认 `'none'`；2.0 v31 扩列）。
  ///
  /// 闭集见 `MissionReviewState`（`none` / `pending_review` / `approved` /
  /// `rework_requested`）。
  TextColumn get reviewState => text().withDefault(const Constant('none'))();

  /// 是否已在掌控看板单卡静音隐藏（0/1，默认 0；2.0 v31 扩列）。
  IntColumn get mutedOnBoard => integer().withDefault(const Constant(0))();

  /// 可选弱关联的任务库待办 id（可空；2.0 v31 扩列）。
  TextColumn get linkedTaskId => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{callId};
}

/// 已说过台账（契约 `09` §9.1.2 v1.3 四张新表之二）。
///
/// **为什么必须有这张表**：伙伴「刚才说过了」此前只活在对话上下文里，
/// 上下文一压缩或换代就丢——表现是同一件事隔几分钟又说一遍，而伙伴自己不觉得
/// 重复过。落账后，同 `(session_id, state, summary_hash)` 在 24 小时内被抑制。
///
/// **只在非静默可见回复时落账**：静默处理没有对外说过什么，不该占台账。
@DataClassName('PartnerToldLedgerRow')
class PartnerToldLedger extends Table {
  /// 自增行号（主键）。
  IntColumn get id => integer().autoIncrement()();

  /// 归属伙伴（伙伴域按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 会话 id。
  TextColumn get sessionId => text()();

  /// 说过时的状态（闭集，由写侧保证）。
  TextColumn get state => text()();

  /// 摘要哈希（复读比对键）。
  TextColumn get summaryHash => text()();

  /// 说过的时刻（ISO8601）。
  TextColumn get toldAt => text()();

  /// 过期时刻（ISO8601）——按契约是 `told_at + 14 天`，过期行由巡检清理。
  TextColumn get expiresAt => text()();
}

/// 工作上下文压缩状态（契约 `09` §9.1.2 v1.3 四张新表之三）。
///
/// **只存块映射与消息级标记，绝不改写不可变的 `session_history` 原文**：
/// 压缩块是投影，正文仍是真源；两者对不上时必须能重算，而不是拿压缩块顶替原文。
///
/// **复合主键含 `session_id`**：压缩块按人格、代际、会话与块号隔离，
/// 换代时整代清空，换会话时只清本会话。
///
/// **`persona_key` 参与主键即「同代同块在两个人格下各存一份，互不覆盖」**。
@DataClassName('AcpCompressionStateRow')
class AcpCompressionStates extends Table {
  /// 归属伙伴（人格键，复合主键之一；伙伴域按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 世代号（复合主键之一）。
  IntColumn get generationId => integer()();

  /// 块 id（复合主键之一）。
  TextColumn get blockId => text()();

  /// 会话 id。
  TextColumn get sessionId => text()();

  /// 块覆盖的起始事件序号。
  IntColumn get seqStart => integer()();

  /// 块覆盖的结束事件序号。
  IntColumn get seqEnd => integer()();

  /// 消息级标记（JSON 文本）。
  TextColumn get messageTagsJson => text()();

  /// 用量快照（JSON 文本）。
  TextColumn get tokenSnapshotJson => text()();

  /// 压缩块正文（中文，含三行免责头）。
  TextColumn get compressedBody => text()();

  /// 建立时刻（ISO8601）。
  TextColumn get createdAt => text()();

  /// 更新时刻（ISO8601）。
  TextColumn get updatedAt => text()();

  @override
  Set<Column<Object>> get primaryKey =>
      <Column<Object>>{personaKey, generationId, sessionId, blockId};

  @override
  String get tableName => 'acp_compression_state';
}

/// 跨代不断片桥（契约 `09` §9.1.2 v1.3 四张新表之四）。
///
/// **为什么必须有这张表**：换代（新一代会话接续旧一代）时上下文会断，
/// 断片处只剩「上一轮说了什么」的残影。没有这张表，伙伴换代后要么装作
/// 什么都没发生过，要么把旧事当成新事重说一遍。桥文本上限 200 字。
///
/// **主键 `(persona_key, generation_id)`**：桥是「某人格某一代」之间的接续物，
/// 跨人格各存各的。
///
/// **`persona_key` 参与主键即「同代同块在两个人格下各存一份，互不覆盖」**。
@DataClassName('GenerationBridgeStateRow')
class GenerationBridgeStates extends Table {
  /// 归属伙伴（人格键，主键之一；伙伴域按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 世代号（主键之一）。
  IntColumn get generationId => integer()();

  /// 桥文本（上限 200 字）。
  TextColumn get bridgeText => text()();

  /// 桥的来源（闭集三值，表级 CHECK 兜底）。
  ///
  /// `daily_boundary` / `forget` / `extreme_95`。
  /// **用户显式新对话不生成桥**，所以没有这一档。
  TextColumn get sourceKind => text()();

  /// 建立时刻（ISO8601）。
  TextColumn get createdAt => text()();

  /// 清空时刻（ISO8601，可空）——桥被消费掉之后就记在这里。
  TextColumn get clearedAt => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{personaKey, generationId};

  @override
  String get tableName => 'generation_bridge_state';

  /// 闭集三值的表级 CHECK。
  ///
  /// **为什么这张表能上 CHECK 而镜像表不能**：本表整张是 v1.3 新建的，
  /// CHECK 直接写进建表语句；镜像表是老表，列一旦被 CHECK 点名，
  /// SQLite 便不允许再 `DROP COLUMN`，迁移测试要靠这一句把旧表退回 24 版。
  @override
  List<String> get customConstraints => <String>[
    "CHECK (source_kind IN ('daily_boundary','forget','extreme_95'))",
  ];
}

/// 一次投递（契约 `05` §5.1.5、`02` §2.8/§2.14）。
///
/// **为什么单独一张表**：§2.14.3 的崩溃对账判据是**按每一次投递**判的——
/// 「事件流里有一条 `user/message` 的 `source.rpcId === requestId`」。
/// 单值列表达不了「这个 Worker 投递过 3 次、第 2 次不确定有没有送到」；
/// 合表会让 `needs-repair` 的粒度退化成「整个 Worker 冻结」，
/// 而契约要求的是「某一次投递冻结」。
@DataClassName('WorkerDeliveryRow')
class WorkerDeliveries extends Table {
  TextColumn get id => text()();

  TextColumn get assignmentId => text()();

  /// **重投必须复用同一个，不得改 id**（§2.14.3）。
  /// 它的保护作用只在会话存活时成立（DSH 判重表挂在会话上）。
  TextColumn get requestId => text()();

  /// `context-update` / `next-step` / `next-turn`（§2.8.2 设计语义）。
  TextColumn get intent => text()();

  /// `queue` / `steer`——**实发值，不是意图**（§2.8.3 末段）。
  TextColumn get deliveryMode => text()();

  /// inject 降级必须显式承认，不得报成 inject（§2.8.2）。
  BoolColumn get degraded => boolean().withDefault(const Constant(false))();

  /// `accepted` / `accept-uncertain`（§2.8.4）。
  TextColumn get outcome => text()();

  /// **只记异常类型名，不记正文**（`09` 证据纪律）。
  TextColumn get errorKind => text().nullable()();

  /// **单调标记**（§2.14.1）：`COALESCE(side_effect_started_at, ?)` 写，不可回退。
  /// 它是崩溃对账的唯一判据——「是否已开始」是持久化事实，「超时」是推断。
  TextColumn get sideEffectStartedAt => text().nullable()();

  TextColumn get createdAt => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  /// 外键：孤儿投递行必须被拒（`02` §2.14.5「恢复不 resume」的前提是
  /// 每一行都能追到它的派活）。
  ///
  /// **为什么用 `customConstraints` 而不是 `.references()`**：后者在本工程的
  /// Drift 版本上被生成器静默丢弃（build_runner 只给一句
  /// 「This parameter should be a simple class name」的 warning，生成的 DDL 里
  /// **完全没有 FOREIGN KEY**）。实测证据见 `test/data/db/worker_schema_test.dart`
  /// 的外键组——那三条用例就是为了让这个静默失效不会再回来。
  @override
  List<String> get customConstraints => <String>[
    'FOREIGN KEY (assignment_id) REFERENCES worker_assignments (id)',
  ];
}

/// 未回答的提问（契约 `05` §5.1.5、`02` §2.6.5）。
///
/// 契约原文：「不得让『Worker 说等我』这件事只存在于上下文里。ask 必须是表里
/// 一行，重启后还在」。单值列会在「一个 Worker 两次 blocked 各问一件事」时
/// 丢掉第一个问题，所以独立成表。
@DataClassName('WorkerAskRow')
class WorkerAsks extends Table {
  TextColumn get id => text()();

  TextColumn get assignmentId => text()();

  /// 产生它的那次投递（可空：ask 可能来自非投递触发的报告）。
  TextColumn get deliveryId => text().nullable()();

  TextColumn get summary => text()();

  /// 待办性质（D52）：`approval` / `question`，闭集由表级 CHECK 兜底。
  ///
  /// **同名不同义，别混**：`WorkerAssignments.kind` 是 `local`/`remote`
  /// 工作线类型（活在哪里跑），本列是这条待办的性质（审批还是澄清提问）。
  TextColumn get kind => text().withDefault(const Constant('question'))();

  TextColumn get createdAt => text()();
  TextColumn get resolvedAt => text().nullable()();

  /// `terminal-report` / `superseded` / `manual`（§2.6.5 的三种清理来源）。
  TextColumn get resolution => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  /// 两个外键（`delivery_id` 可空，SQLite 允许 NULL 外键）＋待办性质闭集。
  @override
  List<String> get customConstraints => <String>[
    'FOREIGN KEY (assignment_id) REFERENCES worker_assignments (id)',
    'FOREIGN KEY (delivery_id) REFERENCES worker_deliveries (id)',
    "CHECK (kind IN ('approval', 'question'))",
  ];
}

/// Worker 执行步骤落库（D53，契约 `08` §8.5.2 的步骤行）。
///
/// **数据类名必须是 `WorkerStepDataRow`**：`WorkerStepRow` 已被
/// `lib/app/worker_detail_page.dart` 的 `StatelessWidget` 占用，同名会
/// 触发 `AMBIGUOUS_IMPORT`。
///
/// `group` 是 SQL 关键字，Drift 生成 DDL 时会自动给标识符加引号（`"group"`），
/// 主键按 `lib/data/db/tables.dart::SessionHistory` 的写法声明即可。
@DataClassName('WorkerStepDataRow')
class WorkerSteps extends Table {
  TextColumn get assignmentId => text()();
  IntColumn get seq => integer()();
  TextColumn get group => text()();
  TextColumn get title => text()();
  TextColumn get detail => text().nullable()();
  BoolColumn get ok => boolean().withDefault(const Constant(false))();
  DateTimeColumn get at => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{assignmentId, seq};

  @override
  List<String> get customConstraints => const <String>[
    'FOREIGN KEY (assignment_id) REFERENCES worker_assignments (id)',
    'CHECK (seq >= 0)',
  ];
}

/// 域内幂等账本——每个真正要幂等的库各有一份**独立表类**。
///
/// 为什么不能共用一个 Table 类：Drift 按「表类 × 库」生成伙伴代码，
/// 同一类出现在两个库里会生成同名的 manager/composer，直接编译失败
/// （实测：52 个 duplicate_definition / bound 错误）。共用一个类看似省事，
/// 实际是把「物理隔离」这件事在生成层抹掉。
///
/// 批 W5-3 删了 `IdempotencyEntriesRecords` 与 `IdempotencyEntriesPartner`：
/// 这两个子类全仓零读写方，留着只是两张永远为空的表。基类保留，
/// `IdempotencyEntriesTask` 仍在用（任务域的幂等账本，`schema_test.dart` 有断言）。
@DataClassName('IdempotencyEntryTaskRow')
class IdempotencyEntriesTask extends IdempotencyEntriesBase {}

// ---------------------------------------------------------------------------
// 导入映射账本（契约 `10` §10.5.1 第 5 条、§10.5.6；裁定 M4）
// ---------------------------------------------------------------------------

/// 导入映射账本基类：`(domain, sourceNamespace, sourceId) → localId`。
///
/// ## 为什么必须三张表而不是一张（M4）
///
/// 契约 `10:322` 原文要求「**域内**导入账本与业务行**同事务**保存
/// `(domain, sourceNamespace, sourceId, localId, contentSha256, importedAt)`
/// 映射与唯一约束」。而本文件开头那条纪律是硬事实：**跨库事务不存在**。
/// 一张表只能落在一个 `.db` 文件里，另外两个域的导入写入就必然脱离事务——
/// 那正是「账本说导入了、业务行没落」这类不可解释状态的来源。
///
/// 所以三库各一张：`import_ledger_task` / `import_ledger_records` /
/// `import_ledger_partner`。表的**形状**共用本基类（一处定义、三处实例化），
/// 物理位置各自跟随它所属的库。
///
/// ## 判重语义（§10.5.6）
///
/// - 同 `(sourceNamespace, sourceId)` 且 `contentSha256` 相同 → 跳过，计「相同」；
/// - 同 `(sourceNamespace, sourceId)` 但 hash 不同 → **可见冲突**，不自动覆盖；
/// - 因此唯一键是 `(domain, sourceNamespace, sourceId)`。`contentSha256` 只是
///   该键上一条**可比较**的值，不是键的一部分——否则「冲突」会退化成两行并存，
///   而契约要的是「一份正文 + 一个可见冲突」。
@DataClassName('ImportLedgerRow')
class ImportLedgerBase extends Table {
  /// 域键：`task` / `records` / `partner`（与写链 `FrozenStep.domain` 同字面值）。
  ///
  /// **冗余于库归属**，但保留它有两个用途：跨库汇总审计时不必先知道表名；
  /// 把「导入了什么域」写进回执 JSON 时不用再查表。
  TextColumn get domain => text()();

  /// 来源命名空间：包内 `idNamespace`（`dshpartner.task` 等），或外部笔记的
  /// 稳定路径前缀。**同一 sourceId 在不同命名空间下是不同对象**。
  TextColumn get sourceNamespace => text()();

  /// 包内稳定 ID（外部无 ID 笔记为规范化标题 + contentSha256 派生的稳定键）。
  TextColumn get sourceId => text()();

  /// 本地落库后的 ID（任务为整数 id 的字符串形态，记录为字符串 id，
  /// 心智对象为对象 ID）。冲突行保留**本地既有**的 localId——冲突的语义是
  /// 「本地有一份，包里有另一份」，本地那份才是正本。
  TextColumn get localId => text()();

  /// 包内正文的 sha256（判「相同 / 冲突」的唯一依据）。
  TextColumn get contentSha256 => text()();

  /// 导入时刻（ISO8601，含时区偏移）。
  TextColumn get importedAt => text()();

  /// 这行账本属于哪个伙伴人格（对应 `personas/<personaKey>/`）。
  ///
  /// 空串有两种来路：一是**迁移前写入的旧行**（加列之前的账本没有这个维度），
  /// 二是**该域本来就不按人格分**（文件资产是全局实体，没有所属人格）。
  ///
  /// **为什么不并进唯一键**：判重语义是「同一来源的同一个对象导过一次」，
  /// 任务与记录库本来就跨人格共享（契约 §5.1.4 的 C2），把人格塞进键会让
  /// 「同一个人格重复导入」判不出来。人格在这里只有**一个用途**：清空某个
  /// 人格的记忆时，连带删掉她的账本行，而不动另一个人格的。
  TextColumn get personaKey => text().withDefault(const Constant(''))();

  @override
  Set<Column<Object>> get primaryKey =>
      <Column<Object>>{domain, sourceNamespace, sourceId};

}

/// 三个库共用的 DDL 约束（**必须在每个子类里各写一遍**）。
///
/// ## 为什么不能只写在基类里（实测教训）
///
/// 第一次实现把 `customConstraints` 放在 [ImportLedgerBase]，
/// 结果生成的 `databases.g.dart` 里 `$ImportLedgerTaskTable` **完全没有
/// customConstraints** —— Drift 的生成器只读**被 `@DriftDatabase` 直接注册的
/// 那个类**上的约束，基类上的 getter 对它是不可见的。后果是盘上的表既没有
/// UNIQUE 也没有 CHECK：同键重复行能插进去，判重从「库层硬约束」退化成
/// 「调用方记得先查」——那正是 §10.5.6 要防的。
///
/// 判据由 `test/bundle/import_ledger_test.dart` 直查 `sqlite_master` 与
/// `PRAGMA table_info` 给出（不是看代码里有没有写）。
List<String> kImportLedgerConstraintsFor(String domain) => <String>[
  'UNIQUE (domain, source_namespace, source_id)',
  // **每张表只认自己那一域**（2026-11-06 实测修正）：三表共用一条
  // `IN ('task','records','partner')` 的 CHECK 等于没约束——把 partner 域的行
  // 插进任务库照样成功，而「域内账本」的语义正是「这张表只记这个域」。
  // 判据由 `test/bundle/import_ledger_test.dart` 直插异域行断言必失败给出。
  "CHECK (domain = '$domain')",
];

/// 任务域导入账本（`dshpartner_task.db`）。
@DataClassName('ImportLedgerTaskRow')
class ImportLedgerTask extends ImportLedgerBase {
  @override
  List<String> get customConstraints => kImportLedgerConstraintsFor('task');
}

/// 记录域导入账本（`dshpartner_records.db`）。
@DataClassName('ImportLedgerRecordsRow')
class ImportLedgerRecords extends ImportLedgerBase {
  @override
  List<String> get customConstraints => kImportLedgerConstraintsFor('records');
}

/// 伙伴域导入账本（`dshpartner_partner.db`）。
@DataClassName('ImportLedgerPartnerRow')
class ImportLedgerPartner extends ImportLedgerBase {
  @override
  List<String> get customConstraints => kImportLedgerConstraintsFor('partner');
}

// ---------------------------------------------------------------------------
// 例行任务（M6；落伙伴域库 dshpartner_partner.db）
// ---------------------------------------------------------------------------

/// 例行任务（契约 `06` §6.2.4 的 `routine_*` 四工具、`02` §2.9）。
///
/// ## 为什么在伙伴域库
///
/// 例行任务是 Router 的定时能力：到点 → 派远程 Worker → 汇总 → 报告。
/// 它的每一行都要与派活（`worker_assignments`）在同一个事务里推进——
/// 「推进下次触发时刻的同时记下这次派活」要么都成、要么都不成。跨库事务
/// 不存在（本文件开头的 DDL 约束段），所以必须与派活同库。
///
/// 按 `personaKey` 隔离：例行任务是某个伙伴的作息，不是全设备共享的待办。
///
/// ## 时间列为什么一律 TEXT
///
/// 与既有表同一口径：库里存的都是 ISO8601 串。混用 `DATETIME` 列会让
/// 「ISO 串」与 `DateTime` 两套取值同时出现，读回来的类型取决于写者，
/// 比较语义也会随之漂移。写侧一律写 UTC 的 `Z` 形式（不写本地偏移），
/// 因而字典序即时间序，`next_occurrence_utc` 上可以安全地做字符串比较与排序。
///
/// ## 两个整数布尔的分工
///
/// | 列 | 含义 | 谁改 |
/// |---|---|---|
/// | [enabled] | 用户开关：这条例行任务要不要跑 | 用户（`routine_create`） |
/// | [active] | 行是否仍然有效：取消后为 0，历史行留着可查 | `routine_cancel` |
///
/// 两列不能合并：用户临时关掉一条例行任务，与「这条例行任务被取消了」
/// 是两件事——前者可再打开，后者只留证据。合并会让「关掉」变成不可逆。
@DataClassName('RoutineRow')
class Routines extends Table {
  /// 任务 ID，形如 `rtn_<epochMillis>`（契约 `06` §6.2.4 的前缀判据）。
  TextColumn get id => text()();

  /// 归属伙伴。
  TextColumn get personaKey => text()();

  /// 标题（≤120 字符，工具层校验）。
  TextColumn get title => text()();

  /// 到点后派给 Worker 的正文（≤4096 字符，工具层校验）。
  TextColumn get prompt => text()();

  /// 两行 RRULE（`DTSTART` + `RRULE`），形状与稳定码见
  /// `lib/core/domain/routine/rrule.dart`。
  TextColumn get rrule => text()();

  /// 会话落点：`this_session` / `new_once` / `new`。
  TextColumn get target => text()();

  /// 用户开关（整数布尔，默认 1）。
  IntColumn get enabled => integer().withDefault(const Constant(1))();

  /// 行是否有效（整数布尔，默认 1；取消后置 0，行保留）。
  IntColumn get active => integer().withDefault(const Constant(1))();

  /// 下次触发时刻（UTC 的 ISO 串）。
  TextColumn get nextOccurrenceUtc => text()();

  TextColumn get createdAt => text()();

  /// 取消时刻（null = 未取消）。
  TextColumn get cancelledAt => text().nullable()();

  /// 取消原因（默认空串；空串是「没记原因」，不是「原因为空」）。
  TextColumn get cancelReason => text().withDefault(const Constant(''))();

  /// 上次真正跑起来的时刻（null = 从未跑过）。
  TextColumn get lastRunAt => text().nullable()();

  /// 累计跑过几次（默认 0）。
  IntColumn get runCount => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

// ---------------------------------------------------------------------------
// 伙伴域 · 承诺时刻（dshpartner_partner.db）
// ---------------------------------------------------------------------------

/// 承诺时刻登记（契约 `02` §2.12.4「承诺登记要跨重启」、`09` §9.1.2）。
///
/// 「我十分钟后叫你」这类承诺在兑现前必须扛得住进程被系统回收：进程内的
/// Map 一被杀就没了，而承诺唯一的价值就是「过一会儿还在」。落伙伴域库的
/// 理由与其它结构化表相同——事务：登记与兑现要和同人格的其它写一起成立，
/// 跨库事务不存在。
///
/// ## 三条写侧口径（`02` §2.12.4，与内存实现共用同一份逻辑）
///
/// 1. 同 [id] 重复登记只算一条，**不覆盖**首次的 [atUtc]、[reason]、
///    [registeredAtUtc]——承诺时刻是许出去的话，不能被后来的重复登记改写。
/// 2. 已兑现的行保留 6 小时供诊断，过期才删（[keptAtUtc] 非空即已兑现）。
/// 3. 每人格满 200 行时丢**最早登记**的行（按 [registeredAtUtc]），不是
///    最早到期的行：先许下的先被文字覆盖，才符合「记忆有限」的直觉。
///
/// ## 时间列一律 UTC 的 ISO 串
///
/// 与库内其它表同口径（见 `lib/data/db/routine_store.dart::isoUtc`）：
/// 截到毫秒、不带时区偏移，因而等长串的字典序即时间序，比较与排序直接走
/// 字符串，不在列上做时间函数。
@DataClassName('SpeakPromiseRow')
class SpeakPromises extends Table {
  /// 承诺 ID（登记方生成、稳定；生产为 `wake:` 前缀的唤醒卡键，重排同一张卡
  /// 会拿到新 id，旧承诺留在表里自然过期）。
  TextColumn get id => text()();

  /// 归属伙伴（伙伴库按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 承诺时刻（UTC 的 ISO 串）：到这个点该开口。
  TextColumn get atUtc => text()();

  /// 当初许诺的原话（逐字留证，不截断）。
  TextColumn get reason => text()();

  /// 登记时刻（UTC 的 ISO 串）：容量淘汰按它排先后，不按 [atUtc]。
  TextColumn get registeredAtUtc => text()();

  /// 关联的工作线 ID（null = 与具体派活无关）。
  TextColumn get worklineId => text().nullable()();

  /// 兑现时刻（null = 尚未兑现）。
  TextColumn get keptAtUtc => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

// ---------------------------------------------------------------------------
// 伙伴域 · 净差基线（dshpartner_partner.db）
// ---------------------------------------------------------------------------

/// 净差观察的持久化基线（契约 `09` §9.5.1–§9.5.3、`04` §4.3.7，批 G4 补）。
///
/// 「净差」是每轮重算的投影，**不落盘**；落盘的只有基线——即「上一轮注入时
/// 盘上长什么样」。下一轮拿当前盘上集合与它逐项比对，才答得出「加了什么、
/// 改了什么、撤了什么」。没有这张表，净差每次启动都从零开始，等于永远静默。
///
/// ## 为什么落在伙伴域库、为什么主键是两列
///
/// 基线是**按人格隔离**的（伙伴库是唯一按 personaKey 隔离的库）：同一个对象
/// 集合在不同人格下互不相干，混在一起会让 A 的删除被算成 B 的「消失」。
/// 主键取 `(persona_key, path)`：同一个相对路径在同一人格下只允许一条基线，
/// 重复行会让「这条路径算新增还是算已存在」变成随机结果。
///
/// ## 列的意义（`sha256` 才是判据，其余三列是证据）
///
/// 判定「变没变」只认 [sha256]：大小与 mtime 会因一次无改动的重写而变
/// （落盘走临时文件 + rename，mtime 必然更新），拿 mtime 当判据会把
/// 「逐字节相同的一次重写」报成变更。而 [sizeBytes] / [mtimeMs] / [revision]
/// 留在表里是为了**事后解释**：看到一条「变化」时能回答「是长度变了还是
/// 只换了 revision」，不必再去翻 journal。
///
/// 时间列是**毫秒整数**（[updatedAtMs]）：基线只在比对成功时整批推进，
/// 精度到毫秒足够区分轮次，且整数列在排序与去重上比 ISO 串便宜。
@DataClassName('MemoryBaselineRow')
class MemoryBaselines extends Table {
  /// 归属人格（伙伴库按 personaKey 隔离）。
  TextColumn get personaKey => text()();

  /// 相对 persona 根的对象路径（与 journal 的 `path=` 同口径，正斜杠）。
  TextColumn get path => text()();

  /// 基线时刻该对象的 sha256（判据：与它不等即「变了」）。
  TextColumn get sha256 => text()();

  /// 基线时刻的对象字节数（解释用，不参与判定）。
  IntColumn get sizeBytes => integer()();

  /// 基线时刻的 mtime（毫秒时间戳，解释用）。
  IntColumn get mtimeMs => integer()();

  /// 基线时刻对象 front-matter 里的 revision（解释用）。
  /// 读不懂 front-matter 的对象记 -1（与 `MemoryStore` 的 `_diskRevision` 同口径）。
  IntColumn get revision => integer()();

  /// 基线推进时刻（毫秒时间戳）。
  IntColumn get updatedAtMs => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{personaKey, path};
}

