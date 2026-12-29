import 'package:lunar/lunar.dart' show Lunar, LunarYear, Solar;

/// 只注记节日名称，不推断放假、调休或是否工作日；不生成任务。
abstract final class HolidayUtils {
  static const Map<String, String> _fixedHolidays = {
    '01-01': '元旦',
    '02-14': '情人节',
    '03-08': '妇女节',
    '03-12': '植树节',
    '04-01': '愚人节',
    '05-01': '劳动节',
    '05-04': '青年节',
    '06-01': '儿童节',
    '07-01': '建党节',
    '08-01': '建军节',
    '09-10': '教师节',
    '10-01': '国庆节',
    '12-24': '平安夜',
    '12-25': '圣诞节',
  };

  static const _traditional = {
    (1, 1): '春节',
    (1, 15): '元宵节',
    (2, 2): '龙抬头',
    (5, 5): '端午节',
    (7, 7): '七夕',
    (8, 15): '中秋节',
    (9, 9): '重阳节',
    (12, 8): '腊八节',
  };

  // 月历最多会同时渲染上月、当月和下月。整年只换算一次，避免逐格推算。
  static final _years = <int, Map<int, String>>{};

  static List<String> names(DateTime date) {
    final y = date.year;
    if (_years.length >= 3 && !_years.containsKey(y)) {
      _years.remove(_years.keys.first);
    }
    final lunar = _years.putIfAbsent(y, () => _year(y));
    final key =
        '${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
    return [
      ?lunar[date.month * 100 + date.day],
      ?_fixedHolidays[key],
      if (date.weekday == DateTime.sunday &&
          date.month == 5 &&
          (date.day - 1) ~/ 7 == 1)
        '母亲节',
      if (date.weekday == DateTime.sunday &&
          date.month == 6 &&
          (date.day - 1) ~/ 7 == 2)
        '父亲节',
    ];
  }

  static String? getHolidayName(DateTime date) => names(date).firstOrNull;

  static Map<int, String> _year(int year) {
    final days = <int, String>{};
    void mark(Solar solar, String name) {
      if (solar.getYear() == year) {
        days[solar.getMonth() * 100 + solar.getDay()] = name;
      }
    }

    // 该公历年的月序还包含上个农历年岁末；闰月编号为负，不重复过节。
    for (final m in LunarYear.fromYear(year).getMonths()) {
      final month = m.getMonth();
      if (month < 1) continue;
      final first = m.getFirstJulianDay();
      if (month == 1) {
        // 正月初一的前一天，不限定为腊月三十。
        mark(Solar.fromJulianDay(first - 1), '除夕');
      }
      for (final e in _traditional.entries) {
        if (month == e.key.$1) {
          mark(Solar.fromJulianDay(first + e.key.$2 - 1), e.value);
        }
      }
    }
    final qingming = Lunar.fromYmd(year, 1, 1).getJieQiTable()['清明'];
    if (qingming != null) mark(qingming, '清明节');
    return days;
  }
}
