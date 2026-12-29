/// compute 的预置纯函数库（契约 `02` §2.2.2B T6「预置函数库」行）。
///
/// 契约给这条的定性是「**纯函数**，作为可调用的库存在，不是独立工具」。所以这里：
/// - **不读系统时钟**：日期一律 ISO-8601 字符串或 `{y,m,d}` 形，当前时间由调用方经
///   `now` 变量注入（`ComputeTool` 与 T7 都遵守同一条）。没有这条约束，「同一脚本
///   两次跑出同一结果」这个判据根本不成立。
/// - **不碰 IO / 网络 / 进程**：只用 `dart:core` 的数值、字符串与 `DateTime`
///   （这里的 `DateTime` 是纯值运算对象：不调 `now`、不查本机时区）。
/// - **草稿由库函数自己写**：装箱这类迭代必须把「被淘汰的候选」记进草稿，
///   否则模型只拿到一个数、无法分析——那正是契约反对做专用排期工具的理由。
///
/// 日期串口径（[ComputeDates.parse] 是唯一入口，测试按它断言）：
/// - 接受 `2026-11-04`、`2026-11-04T09:30`、`2026-11-04T09:30:15`、
///   `2026-11-04 09:30:15`，以及 `{y,m,d,h,mi,s}` 映射；
/// - 带 `Z` 视为 UTC；带 `+08:00` / `-05:00` 折成 UTC 墙上时间；
/// - 输出：整零点回 `yyyy-MM-dd`，否则 `yyyy-MM-ddTHH:mm[:ss]`。
library;

import 'compute_sandbox.dart';
import 'compute_values.dart';

// ---------------------------------------------------------------------------
// 日期原语（T6 的函数与 T7 的工具共用，避免两份实现分叉）
// ---------------------------------------------------------------------------

abstract final class ComputeDates {
  /// 解析日期串 / `{y,m,d,...}` 映射。
  ///
  /// **不用 `DateTime.parse`**：它对没有时区标记的串按**本机时区**解释，
  /// 同一份脚本在 UTC 机器与 +08 机器上结果不同，确定性判据直接破。
  /// 这里手工取字段，一律落成 `DateTime.utc` 的墙上时间。
  static DateTime parse(Object? value, String who) {
    if (value is DateTime) return value.toUtc();
    if (value is Map<Object?, Object?>) {
      return DateTime.utc(
        _intField(value, 'y', who),
        _intField(value, 'm', who),
        _intField(value, 'd', who),
        _optIntField(value, 'h') ?? 0,
        _optIntField(value, 'mi') ?? _optIntField(value, 'minute') ?? 0,
        _optIntField(value, 's') ?? _optIntField(value, 'second') ?? 0,
      );
    }
    final String text = computeAsString(value, who).trim();
    if (text.isEmpty) {
      throw ComputeAbort('${ComputeErrorCodes.badArgument}:$who 日期为空');
    }
    final int sep = _dateTimeSeparator(text);
    final String datePart = sep < 0 ? text : text.substring(0, sep);
    final String timePart = sep < 0 ? '' : text.substring(sep + 1);
    final List<int>? ymd = _parseDatePart(datePart);
    if (ymd == null) {
      throw ComputeAbort(
        '${ComputeErrorCodes.badArgument}:$who 无法解析日期'
        '「${_clampText(text)}」（用 yyyy-MM-dd 或 yyyy-MM-ddTHH:mm:ss）',
      );
    }
    int h = 0;
    int mi = 0;
    int s = 0;
    if (timePart.isNotEmpty) {
      final List<int>? hms = _parseTimePart(timePart);
      if (hms == null) {
        throw ComputeAbort(
          '${ComputeErrorCodes.badArgument}:$who 无法解析时间「${_clampText(text)}」',
        );
      }
      h = hms[0];
      mi = hms[1];
      s = hms[2];
    }
    final int offset = _parseZoneOffset(text);
    final DateTime wall = DateTime.utc(ymd[0], ymd[1], ymd[2], h, mi, s);
    return offset == 0 ? wall : wall.subtract(Duration(minutes: offset));
  }

  /// 内部日期 → ISO 串（口径见文件头）。
  static String format(DateTime value) {
    final DateTime utc = value.toUtc();
    final String date = '${_pad4(utc.year)}-${_pad2(utc.month)}-${_pad2(utc.day)}';
    if (utc.hour == 0 && utc.minute == 0 && utc.second == 0) return date;
    final String seconds =
        utc.second == 0 && utc.millisecond == 0 ? '' : ':${_pad2(utc.second)}';
    return '${date}T${_pad2(utc.hour)}:${_pad2(utc.minute)}$seconds';
  }

  /// 日历加法（月/年按日历并夹到月末：`2026-01-31 + 1 mo = 2026-02-28`）。
  static DateTime add(DateTime from, int amount, String unit) {
    switch (unit) {
      case 'ms':
      case 'millisecond':
        return from.add(Duration(milliseconds: amount));
      case 's':
      case 'sec':
      case 'second':
      case 'seconds':
        return from.add(Duration(seconds: amount));
      case 'm':
      case 'min':
      case 'minute':
      case 'minutes':
        return from.add(Duration(minutes: amount));
      case 'h':
      case 'hour':
      case 'hours':
        return from.add(Duration(hours: amount));
      case 'd':
      case 'day':
      case 'days':
        return _addDays(from, amount);
      case 'w':
      case 'week':
      case 'weeks':
        return _addDays(from, amount * 7);
      case 'mo':
      case 'month':
      case 'months':
        return _addMonths(from, amount);
      case 'y':
      case 'year':
      case 'years':
        return _addMonths(from, amount * 12);
      default:
        throw ComputeAbort(
          '${ComputeErrorCodes.badArgument}:时间单位 "$unit" 不认识（ms s m h d w mo y）',
        );
    }
  }

  /// 差值。整天按日界算（`2026-11-01T23` → `2026-11-02T01` 记 1 天）。
  static num diff(DateTime a, DateTime b, String unit) {
    final Duration d = b.difference(a);
    switch (unit) {
      case 'ms':
      case 'millisecond':
        return d.inMilliseconds;
      case 's':
      case 'sec':
      case 'second':
      case 'seconds':
        return d.inMilliseconds / 1000.0;
      case 'm':
      case 'min':
      case 'minute':
      case 'minutes':
        return d.inMinutes;
      case 'h':
      case 'hour':
      case 'hours':
        return d.inMinutes / 60.0;
      case 'd':
      case 'day':
      case 'days':
        return _wholeDays(a, b);
      case 'w':
      case 'week':
      case 'weeks':
        return _wholeDays(a, b) / 7.0;
      case 'mo':
      case 'month':
      case 'months':
        return _wholeMonths(a, b);
      case 'y':
      case 'year':
      case 'years':
        return _wholeMonths(a, b) / 12.0;
      default:
        throw ComputeAbort(
          '${ComputeErrorCodes.badArgument}:时间单位 "$unit" 不认识（ms s m h d w mo y）',
        );
    }
  }

  /// `formatDate` 的样式表（只用 ASCII 日序令牌，不引入 locale 与依赖）。
  static String formatWithPattern(DateTime at, String pattern) {
    final StringBuffer out = StringBuffer();
    int i = 0;
    while (i < pattern.length) {
      if (pattern.startsWith('yyyy', i)) {
        out.write(_pad4(at.year));
        i += 4;
      } else if (pattern.startsWith('MM', i)) {
        out.write(_pad2(at.month));
        i += 2;
      } else if (pattern.startsWith('dd', i)) {
        out.write(_pad2(at.day));
        i += 2;
      } else if (pattern.startsWith('HH', i)) {
        out.write(_pad2(at.hour));
        i += 2;
      } else if (pattern.startsWith('mm', i)) {
        out.write(_pad2(at.minute));
        i += 2;
      } else if (pattern.startsWith('ss', i)) {
        out.write(_pad2(at.second));
        i += 2;
      } else if (pattern.startsWith('M', i)) {
        out.write('${at.month}');
        i += 1;
      } else if (pattern.startsWith('d', i)) {
        out.write('${at.day}');
        i += 1;
      } else if (pattern.startsWith('H', i)) {
        out.write('${at.hour}');
        i += 1;
      } else if (pattern.startsWith('D', i)) {
        out.write('${at.weekday}');
        i += 1;
      } else {
        out.write(pattern[i]);
        i += 1;
      }
    }
    return out.toString();
  }

  /// 循环规则 → 下 `count` 个触发点（契约 `12` §12.4.1 的求值算法逐条对应）。
  ///
  /// 只吃规则映射与起点，不吃时钟。`endDate` / `maxOccurrences` 终止，
  /// 并保留 §12.4.1 第 3 条要求的**防死循环护栏**（尝试上限 count+100）。
  static List<String> nextOccurrences(
    Map<Object?, Object?> rule,
    DateTime from,
    int count,
    String who,
  ) {
    final String freq = computeAsString(rule['freq'] ?? rule['frequency'] ?? '', who);
    final int interval = (rule['interval'] as num?)?.toInt() ?? 1;
    if (interval < 1) {
      throw ComputeAbort('${ComputeErrorCodes.badArgument}:$who interval 必须 >= 1');
    }
    if (count < 1 || count > 500) {
      throw ComputeAbort('${ComputeErrorCodes.badArgument}:$who count 需在 1..500');
    }
    final DateTime? end =
        rule['endDate'] == null ? null : parse(rule['endDate'], who);
    final int? maxOccurrences = (rule['maxOccurrences'] as num?)?.toInt();
    final List<int>? weekdays = rule['byWeekday'] == null
        ? null
        : <int>[
            for (final Object? w in computeAsList(rule['byWeekday'], who))
              computeAsNum(w, who).toInt(),
          ];
    final int? byMonthDay = (rule['byMonthDay'] as num?)?.toInt();

    final List<String> out = <String>[];
    DateTime cursor = from;
    int attempts = 0;
    final int attemptCap = count + 100;
    while (out.length < count) {
      attempts++;
      if (attempts > attemptCap) break; // 护栏：§12.4.1 第 3 条，必须保留
      cursor = _step(cursor, freq, interval);
      if (weekdays != null && !weekdays.contains(cursor.weekday)) continue;
      if (byMonthDay != null && cursor.day != byMonthDay) continue;
      if (end != null && cursor.isAfter(end)) break;
      if (maxOccurrences != null && out.length >= maxOccurrences) break;
      out.add(format(cursor));
    }
    return out;
  }

  /// 时区换算：输入串的字段是 [fromOffsetMinutes] 时区的墙上时间，
  /// 输出是 [toOffsetMinutes] 时区下**同一瞬时**的墙上时间。
  static ({String iso, int offsetMinutes}) zoneConvert(
    Object? value,
    int fromOffsetMinutes,
    int toOffsetMinutes,
    String who,
  ) {
    final DateTime asWall = parse(value, who);
    final DateTime instant = asWall.subtract(Duration(minutes: fromOffsetMinutes));
    final DateTime shifted = instant.add(Duration(minutes: toOffsetMinutes));
    return (iso: format(shifted), offsetMinutes: toOffsetMinutes);
  }

  /// 逻辑日判定（契约 `12` §12.4.1：日期归属按逻辑日，不按物理零点）。
  ///
  /// 规则照 §12.4.1：开启且当前时刻早于 `dayStartHour` → 「今天」回退一天。
  static ({String logicalDate, String physicalDate, bool rolledBack}) logicalDay(
    Object? value,
    int dayStartHour,
    bool enabled,
    String who,
  ) {
    final DateTime at = parse(value, who);
    final DateTime physical = DateTime.utc(at.year, at.month, at.day);
    final bool rolledBack = enabled && at.hour < dayStartHour;
    final DateTime logical =
        rolledBack ? physical.subtract(const Duration(days: 1)) : physical;
    return (
      logicalDate: format(logical),
      physicalDate: format(physical),
      rolledBack: rolledBack,
    );
  }

  static DateTime _step(DateTime from, String freq, int interval) {
    switch (freq) {
      case 'daily':
        return _addDays(from, interval);
      case 'weekly':
        return _addDays(from, interval * 7);
      case 'monthly':
        return _addMonths(from, interval);
      case 'yearly':
        return _addMonths(from, interval * 12);
      default:
        throw ComputeAbort(
          '${ComputeErrorCodes.badArgument}:freq "$freq" 不认识'
          '（daily weekly monthly yearly）',
        );
    }
  }

  static DateTime _addDays(DateTime from, int days) => days >= 0
      ? from.add(Duration(days: days))
      : from.subtract(Duration(days: -days));

  static DateTime _addMonths(DateTime from, int months) {
    final int zeroBased = from.month - 1 + months;
    final int yearShift =
        zeroBased >= 0 ? zeroBased ~/ 12 : -(((-zeroBased) + 11) ~/ 12);
    final int year = from.year + yearShift;
    final int month = zeroBased - yearShift * 12 + 1;
    final int lastDay = _daysInMonth(year, month);
    final int day = from.day > lastDay ? lastDay : from.day;
    return DateTime.utc(year, month, day, from.hour, from.minute, from.second);
  }

  static int _daysInMonth(int year, int month) {
    if (month == 2) {
      final bool leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
      return leap ? 29 : 28;
    }
    const List<int> days = <int>[31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
    return days[month - 1];
  }

  static num _wholeDays(DateTime a, DateTime b) {
    final DateTime da = DateTime.utc(a.year, a.month, a.day);
    final DateTime db = DateTime.utc(b.year, b.month, b.day);
    return db.difference(da).inDays;
  }

  static num _wholeMonths(DateTime a, DateTime b) {
    final int sign = b.isBefore(a) ? -1 : 1;
    final DateTime lo = sign > 0 ? a : b;
    final DateTime hi = sign > 0 ? b : a;
    int months = (hi.year - lo.year) * 12 + (hi.month - lo.month);
    if (hi.day < lo.day ||
        (hi.day == lo.day && hi.hour < lo.hour) ||
        (hi.day == lo.day && hi.hour == lo.hour && hi.minute < lo.minute)) {
      months -= 1;
    }
    if (months < 0) months = 0;
    return months * sign;
  }

  /// `T` / `t` / 空格作为日期与时间的分界（取最后一个，避免误吃日期里的 `-`）。
  static int _dateTimeSeparator(String text) {
    for (int i = text.length - 1; i >= 1; i--) {
      final int c = text.codeUnitAt(i);
      if (c == 0x54 || c == 0x74 || c == 0x20) return i;
    }
    return -1;
  }

  static List<int>? _parseDatePart(String part) {
    final List<String> bits = part.split('-');
    if (bits.length != 3) return null;
    final int? y = int.tryParse(bits[0]);
    final int? m = int.tryParse(bits[1]);
    final int? d = int.tryParse(bits[2]);
    if (y == null || m == null || d == null) return null;
    if (y < 1 || m < 1 || m > 12 || d < 1 || d > 31) return null;
    return <int>[y, m, d];
  }

  static List<int>? _parseTimePart(String part) {
    String body = part;
    for (int i = 0; i < body.length; i++) {
      final int c = body.codeUnitAt(i);
      if (c == 0x5A || c == 0x7A || c == 0x2B || c == 0x2D) {
        body = body.substring(0, i);
        break;
      }
    }
    final List<String> bits = body.split(':');
    if (bits.isEmpty || bits.length > 3) return null;
    final int? h = int.tryParse(bits[0]);
    final int? mi = bits.length > 1 ? int.tryParse(bits[1]) : 0;
    final int? s = bits.length > 2 ? int.tryParse(bits[2]) : 0;
    if (h == null || mi == null || s == null) return null;
    if (h > 23 || mi > 59 || s > 59) return null;
    return <int>[h, mi, s];
  }

  /// 尾部的 `Z` / `+08:00` / `-0500` → 偏移分钟；无标记返回 0（按墙上时间处理）。
  static int _parseZoneOffset(String text) {
    final int len = text.length;
    if (len == 0) return 0;
    if (text.codeUnitAt(len - 1) == 0x5A || text.codeUnitAt(len - 1) == 0x7A) {
      return 0;
    }
    for (int i = len - 6; i < len; i++) {
      if (i <= 0) break;
      final int c = text.codeUnitAt(i);
      if (c != 0x2B && c != 0x2D) continue;
      final String rest = text.substring(i + 1).replaceAll(':', '');
      if (rest.length != 4) continue;
      final int? hh = int.tryParse(rest.substring(0, 2));
      final int? mm = int.tryParse(rest.substring(2));
      if (hh == null || mm == null) continue;
      final int minutes = hh * 60 + mm;
      return c == 0x2D ? -minutes : minutes;
    }
    return 0;
  }

  static int _intField(Map<Object?, Object?> map, String key, String who) {
    final int? v = _optIntField(map, key);
    if (v == null) {
      throw ComputeAbort('${ComputeErrorCodes.badArgument}:$who 日期映射缺字段 $key');
    }
    return v;
  }

  static int? _optIntField(Map<Object?, Object?> map, String key) {
    final Object? raw = map[key];
    if (raw == null) return null;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw.toString());
  }
}

String _pad2(int v) => v < 10 ? '0$v' : '$v';

String _pad4(int v) {
  final String s = '$v';
  if (s.length >= 4) return s;
  return '0' * (4 - s.length) + s;
}

String _clampText(String text) =>
    text.length <= 40 ? text : '${text.substring(0, 40)}…';

// ---------------------------------------------------------------------------
// 函数表
// ---------------------------------------------------------------------------

/// 预置函数库。
///
/// 这张表是**闭集**：模型只能调这里的函数。名字、参数个数、说明都进 T6 的
/// spec 描述（见 `compute.dart`），改一条要同步改测试（`compute_test.dart`
/// 断言清单不漂移）。
final class ComputeLibrary {
  ComputeLibrary._();

  static final Map<String, ComputeBuiltin> byName = <String, ComputeBuiltin>{
    for (final ComputeBuiltin b in entries) b.name: b,
  };

  /// 函数签名清单（按名字排序，进 spec 描述）。
  static List<String> get docs {
    final List<ComputeBuiltin> sorted = <ComputeBuiltin>[...entries]
      ..sort((ComputeBuiltin a, ComputeBuiltin b) => a.name.compareTo(b.name));
    return <String>[for (final ComputeBuiltin b in sorted) b.arityDoc];
  }

  static List<ComputeBuiltin> get entries => <ComputeBuiltin>[
        // ---- 日期与时间（全部确定性：只吃入参，不吃时钟）----
        _b(
          'dateAdd',
          2,
          3,
          'dateAdd(从, 数量, 单位=days) -> ISO 串；单位 ms s m h d w mo y',
          (ComputeSink sink, List<Object?> args) => ComputeDates.format(
                ComputeDates.add(
                  ComputeDates.parse(args[0], 'dateAdd'),
                  computeAsNum(args[1], 'dateAdd 数量').toInt(),
                  args.length > 2
                      ? computeAsString(args[2], 'dateAdd 单位')
                      : 'days',
                ),
              ),
        ),
        _b(
          'dateDiff',
          2,
          3,
          'dateDiff(起, 止, 单位=hours) -> 数字（整天按日界算）',
          (ComputeSink sink, List<Object?> args) => ComputeDates.diff(
                ComputeDates.parse(args[0], 'dateDiff 起'),
                ComputeDates.parse(args[1], 'dateDiff 止'),
                args.length > 2
                    ? computeAsString(args[2], 'dateDiff 单位')
                    : 'hours',
              ),
        ),
        _b(
          'formatDate',
          1,
          2,
          'formatDate(日期[, 样式]) -> 文本；样式令牌 yyyy MM dd HH mm ss M d H D',
          (ComputeSink sink, List<Object?> args) => args.length > 1
              ? ComputeDates.formatWithPattern(
                  ComputeDates.parse(args[0], 'formatDate'),
                  computeAsString(args[1], 'formatDate 样式'),
                )
              : ComputeDates.format(ComputeDates.parse(args[0], 'formatDate')),
        ),
        _b(
          'dateParts',
          1,
          1,
          'dateParts(日期) -> {y,m,d,h,mi,s,weekday,iso}',
          (ComputeSink sink, List<Object?> args) {
            final DateTime at = ComputeDates.parse(args[0], 'dateParts');
            return <String, Object?>{
              'y': at.year,
              'm': at.month,
              'd': at.day,
              'h': at.hour,
              'mi': at.minute,
              's': at.second,
              'weekday': at.weekday,
              'iso': ComputeDates.format(at),
            };
          },
        ),
        _b(
          'overlaps',
          4,
          4,
          'overlaps(起A, 止A, 起B, 止B) -> 布尔（半开区间 [起,止)）',
          (ComputeSink sink, List<Object?> args) {
            final DateTime aS = ComputeDates.parse(args[0], 'overlaps 起A');
            final DateTime aE = ComputeDates.parse(args[1], 'overlaps 止A');
            final DateTime bS = ComputeDates.parse(args[2], 'overlaps 起B');
            final DateTime bE = ComputeDates.parse(args[3], 'overlaps 止B');
            return aS.isBefore(bE) && bS.isBefore(aE);
          },
        ),
        _b(
          'rangeIntersect',
          4,
          4,
          'rangeIntersect(起A, 止A, 起B, 止B) -> [起,止] 或 null',
          (ComputeSink sink, List<Object?> args) {
            final DateTime aS = ComputeDates.parse(args[0], 'rangeIntersect 起A');
            final DateTime aE = ComputeDates.parse(args[1], 'rangeIntersect 止A');
            final DateTime bS = ComputeDates.parse(args[2], 'rangeIntersect 起B');
            final DateTime bE = ComputeDates.parse(args[3], 'rangeIntersect 止B');
            final DateTime start = aS.isAfter(bS) ? aS : bS;
            final DateTime end = aE.isBefore(bE) ? aE : bE;
            if (!start.isBefore(end)) return null;
            return <Object?>[
              ComputeDates.format(start),
              ComputeDates.format(end),
            ];
          },
        ),
        _b(
          'nextOccurrence',
          2,
          3,
          'nextOccurrence({freq,interval,byWeekday,byMonthDay,endDate,maxOccurrences}, '
              '起[, 条数=1]) -> [ISO 串…]',
          (ComputeSink sink, List<Object?> args) {
            final Map<Object?, Object?> rule =
                computeAsMap(args[0], 'nextOccurrence 规则');
            final DateTime from = ComputeDates.parse(args[1], 'nextOccurrence 起');
            final int count = args.length > 2
                ? computeAsNum(args[2], 'nextOccurrence 条数').toInt()
                : 1;
            sink.burn(count);
            return ComputeDates.nextOccurrences(rule, from, count, 'nextOccurrence');
          },
        ),
        _b(
          'logicalDay',
          1,
          3,
          'logicalDay(时刻[, dayStartHour=9][, 开启=true]) -> '
              '{logicalDate,physicalDate,rolledBack}',
          (ComputeSink sink, List<Object?> args) {
            final int dayStartHour = args.length > 1
                ? computeAsNum(args[1], 'logicalDay dayStartHour').toInt()
                : 9;
            final bool enabled = args.length > 2 ? computeTruthy(args[2]) : true;
            final ({bool rolledBack, String logicalDate, String physicalDate}) r =
                ComputeDates.logicalDay(args[0], dayStartHour, enabled, 'logicalDay');
            return <String, Object?>{
              'logicalDate': r.logicalDate,
              'physicalDate': r.physicalDate,
              'rolledBack': r.rolledBack,
            };
          },
        ),
        _b(
          'tzConvert',
          2,
          3,
          'tzConvert(时刻, 来源偏移分钟[, 目标偏移分钟=0]) -> {iso,offsetMinutes}',
          (ComputeSink sink, List<Object?> args) {
            final int fromOffset =
                computeAsNum(args[1], 'tzConvert 来源偏移').toInt();
            final int toOffset = args.length > 2
                ? computeAsNum(args[2], 'tzConvert 目标偏移').toInt()
                : 0;
            final ({String iso, int offsetMinutes}) r =
                ComputeDates.zoneConvert(args[0], fromOffset, toOffset, 'tzConvert');
            return <String, Object?>{
              'iso': r.iso,
              'offsetMinutes': r.offsetMinutes,
            };
          },
        ),

        // ---- 装箱 ----
        _b(
          'fitIntoSlots',
          2,
          3,
          'fitIntoSlots([{id,minutes,purpose,splittable}], '
              '[{day,start,minutes,purpose}][, strategy=largestFirst|given]) '
              '-> {assignments,dayTotals,unscheduled,finishDay,daysUsed,…}',
          (ComputeSink sink, List<Object?> args) => _fitIntoSlots(
                sink,
                args[0],
                args[1],
                args.length > 2
                    ? computeAsString(args[2], 'fitIntoSlots strategy')
                    : 'largestFirst',
              ),
        ),

        // ---- 聚合 ----
        _b(
          'sum',
          1,
          2,
          'sum(列表[, 取数字段]) -> 数字',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'sum', sink);
            final String? key =
                args.length > 1 ? computeAsString(args[1], 'sum 字段') : null;
            double total = 0;
            for (final Object? element in list) {
              sink.burn(1);
              total += computeAsNum(_fieldOf(element, key) ?? 0, 'sum').toDouble();
            }
            return _numOut(total);
          },
        ),
        _b(
          'avg',
          1,
          2,
          'avg(列表[, 取数字段]) -> 数字（空列表返回 null）',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'avg', sink);
            if (list.isEmpty) return null;
            final String? key =
                args.length > 1 ? computeAsString(args[1], 'avg 字段') : null;
            double total = 0;
            for (final Object? element in list) {
              sink.burn(1);
              total += computeAsNum(_fieldOf(element, key) ?? 0, 'avg').toDouble();
            }
            return total / list.length;
          },
        ),
        _b(
          'groupBy',
          2,
          2,
          'groupBy(列表, 分组字段) -> {键: [元素…]}（按键首次出现顺序）',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'groupBy', sink);
            final String key = computeAsString(args[1], 'groupBy 字段');
            final Map<String, Object?> out = <String, Object?>{};
            for (final Object? element in list) {
              sink.burn(1);
              final String groupKey = computeText(_fieldOf(element, key));
              final List<Object?>? bucket = out[groupKey] as List<Object?>?;
              if (bucket == null) {
                final List<Object?> created = <Object?>[element];
                sink.guardCollection(1);
                out[groupKey] = created;
              } else {
                sink.guardCollection(bucket.length + 1);
                bucket.add(element);
              }
            }
            sink.guardCollection(out.length);
            return out;
          },
        ),
        _b(
          'count',
          1,
          2,
          'count(列表[, 条件函数]) -> 数字',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'count', sink);
            if (args.length < 2) return list.length;
            int hits = 0;
            for (final Object? element in list) {
              sink.burn(2);
              if (computeTruthy(sink.apply(args[1], <Object?>[element]))) hits++;
            }
            return hits;
          },
        ),
        _b(
          'min',
          1,
          null,
          'min(列表 或 若干值) -> 最小值',
          (ComputeSink sink, List<Object?> args) => _extreme(args, true),
        ),
        _b(
          'max',
          1,
          null,
          'max(列表 或 若干值) -> 最大值',
          (ComputeSink sink, List<Object?> args) => _extreme(args, false),
        ),
        _b(
          'sort',
          1,
          3,
          'sort(列表[, 排序字段][, 降序=true]) -> 新列表（等值保原序）',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'sort', sink);
            final String? key = args.length > 1 && args[1] != null
                ? computeAsString(args[1], 'sort 字段')
                : null;
            final bool descending = args.length > 2 && computeTruthy(args[2]);
            // 带序号排序：Dart 的 sort 不稳定，序号兜住确定性。
            final List<Object?> tagged = <Object?>[
              for (int i = 0; i < list.length; i++) <Object?>[list[i], i],
            ];
            tagged.sort((Object? a, Object? b) {
              sink.burn(1);
              final List<Object?> pa = a! as List<Object?>;
              final List<Object?> pb = b! as List<Object?>;
              final int byValue = _compareValues(
                _fieldOf(pa[0], key),
                _fieldOf(pb[0], key),
              );
              if (byValue != 0) return descending ? -byValue : byValue;
              return (pa[1]! as int).compareTo(pb[1]! as int);
            });
            return <Object?>[for (final Object? p in tagged) (p! as List<Object?>)[0]];
          },
        ),
        _b(
          'reverse',
          1,
          1,
          'reverse(列表) -> 新列表',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'reverse', sink);
            return <Object?>[...list.reversed];
          },
        ),
        _b(
          'unique',
          1,
          2,
          'unique(列表[, 去重字段]) -> 新列表（保首次顺序）',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'unique', sink);
            final String? key =
                args.length > 1 ? computeAsString(args[1], 'unique 字段') : null;
            final List<Object?> out = <Object?>[];
            final Set<String> seen = <String>{};
            for (final Object? element in list) {
              sink.burn(1);
              final String mark = computeText(_fieldOf(element, key));
              if (seen.add(mark)) {
                sink.guardCollection(out.length + 1);
                out.add(element);
              }
            }
            return out;
          },
        ),
        _b(
          'map',
          2,
          2,
          'map(列表, fn(元素)) -> 新列表',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'map', sink);
            final List<Object?> out = <Object?>[];
            for (final Object? element in list) {
              sink.burn(2);
              sink.guardCollection(out.length + 1);
              out.add(sink.apply(args[1], <Object?>[element]));
            }
            return out;
          },
        ),
        _b(
          'filter',
          2,
          2,
          'filter(列表, fn(元素)) -> 保留真值项',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'filter', sink);
            final List<Object?> out = <Object?>[];
            for (final Object? element in list) {
              sink.burn(2);
              if (computeTruthy(sink.apply(args[1], <Object?>[element]))) {
                sink.guardCollection(out.length + 1);
                out.add(element);
              }
            }
            return out;
          },
        ),
        _b(
          'reduce',
          2,
          3,
          'reduce(列表, fn(累计, 元素)[, 初值]) -> 累计值',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'reduce', sink);
            final bool hasSeed = args.length > 2;
            Object? acc = hasSeed
                ? args[2]
                : (list.isEmpty ? null : list.first);
            for (int i = hasSeed ? 0 : 1; i < list.length; i++) {
              sink.burn(2);
              acc = sink.apply(args[1], <Object?>[acc, list[i]]);
            }
            return acc;
          },
        ),
        _b(
          'any',
          2,
          2,
          'any(列表, fn(元素)) -> 布尔',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'any', sink);
            for (final Object? element in list) {
              sink.burn(2);
              if (computeTruthy(sink.apply(args[1], <Object?>[element]))) return true;
            }
            return false;
          },
        ),
        _b(
          'all',
          2,
          2,
          'all(列表, fn(元素)) -> 布尔',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'all', sink);
            for (final Object? element in list) {
              sink.burn(2);
              if (!computeTruthy(sink.apply(args[1], <Object?>[element]))) {
                return false;
              }
            }
            return true;
          },
        ),

        // ---- 容器与文本 ----
        _b(
          'len',
          1,
          1,
          'len(列表|映射|字符串) -> 数字',
          (ComputeSink sink, List<Object?> args) {
            final Object? v = args[0];
            if (v is List<Object?>) return v.length;
            if (v is Map<Object?, Object?>) return v.length;
            if (v is String) return v.length;
            if (v == null) return 0;
            throw ComputeAbort(
              '${ComputeErrorCodes.typeError}:len 不支持 ${v.runtimeType}',
            );
          },
        ),
        _b(
          'range',
          1,
          3,
          'range(n) / range(起, 止[, 步长]) -> 整数列表',
          (ComputeSink sink, List<Object?> args) {
            int start = 0;
            int stop;
            int step = 1;
            if (args.length == 1) {
              stop = computeAsNum(args[0], 'range').toInt();
            } else {
              start = computeAsNum(args[0], 'range 起').toInt();
              stop = computeAsNum(args[1], 'range 止').toInt();
              step = args.length > 2
                  ? computeAsNum(args[2], 'range 步长').toInt()
                  : 1;
            }
            if (step == 0) {
              throw const ComputeAbort(
                '${ComputeErrorCodes.badArgument}:range 步长不能为 0',
              );
            }
            final int span = step > 0 ? stop - start : start - stop;
            final int size = span <= 0 ? 0 : (span / step).ceil();
            sink.guardCollection(size);
            final List<Object?> out = <Object?>[];
            int cursor = start;
            while (out.length < size) {
              out.add(cursor);
              cursor += step;
              sink.burn(1);
            }
            return out;
          },
        ),
        _b(
          'keys',
          1,
          1,
          'keys(映射) -> [键…]（插入序）',
          (ComputeSink sink, List<Object?> args) {
            final Map<Object?, Object?> m = computeAsMap(args[0], 'keys');
            sink.guardCollection(m.length);
            return <Object?>[...m.keys];
          },
        ),
        _b(
          'values',
          1,
          1,
          'values(映射) -> [值…]（插入序）',
          (ComputeSink sink, List<Object?> args) {
            final Map<Object?, Object?> m = computeAsMap(args[0], 'values');
            sink.guardCollection(m.length);
            return <Object?>[...m.values];
          },
        ),
        _b(
          'entries',
          1,
          1,
          'entries(映射) -> [[键, 值]…]（插入序）',
          (ComputeSink sink, List<Object?> args) {
            final Map<Object?, Object?> m = computeAsMap(args[0], 'entries');
            sink.guardCollection(m.length);
            return <Object?>[
              for (final MapEntry<Object?, Object?> e in m.entries) <Object?>[e.key, e.value],
            ];
          },
        ),
        _b(
          'push',
          2,
          null,
          'push(列表, 值…) 就地追加，返回该列表',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _requireMutableList(args[0], 'push');
            sink.guardCollection(list.length + args.length - 1);
            for (int i = 1; i < args.length; i++) {
              list.add(args[i]);
              sink.burn(1);
            }
            return list;
          },
        ),
        _b(
          'concat',
          1,
          null,
          'concat(列表…) -> 新列表',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> out = <Object?>[];
            for (final Object? arg in args) {
              final List<Object?> part = _argList(arg, 'concat', sink);
              sink.guardCollection(out.length + part.length);
              out.addAll(part);
              sink.burn(part.length);
            }
            return out;
          },
        ),
        _b(
          'contains',
          2,
          2,
          'contains(列表|映射|字符串, 值) -> 布尔',
          (ComputeSink sink, List<Object?> args) {
            final Object? container = args[0];
            final Object? needle = args[1];
            if (container is List<Object?>) {
              for (final Object? element in container) {
                sink.burn(1);
                if (computeEquals(element, needle)) return true;
              }
              return false;
            }
            if (container is Map<Object?, Object?>) {
              for (final Object? key in container.keys) {
                sink.burn(1);
                if (computeEquals(key, needle)) return true;
              }
              return false;
            }
            if (container is String && needle is String) {
              sink.guardString(container.length);
              return container.contains(needle);
            }
            throw const ComputeAbort(
              '${ComputeErrorCodes.typeError}:contains 参数类型不符',
            );
          },
        ),
        _b(
          'at',
          2,
          3,
          'at(列表|映射, 下标或键[, 缺省值]) -> 值',
          (ComputeSink sink, List<Object?> args) {
            final Object? container = args[0];
            final Object? index = args[1];
            final Object? fallback = args.length > 2 ? args[2] : null;
            if (container is List<Object?>) {
              final int? at =
                  computeNormalizeIndex(index, container.length, 'at');
              return at == null ? fallback : container[at];
            }
            if (container is Map<Object?, Object?>) {
              return container.containsKey(index) ? container[index] : fallback;
            }
            if (container is String) {
              final int? at =
                  computeNormalizeIndex(index, container.length, 'at');
              if (at == null) return fallback;
              return String.fromCharCode(container.runes.elementAt(at));
            }
            return fallback;
          },
        ),
        _b(
          'slice',
          2,
          3,
          'slice(列表|字符串, 起[, 止]) -> 同类型片段',
          (ComputeSink sink, List<Object?> args) {
            final Object? source = args[0];
            final int length = source is List<Object?>
                ? source.length
                : (source is String ? source.length : 0);
            int from = computeAsNum(args[1], 'slice 起').toInt();
            int to = args.length > 2
                ? computeAsNum(args[2], 'slice 止').toInt()
                : length;
            if (from < 0) from += length;
            if (to < 0) to += length;
            final int lo = from.clamp(0, length);
            final int hi = to < lo ? lo : to.clamp(lo, length);
            if (source is List<Object?>) {
              final List<Object?> out = <Object?>[...source.sublist(lo, hi)];
              sink.guardCollection(out.length);
              return out;
            }
            if (source is String) return source.substring(lo, hi);
            throw ComputeAbort(
              '${ComputeErrorCodes.typeError}:slice 不支持 ${source.runtimeType}',
            );
          },
        ),
        _b(
          'pluck',
          2,
          2,
          'pluck(列表, 字段) -> [字段值…]',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'pluck', sink);
            final String key = computeAsString(args[1], 'pluck 字段');
            final List<Object?> out = <Object?>[];
            for (final Object? element in list) {
              sink.burn(1);
              out.add(_fieldOf(element, key));
            }
            return out;
          },
        ),
        _b(
          'join',
          1,
          2,
          'join(列表[, 分隔符="、"]) -> 文本',
          (ComputeSink sink, List<Object?> args) {
            final List<Object?> list = _argList(args[0], 'join', sink);
            final String sep =
                args.length > 1 ? computeAsString(args[1], 'join 分隔符') : '、';
            final StringBuffer buf = StringBuffer();
            for (int i = 0; i < list.length; i++) {
              sink.burn(1);
              if (i > 0) buf.write(sep);
              buf.write(computeText(list[i]));
              sink.guardString(buf.length);
            }
            return buf.toString();
          },
        ),
        _b(
          'split',
          1,
          2,
          'split(文本[, 分隔符=","]) -> [片段…]',
          (ComputeSink sink, List<Object?> args) {
            final String text = computeAsString(args[0], 'split');
            sink.guardString(text.length);
            final String sep =
                args.length > 1 ? computeAsString(args[1], 'split 分隔符') : ',';
            final List<String> parts =
                sep.isEmpty ? <String>[...text.split('')] : text.split(sep);
            sink.guardCollection(parts.length);
            return <Object?>[...parts];
          },
        ),
        _b(
          'str',
          1,
          1,
          'str(任意值) -> 文本',
          (ComputeSink sink, List<Object?> args) {
            final String out = computeText(args[0]);
            sink.guardString(out.length);
            return out;
          },
        ),
        _b(
          'num',
          1,
          1,
          'num(值) -> 数字（不可转换报 type_error）',
          (ComputeSink sink, List<Object?> args) =>
              computeAsNum(args[0], 'num'),
        ),
        _b(
          'typeOf',
          1,
          1,
          'typeOf(值) -> number|string|bool|null|list|map|fn',
          (ComputeSink sink, List<Object?> args) => _typeName(args[0]),
        ),

        // ---- 数学 ----
        _b(
          'round',
          1,
          2,
          'round(数[, 小数位=0])（.5 远离 0）',
          (ComputeSink sink, List<Object?> args) {
            final num v = computeAsNum(args[0], 'round');
            final int digits = args.length > 1
                ? computeAsNum(args[1], 'round 小数位').toInt()
                : 0;
            if (digits < 0 || digits > 9) {
              throw const ComputeAbort(
                '${ComputeErrorCodes.badArgument}:round 小数位需在 0..9',
              );
            }
            final double factor = _pow10(digits);
            final double scaled = v * factor;
            final double rounded = scaled >= 0
                ? (scaled + 0.5).floorToDouble()
                : (scaled - 0.5).ceilToDouble();
            final double out = rounded / factor;
            return digits == 0 ? out.round() : out;
          },
        ),
        _b(
          'floor',
          1,
          1,
          'floor(数)',
          (ComputeSink sink, List<Object?> args) =>
              computeAsNum(args[0], 'floor').floor(),
        ),
        _b(
          'ceil',
          1,
          1,
          'ceil(数)',
          (ComputeSink sink, List<Object?> args) =>
              computeAsNum(args[0], 'ceil').ceil(),
        ),
        _b(
          'abs',
          1,
          1,
          'abs(数)',
          (ComputeSink sink, List<Object?> args) =>
              computeAsNum(args[0], 'abs').abs(),
        ),
        _b(
          'intDiv',
          2,
          2,
          'intDiv(被除数, 除数) -> 整数商',
          (ComputeSink sink, List<Object?> args) {
            final num divisor = computeAsNum(args[1], 'intDiv 除数');
            if (divisor == 0) {
              throw const ComputeAbort(
                '${ComputeErrorCodes.badArgument}:intDiv 除数为 0',
              );
            }
            return computeAsNum(args[0], 'intDiv 被除数') ~/ divisor;
          },
        ),
        _b(
          'clamp',
          3,
          3,
          'clamp(数, 下限, 上限)',
          (ComputeSink sink, List<Object?> args) {
            final num v = computeAsNum(args[0], 'clamp 值');
            final num low = computeAsNum(args[1], 'clamp 下限');
            final num high = computeAsNum(args[2], 'clamp 上限');
            if (low > high) {
              throw const ComputeAbort(
                '${ComputeErrorCodes.badArgument}:clamp 下限大于上限',
              );
            }
            if (v < low) return low;
            if (v > high) return high;
            return v;
          },
        ),

        // ---- 草稿 ----
        _b(
          'log',
          1,
          null,
          'log(文本…) 写进草稿（不进结果）',
          (ComputeSink sink, List<Object?> args) {
            final StringBuffer buf = StringBuffer('脚本草稿: ');
            for (final Object? arg in args) {
              buf.write(computeText(arg));
              buf.write(' ');
            }
            final String out = buf.toString().trimRight();
            sink.guardString(out.length);
            sink.note(out);
            return null;
          },
        ),
      ];

  static ComputeBuiltin _b(
    String name,
    int minArgs,
    int? maxArgs,
    String doc,
    Object? Function(ComputeSink sink, List<Object?> args) fn,
  ) =>
      ComputeBuiltin(
        name: name,
        minArgs: minArgs,
        maxArgs: maxArgs,
        arityDoc: doc,
        fn: fn,
      );
}

// ---------------------------------------------------------------------------
// 装箱实现
// ---------------------------------------------------------------------------

/// 贪心装箱。
///
/// 语义（写死在这里，测试按它断言）：
/// - `items`：`[{id, minutes, purpose?, splittable?}]`，也接受纯数字（补 id `item1…`）；
/// - `slots`：`[{day, minutes, start?, purpose?}]`，按**给定的时间顺序**扫描，
///   也接受纯数字（补 day 为槽位序号）；
/// - `strategy`：`largestFirst`（默认，按 minutes 降序、等长保原序）或 `given`（按给定优先级）；
/// - 用途匹配：`item.purpose` 为空只能进 `purpose` 也为空的槽，非空时必须相等——
///   「每天留 1 小时做题」就是给那一段打 purpose 实现的；
/// - 不可拆项必须整块进同一个槽；可拆项按槽序吃剩余容量；
/// - 每一次**因容量不足被跳过的候选**写进草稿（契约：草稿含被淘汰的候选方案）。
Map<String, Object?> _fitIntoSlots(
  ComputeSink sink,
  Object? itemsArg,
  Object? slotsArg,
  String strategy,
) {
  const double eps = 0.000001;
  if (strategy != 'largestFirst' && strategy != 'given') {
    throw ComputeAbort(
      '${ComputeErrorCodes.badArgument}:strategy "$strategy" 不认识'
      '（largestFirst | given）',
    );
  }
  final List<Object?> rawItems = _argList(itemsArg, 'fitIntoSlots items', sink);
  final List<Object?> rawSlots = _argList(slotsArg, 'fitIntoSlots slots', sink);
  sink.guardCollection(rawItems.length);
  sink.guardCollection(rawSlots.length);

  final List<_PackItem> items = <_PackItem>[];
  for (int i = 0; i < rawItems.length; i++) {
    final Object? element = rawItems[i];
    if (element is Map<Object?, Object?>) {
      items.add(
        _PackItem(
          order: i,
          id: element['id'] == null ? 'item${i + 1}' : computeText(element['id']),
          minutes: computeAsNum(element['minutes'] ?? 0, 'fitIntoSlots minutes')
              .toDouble(),
          purpose:
              element['purpose'] == null ? null : computeText(element['purpose']),
          splittable: computeTruthy(element['splittable'] ?? false),
        ),
      );
    } else if (element is num) {
      items.add(
        _PackItem(
          order: i,
          id: 'item${i + 1}',
          minutes: element.toDouble(),
          purpose: null,
          splittable: false,
        ),
      );
    } else {
      throw ComputeAbort(
        '${ComputeErrorCodes.typeError}:fitIntoSlots 第 $i 项既不是映射也不是数字',
      );
    }
  }

  final List<_PackSlot> slots = <_PackSlot>[];
  for (int i = 0; i < rawSlots.length; i++) {
    final Object? element = rawSlots[i];
    if (element is Map<Object?, Object?>) {
      slots.add(
        _PackSlot(
          index: i,
          label: element['day'] == null ? '$i' : computeText(element['day']),
          start: element['start'] == null ? null : computeText(element['start']),
          purpose:
              element['purpose'] == null ? null : computeText(element['purpose']),
          remaining:
              computeAsNum(element['minutes'] ?? 0, 'fitIntoSlots minutes')
                  .toDouble(),
        ),
      );
    } else if (element is num) {
      slots.add(
        _PackSlot(
          index: i,
          label: '$i',
          start: null,
          purpose: null,
          remaining: element.toDouble(),
        ),
      );
    } else {
      throw ComputeAbort(
        '${ComputeErrorCodes.typeError}:fitIntoSlots 第 $i 个槽既不是映射也不是数字',
      );
    }
  }

  if (strategy == 'largestFirst') {
    items.sort((_PackItem a, _PackItem b) {
      final int byLength = b.minutes.compareTo(a.minutes);
      return byLength != 0 ? byLength : a.order.compareTo(b.order);
    });
    sink.note(
      'fitIntoSlots 装载顺序($strategy)：'
          '${items.map((_PackItem i) => i.id).join(' ')}',
    );
  }

  final List<Map<String, Object?>> assignments = <Map<String, Object?>>[];
  final List<Map<String, Object?>> unscheduled = <Map<String, Object?>>[];
  final Map<String, Object?> dayTotals = <String, Object?>{};
  double placed = 0;
  int traceNotes = 0;

  for (final _PackItem item in items) {
    sink.burn(1 + slots.length);
    if (item.minutes <= 0) {
      unscheduled.add(<String, Object?>{
        'id': item.id,
        'reason': 'minutes_not_positive',
        'minutesRemaining': _numOut(item.minutes),
      });
      continue;
    }
    double remaining = item.minutes;
    bool placedAny = false;
    for (final _PackSlot slot in slots) {
      if (remaining <= eps) break;
      if (!slot.matchesPurpose(item.purpose)) continue;
      if (slot.remaining <= eps) continue;
      final bool enough = slot.remaining + eps >= item.minutes;
      if (!enough && !item.splittable) {
        if (traceNotes < kComputePackTraceCap) {
          traceNotes++;
          sink.note(
            'fitIntoSlots 淘汰候选 ${item.id} → ${slot.label}#${slot.index}'
            '（剩 ${_numOut(slot.remaining)} < 需 ${_numOut(item.minutes)}）',
          );
        }
        continue;
      }
      final double take = remaining < slot.remaining ? remaining : slot.remaining;
      slot.remaining -= take;
      remaining -= take;
      placed += take;
      placedAny = true;
      assignments.add(<String, Object?>{
        'id': item.id,
        'day': slot.label,
        'slotIndex': slot.index,
        if (slot.start != null) 'slotStart': slot.start,
        'minutes': _numOut(take),
        if (item.purpose != null) 'purpose': item.purpose,
      });
      dayTotals[slot.label] = _numOut(
        (dayTotals[slot.label] as num? ?? 0) + take,
      );
      if (traceNotes < kComputePackTraceCap) {
        traceNotes++;
        sink.note(
          'fitIntoSlots 装进 ${item.id} → ${slot.label}#${slot.index} '
          '${_numOut(take)} 分钟（槽剩 ${_numOut(slot.remaining)}）',
        );
      }
      if (!item.splittable) break;
    }
    if (remaining > eps) {
      unscheduled.add(<String, Object?>{
        'id': item.id,
        'reason': placedAny ? 'partial' : 'no_fit',
        'minutesRemaining': _numOut(remaining),
      });
    }
  }

  String? finishDay;
  int lastSlot = -1;
  for (final Map<String, Object?> a in assignments) {
    final int idx = a['slotIndex']! as int;
    if (idx > lastSlot) {
      lastSlot = idx;
      finishDay = a['day']! as String;
    }
  }
  final Set<String> daysUsed = <String>{
    for (final Map<String, Object?> a in assignments) a['day']! as String,
  };
  final double demand =
      items.fold<double>(0, (double s, _PackItem i) => s + i.minutes);

  return <String, Object?>{
    'assignments': assignments,
    'dayTotals': dayTotals,
    'unscheduled': unscheduled,
    'finishDay': finishDay,
    'daysUsed': daysUsed.length,
    'placedMinutes': _numOut(placed),
    'totalMinutes': _numOut(demand),
    'slotRemaining': <Object?>[
      for (final _PackSlot slot in slots)
        <String, Object?>{
          'day': slot.label,
          'index': slot.index,
          'remaining': _numOut(slot.remaining),
        },
    ],
  };
}

/// 装箱草稿的条数上限（超了继续算，只是不再逐条写草稿）。
const int kComputePackTraceCap = 240;

final class _PackItem {
  _PackItem({
    required this.order,
    required this.id,
    required this.minutes,
    required this.purpose,
    required this.splittable,
  });

  final int order;
  final String id;
  final double minutes;
  final String? purpose;
  final bool splittable;
}

final class _PackSlot {
  _PackSlot({
    required this.index,
    required this.label,
    required this.start,
    required this.purpose,
    required this.remaining,
  });

  final int index;
  final String label;
  final String? start;
  final String? purpose;
  double remaining;

  bool matchesPurpose(String? want) =>
      want == null ? purpose == null : purpose == want;
}

// ---------------------------------------------------------------------------
// 库内共享的小工具
// ---------------------------------------------------------------------------

/// 参数必须是列表；同时把它计入集合长度上限。
List<Object?> _argList(Object? value, String who, ComputeSink sink) {
  final List<Object?> list = computeAsList(value, who);
  sink.guardCollection(list.length);
  return list;
}

/// 需要就地修改的列表（`push`）。映射与文本不可改，直接拒。
List<Object?> _requireMutableList(Object? value, String who) {
  if (value is List<Object?>) return value;
  throw ComputeAbort(
    '${ComputeErrorCodes.readOnlyValue}:$who 需要可变的列表，实到 ${value.runtimeType}',
  );
}

/// 取字段：映射按键，列表按下标，其余为 null。
Object? _fieldOf(Object? element, String? key) {
  if (key == null) return element;
  if (element is Map<Object?, Object?>) return element[key];
  if (element is List<Object?>) {
    final int? at = int.tryParse(key);
    if (at != null) {
      final int index = at < 0 ? at + element.length : at;
      if (index >= 0 && index < element.length) return element[index];
    }
    return null;
  }
  return null;
}

Object? _extreme(List<Object?> args, bool wantMin) {
  final List<Object?> pool =
      args.length == 1 && args[0] is List<Object?>
          ? args[0]! as List<Object?>
          : args;
  if (pool.isEmpty) return null;
  Object? best = pool.first;
  for (final Object? candidate in pool) {
    final int order = _compareValues(candidate, best);
    if (wantMin ? order < 0 : order > 0) best = candidate;
  }
  return best;
}

/// 通用比较：数字 < 文本按各自序，null 最小，其余按文本。
int _compareValues(Object? a, Object? b) {
  if (a == null && b == null) return 0;
  if (a == null) return -1;
  if (b == null) return 1;
  if (a is num && b is num) return a.compareTo(b);
  if (a is String && b is String) return a.compareTo(b);
  return computeText(a).compareTo(computeText(b));
}

String _typeName(Object? value) {
  if (value == null) return 'null';
  if (value is bool) return 'bool';
  if (value is num) return 'number';
  if (value is String) return 'string';
  if (value is List<Object?>) return 'list';
  if (value is Map<Object?, Object?>) return 'map';
  if (value is ComputeCallableValue) return 'fn';
  return value.runtimeType.toString();
}

/// 整数化输出：装箱的分钟都是整数，别让结果里出现 `120.0`。
num _numOut(double value) =>
    value == value.roundToDouble() && value.abs() < 1e15
        ? value.round()
        : value;

double _pow10(int digits) {
  double out = 1;
  for (int i = 0; i < digits; i++) {
    out *= 10;
  }
  return out;
}
