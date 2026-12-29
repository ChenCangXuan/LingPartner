/// 记忆层通用时间区间（左闭右开 `[start, end)`，契约 `04` §4.1.3）。
///
/// `EpisodeStore.rollupDaily` 与 `PortraitStore.list` 共用这一轻量值类型；
/// 按生活日界切分时统一委托 [LogicalDay]，禁止自行按午夜截断日期。
library;

import '../../business/logical_day.dart';

/// 半开时间区间 `[start, end)`。
class DateRange {
  DateRange(this.start, this.end) {
    if (end.isBefore(start)) {
      throw ArgumentError('DateRange.end 不得早于 start（$start → $end）');
    }
  }

  /// [at] 所属完整本地生活日 `[dayStart, dayEnd)`（默认 04:00 至次日 04:00）。
  factory DateRange.day(DateTime at, {int? dayStartHour}) {
    final ({DateTime dayStart, DateTime dayEnd}) b = LogicalDay.boundaryAt(
      at,
      dayStartHour: dayStartHour,
    );
    return DateRange(b.dayStart, b.dayEnd);
  }

  /// 给定生活日命名日期 [logicalDate] 对应的完整本地生活日区间。
  factory DateRange.forLogicalDate(DateTime logicalDate, {int? dayStartHour}) {
    final ({DateTime dayStart, DateTime dayEnd}) b =
        LogicalDay.boundaryForLogicalDate(
          logicalDate,
          dayStartHour: dayStartHour,
        );
    return DateRange(b.dayStart, b.dayEnd);
  }

  final DateTime start;
  final DateTime end;

  /// 左闭右开包含判定：`start <= at < end`。
  bool contains(DateTime at) => !at.isBefore(start) && at.isBefore(end);

  Duration get duration => end.difference(start);

  @override
  bool operator ==(Object other) =>
      other is DateRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() =>
      'DateRange(${start.toIso8601String()} → ${end.toIso8601String()})';
}
