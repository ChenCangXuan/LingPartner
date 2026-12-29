import 'package:intl/intl.dart';

class AppDateUtils {
  AppDateUtils._();

  static bool isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  static DateTime startOfDay(DateTime date) {
    return DateTime(date.year, date.month, date.day);
  }

  static DateTime endOfDay(DateTime date) {
    return DateTime(date.year, date.month, date.day, 23, 59, 59);
  }

  static String formatDate(DateTime date, {String pattern = 'yyyy-MM-dd'}) {
    return DateFormat(pattern).format(date);
  }

  static String get weekDayStr {
    const days = ['一', '二', '三', '四', '五', '六', '日'];
    return days[DateTime.now().weekday - 1];
  }

  static String get sysDateStr {
    final d = DateTime.now();
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }
}

extension DateTimeFormatting on DateTime {
  String toShortDate() => DateFormat('yyyy-MM-dd').format(this);

  String toShortDateTime() =>
      '${DateFormat('yyyy-MM-dd').format(this)} ${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  String toMonthDay() => '$month/$day';

  /// 界面日期时间的**唯一写法**：`MM-dd HH:mm`（契约 08 §8.12a.5）。
  ///
  /// 界面上凡是「某件事发生在什么时候」的读数一律走这里，不在调用点自己拼
  /// 另一套格式：既有 `yyyy-MM-dd HH:mm`（带年份、偏长）、`M/d HH:mm`
  /// （月日不补零、并排时对不齐）、带微秒的时间戳（看不出时区）三套写法并存，
  /// 用户无法判断「12-04」与「12/4」是不是同一天。
  ///
  /// 不带年份是刻意的：本应用内的记录都在近期，年份不提供额外信息，
  /// 却会把一行读数撑长到挤掉标题。星期不拼进来，星期只出现在日历域的日期条上。
  String toUiDateTime() =>
      '${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')} '
      '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';

  String toDisplayDate() => toDisplayDateWithBase(DateTime.now());

  String toDisplayDateWithBase(DateTime baseDate) {
    final today = DateTime(baseDate.year, baseDate.month, baseDate.day);
    final target = DateTime(year, month, day);
    if (target == today) return '今天';
    if (target == today.subtract(const Duration(days: 1))) return '昨天';
    return '${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
  }

  String toDisplayDateTime() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final target = DateTime(year, month, day);
    if (target == today) {
      return '${hour.toString().padLeft(2, '0')}:${minute.toString().padLeft(2, '0')}';
    }
    if (target == today.subtract(const Duration(days: 1))) return '昨天';
    return '${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
  }

  String toRelativeDate() => toRelativeDateWithBase(DateTime.now());

  String toRelativeDateWithBase(DateTime baseDate) {
    final diff = baseDate.difference(this);
    if (diff.inDays == 0) return '今天';
    if (diff.inDays == 1) return '昨天';
    if (diff.inDays < 7) return '${diff.inDays}天前';
    if (diff.inDays < 30) return '${(diff.inDays / 7).floor()}周前';
    return toShortDate();
  }
}

/// ISO 8601 字符串的界面日期入口（契约 08 §8.12a.5）。
///
/// 数据层存的是 `toIso8601String()` 的原始串（含微秒、`Z`、`T` 分隔符），
/// 那种串直接上界面既看不出时区也挤占行宽。界面一律经这里转成
/// `MM-dd HH:mm`；解析失败**原样返回**，不抛异常也不猜格式——
/// 数据层的脏值不该让界面崩在这一行读数上。
extension IsoDateTimeFormatting on String {
  String toUiDateTime() {
    final DateTime? parsed = DateTime.tryParse(this);
    return parsed == null ? this : parsed.toUiDateTime();
  }
}
