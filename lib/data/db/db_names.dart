/// 三域 + 观察域的库名、物理路径与 schema 版本（契约 `05` §5.1.2、§5.1.3、§5.9.1）。
///
/// **为什么把这些集中在一个文件**：库名与路径是 P 组（可携）与 D 组（数据域）的
/// 共同判据，散落在各库定义里会让「改名只改一半」成为可能——而库名错一位
/// 就等于「用户数据在，但应用读不到」。集中一处，检查手段只需一个 grep。
///
/// 三条纪律：
/// 1. 统一 `dshpartner_*` 前缀，不沿用旧工程的库名（§5.1.3）。保留旧名会
///    制造「可读旧数据」的假象。
/// 2. 全部在 App 私有目录 `filesDir/db/`，进 rootfs 就是 reset 即丢（C1）。
/// 3. `schemaVersion` 是迁移账本：发布后必须前向迁移（契约 `09` §9.6.2）；
///    只有开发期显式删库重装这一条例外。换 schema 仍要 bump 版本并同步
///    检查迁移规则，不能靠「版本不一致就重建」兜底。
library;

/// 四个库的逻辑标识。
enum PartnerDb {
  /// 任务域：tasks、task_lists、task_list_groups、提醒覆盖、域内幂等账本、FTS。
  /// 跨 persona 共享（C2）。
  task('task'),

  /// 记录域：records 公共脊柱、record_types、attachments、file_library、FTS。
  /// 跨 persona 共享（C2）。
  records('records'),

  /// 伙伴域结构化半区：会话索引、提案/计划/步骤/回执、引擎动作账本、outreach、
  /// outreach_effects、capability health、技能安装审计。按 personaKey 隔离。
  partner('partner'),

  /// 观察域：帧、blob、事件、活动段、计划对齐。**persona 中立，无 personaKey 列**
  /// （§5.1.4）。持有进程待定，本包只定路径与版本，不建表。
  obs('obs');

  const PartnerDb(this.suffix);

  /// 库名后缀。完整名见 [fileName]。
  final String suffix;

  /// 库文件名，形如 `dshpartner_task.db`。
  String get fileName => 'dshpartner_$suffix.db';

  /// 相对 App 私有目录的路径，形如 `db/dshpartner_task.db`。
  String get relativePath => 'db/$fileName';

  /// 该库当前 schema 版本。
  ///
  /// 只在两种情形 bump：表结构变化、或 bundle manifest 需要区分新旧导出
  /// （§5.9.1）。bump 必须同时保证 `onUpgrade` 能保住存量行（契约 `09`
  /// §9.6.2：不允许破坏性迁移）：版本号不是常量，是迁移账本。
  int get schemaVersion => switch (this) {
    // 包 05 引入域账本 write_ledger_task（契约 06 §6.1.5）；
    // **包 09 bump 2→3**：tasks 表按契约 12 §12.2.1 的**列类型**重写
    // （DATETIME 日期列、整数外键、REAL siblingOrder、文本三档 priority），
    // 并新增 task_lists / task_list_groups / task_mutation_requests。
    //
    // 这次 bump 是必须的：不 bump 时 Drift 不触发 onUpgrade，
    // 设备上会留着旧 schema 的库（实测 `tasks` 仍是 11 列、`id` 是 TEXT），
    // 而新代码按 24 列读写——表现是「表存在但列不存在」，
    // 那比「表不存在」难查得多。
    // **2026-11-05 bump 3→4**：删 `tasks.dropped_at` 列（状态二值化，
    // 用户裁定「任务只有完成和待办」）。删列必须 bump——不 bump 的后果
    // 与上面两次一模一样：设备上留着含 dropped_at 的旧表，新代码按 23 列
    // 读写 → 「表存在但列不存在」，实测报 `no such column`。
    //
    // 该次删列发生在开发期，存量行是 devpack 样本；发布后的等价变更
    // 必须走前向迁移（契约 `09` §9.6.2），不能靠重建兜底。
    // **包 11 bump 4→5（W7-1，可携 bundle）**：新增 `import_ledger_task`
    // ——域内导入映射账本（契约 `10` §10.5.1 第 5 条：「域内导入账本与业务行
    // 同事务」）。**为什么必须在本库**：跨库事务不存在（`tables.dart`），
    // 账本必须与它保护的任务行同库同事务，所以三域各一张，不是一张。
    // 新增表必须 bump：不 bump 时 Drift 不跑 onCreate，设备上留着无此表的旧
    // schema，导入时表现为「表不存在」；前向迁移器会补建缺失的表。
    // **2026-11-18 bump 5→6（批 D5，D92 导入账本补人格维度）**：
    // `import_ledger_task` 新增 `persona_key` 列（默认空串，契约 `09` §9.6.2）。
    // 为什么三库要一起 bump：`ImportLedgerBase` 是三张账本表的共同基类，
    // 加一列等于三张表都多一列。**只 bump 伙伴库是真实缺陷**——已装设备上
    // 任务库的 `user_version` 仍是 5，`onUpgrade` 不会跑，迁移器不会补列，
    // 而 drift 生成的 SELECT 已经带上 `persona_key`，导入首个任务就报
    // `no such column: persona_key`。任务/记录两库虽不按人格隔离（C2），
    // 但这张账本表的列对不上，读侧一样打不开。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「列不存在」。
    // **bump 6→7（批 W5-3，僵尸表清理）**：删 `task_mutation_requests`
    // （包 09 引入的「域内幂等账本」，全仓零读写方：任务域真正的幂等账本
    // 是 `idempotency_entries_task`，那张表在用它）。
    // 为什么删表也要 bump：不 bump 时 Drift 不跑 onUpgrade，设备上留着这张
    // 空表，前向迁移器也就不会按新表集重建——`PRAGMA table_info` 与
    // `allTables` 的差集永远清不掉，「删了」只存在于源码里。
    PartnerDb.task => 7,
    // 包 05 引入域账本 write_ledger_records（契约 06 §6.1.5）
    // **包 09 bump 2→3**：records / record_types / file_library 三表按契约
    // 12 §12.6.1 的**列类型**与完整列集重写（补 kind/format/folderPath/
    // occurredAt/source/version 六列；日期改 DATETIME；砍掉 aiTags/userTags）。
    // **包 09 再 bump 3→4**：`file_library_entries_v2` 补 `deleted_at` 列
    // （软删）。不 bump 的后果与任务表那次一模一样：设备上留着旧 schema，
    // 新代码按新列读写 → 「表存在但列不存在」，实测报
    // `no such column: deleted_at`。
    // **包 11 bump 4→5（W7-1，可携 bundle）**：新增 `import_ledger_records`
    // （契约 `10` §10.5.1 第 5 条）。与任务库同批、同理由；两库各自独立 bump
    // 是 §5.9.1 的纪律——换一个域的 schema 不该让另一个库的 manifest 版本跟着动。
    // **2026-11-18 bump 5→6（批 D5，D92）**：`import_ledger_records` 新增
    // `persona_key` 列。与任务库同批、同理由（同一基类加列，两库都得补列）；
    // 两库各自独立 bump 是 §5.9.1 的纪律——换一个域的 schema 不该让另一个库
    // 的 manifest 版本跟着动。
    // **bump 6→7（批 W5-3，僵尸表清理）**：删 `section_events`（包 09 引入的
    // 段落事件表，派生侧从未接上读方）与 `idempotency_entries_records`
    // （记录域幂等账本，全仓零读写方）。理由与任务库同批同款：不 bump 就
    // 不会跑 onUpgrade，设备上的两张空表会一直留着。
    PartnerDb.records => 7,
    // 包 05 引入 plans / plan_steps_v2 / engine_actions_v2 /
    // write_ledger_partner（契约 06 §6.1.5、§6.6.4）；
    // 包 04 引入 worker_assignments / worker_deliveries / worker_asks（05 §5.1.5）。
    // 包 07 引入 outreach / outreach_effects（07 §7.7.2–§7.7.3，落在伙伴域）。
    // **包 09 bump 4→5**：新增 reminder_occurrences（12 §12.4.2 补齐段，
    // occurrence 账本 + occurrence_key 唯一索引）。旧契约 :65 的归属行
    // 早就把这件事判给 PartnerDatabase，但表形直到包 09 才补齐。
    // **包 09 再 bump 5→6**：新增 focus_sessions（12 §12.5，专注运行态）。
    // 同一次交付内的第二次 bump：两者是不同批次（T4 与 T10/T11），
    // 各自独立提交，版本号只增不减（§5.9.1 的 bump 纪律）。
    // **包 11 bump 6→7（W7-1，可携 bundle）**：新增 `import_ledger_partner`
    // （契约 `10` §10.5.1 第 5 条）。伙伴域的心智对象是 MD（不受 schema 影响），
    // 但审计半区是结构化行，其导入映射账本必须落本库才能与那些行同事务。
    // **2026-11-08 bump 7→8（W6-1，派活归属）**：`worker_assignments` 新增
    // `origin_session_id` 列（契约 `05` §5.1.5）。补这一列之前，「这条 Worker
    // 是被哪个会话派出去的」只存在于进程内存，**重启即丢**——表现是
    // 「重新打开 App 后 Worker 还在跑、但报告不知道该归给谁」，且无报错。
    // 必须 bump：不 bump 时 Drift 不跑 onUpgrade，设备上留着 15 列的旧表，
    // 新代码按 16 列读写 → 「表存在但列不存在」。
    // **2026-11-10 bump 8→9（派活落区）**：`worker_assignments` 新增
    // `workspace_backfill_state` 列（闭集 `mapped`/`legacy`/`unresolved`），
    // 配合 `workspace_id` 存**引擎工作区身份串**（契约 `02` §2.7.1「值空间唯一」）。
    // 补这一列之前，`workspace_id` 恒为 `'default'`（从未被写入过），
    // 表现是「每条派活既没落进区、宿主也没换目录」——Worker 产物落在
    // 宿主进程 cwd，界面上也不归属任何工作区。
    // 必须 bump：新增列在旧表里不存在，不 bump 就是「表存在但列不存在」。
    // **2026-11-10 bump 9→10（P1-b，语义层）**：新增 `partner_workspaces` 表
    // （契约 `05` §5.1.6）。伙伴要知道「哪个区负责什么」才能在派活前选对区；
    // 这是唯一必须人写的一层（`duty`/`triggers`），其余由引擎回填。
    // 必须 bump：新增表在旧库里不存在，不 bump 就是「表不存在」。
    // **2026-11-12 bump 10→11（M1-B1，远程会话缓存）**：新增 `session_history`
    // 与 `session_cursor` 两表（契约 `07` §7.3.3）。前者是会话日志的本地镜像，
    // 后者是续接游标；两表必须同库，因为「写内容 + 推进游标」要在一个事务里
    // 完成，而跨库事务不存在（`tables.dart` 的 DDL 约束段说明了这一点）。
    // 必须 bump：新增表在旧库里不存在，不 bump 就是「表不存在」。
    // **2026-11-12 bump 11→12（M3 第一段，人物表）**：新增 `person_relations`
    // （契约 `04` §4.6.1）。人物表落本库而不是心智树，因为它是结构化事实源：
    // 要按 `mention_count` 排序、按 `relation` 过滤、按名字唯一。与
    // `partner_sessions` 同库的理由同样是事务——「写人 + 记一条 mention」
    // 要一起成立，而跨库事务不存在（`tables.dart`）。
    // 必须 bump：新增表在旧库里不存在，不 bump 就是「表不存在」。
    // **2026-11-13 bump 12→13（M3 修复二轮 W7A，会话历史来源标记）**：
    // `session_history` 新增 `origin` 列（闭集 `remote`/`partner`，表级
    // `CHECK` 兜底），并加表级约束（契约 `04` §4.7.9）。为什么要这一列：
    // 这张表要同时承接远程宿主事件与伙伴对话条目，两者载荷形状相近，
    // 不标来源就只能靠猜形状——猜错会让折叠把「本地没有完整副本」的区间
    // 判成有备份，然后把用户真正说过的话摘要掉。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「列不存在」；前向
    // 迁移按契约 `04` §4.7.9 给存量行一律填 `remote`，读侧照常分派。
    // **2026-11-14 bump 13→14（M5 前置债 A·D36 派活宿主身份）**：
    // `worker_assignments` 新增两列：`host_id`（派活目标宿主）与
    // `dispatch_failure_code`（阶段 5 链路态失败码，契约 `02` §2.4.1/§2.4.2、
    // `00` §0.5 I9）。为什么要这两列：派活涉及三处宿主身份——工具入参
    // `host`、落库的 `worker_assignments.host_id`、工作区登记行
    // `partner_workspaces.host_id`——三处必须同一台宿主，否则无法判定派活
    // 到底落在了哪台机器上；而链路态失败若只进 outcome，工作线行会永远停在
    // `working`，"宿主连不上"就被冒充成"还在干活"。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「表存在但列不存在」——
    // 读侧按列取值会直接报错，迁移器也不会被触发。
    // **2026-11-14 bump 14→15（M5 前置债 A·W3b，报告回收游标）**：
    // 新增 `report_cursor` 表（契约 `02` §2.5.8），与 `worker_assignments` 的
    // `latest_report_*` 在「报告写库」这同一个事务里推进 `last_processed_seq`。
    // 为什么必须有这张表：报告走会话事件流、不落任何文件（§2.5.5），壳进程被杀
    // 后内存里「读到哪条」就没了；没有持久游标，启动期回扫取不到
    // `last_processed_seq + 1` 这个起点，Worker 在离线期间发出的报告永远回不来。
    // 必须 bump：新增表在旧库里不存在，不 bump 就是「表存在但表不存在」——
    // 迁移器不会被触发，`report_cursor` 不会被 `createAll()` 建出来，报告回收
    // 写游标直接抛 `no such table: report_cursor`；同时存量行里
    // `workspace_backfill_state='mapped'` 的历史行也不会被回填成 `legacy`
    // （§2.4.7），会被当成对上了区、继续参与连续性复用。
    // **2026-11-15 bump 15→16（M5a，D15 派活类型）**：
    // `worker_assignments` 新增 `kind` 列（`local`/`remote`，契约 `02` §2.3、
    // §2.4.1），默认 `remote`——D15 接线前只可能派出远程 Worker，存量行的事实
    // 就是 remote。为什么必须有这一列：启动期对账只该扫远程行，本地行的
    // `session_id` 在宿主上不存在，扫进去会被判「崩溃中断」并置 `error`。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「表存在但列不存在」。
    // **2026-11-15 bump 16→17（M5c-1，D52 待办性质 / D53 步骤落库 / D55 白话正文列）**：
    // 三处变更——
    // 1. `worker_asks` 新增 `kind` 列（待办性质 `approval`/`question`，带默认
    //    `'question'`、表级 CHECK 兜底；D52）。与 `worker_assignments.kind`
    //    （`local`/`remote` 工作线类型）同名不同义，别混。
    // 2. 新增 `worker_steps` 表与 `ix_worker_steps_assignment` 索引（D53，
    //    `worker_steps` 按 `(assignment_id, seq)` 存执行步骤）。
    // 3. `worker_assignments` 新增可空的 `plain_summary` 列（D55，白话正文）。
    // 必须 bump：新增列/表在旧库里不存在，不 bump 就是「表存在但列/表不存在」，
    // 迁移器也不会被触发。
    // **2026-11-16 bump 17→18（M6，例行任务）**：
    // 新增 `routines` 表（契约 `06` §6.2.4、`02` §2.9）与
    // `ix_routines_active_next` 索引（`(active, next_occurrence_utc)`）。
    // 为什么必须有这张表：例行任务要跨重启活着——「下次什么时候触发」与
    // 「已经跑过几次」不能只存在内存里，否则进程一被杀，昨天定的每周提醒就
    // 再也醒不过来。落伙伴域库是为了事务：推进下次触发时刻与记这次派活要么
    // 都成、要么都不成。
    // 必须 bump：新增表在旧库里不存在，不 bump 时 Drift 不跑 onCreate/onUpgrade，
    // 设备上表现为「表不存在」——调度器一读就抛 `no such table: routines`，
    // 而迁移器根本没被触发，连重建的机会都没有。
    // **2026-11-18 bump 18→19（批 D3，D64 承诺时刻登记）**：
    // 新增 `speak_promises` 表（契约 `02` §2.12.4、`09` §9.1.2/§9.6.2）。
    // 为什么必须有这张表：承诺时刻此前只在进程内存里，App 被系统回收或用户
    // 重登之后，「我十分钟后叫你」这类尚未兑现的话全部消失，且无任何报错——
    // 表现是「到点了它没开口，像忘了一样」。承诺唯一的价值就是过一会儿还在，
    // 而进程被回收正是最常见的过一会儿。
    // 必须 bump：新增表在旧库里不存在，不 bump 时 Drift 不跑 onCreate/onUpgrade，
    // 设备上表现为 `no such table: speak_promises`，而迁移器根本没被触发。
    // **2026-11-18 bump 19→20（批 D5，D92）**：`import_ledger_partner` 新增
    // `persona_key` 列（默认空串，旧行由 SQLite 补值）。要这一列的原因：
    // 清空某个人的记忆此前按命名空间一刀切（`WHERE source_namespace = ?`），
    // 清掉的是**所有人格**在这个命名空间下的账本行——另一个人的导入记录被
    // 一起抹掉，下次导入同一个人格的同一份包会判成「没导过」而重复写入。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「列不存在」。
    // **2026-11-18 bump 20→21（批 G4，D4 净差观察器）**：新增
    // `memory_baselines` 表（契约 `09` §9.5.1–§9.5.3、`04` §4.3.7，主键
    // `(persona_key, path)`）。为什么必须有这张表：净差是「与上一轮比」的
    // 投影，没有持久化基线就没有「上一轮」——每次启动都从零开始，净差永远
    // 为零，用户看到的「记忆变了」提醒一次都不会出现。
    // 必须 bump：新增表在旧库里不存在，不 bump 时 Drift 不跑 onCreate/onUpgrade，
    // 设备上表现为 `no such table: memory_baselines`，而迁移器根本没被触发。
    // **2026-11-19 bump 21→22（批 G16，三级选模策略第一级接线）**：
    // `worker_assignments` 新增 `model_requested` / `model_applied` 两列
    // （契约 `02` §2.4.4）。为什么必须有这两列：`create_assignment` 的 `model`
    // 此前是纯装饰——远程 Worker 侧根本没调 `session/selectModel`，返回体固定
    // 给「未接线」，而「请求了什么 / 真生效没有」一个字节都没留下。两列落库后
    // `inspect_assignment` 才能如实回答「这条活当初要的是哪个模型、最后跑的是不是它」。
    // `model_applied` 必须是三态（1 生效 / 0 未生效 / NULL 没请求或未落定）：
    // 合成两态会把「没请求」读成「请求失败」，或把静默降级藏起来。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「列不存在」。
    // **2026-11-19 bump 22→23（批 G19，D134 推理档位接线）**：
    // `worker_assignments` 新增 `effort_requested` / `effort_applied` 两列
    // （契约 `02` §2.4.4、`09` §9.6.2）。为什么必须有这两列：`create_assignment`
    // 的 `effort` 此前根本不存在——`session/selectModel` 的 `reasoningEffort`
    // 字段一个字节都没被填过，「请求了哪个档 / 宿主最后跑的是不是它」无从回答。
    // 两列与模型那两列**同形但分开记**：一次调用可能只成一半（宿主接受了模型
    // 却把档位回退成别的），合成一个布尔会让「档位没生效」被模型生效掩盖。
    // 必须 bump：新增列在旧库里不存在，不 bump 就是「列不存在」。
    // **2026-11-20 bump 23→24（批 A，V1.1-W3 控制权落库）**：
    // `worker_assignments` 新增五列（契约 `02` §2.4.8）：
    // 1. `control_mode`（text，默认 `managed`，闭集
    //    `observing`/`managed`/`human_paused`）——控制权三态的持久事实；
    // 2. `pause_reason`（text nullable，闭集
    //    `human_message`/`human_abort`/NULL）——分开人类发言与人类按停；
    // 3. `last_managed_seq`（integer nullable）——托管态已处理的最后宿主事件序号；
    // 4. `handed_off_to_session_id`（text nullable）——交接后接管方会话 id；
    // 5. `origin_source`（text，默认 `partner_created`，闭集
    //    `partner_created`/`adopted_host_session`/`handoff_inherited`）——来源渠道。
    // 另新增 `host_session_mirror` 表——宿主未纳管会话的只读镜像，供
    // `list_all_sessions` 统一视图；`dispatched_parent_id` 记录父子派发血缘。
    // 为什么控制权三态必须有：归属此前只存在宿主插件的易失设置里，进程被杀
    // 即丢，重启后伙伴会对着人类已接管的会话继续下指令；落库后才能查询、
    // 审计并正确退让。`human_abort` 永不自动归还，`human_message` 才可能
    // 在静默满足后归还，两者必须分列存储。
    // 必须 bump：新增列/表在旧库里不存在，不 bump 就是「列不存在」或
    // 「no such table」——迁移器不会被触发，读侧按新列读直接报错。
    // **2026-11-24 bump 24→25（批 W2a，v1.3 四表两扩列）**：
    // 新增四张表（契约 `09` §9.1.2 v1.3 列清单）：
    // 1. `host_session_reports`（宿主会话报告总账，主键 `call_id`）；
    // 2. `partner_told_ledger`（已说过台账，24 小时抑制复读、留 14 天）；
    // 3. `acp_compression_state`（压缩块映射与消息级标记，复合主键
    //    `(generation_id, block_id)`）；
    // 4. `generation_bridge_state`（跨代不断片桥，主键 `generation_id`）。
    // 两处扩列：`host_session_mirror` 加 `root_session_id` / `hierarchy_depth` /
    // `subagent_summary_json` / `last_stop_reason` / `last_idle_at` 五列；
    // `worker_assignments` 加 `human_turn_settled_at` 一列。
    // 为什么必须入库：这四张表全是「进程被杀之后还得知道」的事实——报告回不来、
    // 复读、压缩块与原文对不上、换代断片，缺一项就只能活一个进程周期。
    // 必须 bump：新增表/列在旧库里不存在，不 bump 就是「列不存在」或
    // 「no such table」，迁移器不会被触发，读侧按新列读直接报错。
    // **bump 25→26（批 W2-1，伙伴域按 personaKey 分键）**：
    // `acp_compression_state` 加 `persona_key` 并入主键，复合主键改为
    // `(persona_key, generation_id, block_id)`；`generation_bridge_state` 加
    // `persona_key` 并入主键，主键改为 `(persona_key, generation_id)`。
    // 为什么必须入库：这两张表记的是「某人格某一代的压缩块与跨代桥」，
    // 不带人格键就分不清是 dafeiyu 的还是 jiqimao 的，两个人格会互相覆盖。
    // 必须 bump：两列非空且无默认值，旧库里根本没有这两列，不 bump 就是
    // 「no such column: persona_key」——迁移器不会被触发，读侧按新列读直接报错。
    // 旧行由迁移填 `dafeiyu`（两表在加列前只有默认人格会写入）。
    // **bump 26→27（批 W2-3，条目 11）**：`person_relations` 新增 `revision`
    // 真列（整数、默认 1），常驻摘要缓存键改读这一列。旧库没有该列，不 bump
    // 时 Drift 不跑 onUpgrade，读侧按新列取值直接报 `no such column`；
    // 前向迁移给存量行填 1。
    // **bump 27→28（批 W5-3，僵尸表清理）**：删两张零读写方的表——
    // `engine_attempts`（包 05 引入的「尝试历史」，但尝试状态本来就写在
    // `engine_actions_v2.status` 与 `reason_code` 上，这张表全仓没有任何
    // 写入方，删前实测恒为空）与 `idempotency_entries_partner`（伙伴域
    // 幂等账本，同样零读写方）。
    // 必须 bump：不 bump 时 Drift 不跑 onUpgrade，前向迁移器不执行，
    // 设备上这两张空表永远留在库里，而 `allTables` 已经不含它们——
    // 「源码删了、设备还在」，下一次全库导出或表集比对就会对不上。
    // **bump 28→29（V1.6-W3，退役控制权三态状态机）**：删 `worker_assignments` 的
    // 5 列控制态字段（`control_mode` / `pause_reason` / `last_managed_seq` /
    // `origin_source` / `human_turn_settled_at`，保留 `handed_off_to_session_id`）
    // 与 `host_session_mirror.adopted_assignment_id`，通过 `allowedDroppedColumns`
    // 明确放行有签字的删列，保留全部存量工作线与镜像历史行。
    // **bump 29→30（P2，设备本地用量统计底表）**：新增 `token_usage_daily`
    // （`lib/data/db/usage_tables.dart::TokenUsageDailyBase`，主键
    // `(day_key, caller, model_id)`）。必须 bump：不 bump 时 Drift 不跑
    // `onUpgrade`，设备上这张表根本不会被建出来，而装饰器已经按新表写——
    // 每次模型调用都会在写用量时抛 `no such table`，用量统计静默全空。
    // 前向迁移只新增本表，不改既有表列（09 §9.1.6）。
    // **bump 30→31（2.0 Work-First 活目标板、成果凭证与验收状态）**：
    // 两张表扩列以承接双端统一 Workpad、Proof、智能验收分流与跨库弱关联：
    // 1. `worker_assignments` 新增 `workpad_json`（默认空串）、`proof_json`
    //    （默认 `'[]'`）、`review_state`（默认 `'none'`）、`muted_on_board`
    //    （默认 0）、`reopen_count`（默认 0）与可空 `linked_task_id`；
    // 2. `host_session_reports` 新增 `proof_json`（默认 `'[]'`）、`needs_review`
    //    （默认 0）、`review_state`（默认 `'none'`）、`muted_on_board`（默认 0）
    //    与可空 `linked_task_id`。
    // 必须 bump：新增列在旧库里不存在，不 bump 时 Drift 不触发 `onUpgrade`，
    // 新代码按新列集查询会直接报 `no such column`。全部新列均带默认值或可空，
    // 由 `runForwardMigration` 在单事务内无损前向回填，存量历史行保持
    // `review_state = 'none'` 不惊扰旧数据。
    // **bump 31→32（跨端多级会话树与换壳单卡归并）**：
    // `host_session_mirror` 新增可空 `handed_off_to_session_id` 列，
    // 用于持久化记录电脑端自开/托管根会话的线性换壳交接边（`R1 -> R2`），
    // 与 `dispatched_parent_id` 父子派发边严格分离；新列可空，
    // 由 `runForwardMigration` 在单事务内无损前向迁移。
    // **bump 32→33（子代理身份落到手机端镜像）**：`host_session_mirror`
    // 新增 `is_subagent` 整数列（默认 0，闭集 0/1），由观察器按协议 `origin`
    // 三态写入：`subagent` 写 1、其它非空值写 0、`origin` 缺省保持旧值不动。
    // 为什么必须 bump：子代理身份不落库时，离线重启后首批子代理只剩当次协议帧
    // 可判，抽屉归组的兜底守卫必漏；且旧库没有这一列，不 bump 时 Drift 不跑
    // `onUpgrade`，读侧按新列取值直接报 `no such column: is_subagent`。
    // 新列带 `DEFAULT 0`，前向迁移按列名交集回插时该列不进 INSERT 清单，
    // 存量行由 SQLite 补 0——0 只表示「未判定」，读侧与 `origin` 取或，不误删历史会话。
    // 34 增加工作、要求版本、命令回执与待办，旧会话及派工保持原样。
    // 35→36（会话隔离）：`acp_compression_state` 主键加入 `session_id`，
    // 同人格同代不同会话的压缩块与元信息不再互相覆盖。旧键按原会话回插，
    // 物理键带 `session-v2:` 前缀的行由存储层继续按会话解码。
    // 36→37（统一发送入口）：新增 `bound_action_deliveries`，记录唯一动作身份、
    // 内容指纹与实际落点，供追加、重做、重试和远控直投共用重放判据。
    PartnerDb.partner => 37,
    PartnerDb.obs => 1,
  };

  /// 该库是否按 personaKey 隔离。任务/记录/观察三库为 false（C2 与 §5.1.4）。
  bool get isPersonaScoped => this == PartnerDb.partner;

  /// 该库是否由本包建立表定义。
  ///
  /// 观察库的持有进程（Kotlin 或 Dart）按 §5.1.4 由观察包定案，**定案前不得
  /// 两侧各建一份表**。本包只提供路径与版本，不建表。
  bool get hasSchemaInThisPackage => this != PartnerDb.obs;
}

/// 数据层物理布局（相对 App 私有目录）。
///
/// 与契约 §5.1.2 的表逐项对应。任何新增路径都必须先改契约 §5.1.2 的物理位置表，
/// 再改这里——顺序反了就会出现「代码里有、契约里没有」的野路径。
abstract final class PartnerPaths {
  static const String dbDir = 'db';

  /// 伙伴域心智根（MD）。persona 目录在它下面。
  static const String personasDir = 'personas';

  /// 用户共享连续域根（L4 每日画像 `user/portrait/<YYYY-MM-DD>.md` 等）。
  static const String userDir = 'user';

  /// 用户共享画像相对路径子目录。
  static const String userPortraitSubdir = 'portrait';

  /// SAF 单次读入的外部文件落点，投影进 workspace 前的中转（§5.5 场景三）。
  static const String inboxDir = 'inbox';

  /// bundle 导出动作的产出落点（§5.8）。
  static const String exportsDir = 'exports';

  /// 引擎域根（rootfs）。**产品数据一律不写这里**（C1）。
  static const String runtimeDir = 'runtime';

  /// 除 [runtimeDir] 外的全部产品数据根。检查手段：D2 的路径审计只允许这几个。
  static const List<String> productRoots = <String>[
    dbDir,
    personasDir,
    userDir,
    inboxDir,
    exportsDir,
  ];

  /// 用于 D1 的库名清单。检查手段：全仓 grep 旧前缀必须零命中
  /// （判据实现见 test/data/db/schema_test.dart，逐行扫描 `lib/**/*.dart`）。
  static List<String> get allDbFileNames =>
      PartnerDb.values.map((PartnerDb db) => db.fileName).toList(growable: false);
}
