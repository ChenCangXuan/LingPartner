/// 任务域表定义（契约 `12` §12.2.1；验收 T1、T6）。
///
/// ## 列类型逐字对齐 SymNex（§12.2.1「列类型」段）
///
/// 这一条不是实现层自由选择：§12.1 裁定「源码级迁移任务域整套界面」，
/// 而迁入的日历与任务表 widgets **直接消费** `Task` 的字段类型。
/// 首版用 `TextColumn` 存日期，迁移后 100+ 处 `argument_type_not_assignable`——
/// 那正是 §12.1 禁止的「重写」。
///
/// | 类型 | 列 |
/// |---|---|
/// | DATETIME | `createdAt`/`updatedAt`/`deletedAt`/`completedAt`/`plannedStart`/`plannedEnd` |
/// | TEXT | `id`/`title`/`content`/`source`/`status`/`priority`/`checklist`/`recurrence`/`lastFocusSessionId` |
/// | INTEGER | `version`/`sortOrder`/`focusSeconds`/`focusSessions`/`listId`/`listGroupId`/`parentTaskId` |
/// | REAL | `siblingOrder`（中值插入） |
///
/// ## 两处值集差异别混
///
/// - `status` 是**二值闭集**（`pending`/`completed`，2026-11-05 修订：无 dropped）；
/// - `priority` 是**文本三档**（`low`/`medium`/`high`），**不是 0–3 整数**。
///
/// ## 日期时间列是 Drift 的默认 UTC 毫秒（**时区归一在仓储层做**）
///
/// Drift 的 `dateTime()` **把 `DateTime` 存成 UTC unix 时间戳（秒精度）**，
/// 读回来是 **UTC 的 `DateTime`**。后果：
///
/// **时区错位**：库里写的是本地 21:00，读回来 `.hour` 是 13:00（UTC）。
/// 实测现象：任务板把「21:00–23:00」显示成「16:00–00:00」。
/// 这个错**不报异常**，只让所有时间显示偏移——是最难自查的一类。
///
/// **处置**：表定义保持 Drift 默认（存 UTC 毫秒，跨时区设备天然正确），
/// **时区归一只在 `TaskRepository` 一处做**（读出后 `.toLocal()`）。
/// 这样「一个地方负责时区」而不是「每个消费点自己记得转」——
/// 后者漏一处就是一处偏移。
library;

import 'package:drift/drift.dart';

/// 任务清单（三层组织的最外层，`task_lists`）。
@DataClassName('TaskListRow')
class TaskLists extends Table {

  /// 整数主键（任务通过 `listId` 引用它）。
  IntColumn get id => integer().autoIncrement()();

  TextColumn get name => text()();

  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  /// 颜色（用户可选的清单色）。
  TextColumn get color => text().nullable()();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 清单内分组（`task_list_groups`）。
///
/// **只对根任务生效**（§12.2.1）：子任务写入时 `listGroupId` 应被清空。
@DataClassName('TaskListGroupRow')
class TaskListGroups extends Table {

  IntColumn get id => integer().autoIncrement()();

  /// 挂在哪张清单下。
  IntColumn get listId => integer()();

  TextColumn get name => text()();

  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  TextColumn get color => text().nullable()();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};
}

/// 任务（§12.2.1 的完整列集 + 列类型）。
@DataClassName('TaskRow')
class Tasks extends Table {

  IntColumn get id => integer().autoIncrement()();

  TextColumn get title => text()();
  TextColumn get content => text().withDefault(const Constant(''))();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  /// 软删除时间。**不物理删**：审计链要能回答「这条去哪了」。
  DateTimeColumn get deletedAt => dateTime().nullable()();

  /// 来源（`user` / `ai` / `import`）。
  TextColumn get source => text().withDefault(const Constant('user'))();

  IntColumn get version => integer().withDefault(const Constant(1))();

  // ---- 状态（**二值闭集**，2026-11-05 修订）----
  //
  // `pending`（待办）/ `completed`（已完成），仅此二者。
  // 「放弃」不是状态：它等价于「这件任务不该存在」，走 `deletedAt` 软删。
  // 曾经的 `droppedAt` 列已整列删除——不留「永远为 NULL 的列」，
  // 那会让后来的人以为这个状态还存在、只是暂时没人用。
  TextColumn get status => text().withDefault(const Constant('pending'))();
  DateTimeColumn get completedAt => dateTime().nullable()();

  /// 优先级：**文本三档**（`low`/`medium`/`high`）。
  ///
  /// **不是 0–3 整数**——迁入的优先级选择器消费文本值。
  TextColumn get priority => text().withDefault(const Constant('medium'))();

  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  // ---- 时间（持续时间由两者推导，不单列）----
  /// 计划开始。**仅日期形态表示全天任务**（§12.2.2）。
  DateTimeColumn get plannedStart => dateTime().nullable()();

  /// 计划结束。跨日区间用它表达结束日。
  DateTimeColumn get plannedEnd => dateTime().nullable()();

  // ---- 组织 ----
  /// 归属清单（`task_lists.id`）。**整数引用**。
  IntColumn get listId => integer().nullable()();

  /// 归属分组（`task_list_groups.id`）。**只对根任务生效**。
  IntColumn get listGroupId => integer().nullable()();

  /// 父任务（多级嵌套、防环）。**整数引用**。
  IntColumn get parentTaskId => integer().nullable()();

  /// 同父兄弟顺序。
  ///
  /// **REAL**：支持中值插入（在两兄弟之间插一条不用重排全部），
  /// 写入后归一化为整数序列（§12.2.1 列类型表）。
  RealColumn get siblingOrder => real().withDefault(const Constant(0))();

  /// 步骤清单（JSON 数组字符串：`[{"n":"内容","d":0|1}]`，§12.2.5）。
  ///
  /// **NULL = 无清单**；不建表、不进搜索索引。
  TextColumn get checklist => text().nullable()();

  // ---- 循环 ----
  /// `recurrence` JSON 字符串（§12.2.3）。
  ///
  /// **循环任务的 `plannedStart` 可以非空**（2026-11-03 裁定）：
  /// 「保持 null」只约束**模型提案**（提示词要求模型留空、由软件算锚点），
  /// 不约束持久化形态——完成续环生成的新实例**必须**带软件算出的锚点
  /// （§12.4.1 第 4 条）。按字面当持久化禁令会让循环任务恒判
  /// `TaskTimeKind.none` → 不可提醒 → 不进日历 → 不进清单 → 续环不可表达。
  TextColumn get recurrence => text().nullable()();

  // ---- 专注累计（运行态只归伙伴域，§12.5）----
  IntColumn get focusSeconds => integer().withDefault(const Constant(0))();
  IntColumn get focusSessions => integer().withDefault(const Constant(0))();
  TextColumn get lastFocusSessionId => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // **二值闭集**（§12.2.1，2026-11-05 修订）。
    "CHECK (status IN ('pending','completed'))",
    // **priority 是文本三档**，不是 0–3 整数。
    "CHECK (priority IN ('low','medium','high'))",
    // 终态必须带时间戳，非终态必须不带。
    "CHECK (status <> 'completed' OR completed_at IS NOT NULL)",
    'CHECK (focus_seconds >= 0)',
    'CHECK (focus_sessions >= 0)',
    // **循环任务可以带 plannedStart**（2026-11-03 裁定，见 recurrence 列注释）。
    // 首版这里是 `CHECK (recurrence IS NULL OR planned_start IS NULL)`，
    // 它让续环生成的新实例**根本写不进库**——契约 §12.4.1 第 4 条因此不可实现。
    // 提案层的禁令（模型不得给循环任务填 planned_start）归 `task_field_spec`
    // 的提案校验，不在 schema 层重复表达：schema 管持久化形态，不管谁写的。
  ];
}

/// 提醒覆盖（§12.2.1 覆盖表；T6）。
///
/// **主键就是 {taskId}**：每任务至多一行覆盖，**缺行 = 走全局默认**。
/// 任务表上**不留任何提醒列**——关闭 = `mode=off`，避免双开关。
@DataClassName('TaskReminderOverrideRow')
class TaskReminderOverrides extends Table {

  /// 主键（整数 task id）。
  IntColumn get taskId => integer()();

  /// `default` / `lead` / `fixed` / `off`（四值闭集）。
  TextColumn get mode => text().withDefault(const Constant('default'))();

  /// `lead` 模式的提前量（分钟）。
  IntColumn get leadMinutes => integer().nullable()();

  /// `fixed` 模式的时刻（`HH:mm`）。
  TextColumn get fixedTime => text().nullable()();

  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{taskId};

  @override
  List<String> get customConstraints => <String>[
    "CHECK (mode IN ('default','lead','fixed','off'))",
    // lead 必须带合法提前量；fixed 必须带合法时刻；
    // default/off 不得带这两个字段（多余字段是配置漂移信号）。
    "CHECK (mode <> 'lead' OR (lead_minutes IS NOT NULL AND lead_minutes >= 0))",
    "CHECK (mode <> 'fixed' OR fixed_time IS NOT NULL)",
    "CHECK (mode IN ('lead','fixed') OR (lead_minutes IS NULL AND fixed_time IS NULL))",
  ];
}
