/// 统一本地生活日界与带时区偏移 ISO 8601 时间格式化（委托 `LogicalDay` 唯一入口）。
///
/// 记忆归档、日汇总、周索引与日结均按生活日切分（默认 `04:00` → 次日 `04:00`），
/// 禁止本文件自行按午夜截断日期。
library;

import '../../business/logical_day.dart';

/// 本地生活日界工具（转发至 [LogicalDay]，零独立日期逻辑）。
abstract final class LocalDay {
  /// [at] 所属本地生活日的 `[dayStart, dayEnd)`（左闭右开）。
  static ({DateTime dayStart, DateTime dayEnd}) boundary(
    DateTime at, {
    int? dayStartHour,
  }) => LogicalDay.boundaryAt(at, dayStartHour: dayStartHour);

  /// 给定生活日命名日期 [logicalDate] 对应的 `[dayStart, dayEnd)`（左闭右开）。
  static ({DateTime dayStart, DateTime dayEnd}) forLogicalDate(
    DateTime logicalDate, {
    int? dayStartHour,
  }) => LogicalDay.boundaryForLogicalDate(
    logicalDate,
    dayStartHour: dayStartHour,
  );

  /// [at] 所属 ISO 周（周一 → 下周一，左闭右开；按入参的本地日期归周，不二次回退）。
  static ({DateTime weekStart, DateTime weekEnd}) weekOf(DateTime at) {
    final DateTime date = LogicalDay.calendarDateOf(at);
    final DateTime monday = LogicalDay.weekStartOf(date);
    final DateTime nextMonday = DateTime(
      monday.year,
      monday.month,
      monday.day + 7,
    );
    return (weekStart: monday, weekEnd: nextMonday);
  }

  /// 是否落在同一本地生活日。
  static bool isSameDay(DateTime a, DateTime b, {int? dayStartHour}) =>
      boundary(a, dayStartHour: dayStartHour).dayStart ==
      boundary(b, dayStartHour: dayStartHour).dayStart;
}

/// 带时区偏移的 ISO 8601 格式化与解析（契约 `04` §4.2.4）。
///
/// Dart 自带的 `DateTime.toIso8601String()` 对本地时间**不写偏移量**
/// （只输出 `2026-11-04T00:00:00.000`），重读时跨时区会漂移。本类显式拼上
/// `+HH:MM` / `-HH:MM`，让文本自身完整表达瞬时与本地墙钟。
abstract final class IsoTime {
  /// 格式化为 UTC ISO-8601 字符串。
  static String utc(DateTime at) => at.toUtc().toIso8601String();

  /// 格式化为本地时间 + 显式时区偏移（如 `2026-11-04T04:00:00+08:00`）。
  static String local(DateTime at) {
    final DateTime d = at.toLocal();
    final Duration offset = d.timeZoneOffset;
    final String sign = offset.isNegative ? '-' : '+';
    final int totalMinutes = offset.inMinutes.abs();
    final int offH = totalMinutes ~/ 60;
    final int offM = totalMinutes % 60;
    return '${_pad(d.year, 4)}-${_pad(d.month, 2)}-${_pad(d.day, 2)}'
        'T${_pad(d.hour, 2)}:${_pad(d.minute, 2)}:${_pad(d.second, 2)}'
        '$sign${_pad(offH, 2)}:${_pad(offM, 2)}';
  }

  /// 宽容解析 ISO 8601；非法串返回 null。
  static DateTime? tryParse(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return DateTime.tryParse(trimmed);
  }

  static String _pad(int value, int width) => value.toString().padLeft(width, '0');
}
