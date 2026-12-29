/// 旧工程 `task_database.dart` 名字的兼容层（2026-11-10）。
///
/// ## 为什么不是拷贝旧文件
///
/// 旧工程的 `TaskDatabase`（`SymNex/lib/data/database/task_database.dart`，109 行）
/// 是**自建 drift 数据库**：`@DriftDatabase` 注解、`schemaVersion = 1`、
/// 自己的 `openTaskConnection()`、自己 `part 'task_database.g.dart'`。
///
/// 本工程的 `TaskDatabase` 在 `lib/data/db/databases.dart`：同一个类名、同样持有
/// tasks / task_lists / task_list_groups，但
/// - 表定义在 `lib/data/db/task_tables_v2.dart`（数据类名 `TaskRow`，不是 `Task`）；
/// - `schemaVersion` 取 `PartnerDb.task.schemaVersion`（契约 `05` §5.1.2 统一版本）；
/// - 连接由 `PartnerDataLayer` 建立，**不允许**第二个 `openTaskConnection`。
///
/// 拷贝旧文件 = 同一个进程里两个 SQLite 连接指向两个文件，且旧文件还会因
/// `part 'task_database.g.dart'` 缺失而编译失败。所以这里只做**类型转发**。
///
/// ## 边界
///
/// 只服务 `lib/features/task/**`。新代码直接 import `lib/data/db/databases.dart`。
library;

// `export show` 只把名字导出给使用方，**不把名字带进本文件**的
// 命名空间；下面的 typedef 需要在本文件里认得出 TaskRow，所以再 import 一次。
import '../db/databases.dart';

/// 旧名 `TaskDatabase` → 本工程的 `TaskDatabase`。
///
/// `export show` 而不是 `typedef`：拷入文件里既有 `TaskDatabase` 作类型标注，
/// 也有 `.tasks` / `.taskLists` 这类成员访问，`typedef` 两者都能满足，
/// 但 `export` 还能让 `dart:drift` 的伴生类型（`TasksCompanion` 等）一起可见，
/// 与旧文件 `import` 后的可用面一致。
///
/// 注意本工程的表类名：`Tasks` / `TaskLists` / `TaskListGroups` /
/// `TaskReminderOverrides`（旧工程的 `TaskReminders` 与 `TaskAlarms` 在本工程
/// 合并成了 `TaskReminderOverrides`，见 `task_tables_v2.dart` 的表注释）。
/// 批 W5-3 删掉了 `TaskMutationRequests`——任务域的幂等账本是
/// `IdempotencyEntriesTask`，那张表在 `tables.dart` 里且有真实读写方。
export '../db/databases.dart'
    show
        TaskDatabase,
        TaskRow,
        TaskListRow,
        TaskListGroupRow,
        TaskReminderOverrideRow,
        /// task_sheet 等从本路径取 `TasksCompanion` 做补丁构造（20 处）。
        /// 缺这一行会报 `Undefined class 'TasksCompanion'`，而报错位置在
        /// 调用方，看起来像「调用方写错了」，实际是这里没导出。
        TasksCompanion,
        TaskListsCompanion,
        TaskListGroupsCompanion;

/// 旧工程的数据类名 → 本工程的数据类名。
///
/// ## 为什么需要这三个别名
///
/// 旧工程用 `@DataClassName` 缺省名（`Task` / `TaskList` / `TaskListGroup`），
/// 本工程 `task_tables_v2.dart` 显式指定了 `TaskRow` / `TaskListRow` /
/// `TaskListGroupRow`（加 `Row` 后缀，与 `lib/data/db/` 里其它表一致）。
///
/// 拷入的 task 层有 97 处 `Task`、5 处 `TaskListGroup`、1 处 `TaskList`
/// ——它们是**类型标注**与**集合元素类型**，不是构造函数调用
/// （构造走 `TasksCompanion`，那个名字两边一致）。
///
/// 所以 `typedef` 就够：`Task` 与 `TaskRow` 是同一个类型，
/// `List<Task>` 与 `List<TaskRow>` 等价，读写成员全部直接可用。
///
/// ## 为什么不去全局改名
///
/// 97 处分散在 20 个文件里，改名是机械但高风险的（`Task` 也是英文常用词，
/// 正则容易误伤注释与 `TaskRow` 自身）。typedef 一次解决，且**将来真要统一改名时**
/// 这层别名可以整体删除，删的时候 `dart analyze` 会指出所有残留引用。
typedef Task = TaskRow;

/// 见 [Task]。
typedef TaskList = TaskListRow;

/// 见 [Task]。
typedef TaskListGroup = TaskListGroupRow;
