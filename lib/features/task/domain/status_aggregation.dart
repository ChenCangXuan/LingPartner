/// 任务进度二态判定（契约 `12` §12.2.1，2026-11-05 修订）。
///
/// ## 为什么从三态变二态
///
/// 原文是 `pending` / `completed` / `dropped` 三态，依据是「源码级迁移，
/// 旧工程是三态」。**用户裁定否掉第三种**：
///
/// > 「drop 我们不要 drop 这种状态。任务只有完成和待办两种状态。」
///
/// 「放弃」在语义上不是第三种进度，而是「这件任务不该存在」——
/// 那是删除（软删 `deletedAt`），不是状态。把它做成状态会让统计口径
/// 被污染（完成率的分母含「已放弃」时永远算不准），并逼界面表达三种视觉态。
///
/// ## 这个文件补的是什么
///
/// 日历的任务卡片、任务条、任务芯片三处都要回答同一个问题：
/// 「这条任务在视觉上算待办、还是已完成」。三处各写一遍
/// `if (status == 'completed')` 会让判断散开，而散开的后果是某一处漏改
/// 时那条任务会显示成错误的视觉态。
///
/// SymNex 的 `status_aggregation.dart` 只有 15 行，但它 import 了
/// `data/database/task_database.dart`（整个数据库层）。本工程按
/// 「业务层不 import 数据层的生成类」的纪律，改成接受 `status` 字符串
/// 而不是 `Task` 行对象——**判据完全等价**，依赖面从一张表降到零。
///
/// ## 为什么 blocked / waiting 不在闭集里
///
/// D8 状态降维：`blocked` / `waiting` 不再是状态，而是属性徽章（badge）。
/// 把它们做成状态会让「等待中」的任务在日历上显示成第三种颜色，
/// 而用户真正想知道的是「这条还没做完」。
library;

/// 任务进度二态（**闭集**）。
enum TaskProgressStatus {
  pending('pending'),
  completed('completed');

  const TaskProgressStatus(this.wire);

  /// 稳定 wire 值（进日志与测试，**不得改名**）。
  final String wire;

  /// 从库里的 `status` 字符串判定。
  ///
  /// **闭集外的值一律当 `pending`**，而不是抛错：给一个未预期的状态抛错
  /// 会让整屏日历白屏，而正确的降级是「当作待办显示」。
  ///
  /// 历史数据里可能残留 `dropped`（本工程 schema 已禁止写入，但旧库文件
  /// 里仍有行）。它落到 `pending` 分支——用户能看到并重新处理，
  /// 比显示成第三种未知视觉态要好。
  static TaskProgressStatus fromStatus(String? status) {
    if (status == 'completed') return TaskProgressStatus.completed;
    return TaskProgressStatus.pending;
  }
}

/// 进度判定的**唯一入口**（多个消费方共用一个）。
///
/// 名字保留 `StatusAggregation` 是为了让迁入的 widget 一行不改
/// （它们写的是 `StatusAggregation.progressStatusOf(...)`）。
abstract final class StatusAggregation {
  /// 进度二态判定。
  ///
  /// 参数从 `Task` 行对象改成 `status` 字符串：判据只用这一个字段，
  /// 传整行会让业务层不得不 import 生成的行类。
  static TaskProgressStatus progressStatusOf(String? status) =>
      TaskProgressStatus.fromStatus(status);

  /// 是否算「已完成」。
  ///
  /// 已完成不出现在待办计数里，也不该显示成红色逾期。
  /// **没有「已放弃算不算完成」这个问题了**——那个状态不存在。
  static bool isDone(String? status) =>
      progressStatusOf(status) != TaskProgressStatus.pending;
}
