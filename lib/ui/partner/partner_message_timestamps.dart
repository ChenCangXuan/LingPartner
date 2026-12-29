part of 'partner_chat_view_models.dart';

// ============================================================================
// 对话时间戳方案 A（自动时间锚点规则、接缝计算、紧凑/完整/精确到秒纯格式化）
// ============================================================================

/// 一天内七个自然时段分界（用于规则 5：跨时段且间隔 >= 3 分钟显锚点）。
enum PartnerDayPeriod {
  /// 凌晨 00:00–04:59
  lateNight,

  /// 清晨早间 05:00–08:59
  earlyMorning,

  /// 上午 09:00–11:59
  morning,

  /// 中午 12:00–13:59
  noon,

  /// 下午 14:00–17:59
  afternoon,

  /// 傍晚 18:00–19:59
  evening,

  /// 夜间 20:00–23:59
  night,
}

/// 单个时间分隔条的原地展示详略档位。
enum MessageTimestampDetailLevel {
  /// 紧凑态（默认：`21:35`、`昨天 21:35`、`周三 21:35`、`11月28日 21:35`）。
  compact,

  /// 完整日期星期时分（轻触切换：`2026年12月5日 周六 21:35`）。
  detailed,

  /// 精确到秒（长按展开：`2026-12-05 21:35:42`）。
  precise,
}

/// 任意两条相邻消息触发时间锚点的最小时间间隔（5 分钟，支柱六第 1 条）。
const Duration kTimestampGapThreshold = Duration(minutes: 5);

/// 无论同方连发还是双方你来我往，距上次已显时间锚点累计跨度阈值（15 分钟）。
const Duration kTimestampCumulativeThreshold = Duration(minutes: 15);

/// 同方连发组内间距阈值（与 [kTimestampGapThreshold] 统一为 5 分钟）。
const Duration kTimestampBurstThreshold = Duration(minutes: 5);

/// 跨自然时段分界触发时间锚点的最小时间间隔（3 分钟）。
const Duration kTimestampPeriodShiftMinGap = Duration(minutes: 3);

const List<String> _kChineseWeekdays = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

/// 解析本地时刻所属的自然时段分界。
PartnerDayPeriod dayPeriodOf(DateTime timestamp) {
  final int hour = timestamp.toLocal().hour;
  if (hour < 5) return PartnerDayPeriod.lateNight;
  if (hour < 9) return PartnerDayPeriod.earlyMorning;
  if (hour < 12) return PartnerDayPeriod.morning;
  if (hour < 14) return PartnerDayPeriod.noon;
  if (hour < 18) return PartnerDayPeriod.afternoon;
  if (hour < 20) return PartnerDayPeriod.evening;
  return PartnerDayPeriod.night;
}

/// 判断单条消息 [current] 上方是否应显示时间分隔条（五条自动时间锚点规则）。
bool shouldShowMessageTimestamp(
  PartnerMessage? previous,
  PartnerMessage current, {
  DateTime? lastAnchorTime,
}) {
  final DateTime? cur = current.createdAt;
  if (cur == null) return false;
  final DateTime? prev = previous?.createdAt;
  if (prev == null) return true;

  final DateTime localCur = cur.toLocal();
  final DateTime localPrev = prev.toLocal();

  // 规则 2：跨自然日必显。
  if (localCur.year != localPrev.year ||
      localCur.month != localPrev.month ||
      localCur.day != localPrev.day) {
    return true;
  }

  final Duration gapFromPrev = localCur.difference(localPrev).abs();

  // 规则 3：任意相邻两条消息间隔 >= 5 分钟必显（跨方/同方统一 5 分钟门槛）。
  if (gapFromPrev >= kTimestampGapThreshold) {
    return true;
  }

  // 规则 4：无论同方连发还是双方你来我往，距上次已显锚点累计跨度 >= 15 分钟必显。
  if (lastAnchorTime != null &&
      localCur.difference(lastAnchorTime.toLocal()).abs() >=
          kTimestampCumulativeThreshold) {
    return true;
  }

  // 规则 5：跨时段分界且距上一条 >= 3 分钟必显。
  if (dayPeriodOf(localCur) != dayPeriodOf(localPrev) &&
      gapFromPrev >= kTimestampPeriodShiftMinGap) {
    return true;
  }

  return false;
}

/// 一次性为整条消息流计算每条消息上方是否渲染时间分隔条（O(N) 确定性投影）。
List<bool> computeMessageTimestampAnchors(List<PartnerMessage> messages) {
  final List<bool> anchors = List<bool>.filled(messages.length, false);
  DateTime? lastAnchorTime;
  PartnerMessage? previousWithTime;
  for (int i = 0; i < messages.length; i++) {
    final PartnerMessage current = messages[i];
    if (current.createdAt == null) {
      anchors[i] = false;
      continue;
    }
    final PartnerMessage? prev = i > 0 ? messages[i - 1] : null;
    final PartnerMessage? comparePrev = prev?.createdAt != null
        ? prev
        : previousWithTime;
    final bool show = shouldShowMessageTimestamp(
      comparePrev,
      current,
      lastAnchorTime: lastAnchorTime,
    );
    anchors[i] = show;
    if (show) {
      lastAnchorTime = current.createdAt;
    }
    previousWithTime = current;
  }
  return anchors;
}

/// 计算指定索引消息与上下相邻气泡的接缝态（跨时间分隔条一律断开接缝恢复常规圆角）。
({bool seamAbove, bool seamBelow}) computeBubbleSeams({
  required List<PartnerMessage> messages,
  required List<bool> showTimestamps,
  required int index,
}) {
  if (index < 0 || index >= messages.length) {
    return (seamAbove: false, seamBelow: false);
  }
  final PartnerMessage current = messages[index];
  final bool showAbove = index < showTimestamps.length && showTimestamps[index];
  final bool showNext =
      index + 1 < showTimestamps.length && showTimestamps[index + 1];
  final bool seamAbove =
      !showAbove &&
      index > 0 &&
      messages[index - 1].fromPartner == current.fromPartner;
  final bool seamBelow =
      !showNext &&
      index + 1 < messages.length &&
      messages[index + 1].fromPartner == current.fromPartner;
  return (seamAbove: seamAbove, seamBelow: seamBelow);
}

/// 紧凑态时间分隔条文案：
/// 今天 `HH:mm`、昨天 `昨天 HH:mm`、本周 `周X HH:mm`、同年 `M月d日 HH:mm`、跨年 `yyyy年M月d日 HH:mm`。
String formatMessageTimestamp(DateTime timestamp, {DateTime? now}) {
  final DateTime local = timestamp.toLocal();
  final DateTime ref = (now ?? DateTime.now()).toLocal();
  final String hm = '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
  final DateTime today = DateTime(ref.year, ref.month, ref.day);
  final DateTime msgDay = DateTime(local.year, local.month, local.day);
  final int dayDiff = today.difference(msgDay).inDays;
  if (dayDiff == 0) return hm;
  if (dayDiff == 1) return '昨天 $hm';
  if (dayDiff > 1 && dayDiff < 7 && _isSameIsoWeek(msgDay, today)) {
    return '${_weekdayWord(local.weekday)} $hm';
  }
  if (local.year == ref.year) {
    return '${local.month}月${local.day}日 $hm';
  }
  return '${local.year}年${local.month}月${local.day}日 $hm';
}

/// 详态文案（轻触时间分隔条原地切换）：完整日期星期时分，如 `2026年12月5日 周六 21:35`。
String formatDetailedMessageTimestamp(DateTime timestamp) {
  final DateTime local = timestamp.toLocal();
  final String hm = '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}';
  return '${local.year}年${local.month}月${local.day}日 ${_weekdayWord(local.weekday)} $hm';
}

/// 精确到秒文案（长按时间锚点或长按气泡菜单头）：`2026-12-05 21:35:42`。
String formatPreciseMessageTimestamp(DateTime timestamp) {
  final DateTime local = timestamp.toLocal();
  return '${local.year}-${_twoDigits(local.month)}-${_twoDigits(local.day)} '
      '${_twoDigits(local.hour)}:${_twoDigits(local.minute)}:${_twoDigits(local.second)}';
}

/// 按当前展开档位格式化时间戳分隔条文案。
String formatTimestampForLevel(
  DateTime timestamp,
  MessageTimestampDetailLevel level, {
  DateTime? now,
}) {
  return switch (level) {
    MessageTimestampDetailLevel.compact => formatMessageTimestamp(
      timestamp,
      now: now,
    ),
    MessageTimestampDetailLevel.detailed => formatDetailedMessageTimestamp(
      timestamp,
    ),
    MessageTimestampDetailLevel.precise => formatPreciseMessageTimestamp(
      timestamp,
    ),
  };
}

String _weekdayWord(int weekday) {
  final int idx = (weekday - 1).clamp(0, _kChineseWeekdays.length - 1);
  return _kChineseWeekdays[idx];
}

bool _isSameIsoWeek(DateTime a, DateTime b) {
  final DateTime monA = DateTime(a.year, a.month, a.day - (a.weekday - 1));
  final DateTime monB = DateTime(b.year, b.month, b.day - (b.weekday - 1));
  return monA.year == monB.year &&
      monA.month == monB.month &&
      monA.day == monB.day;
}

String _twoDigits(int value) => value.toString().padLeft(2, '0');
