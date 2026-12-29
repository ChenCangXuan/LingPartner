/// 统一生活日与深夜时间理解的唯一真源（契约 `12` §12.2.3；裁定 `2026-12-07-统一生活日与时间理解口径裁定`）。
///
/// 全仓只有一套「今天」：记忆抽取、日汇总、画像、日结、任务清单与 `time_now`
/// 全部经本文件换算生活日边界，严禁各模块自行按午夜截断或另立日界常量。
///
/// 设置只有一项「我的一天从几点开始」（默认 `4`，设为 `0` 表示按自然日）。
/// 修改日界小时仅影响后续归属，不重排历史数据。
library;

/// 深夜写入前核对结果（供写工具返回体附带人话时间与歧义/边界提示）。
class LateNightScheduleCheck {
  const LateNightScheduleCheck({
    required this.humanTime,
    required this.lateNight,
    required this.sleepReadingDiffers,
    required this.requiresAskBeforeWrite,
    this.confirmationHint,
    this.askBeforeWriteReason,
  });

  /// 面向用户的绝对日期 + 星期 + 时刻 + 距现在时长（如「12 月 8 日（周二）07:00，约 4 小时后」）。
  final String humanTime;

  /// 当前是否处于深夜窗口（`00:00` 至日界小时之间）。
  final bool lateNight;

  /// 睡醒锚点读法与日历读法是否不同（仅在深夜窗口且推定未睡时为 true）。
  final bool sleepReadingDiffers;

  /// 深夜窗口内解析结果距现在不足 1 小时或超过 30 小时时，必须先问再写。
  final bool requiresAskBeforeWrite;

  /// 两种读法不同时的确认补注（`按你还没睡算的`）。
  final String? confirmationHint;

  /// 触发先问再写时的原因说明。
  final String? askBeforeWriteReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'humanTime': humanTime,
    'lateNight': lateNight,
    'sleepReadingDiffers': sleepReadingDiffers,
    'requiresAskBeforeWrite': requiresAskBeforeWrite,
    if (confirmationHint != null) 'confirmationHint': confirmationHint,
    if (askBeforeWriteReason != null)
      'askBeforeWriteReason': askBeforeWriteReason,
  };
}

/// 生活日设置（唯一设置项：`dayStartHour`，默认 `4`，`0` = 自然日）。
class LogicalDaySettings {
  /// 默认日界小时：凌晨 4 点（覆盖常见晚睡，极少误伤早起）。
  static const int defaultStartHour = 4;

  /// 唯一有效值域为 `0..23`（`0` 表示自然日，无单独开关）。
  ///
  /// 保留可选历史形参 [enabled] 仅用于兼容旧 YAML 或历史构造调用：
  /// 显式传 `enabled: false` 等价于 `dayStartHour = 0`（自然日）。
  const LogicalDaySettings({
    int dayStartHour = defaultStartHour,
    bool? enabled,
  }) : dayStartHour = enabled == false ? 0 : dayStartHour;

  /// 自然日快捷构造（`dayStartHour = 0`）。
  const LogicalDaySettings.naturalDay() : dayStartHour = 0;

  /// 凌晨几点算新的一天（`0..23`，默认 `4`；`0` = 自然日）。
  final int dayStartHour;

  /// 是否启用非零点生活日界（由 `dayStartHour > 0` 唯一派生，无独立开关）。
  bool get enabled => dayStartHour > 0;

  /// 兼容旧名（指向 [dayStartHour]）。
  int get cutoffHour => dayStartHour;

  /// 夹紧后的日界小时（`0..23`）。
  int get effectiveStartHour => dayStartHour.clamp(0, 23);

  /// 校验是否在合法区间（`0..23`）。
  bool get isValid => dayStartHour >= 0 && dayStartHour <= 23;

  /// 夹紧后的副本：入参不合法时由调用方决定报错还是夹紧。
  LogicalDaySettings normalized() {
    final int clamped = dayStartHour.clamp(0, 23);
    return LogicalDaySettings(dayStartHour: clamped);
  }

  LogicalDaySettings copyWith({int? dayStartHour, int? cutoffHour}) {
    final int next = dayStartHour ?? cutoffHour ?? this.dayStartHour;
    return LogicalDaySettings(dayStartHour: next);
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'dayStartHour': dayStartHour,
    'enabled': enabled,
  };

  @override
  bool operator ==(Object other) =>
      other is LogicalDaySettings && other.dayStartHour == dayStartHour;

  @override
  int get hashCode => dayStartHour.hashCode;

  @override
  String toString() => 'LogicalDaySettings(dayStartHour=$dayStartHour)';
}

/// 统一生活日换算与深夜时间理解工具（全仓唯一入口，时间一律显式传入 [now]）。
abstract final class LogicalDay {
  static const List<String> _weekdays = <String>[
    '周一',
    '周二',
    '周三',
    '周四',
    '周五',
    '周六',
    '周日',
  ];

  /// 进程内当前生效的生活日日界小时（默认 `4`；设置加载或变更时同步更新）。
  static int _currentStartHour = LogicalDaySettings.defaultStartHour;

  /// 当前生效的日界小时（`0..23`，默认 `4`）。
  static int get currentStartHour => _currentStartHour;

  /// 当前生效的生活日设置快照。
  static LogicalDaySettings get currentSettings =>
      LogicalDaySettings(dayStartHour: _currentStartHour);

  /// 同步进程内生效的生活日日界小时（仅影响之后的新归属，不重排历史）。
  static void setCurrentStartHour(int hour) {
    _currentStartHour = hour.clamp(0, 23);
  }

  /// 测试重置入口：恢复默认凌晨 4 点日界。
  static void resetCurrentStartHourForTesting() {
    _currentStartHour = LogicalDaySettings.defaultStartHour;
  }

  /// 剥离时分秒，取本地物理日历日 `00:00:00`（纯日期运算唯一出口）。
  static DateTime calendarDateOf(DateTime at) {
    final DateTime local = at.toLocal();
    return DateTime(local.year, local.month, local.day);
  }

  /// 给定 [now] 所在的逻辑日（本地日期，时分秒清零，以生活日起点日期命名）。
  static DateTime logicalTodayAt(
    DateTime now, [
    LogicalDaySettings? settings,
  ]) {
    final DateTime local = now.toLocal();
    final int startHour = (settings ?? currentSettings).effectiveStartHour;
    if (startHour <= 0) {
      return DateTime(local.year, local.month, local.day);
    }
    if (local.hour < startHour) {
      return DateTime(local.year, local.month, local.day - 1);
    }
    return DateTime(local.year, local.month, local.day);
  }

  /// 给定 [now] 所属生活日的左闭右开区间 `[dayStart, dayEnd)`（均为本地时刻）。
  ///
  /// 例如日界为 `4` 时，`2026-12-08 02:30` 返回 `[2026-12-07 04:00, 2026-12-08 04:00)`；
  /// 日界为 `0`（自然日）时返回 `[2026-12-08 00:00, 2026-12-09 00:00)`。
  static ({DateTime dayStart, DateTime dayEnd}) boundaryAt(
    DateTime now, {
    int? dayStartHour,
  }) {
    final int h = (dayStartHour ?? _currentStartHour).clamp(0, 23);
    final DateTime logicalDate = logicalTodayAt(
      now,
      LogicalDaySettings(dayStartHour: h),
    );
    return boundaryForLogicalDate(logicalDate, dayStartHour: h);
  }

  /// 给定生活日命名日期 [logicalDate] 对应的左闭右开区间 `[D HH:00, D+1 HH:00)`。
  static ({DateTime dayStart, DateTime dayEnd}) boundaryForLogicalDate(
    DateTime logicalDate, {
    int? dayStartHour,
  }) {
    final int h = (dayStartHour ?? _currentStartHour).clamp(0, 23);
    final DateTime local = logicalDate.toLocal();
    final DateTime start = DateTime(local.year, local.month, local.day, h);
    final DateTime end = DateTime(local.year, local.month, local.day + 1, h);
    return (dayStart: start, dayEnd: end);
  }

  /// 严格晚于 [from] 的下一个生活日界时刻。
  static DateTime nextBoundaryAt(DateTime from, {int? dayStartHour}) =>
      boundaryAt(from, dayStartHour: dayStartHour).dayEnd;

  /// 两个时刻是否落在同一逻辑日内。
  static bool isSameLogicalDay(
    DateTime a,
    DateTime b, [
    LogicalDaySettings? settings,
  ]) => logicalTodayAt(a, settings) == logicalTodayAt(b, settings);

  /// 任务分桶基准日：与 [logicalTodayAt] 同源同 [now]。
  static DateTime bucketDayFor(
    DateTime now, [
    LogicalDaySettings? settings,
  ]) => logicalTodayAt(now, settings);

  /// 某逻辑日所在自然周的周一日期（00:00:00）。
  static DateTime weekStartOf(DateTime date) {
    final DateTime d = calendarDateOf(date);
    return DateTime(d.year, d.month, d.day - (d.weekday - 1));
  }

  /// 当前时刻是否处于深夜窗口（`00:00` 至日界小时之间，左闭右开）。
  static bool isLateNight(DateTime now, [LogicalDaySettings? settings]) {
    final int h = (settings ?? currentSettings).effectiveStartHour;
    return h > 0 && now.toLocal().hour < h;
  }

  /// 推定深夜窗口内用户是否「还没睡」：
  /// 深夜窗口内，若用户在最近 [window]（默认 4 小时）内有过对话，推定还没睡（`true`）；
  /// 静默超过 4 小时或非深夜窗口返回 `false`。
  static bool inferAwakeSinceEvening({
    required DateTime now,
    DateTime? lastUserActivityAt,
    LogicalDaySettings? settings,
    Duration window = const Duration(hours: 4),
  }) {
    if (!isLateNight(now, settings)) return false;
    if (lastUserActivityAt == null) return false;
    final Duration silence = now.toLocal().difference(
      lastUserActivityAt.toLocal(),
    );
    return !silence.isNegative && silence <= window;
  }

  /// 给出「按睡醒算的明天」与「按日历算的明天」两个 ISO 日期（模型不自行推算）。
  static ({String sleepTomorrowDate, String calendarTomorrowDate})
  tomorrowDatesAt(
    DateTime now, {
    LogicalDaySettings? settings,
    required bool awakeSinceEvening,
  }) {
    final DateTime physical = calendarDateOf(now);
    final DateTime calendarTomorrow = DateTime(
      physical.year,
      physical.month,
      physical.day + 1,
    );
    final bool lateNight = isLateNight(now, settings);
    final DateTime sleepTomorrow =
        (lateNight && awakeSinceEvening) ? physical : calendarTomorrow;
    return (
      sleepTomorrowDate: formatIsoDate(sleepTomorrow),
      calendarTomorrowDate: formatIsoDate(calendarTomorrow),
    );
  }

  /// 评估写入目标时间在深夜窗口下的回读确认与先问再写边界。
  static LateNightScheduleCheck checkLateNightSchedule({
    required DateTime now,
    required DateTime target,
    LogicalDaySettings? settings,
    required bool awakeSinceEvening,
    bool includeTime = true,
  }) {
    final DateTime localNow = now.toLocal();
    final DateTime localTarget = target.toLocal();
    final bool lateNight = isLateNight(localNow, settings);
    final bool sleepDiffers = lateNight && awakeSinceEvening;
    final Duration diff = localTarget.difference(localNow);
    final bool tooSoon =
        lateNight && !diff.isNegative && diff < const Duration(hours: 1);
    final bool tooFar = lateNight && diff > const Duration(hours: 30);
    final bool requiresAsk = tooSoon || tooFar;
    final String? askReason = tooSoon
        ? '深夜窗口内目标时刻距现在不足 1 小时，写入前请先向用户确认'
        : (tooFar ? '深夜窗口内目标时刻距现在超过 30 小时，写入前请先向用户确认' : null);
    return LateNightScheduleCheck(
      humanTime: formatHumanTime(
        localTarget,
        now: localNow,
        includeTime: includeTime,
      ),
      lateNight: lateNight,
      sleepReadingDiffers: sleepDiffers,
      requiresAskBeforeWrite: requiresAsk,
      confirmationHint: sleepDiffers ? '按你还没睡算的' : null,
      askBeforeWriteReason: askReason,
    );
  }

  /// 格式化 `YYYY-MM-DD`。
  static String formatIsoDate(DateTime date) {
    final DateTime local = date.toLocal();
    return '${local.year.toString().padLeft(4, '0')}-'
        '${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')}';
  }

  /// 中文星期标签（`周一`–`周日`）。
  static String weekdayLabel(int weekday) {
    final int idx = (weekday - 1).clamp(0, _weekdays.length - 1);
    return _weekdays[idx];
  }

  /// 格式化人话绝对时间 + 星期 + 距现在时长（如「12 月 8 日（周二）07:00，约 4 小时后」）。
  static String formatHumanTime(
    DateTime target, {
    required DateTime now,
    bool includeTime = true,
  }) {
    final DateTime local = target.toLocal();
    final String datePart =
        '${local.month} 月 ${local.day} 日（${weekdayLabel(local.weekday)}）';
    final String timePart = includeTime
        ? '${local.hour.toString().padLeft(2, '0')}:'
            '${local.minute.toString().padLeft(2, '0')}'
        : '';
    final String rel = formatRelativeDuration(local.difference(now.toLocal()));
    return '$datePart$timePart，$rel';
  }

  /// 格式化相对时长（未来：`约 N 分钟后` / `约 N 小时后` / `约 N 天后`；过去：`已过 ...`）。
  static String formatRelativeDuration(Duration diff) {
    if (diff.isNegative) {
      final Duration ago = diff.abs();
      if (ago.inMinutes < 60) {
        final int mins = ago.inMinutes <= 0 ? 1 : ago.inMinutes;
        return '已过约 $mins 分钟';
      }
      if (ago.inHours < 48) {
        final int hours = (ago.inMinutes / 60).round().clamp(1, 48);
        return '已过约 $hours 小时';
      }
      final int days = (ago.inHours / 24).round().clamp(2, 9999);
      return '已过约 $days 天';
    }
    if (diff.inMinutes < 60) {
      final int mins = diff.inMinutes <= 0 ? 1 : diff.inMinutes;
      return '约 $mins 分钟后';
    }
    if (diff.inHours <= 48) {
      final int hours = (diff.inMinutes / 60).round().clamp(1, 48);
      return '约 $hours 小时后';
    }
    final int days = (diff.inHours / 24).round().clamp(2, 9999);
    return '约 $days 天后';
  }

  /// 清单桶标题（带绝对日期与星期，如「今天（12 月 7 日 周一）」）。
  static String formatBucketHeader(String label, DateTime date) {
    final DateTime local = date.toLocal();
    return '$label（${local.month} 月 ${local.day} 日 ${weekdayLabel(local.weekday)}）';
  }

  /// 某逻辑日的全天任务批量提醒时刻（默认 `09:00`）。
  static DateTime batchMomentFor({
    required DateTime now,
    required LogicalDaySettings settings,
    required String alldayTime,
  }) {
    final DateTime day = logicalTodayAt(now, settings);
    final ({int hour, int minute}) parsed = parseHhmm(alldayTime);
    return DateTime(day.year, day.month, day.day, parsed.hour, parsed.minute);
  }

  /// 该逻辑日的批量提醒时刻是否已经过去（不追溯补投）。
  static bool batchMomentPassed({
    required DateTime now,
    required LogicalDaySettings settings,
    required String alldayTime,
  }) {
    final DateTime moment = batchMomentFor(
      now: now,
      settings: settings,
      alldayTime: alldayTime,
    );
    return !moment.isAfter(now);
  }

  /// 解析 `HH:mm`（24 小时制）；非法格式回落 09:00。
  static ({int hour, int minute}) parseHhmm(String raw) {
    final List<String> parts = raw.trim().split(':');
    if (parts.length != 2 || parts[0].length != 2 || parts[1].length != 2) {
      return (hour: 9, minute: 0);
    }
    final int? h = int.tryParse(parts[0]);
    final int? m = int.tryParse(parts[1]);
    if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) {
      return (hour: 9, minute: 0);
    }
    return (hour: h, minute: m);
  }
}
