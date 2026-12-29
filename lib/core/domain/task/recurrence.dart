import 'dart:convert';
import 'dart:math' show min;

/// 「不循环」在 `tasks.recurrence` 列里的字面值（建表默认值）。
///
/// **唯一取值处**：解析与建表/表单写入都引用它，避免字面量散落。
const String kRecurrenceNone = 'none';

/// 频率闭集（契约 `12` §12.2.3）。
///
/// [wire] 是落库/出参用的字面值，与枚举名一致但**不依赖枚举名**——
/// 序列化只读 [wire]，这样重命名枚举成员不会悄悄改掉存储格式。
enum RecurrenceFrequency {
  daily('daily'),
  weekly('weekly'),
  monthly('monthly'),
  yearly('yearly');

  const RecurrenceFrequency(this.wire);

  /// 落库/出参用的字面值。
  final String wire;

  /// 按 [wire] 解析；未知值与 `null` 都返回 `null`。
  ///
  /// **返回 `null` 而不是降级**：降级目标（daily）是 [Recurrence] 层的事，
  /// 枚举层只回答「这个字面值认不认得」。
  static RecurrenceFrequency? tryParse(String? value) {
    for (final RecurrenceFrequency f in values) {
      if (f.wire == value) return f;
    }
    return null;
  }

  /// 全部合法字面值（供校验与提示词侧枚举用）。
  static const List<String> allWires = <String>[
    'daily',
    'weekly',
    'monthly',
    'yearly',
  ];
}

/// 终止方式闭集（契约 `12` §12.2.3）。
enum RecurrenceEndType {
  never('never'),
  endDate('endDate'),
  maxOccurrences('maxOccurrences');

  const RecurrenceEndType(this.wire);

  /// 落库/出参用的字面值。
  final String wire;

  /// 按 [wire] 解析；未知值与 `null` 都返回 `null`（由调用方降级为 [never]）。
  static RecurrenceEndType? tryParse(String? value) {
    for (final RecurrenceEndType t in values) {
      if (t.wire == value) return t;
    }
    return null;
  }

  /// 全部合法字面值。
  static const List<String> allWires = <String>[
    'never',
    'endDate',
    'maxOccurrences',
  ];
}

/// 循环规则（契约 `12` §12.2.3）：`frequency` / `interval` / `endType` /
/// `endDate` / `maxOccurrences` 五个字段。
class Recurrence {
  const Recurrence({
    required this.frequency,
    this.interval = 1,
    this.endType = RecurrenceEndType.never,
    this.endDate,
    this.maxOccurrences,
  });

  final RecurrenceFrequency frequency;

  /// 间隔（≥1）。
  final int interval;

  final RecurrenceEndType endType;

  /// `endType=endDate` 时的终止日（日期语义，存储形态 `YYYY-MM-DD`）。
  final DateTime? endDate;

  /// `endType=maxOccurrences` 时的最大生成次数。
  final int? maxOccurrences;

  /// 默认规则（解析失败时的降级目标，契约 `12` §12.2.3「降级为 daily」）。
  static const Recurrence fallback = Recurrence(
    frequency: RecurrenceFrequency.daily,
  );

  /// 容错解析一个 JSON 对象。
  ///
  /// **每个字段独立降级，不抛异常**：模型侧写出的 JSON 可能把频率写成数字、
  /// 把 `interval` 写成字符串、把 `endDate` 写成别的东西；此时整体失败会让
  /// 「提一条循环任务」直接报错，而降级成一个可用的规则是合理的猜测。
  ///
  /// 降级表：
  ///
  /// | 字段 | 非法输入 | 取值 |
  /// |---|---|---|
  /// | `frequency` | 非字符串 / 未知字面值 | `daily` |
  /// | `endType` | 非字符串 / 未知字面值 | `never` |
  /// | `interval` | 非 int / < 1 | `1` |
  /// | `maxOccurrences` | 非 int / < 1 | `null` |
  /// | `endDate` | 非字符串 / 解析失败 | `null` |
  factory Recurrence.fromJson(Map<String, dynamic> json) {
    // 先判 `is String` 再解析：频率是数字时 `as String?` 会抛 TypeError，
    // 那是「解析失败」，不该让整条任务写入失败。
    final Object? rawFrequency = json['frequency'];
    final RecurrenceFrequency frequency = rawFrequency is String
        ? (RecurrenceFrequency.tryParse(rawFrequency) ??
              RecurrenceFrequency.daily)
        : RecurrenceFrequency.daily;

    final Object? rawEndType = json['endType'];
    final RecurrenceEndType endType = rawEndType is String
        ? (RecurrenceEndType.tryParse(rawEndType) ?? RecurrenceEndType.never)
        : RecurrenceEndType.never;

    final Object? rawInterval = json['interval'];
    final int interval = rawInterval is int && rawInterval >= 1
        ? rawInterval
        : 1;

    final Object? rawMax = json['maxOccurrences'];
    final int? maxOccurrences = rawMax is int && rawMax >= 1 ? rawMax : null;

    final Object? rawEndDate = json['endDate'];
    final DateTime? endDate = rawEndDate is String
        ? DateTime.tryParse(rawEndDate)
        : null;

    return Recurrence(
      frequency: frequency,
      interval: interval,
      endType: endType,
      endDate: endDate,
      maxOccurrences: maxOccurrences,
    );
  }

  /// 序列化回 JSON 对象（`tasks.recurrence` 的存储形态）。
  ///
  /// 终止字段**只在 `endType` 匹配且值存在时写**：`endType=never` 却带着
  /// 一个 `endDate`，会让「不结束」与「到某天结束」两种语义同时存在。
  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'frequency': frequency.wire,
      'interval': interval,
      'endType': endType.wire,
    };
    if (endType == RecurrenceEndType.endDate && endDate != null) {
      map['endDate'] =
          '${endDate!.year}-${_two(endDate!.month)}-${_two(endDate!.day)}';
    }
    if (endType == RecurrenceEndType.maxOccurrences && maxOccurrences != null) {
      map['maxOccurrences'] = maxOccurrences;
    }
    return map;
  }

  /// 序列化回字符串（供落库 `tasks.recurrence`）。
  ///
  /// [toJsonString] 是它的别名——两个名字都在用，实现只有这一份。
  String encode() => jsonEncode(toJson());

  /// 旧读法的别名（迁入的 widgets 用这个名）。
  String toJsonString() => encode();

  /// 该列值是否表示「不循环」。
  ///
  /// **这是「用户的选择」，不是「解析失败」**——两者语义相反：前者是明确的
  /// 业务状态（`'none'` / 空串 / `NULL`），后者是数据损坏。
  ///
  /// ## 修前的缺陷（2026-11-09）
  ///
  /// 修前 [tryParse] 对 `'none'` 走裸关键字路径 → 频率解析的 `default` 分支
  /// → **daily**，于是调用方（`task_card.dart` 的循环胶囊）判 `!= null` 成立
  /// → **每一条不循环的任务都渲染出一枚「每天」胶囊**。
  ///
  /// 这不是显示瑕疵：它让「今天要做的事」看起来每天都要做，用户会因此
  /// 不敢勾完成。`'none'` 是建表默认值，绝大多数任务都是它。
  static bool isNone(String? raw) {
    if (raw == null) return true;
    final String t = raw.trim();
    return t.isEmpty || t.toLowerCase() == kRecurrenceNone;
  }

  /// 解析 `recurrence` 列。**`null` 表示「不循环」**。
  ///
  /// 判定顺序（**顺序本身是语义**，不得调换）：
  ///
  /// 1. [isNone] 成立 → `null`（用户选择不循环，契约 `12` §12.2.3）；
  /// 2. 裸关键字（[RecurrenceFrequency.allWires] 之一）→ 对应频率、默认间隔；
  /// 3. 其余一律当 JSON 解析，坏 JSON → [fallback]；
  /// 4. 解出来不是对象（`'123'`、`'[1]'`）→ [fallback]；
  /// 5. 是对象 → [fromJson]（字段级容错）。
  ///
  /// | 输入 | 返回 |
  /// |---|---|
  /// | `null` / `''` / `'none'` | **`null`**（不循环） |
  /// | `'daily'` 等裸关键字 | 对应的 [Recurrence] |
  /// | `'{...}'` 完整 JSON | [fromJson] 的结果 |
  /// | 坏 JSON / 非对象 / 未知关键字 | [fallback]（真正的「解析失败」兜底） |
  static Recurrence? tryParse(String? value) {
    // **「不循环」是合法值，不是解析失败**：建表默认值就是 `'none'`。
    if (isNone(value)) return null;
    final String text = value!.trim();

    // 裸关键字形态（提示词侧输出）。
    final RecurrenceFrequency? bare = RecurrenceFrequency.tryParse(text);
    if (bare != null) return Recurrence(frequency: bare);

    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return fallback;
    }
    if (decoded is! Map<String, dynamic>) return fallback;
    return Recurrence.fromJson(decoded);
  }

  /// 下一个触发点（契约 `12` §12.4.1 第 1 条）。
  ///
  /// - daily：按日历加 [interval] 天（`DateTime(y, m, d + interval)`）；
  /// - weekly：按日历加 [interval] × 7 天；
  /// - monthly：[_addMonths]，**月末钳制**（1/31 + 1 月 = 2/28，闰年 2/29）；
  /// - yearly：[_addMonths] 加 [interval] × 12 个月（同样钳制，2/29 + 1 年 = 2/28）。
  ///
  /// **时分秒毫秒保持 `from` 原值**——一个「每天 09:15 提醒」的循环任务，
  /// 若把时刻重置成 00:00，用户会在凌晨被叫醒。
  DateTime nextOccurrence(DateTime from) {
    switch (frequency) {
      case RecurrenceFrequency.daily:
        return DateTime(
          from.year,
          from.month,
          from.day + interval,
          from.hour,
          from.minute,
          from.second,
          from.millisecond,
          from.microsecond,
        );
      case RecurrenceFrequency.weekly:
        return DateTime(
          from.year,
          from.month,
          from.day + interval * 7,
          from.hour,
          from.minute,
          from.second,
          from.millisecond,
          from.microsecond,
        );
      case RecurrenceFrequency.monthly:
        return _addMonths(from, interval);
      case RecurrenceFrequency.yearly:
        return _addMonths(from, interval * 12);
    }
  }

  /// 加月份，**月末钳制**。
  ///
  /// `DateTime(y, m + 1, 31)` 会溢出到下个月（1/31 + 1 月 → 3/3），
  /// 那会让「每月最后一天提醒」漂到下个月初。这里按目标月的实际天数取
  /// `min(from.day, 目标月天数)`，时刻部分原样保留。
  static DateTime _addMonths(DateTime from, int months) {
    final int targetYear = from.year + (from.month - 1 + months) ~/ 12;
    final int targetMonth = (from.month - 1 + months) % 12 + 1;
    // 下个月的第 0 天 = 本月最后一天。
    final int lastDay = DateTime(targetYear, targetMonth + 1, 0).day;
    final int day = min(from.day, lastDay);
    return DateTime(
      targetYear,
      targetMonth,
      day,
      from.hour,
      from.minute,
      from.second,
      from.millisecond,
      from.microsecond,
    );
  }

  /// 候选是否已超过 `endDate`（契约 `12` §12.4.1 第 2 条）。
  ///
  /// **只比日期，不比时刻**：`endDate` 是日期语义（`YYYY-MM-DD`），
  /// 把候选的 09:15 拿去和终止日的 00:00 比，会让终止日当天被误判成「已过期」。
  bool isAfterEnd(DateTime date) {
    if (endType != RecurrenceEndType.endDate) return false;
    final DateTime? end = endDate;
    if (end == null) return false;
    final DateTime endDay = DateTime(end.year, end.month, end.day);
    final DateTime candidateDay = DateTime(date.year, date.month, date.day);
    return candidateDay.isAfter(endDay);
  }

  /// 已生成次数是否已达上限（契约 `12` §12.4.1 第 2 条）。
  bool exceedsMaxOccurrences(int occurrenceCount) {
    if (endType != RecurrenceEndType.maxOccurrences) return false;
    return maxOccurrences != null && occurrenceCount >= maxOccurrences!;
  }

  /// 批量前瞻（契约 `12` §12.4.1 第 3 条）。
  ///
  /// **`start` 本身是第一个候选**（不再先 [nextOccurrence] 再收）：
  /// 调用方传「下一次该触发的时刻」，这里只负责按规则往后铺。
  ///
  /// **防死循环护栏必须保留**：尝试上限 `count + 100` 次。
  /// 没有护栏时，「已达 maxOccurrences 却请求 50 个」或 `interval` 退化
  /// （算出同一个时刻）会无限循环。数量不足时**如实返回已收到的**，
  /// 不补、不抛、不用假数据凑满。
  ///
  /// [generatedCount] 是已生成次数（用于 `maxOccurrences` 判定）。
  List<DateTime> upcomingOccurrences({
    required DateTime start,
    required int count,
    int generatedCount = 0,
  }) {
    final List<DateTime> out = <DateTime>[];
    if (count <= 0) return out;

    // **护栏**：最多尝试 count + 100 次（契约常量，不得改成「无限」）。
    final int maxAttempts = count + 100;
    int attempts = 0;
    DateTime cursor = start;
    int produced = generatedCount;

    while (out.length < count && attempts < maxAttempts) {
      attempts++;
      if (isAfterEnd(cursor)) break;
      if (exceedsMaxOccurrences(produced)) break;
      out.add(cursor);
      produced++;
      cursor = nextOccurrence(cursor);
    }
    return out;
  }

  /// 频率文案：`每天` / `每 2 天` / `每周` / `每 2 周` / `每月` /
  /// `每 2 个月` / `每年` / `每 2 年`。
  ///
  /// **只用于显示，不参与任何判定**：把「每 2 天」这种文案再解析回去是另一种
  /// 漂移源，判定只走字段。
  String get frequencyLabel {
    switch (frequency) {
      case RecurrenceFrequency.daily:
        return interval == 1 ? '每天' : '每 $interval 天';
      case RecurrenceFrequency.weekly:
        return interval == 1 ? '每周' : '每 $interval 周';
      case RecurrenceFrequency.monthly:
        return interval == 1 ? '每月' : '每 $interval 个月';
      case RecurrenceFrequency.yearly:
        return interval == 1 ? '每年' : '每 $interval 年';
    }
  }

  /// 终止文案：`永不结束` / `至 YYYY-MM-DD` / `共 N 次`。
  ///
  /// 缺值（`endType` 说要有终止条件、字段却为空）时兜底 `永不结束`——
  /// 与 [isAfterEnd]、[exceedsMaxOccurrences] 的判定一致：字段为空就不设限。
  String get endLabel {
    switch (endType) {
      case RecurrenceEndType.never:
        return '永不结束';
      case RecurrenceEndType.endDate:
        final DateTime? end = endDate;
        if (end == null) return '永不结束';
        return '至 ${end.year}-${_two(end.month)}-${_two(end.day)}';
      case RecurrenceEndType.maxOccurrences:
        final int? max = maxOccurrences;
        if (max == null) return '永不结束';
        return '共 $max 次';
    }
  }

  /// 界面上显示的一句话（`task_card.dart` 与 `task_sheet.dart` 消费）。
  ///
  /// 形态：`每天` / `每 2 天（至 2026-12-31）` / `每 2 天（共 5 次）`。
  /// 无终止条件时只出 [frequencyLabel]，**不带「永不结束」**——
  /// 绝大多数任务不结束，把默认状态写在每一行上是噪声。
  String get displayLabel {
    switch (endType) {
      case RecurrenceEndType.never:
        return frequencyLabel;
      case RecurrenceEndType.endDate:
        if (endDate == null) return frequencyLabel;
        return '$frequencyLabel（$endLabel）';
      case RecurrenceEndType.maxOccurrences:
        if (maxOccurrences == null) return frequencyLabel;
        return '$frequencyLabel（$endLabel）';
    }
  }

  Recurrence copyWith({
    RecurrenceFrequency? frequency,
    int? interval,
    RecurrenceEndType? endType,
    DateTime? endDate,
    int? maxOccurrences,
  }) {
    return Recurrence(
      frequency: frequency ?? this.frequency,
      interval: interval ?? this.interval,
      endType: endType ?? this.endType,
      endDate: endDate ?? this.endDate,
      maxOccurrences: maxOccurrences ?? this.maxOccurrences,
    );
  }

  /// 两位补零（`2026-1-5` → `2026-01-05`）。日期格式化只走这一处。
  static String _two(int v) => v.toString().padLeft(2, '0');
}
