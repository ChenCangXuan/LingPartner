/// 纯领域层：把两行重复规则（DTSTART + RRULE）解析成可推算的日历时刻。
///
/// 为什么不带 io、为什么不读系统时钟：
/// 「下一次什么时候跑」必须是**给定输入的纯函数**——同一条 DTSTART 与同一条
/// RRULE，在任何机器、任何时刻推出来的下一个时刻都必须一样。一旦这里读了
/// 系统时钟或文件，「重复规则算得对不对」就没法被测，而那正是本文件存在的
/// 唯一理由（契约 docs/spec/06-工具面.md §6.2.4 的 T11 表把 rrule 的形状与
/// 上限钉在工具面）。时刻一律由调用方传入（[RoutineRrule.nextAfter]）。
library;

/// 重复规则的稳定码（工具层映射成 bad_argument:<码>）。
abstract final class RoutineRruleCodes {
  static const String empty = 'rrule_empty';
  static const String notTwoLines = 'rrule_not_two_lines';
  static const String badDtstart = 'rrule_bad_dtstart';
  static const String badFreq = 'rrule_bad_freq';
  static const String countTooLarge = 'rrule_count_too_large';
  static const String unsupportedPart = 'rrule_unsupported_part';
  static const String byDayOnNonWeekly = 'rrule_byday_on_non_weekly';
}

/// 重复规则解析失败（[code] 是稳定码，不是给人看的句子）。
final class RoutineRruleException implements Exception {
  const RoutineRruleException(this.code);

  final String code;

  @override
  String toString() => 'RoutineRruleException($code)';
}

/// 一条重复规则。
///
/// 形状：两行文本——第一行 DTSTART（必须带 Z 或 ±HH:MM 偏移），第二行 RRULE
/// （FREQ 必填，可选 INTERVAL / COUNT / BYDAY / BYHOUR / BYMINUTE）。
/// 其余部件（BYMONTH / BYSETPOS / UNTIL / BYSECOND / BYYEARDAY / BYWEEKNO
/// 等）一律明确拒绝，不静默忽略：静默忽略会把「每月最后一个周五」算成
/// 「每月第一个周五」，模型却以为自己约的是原来那个。
final class RoutineRrule {
  RoutineRrule({
    required DateTime dtstart,
    required this.freq,
    this.interval = 1,
    this.count,
    this.byDay,
    this.byHour,
    this.byMinute,
  }) : dtstart = dtstart.toUtc();

  /// 起点（UTC）。
  final DateTime dtstart;

  /// 频率：DAILY / WEEKLY / MONTHLY / YEARLY。
  final String freq;

  /// 步进倍数（>= 1）。
  final int interval;

  /// 最多发生次数（<= 1000）；null 表示不限次数。
  final int? count;

  /// 周内星期几（1=周一 … 7=周日）；只有 WEEKLY 允许。
  final Set<int>? byDay;

  /// 钉住的时（0-23）。
  final int? byHour;

  /// 钉住的分（0-59）。
  final int? byMinute;

  /// 搜索封顶：连续推算的周期数上限。
  ///
  /// 封顶是为了「推不出下一个时刻」时能返回 null 而不是把调用方挂死；
  /// 5000 个周期在日频下约合 13 年，足够覆盖任何真实排期。
  static const int kMaxSearchPeriods = 5000;

  /// COUNT 的硬上限（契约 06 §6.2.4 的 T11 表）。
  static const int kMaxCount = 1000;

  /// 支持的部件（其余一律 unsupported）。
  static const Set<String> kSupportedParts = <String>{
    'FREQ',
    'INTERVAL',
    'COUNT',
    'BYDAY',
    'BYHOUR',
    'BYMINUTE',
  };

  /// 支持的频率。
  static const Set<String> kSupportedFreqs = <String>{
    'DAILY',
    'WEEKLY',
    'MONTHLY',
    'YEARLY',
  };

  /// 星期几的字面量到 ISO 序号（1=周一 … 7=周日）。
  static const Map<String, int> kWeekdayIndex = <String, int>{
    'MO': 1,
    'TU': 2,
    'WE': 3,
    'TH': 4,
    'FR': 5,
    'SA': 6,
    'SU': 7,
  };

  /// 解析两行规则。
  ///
  /// 失败一律抛 [RoutineRruleException]，[code] 是稳定码。
  static RoutineRrule parse(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) {
      throw const RoutineRruleException(RoutineRruleCodes.empty);
    }
    final List<String> lines = text
        .split('\n')
        .map((String line) => line.trim())
        .toList(growable: false);
    // 只接受「一行 DTSTART + 换行 + 一行 RRULE:」：多一行少一行、
    // 两行顺序颠倒、两行里有一行不是 DTSTART/RRULE 都不是合法形状。
    if (lines.length != 2) {
      throw const RoutineRruleException(RoutineRruleCodes.notTwoLines);
    }
    if (!lines[0].toUpperCase().startsWith('DTSTART:')) {
      throw const RoutineRruleException(RoutineRruleCodes.notTwoLines);
    }
    if (!lines[1].toUpperCase().startsWith('RRULE:')) {
      throw const RoutineRruleException(RoutineRruleCodes.notTwoLines);
    }
    final DateTime dtstart = _parseDtstart(lines[0].substring('DTSTART:'.length));
    return _parseRule(dtstart, lines[1].substring('RRULE:'.length));
  }

  /// 严格大于 [fromUtc] 的第一个发生时刻；COUNT 用尽（或推不出来）时返回 null。
  DateTime? nextAfter(DateTime fromUtc) {
    final DateTime from = fromUtc.toUtc();
    final int? limit = count;
    int emitted = 0;
    for (int period = 0; period < kMaxSearchPeriods; period++) {
      final List<DateTime> candidates = _candidatesForPeriod(period);
      for (final DateTime candidate in candidates) {
        // 起点之前的候选不是发生时刻（例如 WEEKLY 的 BYDAY 落在起点当周更早的日子）。
        if (candidate.isBefore(dtstart)) continue;
        if (limit != null && emitted >= limit) return null;
        emitted++;
        if (candidate.isAfter(from)) return candidate;
      }
    }
    return null;
  }

  /// 某个周期内的发生时刻（按时间升序；该周期没有发生时刻则空列表）。
  List<DateTime> _candidatesForPeriod(int period) {
    final int hour = byHour ?? dtstart.hour;
    final int minute = byMinute ?? dtstart.minute;
    final int second = dtstart.second;
    if (freq == 'DAILY') {
      return <DateTime>[
        DateTime.utc(
          dtstart.year,
          dtstart.month,
          dtstart.day + period * interval,
          hour,
          minute,
          second,
        ),
      ];
    }
    if (freq == 'WEEKLY') {
      // 周一为一周之首：周起点 = 起点所在周的周一。
      final DateTime weekStart = DateTime.utc(
        dtstart.year,
        dtstart.month,
        dtstart.day - (dtstart.weekday - 1),
      );
      final DateTime base = DateTime.utc(
        weekStart.year,
        weekStart.month,
        weekStart.day + period * interval * 7,
      );
      final Set<int>? days = byDay;
      if (days == null || days.isEmpty) {
        return <DateTime>[
          DateTime.utc(
            base.year,
            base.month,
            base.day + (dtstart.weekday - 1),
            hour,
            minute,
            second,
          ),
        ];
      }
      final List<int> ordered = days.toList(growable: false)..sort();
      return <DateTime>[
        for (final int day in ordered)
          DateTime.utc(base.year, base.month, base.day + (day - 1), hour, minute, second),
      ];
    }
    if (freq == 'MONTHLY') {
      final int monthIndex =
          dtstart.year * 12 + (dtstart.month - 1) + period * interval;
      final int year = monthIndex ~/ 12;
      final int month = monthIndex % 12 + 1;
      // 短月跳过，不顺延到月末：顺延等于静默把「每月 31 号」换成「每月最后一天」，
      // 那是另一条规则，用户约的不是它。
      if (dtstart.day > _daysInMonth(year, month)) {
        return const <DateTime>[];
      }
      return <DateTime>[
        DateTime.utc(year, month, dtstart.day, hour, minute, second),
      ];
    }
    if (freq == 'YEARLY') {
      final int year = dtstart.year + period * interval;
      // 2 月 29 日在平年不存在：同样跳过那一年，不顺延到 3 月 1 日。
      if (dtstart.day > _daysInMonth(year, dtstart.month)) {
        return const <DateTime>[];
      }
      return <DateTime>[
        DateTime.utc(year, dtstart.month, dtstart.day, hour, minute, second),
      ];
    }
    return const <DateTime>[];
  }

  /// 解析 RRULE 行（不含 RRULE: 前缀）。
  static RoutineRrule _parseRule(DateTime dtstart, String body) {
    String? freq;
    int interval = 1;
    int? count;
    Set<int>? byDay;
    int? byHour;
    int? byMinute;
    for (final String part in body.split(';')) {
      final String piece = part.trim();
      if (piece.isEmpty) continue;
      final int eq = piece.indexOf('=');
      if (eq <= 0) {
        throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
      }
      final String key = piece.substring(0, eq).trim().toUpperCase();
      final String value = piece.substring(eq + 1).trim();
      if (!kSupportedParts.contains(key)) {
        throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
      }
      if (key == 'FREQ') {
        if (freq != null) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        freq = value.toUpperCase();
      } else if (key == 'INTERVAL') {
        final int? parsed = int.tryParse(value);
        if (parsed == null || parsed < 1) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        interval = parsed;
      } else if (key == 'COUNT') {
        final int? parsed = int.tryParse(value);
        if (parsed == null) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        if (parsed > kMaxCount) {
          throw const RoutineRruleException(RoutineRruleCodes.countTooLarge);
        }
        if (parsed < 1) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        count = parsed;
      } else if (key == 'BYDAY') {
        if (byDay != null) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        final Set<int> parsed = <int>{};
        for (final String token in value.split(',')) {
          final int? day = kWeekdayIndex[token.trim().toUpperCase()];
          if (day == null) {
            throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
          }
          parsed.add(day);
        }
        if (parsed.isEmpty) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        byDay = parsed;
      } else if (key == 'BYHOUR') {
        final int? parsed = int.tryParse(value);
        if (parsed == null || parsed < 0 || parsed > 23) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        byHour = parsed;
      } else {
        final int? parsed = int.tryParse(value);
        if (parsed == null || parsed < 0 || parsed > 59) {
          throw const RoutineRruleException(RoutineRruleCodes.unsupportedPart);
        }
        byMinute = parsed;
      }
    }
    if (freq == null || !kSupportedFreqs.contains(freq)) {
      throw const RoutineRruleException(RoutineRruleCodes.badFreq);
    }
    // BYDAY 只对 WEEKLY 有意义；别的频率上出现它多半是写错了，
    // 明确拒绝比默默忽略更安全。
    if (byDay != null && freq != 'WEEKLY') {
      throw const RoutineRruleException(RoutineRruleCodes.byDayOnNonWeekly);
    }
    return RoutineRrule(
      dtstart: dtstart,
      freq: freq,
      interval: interval,
      count: count,
      byDay: byDay,
      byHour: byHour,
      byMinute: byMinute,
    );
  }

  /// 解析 DTSTART 值：必须带 Z 或 ±HH:MM 偏移，裸本地时间一律拒。
  ///
  /// 裸本地时间会让「哪一天」取决于运行机器的时区，同一条规则在两台机器上
  /// 落在不同的日子上——那不是重复规则，是随机。
  static DateTime _parseDtstart(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) {
      throw const RoutineRruleException(RoutineRruleCodes.badDtstart);
    }
    if (!_hasUtcOffset(text)) {
      throw const RoutineRruleException(RoutineRruleCodes.badDtstart);
    }
    final DateTime? parsed = DateTime.tryParse(_normalizeBasicFormat(text));
    if (parsed == null) {
      throw const RoutineRruleException(RoutineRruleCodes.badDtstart);
    }
    return parsed.toUtc();
  }

  /// 时刻必须带偏移（Z 或 ±HH:MM）。
  ///
  /// 只收带冒号的 ±HH:MM：基本格式的 ±HHMM 也算偏移，但契约写死了偏移的
  /// 形态，多收一种形态就多一条可能漂移的解析路径。
  static bool _hasUtcOffset(String raw) =>
      RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(raw);

  /// 基本格式（20260101T080000Z）归一成扩展格式，其余原样。
  static String _normalizeBasicFormat(String raw) {
    final RegExpMatch? match =
        RegExp(r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})(.*)$')
            .firstMatch(raw);
    if (match == null) return raw;
    return '${match.group(1)}-${match.group(2)}-${match.group(3)}'
        'T${match.group(4)}:${match.group(5)}:${match.group(6)}${match.group(7)}';
  }

  /// 某年某月的天数。
  static int _daysInMonth(int year, int month) =>
      DateTime.utc(year, month + 1, 0).day;
}
