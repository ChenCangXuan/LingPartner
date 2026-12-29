import '../../../data/database/task_database.dart';

/// 旧时间三列 → 新两列的**只读投影**（迁移期兼容层）。
///
/// 背景：旧 `tasks` 用 `dueDate`（日期）+ `startTime`/`endTime`（HH:mm 串）
/// 三列表达一个时间事实；新 schema（契约 §2.2）只留 `plannedStart` /
/// `plannedEnd` 两个可空 datetime，「含时刻则时间点、仅日期则全天」。
///
/// 本文件把旧读法投影回新列，使约 600 处只读消费点无需机械改写：
/// - [dueDate] = `plannedStart` 本身（旧读法把它当日用，取 y/m/d 即可）
/// - [startTime] / [endTime] = `plannedStart`/`plannedEnd` 的 HH:mm，
///   时刻为 00:00 时返回 null（等价于「全天」，见契约 §9 的 R5 修订）
/// - [effectiveTimeMode] 语义保持：null=无日期，allday=仅日期，point=仅开始时刻，range=有结束时刻
///
/// **写侧禁止使用本投影**：新写入必须显式构造 `plannedStart`/`plannedEnd`，
/// 否则会丢掉「日期与时刻分离」的旧假设。N 阶段随兼容分支一并退役。
extension TaskTimeCompat on Task {
  DateTime? get dueDate => plannedStart;

  String? get startTime => _hhmm(plannedStart);

  String? get endTime => _hhmm(plannedEnd);

  /// 时间形态：null=无日期，`allday`=仅日期，`point`=仅开始时刻，`range`=有结束时刻。
  String? get effectiveTimeMode {
    if (plannedStart == null) return null;
    if (_hhmm(plannedStart) == null) return 'allday';
    if (_hhmm(plannedEnd) == null) return 'point';
    return 'range';
  }

  static String? _hhmm(DateTime? value) {
    if (value == null) return null;
    if (value.hour == 0 && value.minute == 0) return null;
    return '${value.hour.toString().padLeft(2, '0')}:'
        '${value.minute.toString().padLeft(2, '0')}';
  }
}
