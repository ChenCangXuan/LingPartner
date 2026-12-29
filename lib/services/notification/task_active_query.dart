/// 活跃通知判据（适配层）。
///
/// ## 语义按本工程的任务时间事实重写
///
/// 旧工程判据建立在 `dueDate` / `startTime` / `endTime` / `effectiveTimeMode`
/// 四组列上；本工程任务的时间事实只有两列（契约 `12` §12.2.1）：
/// `plannedStart`（计划开始）与 `plannedEnd`（计划结束）。
/// 时间形态由 `lib/business/task_time.dart` 的 `TaskTimeKind` 判定：
/// 计划开始是午夜整点 → 全天；否则 → 有具体时刻。
///
/// 于是旧判据收敛为两条：
///
/// - 「可展示」= 非终态 + 未软删 + **有计划开始**；
/// - 「此刻活跃」= 计划开始时刻已到（`now >= plannedStart`）。
///   全天任务的计划开始是当日 00:00，于是「当天及以后都活跃」，
///   与旧工程的全天判据（`dueDay >= today`）同义。
///
/// ## 为什么不写死任务行类型
///
/// 任务行类型由数据层决定（旧工程叫 `Task`，本工程 drift 生成的是 `TaskRow`），
/// UI 层以不同别名传入同一个对象。本适配层**不反向依赖数据层的命名**，
/// 故按鸭子类型读字段：读不到就判「不可展示」并记日志，不静默返回假值。
library;

import '../../core/logging/app_logger.dart';

/// 活跃通知判据。
class TaskActiveQuery {
  TaskActiveQuery._();

  /// 是否应当为该任务展示常驻通知。
  ///
  /// 映射：本工程的任务时间事实（`plannedStart` / `plannedEnd`，契约 `12` §12.2.1）
  /// 取代旧工程的 `dueDate` / `startTime` / `effectiveTimeMode`；
  /// 终态口径补上本工程新增的 `dropped`（放弃终态，与 `completed` 分开）。
  static bool shouldShowActiveNotification(Object? task) {
    final String? status = _readField<String?>(
      task,
      (dynamic t) => t.status as String?,
    );
    if (status == 'completed' || status == 'dropped') return false;
    if (_readField<DateTime?>(task, (dynamic t) => t.deletedAt as DateTime?) !=
        null) {
      return false;
    }
    return _readField<DateTime?>(
          task,
          (dynamic t) => t.plannedStart as DateTime?,
        ) !=
        null;
  }

  /// 该任务的常驻通知此刻是否应当处于活跃状态。
  ///
  /// 映射：同 [shouldShowActiveNotification]——「计划开始时刻已到」即活跃。
  static bool isNotificationActiveNow(Object? task, DateTime now) {
    if (!shouldShowActiveNotification(task)) return false;
    final DateTime? start = _readField<DateTime?>(
      task,
      (dynamic t) => t.plannedStart as DateTime?,
    );
    if (start == null) return false;
    return !now.isBefore(start);
  }

  /// 读一个字段。
  ///
  /// 读不到（字段不存在、类型不符、对象不支持该 getter）时**记日志并返回 null**，
  /// 由调用方按「不可展示」处理——不抛异常，也不假装读到了值。
  static T? _readField<T>(Object? task, T? Function(dynamic t) read) {
    if (task == null) return null;
    try {
      return read(task as dynamic);
    } catch (e) {
      AppLogger.instance.e(
        '活跃通知判据读取任务字段失败',
        tag: LogTag.ui,
        error: e,
      );
      return null;
    }
  }
}
