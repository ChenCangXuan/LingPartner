/// T7 时间与日期（契约 `02` §2.2.2B T7：确定性）。
///
/// T7 只保留 `time_now` 一个能力：日期加减、时差、时区换算、生活日判定四项已移交
/// 手机 Worker，Router 侧不再提供。
///
/// 统一经 `lib/business/logical_day.dart::LogicalDay` 换算生活日与深夜作息态，
/// 确保对话理解、清单分桶、记忆日汇总、日结与画像使用同一时间真源。
library;

import '../../business/logical_day.dart';
import '../../core/compute/compute_library.dart';
import '../session_rotation.dart' show PartnerActivityClock;
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class TimeToolNames {
  static const String now = 'time_now';
}

/// 构建 T7 族。
List<RouterTool> buildTimeTools({
  required ClockPort clock,
  LogicalDaySettings Function()? settingsReader,
  DateTime? Function()? lastUserActivityReader,
}) => <RouterTool>[
  FnRouterTool(
    spec: ToolSpec(
      name: TimeToolNames.now,
      family: RouterToolFamilies.time,
      description: '取设备当前时间（本地时区 + 统一生活日 + 深夜作息态）。'
          '**凡是涉及「现在」「今天」「今晚」「明天」「过多久」的说法，'
          '以及建任务（task_create）、改时间（plannedStart）、设提醒之前，都必须先调用本工具**，'
          '不许凭记忆里的时间、也不许拿历史消息上的时间标签推算。\n'
          '返回字段说明：\n'
          '- nowText / todayDate / nowTime / weekdayText / localIso8601：本地时间与标准偏移格式；\n'
          '- logicalDate / rolledBack / logicalDayEnabled / dayStartHour：全应用统一生活日（默认凌晨 4 点换日，0 点为自然日）；\n'
          '- lateNight：当前是否处于深夜窗口（00:00 至 dayStartHour 前）；\n'
          '- awakeSinceEvening：深夜窗口内近 4 小时持续有对话则为 true（还没睡），静默超 4 小时为 false（早起）；\n'
          '- sleepTomorrowDate：按「还没睡」理解的「明天」（次日天亮，即 todayDate）；\n'
          '- calendarTomorrowDate：按自然日历理解的「明天」（todayDate + 1 天）。\n'
          '深夜相对时间理解与确认规则：\n'
          '1. 当 lateNight=true 且 awakeSinceEvening=true：「明天 + 早/上午/下午/晚上/具体点」按 sleepTomorrowDate（天亮后那一天）；'
          '「今天」指已过去时段按 logicalDate，指未来时段按 sleepTomorrowDate；「后天」按 calendarTomorrowDate。\n'
          '2. 当 lateNight=false 或 awakeSinceEvening=false：按自然日历理解。\n'
          '3. 写完时间相关任务/提醒后，回复必须用绝对日期 + 星期 + 相对时长说清；若按未睡与按日历理解不同，须附一句「按你还没睡算的」。\n'
          '4. 深夜窗口内若目标时间距现在 < 1 小时或 > 30 小时，先开口确认再落库。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'dayStartHour': param('integer', '生活日起点小时（0-23；缺省读全应用当前设置，默认 4）'),
          'logicalDayEnabled': param('boolean', '兼容旧参：显式传 false 时等价于 dayStartHour=0'),
        },
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final LogicalDaySettings current =
          settingsReader?.call() ?? LogicalDay.currentSettings;
      final int? argHour = ToolArgs.optInt(args, 'dayStartHour');
      final Object? rawEnabled = args['logicalDayEnabled'];
      final bool? argEnabled = rawEnabled is bool ? rawEnabled : null;
      final int effectiveHour = argEnabled == false
          ? 0
          : (argHour ?? current.effectiveStartHour);
      final bool effectiveEnabled = effectiveHour > 0;
      return ToolResult.ok(
        timeNowPayload(
          clock,
          dayStartHour: effectiveHour,
          logicalDayEnabled: effectiveEnabled,
          lastUserActivityAt: lastUserActivityReader != null
              ? lastUserActivityReader()
              : PartnerActivityClock.shared.lastActivityAt,
        ),
      );
    },
  ),
];

/// 取当前时间并组装成工具返回体。
///
/// 默认读取全应用单一真源 [LogicalDay.currentSettings]（默认 04:00 换日），
/// 并返回 `lateNight` / `awakeSinceEvening` / `sleepTomorrowDate` / `calendarTomorrowDate`。
Map<String, Object?> timeNowPayload(
  ClockPort clock, {
  int? dayStartHour,
  bool? logicalDayEnabled,
  DateTime? lastUserActivityAt,
}) {
  final LogicalDaySettings base = LogicalDay.currentSettings;
  final int effectiveHour = logicalDayEnabled == false
      ? 0
      : (dayStartHour ?? base.effectiveStartHour).clamp(0, 23);
  final bool effectiveEnabled = effectiveHour > 0;
  final LogicalDaySettings effectiveSettings = LogicalDaySettings(
    dayStartHour: effectiveHour,
  );

  final DateTime utc = clock.nowUtc().toUtc();
  final int offset = clock.defaultOffsetMinutes();
  final DateTime local = utc.add(Duration(minutes: offset));

  // 用与本地偏移一致的本地视图折算生活日与深夜作息态。
  final DateTime localClockWall = DateTime(
    local.year,
    local.month,
    local.day,
    local.hour,
    local.minute,
    local.second,
    local.millisecond,
  );
  final DateTime? lastActivityWall = lastUserActivityAt == null
      ? null
      : _toWallWithOffset(lastUserActivityAt, offset);

  final DateTime physicalDay = LogicalDay.calendarDateOf(localClockWall);
  final DateTime logicalDay = LogicalDay.logicalTodayAt(
    localClockWall,
    effectiveSettings,
  );
  final bool rolledBack = logicalDay != physicalDay;
  final bool lateNight = LogicalDay.isLateNight(
    localClockWall,
    effectiveSettings,
  );
  final bool awakeSinceEvening = LogicalDay.inferAwakeSinceEvening(
    now: localClockWall,
    lastUserActivityAt: lastActivityWall,
    settings: effectiveSettings,
  );
  final ({String sleepTomorrowDate, String calendarTomorrowDate}) tomorrow =
      LogicalDay.tomorrowDatesAt(
        localClockWall,
        settings: effectiveSettings,
        awakeSinceEvening: awakeSinceEvening,
      );

  return <String, Object?>{
    'nowText': _nowText(local, offset),
    'todayDate': LogicalDay.formatIsoDate(physicalDay),
    'nowTime': _hhmm(local),
    'weekdayText': _weekdayText(local.weekday),
    'localIso8601': '${_isoLocal(local)}${_zoneSuffix(offset)}',
    'logicalDate': LogicalDay.formatIsoDate(logicalDay),
    'rolledBack': rolledBack,
    'logicalDayEnabled': effectiveEnabled,
    'dayStartHour': effectiveHour,
    'lateNight': lateNight,
    'awakeSinceEvening': awakeSinceEvening,
    'sleepTomorrowDate': tomorrow.sleepTomorrowDate,
    'calendarTomorrowDate': tomorrow.calendarTomorrowDate,
    'local': ComputeDates.format(local),
    'utc': ComputeDates.format(utc),
    'offsetMinutes': offset,
    'weekday': local.weekday,
  };
}

DateTime _toWallWithOffset(DateTime dt, int offsetMinutes) {
  final DateTime shifted = dt.toUtc().add(Duration(minutes: offsetMinutes));
  return DateTime(
    shifted.year,
    shifted.month,
    shifted.day,
    shifted.hour,
    shifted.minute,
    shifted.second,
    shifted.millisecond,
  );
}

const List<String> _weekdayNames = <String>[
  '周一',
  '周二',
  '周三',
  '周四',
  '周五',
  '周六',
  '周日',
];

String _pad2(int value) => value.toString().padLeft(2, '0');

String _hhmm(DateTime at) => '${_pad2(at.hour)}:${_pad2(at.minute)}';

String _isoLocal(DateTime at) =>
    '${at.year.toString().padLeft(4, '0')}-${_pad2(at.month)}-${_pad2(at.day)}'
    'T${_pad2(at.hour)}:${_pad2(at.minute)}:${_pad2(at.second)}';

String _zoneSuffix(int offsetMinutes) {
  final String sign = offsetMinutes < 0 ? '-' : '+';
  final int abs = offsetMinutes.abs();
  return '$sign${_pad2(abs ~/ 60)}:${_pad2(abs % 60)}';
}

String _weekdayText(int weekday) => _weekdayNames[(weekday - 1).clamp(0, 6)];

String _nowText(DateTime at, int offsetMinutes) =>
    '现在是本地时间 ${_isoLocal(at).substring(0, 10)} '
    '${_weekdayText(at.weekday)} ${_hhmm(at)}（时区 UTC${_zoneSuffix(offsetMinutes)}）';
