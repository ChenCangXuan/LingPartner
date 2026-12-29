/// HH:mm 时刻串的唯一解析真源。
///
/// 背景：`tasks.startTime/endTime/reminderTime` 三列在整页（DetailFieldType.time）
/// 与智能录入落地时都是 HH:mm；任务弹窗的提醒行曾把「准时 / 提前5分钟 / 提前1天」
/// 一类标签串直接写进 `reminderTime`，使 reminder_scheduler 与 task_alarm_service
/// 的 `split(':') + int.parse` 抛 FormatException（冷启动路径无 try/catch）。
///
/// 约定：所有消费点必须走本文件，非法值一律返回 null 由调用方跳过调度，
/// 不得再裸 `split(':') + int.parse`。
class TaskTimeOfDay {
  TaskTimeOfDay._();

  /// 规范化 HH:mm（分钟必须两位，小时 0-23，分钟 0-59）。
  static final RegExp _pattern = RegExp(r'^([01]?\d|2[0-3]):([0-5]\d)$');

  /// 是否为可解析的 HH:mm。标签串（如「提前30分钟」）返回 false。
  static bool isValid(String? value) => parse(value) != null;

  /// 解析 HH:mm；非法或 null 返回 null。
  static (int hour, int minute)? parse(String? value) {
    if (value == null) return null;
    final match = _pattern.firstMatch(value.trim());
    if (match == null) return null;
    return (int.parse(match.group(1)!), int.parse(match.group(2)!));
  }

  /// 组合「日期 + HH:mm」为时刻；任一非法返回 null。
  static DateTime? combine(DateTime? baseDate, String? hhmm, DateTime now) {
    final parsed = parse(hhmm);
    if (parsed == null) return null;
    final base = baseDate ?? DateTime(now.year, now.month, now.day);
    return DateTime(base.year, base.month, base.day, parsed.$1, parsed.$2);
  }

  /// [hhmm] 前移 [minutes] 分钟后的 HH:mm；非法输入或跨日下溢返回 null。
  ///
  /// 提醒时间与 dueDate 组合，本身不带日期，故下溢（如 00:10 提前 30 分钟）
  /// 无法表示，返回 null 由调用方隐藏该选项。
  static String? minusMinutesHhMm(String? hhmm, int minutes) {
    final parsed = parse(hhmm);
    if (parsed == null) return null;
    final total = parsed.$1 * 60 + parsed.$2 - minutes;
    if (total < 0 || total >= 24 * 60) return null;
    final h = total ~/ 60;
    final m = total % 60;
    return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}';
  }
}

/// 提醒预设：相对开始时刻的分钟偏移 → 中文标签。
///
/// 不含「提前1天」：reminderTime 只有 HH:mm，跨日偏移无法表达。
const List<(int minutes, String label)> kRemindMinuteOffsets = [
  (0, '准时'),
  (5, '提前5分钟'),
  (10, '提前10分钟'),
  (30, '提前30分钟'),
  (60, '提前1小时'),
];
