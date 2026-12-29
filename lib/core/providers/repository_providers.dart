/// 数据层与仓储的 riverpod provider（2026-11-10 迁入）。
///
/// ## 为什么这里只有一小部分 provider
///
/// 旧工程的 `core/providers/repository_providers.dart`（162 行）注册了十几个仓储：
/// tasks / task_lists / ai_model_pool / filter_config / saved_filter_states /
/// attachments / raw_input_history / term_mapping，还拖进
/// `classification_boundary_checker`、`md_export_service`、`settings_import_service`、
/// `text_mapping_service` 等一整套服务。
///
/// 那些**本工程一个都没有**，也**不在本轮范围**（task UI 层移植）。
/// 逐个再造一遍 = 把旧工程的数据层整体搬进来，那与契约 `11` §11.3.2
/// 「旧 `lib/data/**` 一行不得进入本工程」直接冲突。
///
/// 所以这里只提供**拷入的 task UI 层真实读取**的那几个：
/// - `tasksRepositoryProvider`（40 处，最高频）
/// - `taskListsRepositoryProvider`（11 处）
/// - `taskDatabaseProvider`（11 处）
///
/// 其余 provider（`calendarFocusDateProvider` / `taskUndoProvider` /
/// `selectionModeProvider` 等）定义在拷入的 UI 文件自己内部，不在这里。
///
/// ## 装配方式：必须由外部 override
///
/// 这三个 provider 都 `throw UnimplementedError`，由 `lib/app/home_shell.dart`
/// 在构造 `ProviderScope` 的 `overrides` 里注入真实实例。
/// **为什么不在 provider 里自己 new**：`TaskRepository` 需要一个 `WriteChain`
/// 与 `EngineActionLedger`，那些是进程级单例，在 provider 里 new 会造出第二份账本
/// （契约 `06` §6.1.1 的「落库唯一路径」要求全进程一套）。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/db/databases.dart';
import '../../data/repositories/tasks_repository_adapter.dart';

/// 任务域数据库。
///
/// 由 `home_shell.dart` 用 `partnerDataLayer.taskDatabase` override。
final taskDatabaseProvider = Provider<TaskDatabase>((Ref ref) {
  throw UnimplementedError(
    'taskDatabaseProvider 必须由 ProviderScope.overrides 注入'
    '（见 lib/app/home_shell.dart 的 partnerDataLayer）',
  );
});

/// 任务仓储（**适配层视图**）。
///
/// 拷入的 task UI 调的是旧方法名（`getById` / `updateWithVersion` /
/// `toggleComplete` / `setTaskList` / `activeTasks` / `watchBucketed` …，
/// 合计 88 处），这些方法只存在于 `TasksRepository` 适配层上。
///
/// 适配层内部持有本工程的 `TaskRepository`（含写链 / 读守卫 / 版本冲突），
/// 所以**写路径仍然是本工程那一条**，只是方法名不同。
///
/// 由 `home_shell.dart` 用 `TasksRepository(本工程TaskRepository实例)` override。
final tasksRepositoryProvider = Provider<TasksRepository>((Ref ref) {
  throw UnimplementedError(
    'tasksRepositoryProvider 必须由 ProviderScope.overrides 注入'
    '（见 lib/app/home_shell.dart，传 TasksRepository(该层的 TaskRepository)）',
  );
});

/// 任务清单仓储：本工程的清单操作都在 `TaskRepository` 上
/// （`queryLists` / `createList` / `renameList` / `deleteList` / `reorderLists`）。
///
/// 旧工程把它拆成了独立的 `TaskListsRepository`；本工程不拆，所以这里
/// 直接复用**同一个适配层实例**。**不是为了「兼容」而造一个新类**：
/// 清单与任务在同一个库、同一个写链里，拆开会让「删清单要不要级联删任务」
/// 这种事务边界变成跨仓储操作。
///
/// 类型是 `TasksRepository`（与 `tasksRepositoryProvider` 同型）：
/// 拷入 UI 对清单也调旧方法名（`createGroup` / `reorderLists` / `watchAllGroups`）。
final taskListsRepositoryProvider = Provider<TasksRepository>((Ref ref) {
  return ref.watch(tasksRepositoryProvider);
});

/// 记录域数据库（资料库选择器需要）。
///
/// 由 `home_shell.dart` 用 `partnerDataLayer.recordsDatabase` override。
/// 只读用途：`showFileLibraryPicker` 从它列文件。
final recordsDatabaseProvider = Provider<RecordsDatabase>((Ref ref) {
  throw UnimplementedError(
    'recordsDatabaseProvider 必须由 ProviderScope.overrides 注入'
    '（见 lib/app/home_shell.dart，传 partnerDataLayer.recordsDatabase）',
  );
});
