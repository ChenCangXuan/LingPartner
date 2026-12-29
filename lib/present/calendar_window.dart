/// 本地日历窗口判定：把包 manifest 里的 `availability` 对象换算成「此刻算不算命中」。
///
/// ## 这个文件负责什么
///
/// 包可以声明自己在什么时候应景。判定所需的一切都来自两个入参：manifest 的
/// availability 对象，以及调用方传入的当前时刻。本类**不读系统时间**、不做 IO、
/// 不缓存「今天」这类随时间变化的量，因此同样的入参会得到同样的结果（纯函数）。
///
/// ## availability 的形状
///
/// 可能含四个键，全部可选：
///
/// - `calendar`：字符串数组，取值见 [calendarKeys]；数组内是「或」。
/// - `season`：字符串数组，取值见 [seasonKeys]；数组内是「或」。
/// - `weekday`：整数数组，1=周一 … 7=周日；与时间性维度做「与」。
/// - `hour`：二维整数数组，每个元素是 `[起, 止)` 的整点区间，左闭右开，
///   支持跨零点（`[22, 2]` 表示 22:00 到次日 02:00）；与时间性维度做「与」。
///
/// 维度之间的关系是固定的，不要按别的口径理解：
///
/// - `calendar` 与 `season` **之间也是「或」**：任一维度命中即算时间性维度命中。
///   只给了其中一个就用那一个；两个都没给（键缺失或都是空数组）时该维度恒真。
/// - `weekday` 与 `hour` 各自若存在且非空，就在时间性维度命中的基础上再「与」。
/// - 四个键全缺、availability 是空 Map、某键对应空数组，都表示该维度不施加约束。
/// - 不认识的 `calendar` / `season` 键不命中，但绝不抛异常，也不当成全年放行。
///
/// ## 农历
///
/// 农历换算用 1900..2100 的位压缩年表（201 项，每项一个年份：
/// 低 4 位是闰月月序，bit16 是该闰月的月长，bit4..15 是 12 个平月的月长）。
/// 换算结果与公历一样只取年月日，时刻一律归零，避免调用方传入带时分秒的
/// DateTime 时把「同一天」判成两天。
abstract final class CalendarWindow {
  /// 18 个日历键，顺序即 manifest 约定的书写顺序。
  ///
  /// 公历类：new_year、qingming、halloween、christmas。
  /// 农历类：spring_festival、lantern_festival、dragon_boat、qixi、
  /// ghost_festival、mid_autumn、double_ninth、laba。
  /// 节气类：lichun、jingzhe、chunfen、liqiu、daxue、dahan。
  ///
  /// 节气类六个键是单日窗口（各自命中一天），追加在既有 12 个之后，
  /// 不重排既有顺序——manifest 与 packgen 都按书写顺序比对。
  static const List<String> calendarKeys = <String>[
    'new_year',
    'spring_festival',
    'lantern_festival',
    'qingming',
    'dragon_boat',
    'qixi',
    'ghost_festival',
    'mid_autumn',
    'double_ninth',
    'laba',
    'halloween',
    'christmas',
    'lichun',
    'jingzhe',
    'chunfen',
    'liqiu',
    'daxue',
    'dahan',
  ];

  /// 4 个季节键，顺序即 manifest 约定的书写顺序。
  static const List<String> seasonKeys = <String>[
    'spring',
    'summer',
    'autumn',
    'winter',
  ];

  /// 农历 1900..2100 的位压缩年表，共 201 项，索引 = 年份 - 1900。
  ///
  /// 每项含义：`& 0xf` 为闰月月序（0 表示无闰月）；`& 0x10000` 非零表示闰月为
  /// 30 天、否则 29 天；`(v >> 4) & 0xfff` 的 12 个位从高到低对应正月..十二月，
  /// 位为 1 表示该平月 30 天、否则 29 天。
  static const List<int> _lunarTable = <int>[
  0x04bd8, 0x04ae0, 0x0a570, 0x054d5, 0x0d260, 0x0d950, 0x16554, 0x056a0, 0x09ad0, 0x055d2,
  0x04ae0, 0x0a5b6, 0x0a4d0, 0x0d250, 0x1d255, 0x0b540, 0x0d6a0, 0x0ada2, 0x095b0, 0x14977,
  0x04970, 0x0a4b0, 0x0b4b5, 0x06a50, 0x06d40, 0x1ab54, 0x02b60, 0x09570, 0x052f2, 0x04970,
  0x06566, 0x0d4a0, 0x0ea50, 0x06e95, 0x05ad0, 0x02b60, 0x186e3, 0x092e0, 0x1c8d7, 0x0c950,
  0x0d4a0, 0x1d8a6, 0x0b550, 0x056a0, 0x1a5b4, 0x025d0, 0x092d0, 0x0d2b2, 0x0a950, 0x0b557,
  0x06ca0, 0x0b550, 0x15355, 0x04da0, 0x0a5b0, 0x14573, 0x052b0, 0x0a9a8, 0x0e950, 0x06aa0,
  0x0aea6, 0x0ab50, 0x04b60, 0x0aae4, 0x0a570, 0x05260, 0x0f263, 0x0d950, 0x05b57, 0x056a0,
  0x096d0, 0x04dd5, 0x04ad0, 0x0a4d0, 0x0d4d4, 0x0d250, 0x0d558, 0x0b540, 0x0b6a0, 0x195a6,
  0x095b0, 0x049b0, 0x0a974, 0x0a4b0, 0x0b27a, 0x06a50, 0x06d40, 0x0af46, 0x0ab60, 0x09570,
  0x04af5, 0x04970, 0x064b0, 0x074a3, 0x0ea50, 0x06b58, 0x05ac0, 0x0ab60, 0x096d5, 0x092e0,
  0x0c960, 0x0d954, 0x0d4a0, 0x0da50, 0x07552, 0x056a0, 0x0abb7, 0x025d0, 0x092d0, 0x0cab5,
  0x0a950, 0x0b4a0, 0x0baa4, 0x0ad50, 0x055d9, 0x04ba0, 0x0a5b0, 0x15176, 0x052b0, 0x0a930,
  0x07954, 0x06aa0, 0x0ad50, 0x05b52, 0x04b60, 0x0a6e6, 0x0a4e0, 0x0d260, 0x0ea65, 0x0d530,
  0x05aa0, 0x076a3, 0x096d0, 0x04afb, 0x04ad0, 0x0a4d0, 0x1d0b6, 0x0d250, 0x0d520, 0x0dd45,
  0x0b5a0, 0x056d0, 0x055b2, 0x049b0, 0x0a577, 0x0a4b0, 0x0aa50, 0x1b255, 0x06d20, 0x0ada0,
  0x14b63, 0x09370, 0x049f8, 0x04970, 0x064b0, 0x168a6, 0x0ea50, 0x06b20, 0x1a6c4, 0x0aae0,
  0x092e0, 0x0d2e3, 0x0c960, 0x0d557, 0x0d4a0, 0x0da50, 0x05d55, 0x056a0, 0x0a6d0, 0x055d4,
  0x052d0, 0x0a9b8, 0x0a950, 0x0b4a0, 0x0b6a6, 0x0ad50, 0x055a0, 0x0aba4, 0x0a5b0, 0x052b0,
  0x0b273, 0x06930, 0x07337, 0x06aa0, 0x0ad50, 0x14b55, 0x04b60, 0x0a570, 0x054e4, 0x0d160,
  0x0e968, 0x0d520, 0x0daa0, 0x16aa6, 0x056d0, 0x04ae0, 0x0a9d4, 0x0a4d0, 0x0d150, 0x0f252,
  0x0d520,
  ];

  /// 表覆盖的第一个农历年。
  static const int _firstLunarYear = 1900;

  /// 表覆盖的最后一个农历年。
  static const int _lastLunarYear = 2100;

  /// 判定 [now] 是否落在 [availability] 声明的窗口内。
  ///
  /// 先算时间性维度（`calendar` 或 `season`，两者之间是「或」），再依次与
  /// `weekday`、`hour` 相「与」。缺键或空数组表示该维度不施加约束。
  static bool matches(Map<String, Object?> availability, DateTime now) {
    if (!_matchesTemporal(availability, now)) {
      return false;
    }
    final List<int> weekdays = _intList(availability['weekday']);
    if (weekdays.isNotEmpty && !weekdays.contains(now.weekday)) {
      return false;
    }
    final List<List<int>> hours = _hourWindows(availability['hour']);
    if (hours.isNotEmpty) {
      bool hit = false;
      for (final List<int> window in hours) {
        if (_hourMatches(now.hour, window)) {
          hit = true;
          break;
        }
      }
      if (!hit) {
        return false;
      }
    }
    return true;
  }

  /// [date] 所在的农历年（正月初一为界）。
  ///
  /// 早于该公历年首日（农历正月初一）的日期属于上一个农历年，因此 1 月初
  /// 常常得到 `date.year - 1`；农历十二月与正月的公历日期可能落在下一个公历
  /// 年，判定时必须靠本方法取年，不能拿 `date.year` 直接查表。
  static int lunarYearOf(DateTime date) {
    final DateTime firstDay = springFestival(date.year);
    return _dayNumber(date) < _dayNumber(firstDay) ? date.year - 1 : date.year;
  }

  /// 农历年月日换公历；越界返回 null。
  ///
  /// [leap] 为 true 表示取闰月。月不在 1..12、日不在 1..该月天数、或该年没有
  /// 闰月（或闰月月序与 [lunarMonth] 不符）时返回 null。
  static DateTime? lunarToSolar(
    int lunarYear,
    int lunarMonth,
    int lunarDay, {
    bool leap = false,
  }) {
    if (lunarYear < _firstLunarYear || lunarYear > _lastLunarYear) {
      return null;
    }
    if (lunarMonth < 1 || lunarMonth > 12) {
      return null;
    }
    final int leapMonth = _leapMonth(lunarYear);
    if (leap && leapMonth != lunarMonth) {
      return null;
    }
    final int monthLength = leap
        ? _leapDays(lunarYear)
        : _monthDays(lunarYear, lunarMonth);
    if (lunarDay < 1 || lunarDay > monthLength) {
      return null;
    }
    int offset = 0;
    for (int year = _firstLunarYear; year < lunarYear; year++) {
      offset += _yearDays(year);
    }
    for (int month = 1; month < lunarMonth; month++) {
      offset += _monthDays(lunarYear, month);
      if (leapMonth != 0 && month == leapMonth) {
        offset += _leapDays(lunarYear);
      }
    }
    if (leap) {
      offset += _monthDays(lunarYear, lunarMonth);
    }
    offset += lunarDay - 1;
    final DateTime solar = DateTime(1900, 1, 31).add(Duration(days: offset));
    return DateTime(solar.year, solar.month, solar.day);
  }

  /// 公历年 [year] 内的农历正月初一。
  ///
  /// 年份超出 1900..2100 时年表没有数据，退化为该年 2 月 5 日（只为不抛异常，
  /// 不代表真实历法）。
  static DateTime springFestival(int year) {
    final DateTime? firstDay = lunarToSolar(year, 1, 1);
    if (firstDay != null) {
      return firstDay;
    }
    return DateTime(year, 2, 5);
  }

  /// 公历年 [year] 的 qingming 日（4 月内的某一天）。
  ///
  /// 经验公式只对 2000..2099 有效；超出范围直接退化为 4 月 5 日。
  static DateTime qingming(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 4, 5);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 4.81).toInt() - (yy ~/ 4);
    return DateTime(year, 4, day);
  }

  /// 公历年 [year] 的 lichun 日（2 月内的某一天）。
  ///
  /// 与 [qingming] 同一族经验公式：`day = (yy * 0.2422 + C) - yy ~/ 4`，
  /// `yy = year % 100`，C 取该节气的经验常数。公式只对 2000..2099 有效；
  /// 超出范围退化为 2 月 4 日（只为不抛异常，不代表真实历法）。
  static DateTime lichun(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 2, 4);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 3.87).toInt() - (yy ~/ 4);
    return DateTime(year, 2, day);
  }

  /// 公历年 [year] 的 jingzhe 日（3 月内的某一天）。
  ///
  /// 公式与有效区间同 [lichun]；超出 2000..2099 退化为 3 月 5 日。
  static DateTime jingzhe(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 3, 5);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 5.63).toInt() - (yy ~/ 4);
    return DateTime(year, 3, day);
  }

  /// 公历年 [year] 的 chunfen 日（3 月内的某一天）。
  ///
  /// 公式与有效区间同 [lichun]；超出 2000..2099 退化为 3 月 20 日。
  static DateTime chunfen(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 3, 20);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 20.646).toInt() - (yy ~/ 4);
    return DateTime(year, 3, day);
  }

  /// 公历年 [year] 的 liqiu 日（8 月内的某一天）。
  ///
  /// 公式与有效区间同 [lichun]；超出 2000..2099 退化为 8 月 7 日。
  static DateTime liqiu(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 8, 7);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 7.5).toInt() - (yy ~/ 4);
    return DateTime(year, 8, day);
  }

  /// 公历年 [year] 的 daxue 日（12 月内的某一天）。
  ///
  /// 公式与有效区间同 [lichun]；超出 2000..2099 退化为 12 月 7 日。
  static DateTime daxue(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 12, 7);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 7.18).toInt() - (yy ~/ 4);
    return DateTime(year, 12, day);
  }

  /// 公历年 [year] 的 dahan 日（1 月内的某一天）。
  ///
  /// 公式与有效区间同 [lichun]；超出 2000..2099 退化为 1 月 20 日。
  /// 注意 dahan 落在次年 1 月：`dahan(2026)` 是 2026 年 1 月的那一个。
  static DateTime dahan(int year) {
    if (year < 2000 || year > 2099) {
      return DateTime(year, 1, 20);
    }
    final int yy = year % 100;
    final int day = (yy * 0.2422 + 20.12).toInt() - (yy ~/ 4);
    return DateTime(year, 1, day);
  }

  /// 单个日历键是否命中 [date]；不认识的键返回 false，不抛异常。
  static bool matchesCalendarKey(String key, DateTime date) {
    return switch (key) {
      'new_year' => date.month == 1 && date.day == 1,
      'spring_festival' => _inSpringWindow(date),
      'lantern_festival' => _onLunarDay(date, 1, 15),
      'qingming' => _sameDay(date, qingming(date.year)),
      'dragon_boat' => _onLunarDay(date, 5, 5),
      'qixi' => _onLunarDay(date, 7, 7),
      'ghost_festival' => _onLunarDay(date, 7, 15),
      'mid_autumn' => _onLunarDay(date, 8, 15),
      'double_ninth' => _onLunarDay(date, 9, 9),
      'laba' => _onLunarDay(date, 12, 8),
      'halloween' => date.month == 10 && date.day == 31,
      'christmas' => date.month == 12 && date.day == 25,
      'lichun' => _sameDay(date, lichun(date.year)),
      'jingzhe' => _sameDay(date, jingzhe(date.year)),
      'chunfen' => _sameDay(date, chunfen(date.year)),
      'liqiu' => _sameDay(date, liqiu(date.year)),
      'daxue' => _sameDay(date, daxue(date.year)),
      'dahan' => _sameDay(date, dahan(date.year)),
      _ => false,
    };
  }

  /// 时间性维度：`calendar` 与 `season` 之间是「或」。
  static bool _matchesTemporal(
    Map<String, Object?> availability,
    DateTime now,
  ) {
    final List<String> calendars = _stringList(availability['calendar']);
    final List<String> seasons = _stringList(availability['season']);
    if (calendars.isEmpty && seasons.isEmpty) {
      return true;
    }
    for (final String key in calendars) {
      if (matchesCalendarKey(key, now)) {
        return true;
      }
    }
    for (final String key in seasons) {
      if (_matchesSeasonKey(key, now)) {
        return true;
      }
    }
    return false;
  }

  /// 季节键按公历月份归属：3-5 春、6-8 夏、9-11 秋、12/1/2 冬。
  static bool _matchesSeasonKey(String key, DateTime date) {
    final int month = date.month;
    return switch (key) {
      'spring' => month >= 3 && month <= 5,
      'summer' => month >= 6 && month <= 8,
      'autumn' => month >= 9 && month <= 11,
      'winter' => month == 12 || month == 1 || month == 2,
      _ => false,
    };
  }

  /// spring_festival 窗口：正月初一前一天到正月初七（含），共 8 天。
  ///
  /// 取年时先看「次日」所在的农历年，这样窗口第一天（正月初一前一天）不会
  /// 因为自己还属于上一个农历年而把窗口错算到上一年。
  static bool _inSpringWindow(DateTime date) {
    final DateTime nextDay = DateTime(date.year, date.month, date.day)
        .add(const Duration(days: 1));
    final DateTime firstDay = springFestival(lunarYearOf(nextDay));
    final int day = _dayNumber(date);
    return day >= _dayNumber(firstDay) - 1 &&
        day <= _dayNumber(firstDay) + 6;
  }

  /// 该日期是否就是它所在农历年的 [month] 月 [day] 日。
  ///
  /// 用 lunarYearOf 而不是 date.year 取年，跨公历年的农历十二月与正月才不会被
  /// 算错。
  static bool _onLunarDay(DateTime date, int month, int day) {
    final DateTime? target = lunarToSolar(lunarYearOf(date), month, day);
    if (target == null) {
      return false;
    }
    return _sameDay(date, target);
  }

  /// 只比年月日，忽略时分秒。
  static bool _sameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  /// 把时刻归零后的「天序号」，用于跨月跨年做整日加减。
  static int _dayNumber(DateTime date) {
    return DateTime.utc(date.year, date.month, date.day)
            .millisecondsSinceEpoch ~/
        Duration.millisecondsPerDay;
  }

  /// 年表项里的闰月月序；0 表示该年无闰月。
  static int _leapMonth(int year) => _lunarTable[year - _firstLunarYear] & 0xf;

  /// 闰月天数；无闰月时为 0。
  static int _leapDays(int year) {
    if (_leapMonth(year) == 0) {
      return 0;
    }
    return (_lunarTable[year - _firstLunarYear] & 0x10000) != 0 ? 30 : 29;
  }

  /// 平月 [month]（1..12）的天数。
  static int _monthDays(int year, int month) {
    return (_lunarTable[year - _firstLunarYear] & (0x10000 >> month)) != 0
        ? 30
        : 29;
  }

  /// 农历年总天数 = 12 个平月 + 闰月。
  static int _yearDays(int year) {
    return 348 +
        _popCount((_lunarTable[year - _firstLunarYear] >> 4) & 0xfff) +
        _leapDays(year);
  }

  /// 循环移位数 1 的个数。
  static int _popCount(int value) {
    int count = 0;
    int bits = value;
    while (bits != 0) {
      count += bits & 1;
      bits >>= 1;
    }
    return count;
  }

  /// 取字符串数组；非 List 或非字符串元素一律忽略。
  static List<String> _stringList(Object? raw) {
    if (raw is! List) {
      return const <String>[];
    }
    final List<String> out = <String>[];
    for (final Object? item in raw) {
      if (item is String) {
        out.add(item);
      }
    }
    return out;
  }

  /// 取整数数组；非 List 或非数值元素一律忽略。
  static List<int> _intList(Object? raw) {
    if (raw is! List) {
      return const <int>[];
    }
    final List<int> out = <int>[];
    for (final Object? item in raw) {
      if (item is num) {
        out.add(item.toInt());
      }
    }
    return out;
  }

  /// 取整点区间；不是「两个数值构成的数组」的元素一律忽略。
  static List<List<int>> _hourWindows(Object? raw) {
    if (raw is! List) {
      return const <List<int>>[];
    }
    final List<List<int>> out = <List<int>>[];
    for (final Object? item in raw) {
      if (item is! List || item.length < 2) {
        continue;
      }
      final Object? start = item[0];
      final Object? end = item[1];
      if (start is! num || end is! num) {
        continue;
      }
      out.add(<int>[start.toInt(), end.toInt()]);
    }
    return out;
  }

  /// 单个整点区间是否含 [hour]；左闭右开，起止相等为空区间（不命中）。
  static bool _hourMatches(int hour, List<int> window) {
    final int start = window[0];
    final int end = window[1];
    if (start == end) {
      return false;
    }
    if (start < end) {
      return hour >= start && hour < end;
    }
    return hour >= start || hour < end;
  }
}
