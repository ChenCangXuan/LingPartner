/// 时间族（4）：`time_date_add` / `time_date_diff` / `time_zone_convert` / `time_logical_day`
/// （契约 `06` §6.3.11）。
///
/// ## 与 Router 侧 `time_*` 的两处差异（都是契约规定的，不是疏忽）
///
/// 1. **参数名**：手机侧用 `date`，Router 侧用 `from`（`06` §6.2 的 T7 参数表）。
///    这里按 §6.3.11 写 `date`，不为了「复用」把契约改掉。
/// 2. **单位闭集**：手机侧只有 6 个单位（`day|week|month|year|hour|minute`），
///    Router 侧多出秒与毫秒。窄的那一套是给模型用的：手机 Worker 不需要毫秒。
///
/// ## 算术全部走 `ComputeDates`
///
/// `lib/core/compute/compute_library.dart::ComputeDates` 已经解决了三个真问题
/// （不用 `DateTime.parse` 避免本机时区污染、月/年按日历并夹到月末、整天按日界算）。
/// 重写一份的后果是同一句「加一个月」在两个工具里给出不同的日期。
///
/// ## 时区换算用 `package:timezone` 的 10 年数据
///
/// 只加载 `latest_10y`（259 KB）而不是 `latest_all`（1.3 MB）：本工具做的是
/// 「现在前后十年内的换算」，历史时区变更与 2035 年后的规则不在需求内。
library;

import 'package:timezone/data/latest_10y.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../../core/compute/compute_library.dart';
import '../../core/compute/compute_sandbox.dart';
import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 手机侧时间单位闭集（`06` §6.3.11）。
const List<String> kPhoneTimeUnits = <String>[
  'day',
  'week',
  'month',
  'year',
  'hour',
  'minute',
];

/// 时区数据库是否已初始化（`package:timezone` 的全局一次性状态）。
bool _tzReady = false;

/// 惰性初始化时区库。
///
/// **只在真正用到时初始化**：四个工具里只有两个碰时区，把 259 KB 的解析
/// 放在每次 Worker 启动时是白花的时间。
void _ensureTz() {
  if (_tzReady) return;
  tzdata.initializeTimeZones();
  _tzReady = true;
}

/// 测试用：把初始化标记清掉（让下一次调用重新装载）。
void resetTimeZoneForTest() => _tzReady = false;

/// 构建时间族。
List<LocalTool> buildTimeTools() => <LocalTool>[
  PhoneTool(
    spec: ToolSpec(
      name: PhoneToolNames.timeDateAdd,
      family: PhoneToolFamilies.time,
      description: '日期加法：在给定日期上加减若干天/周/月/年/小时/分钟，返回 ISO 时间。'
          '月与年按日历并夹到月末（1-31 加一个月 = 2-28/2-29）。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'date': param('string', '起始时刻，ISO-8601 带偏移（如 2026-11-12T09:00:00+08:00）'),
          'amount': <String, Object?>{
            'type': 'integer',
            'description': '加减量，-100000..100000，负数表示往前',
          },
          'unit': <String, Object?>{
            'type': 'string',
            'description': '单位',
            'enum': kPhoneTimeUnits,
          },
        },
        required: const <String>['date', 'amount', 'unit'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String date = ToolArgs.needString(args, 'date');
      final int amount = ToolArgs.needInt(args, 'amount');
      if (amount < -100000 || amount > 100000) {
        return const ToolResult.fail('bad_argument:amount(需 -100000..100000)');
      }
      final String unit = ToolArgs.needEnum(args, 'unit', kPhoneTimeUnits);
      try {
        final DateTime from = ComputeDates.parse(date, 'date');
        final DateTime result = ComputeDates.add(from, amount, unit);
        return ToolResult.ok(<String, Object?>{
          'value': ComputeDates.format(result),
          'unit': unit,
          'zone': _offsetOf(date),
          'source': date,
        });
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code);
      }
    },
  ),
  PhoneTool(
    spec: ToolSpec(
      name: PhoneToolNames.timeDateDiff,
      family: PhoneToolFamilies.time,
      description: '日期差：返回 from 到 to 的差值。整天按日界算'
          '（23:00 到次日 01:00 记 1 天），月与年按整月计。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'from': param('string', '起点，ISO-8601 带偏移'),
          'to': param('string', '终点，ISO-8601 带偏移'),
          'unit': <String, Object?>{
            'type': 'string',
            'description': '单位',
            'enum': kPhoneTimeUnits,
          },
        },
        required: const <String>['from', 'to', 'unit'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String from = ToolArgs.needString(args, 'from');
      final String to = ToolArgs.needString(args, 'to');
      final String unit = ToolArgs.needEnum(args, 'unit', kPhoneTimeUnits);
      try {
        final num value = ComputeDates.diff(
          ComputeDates.parse(from, 'from'),
          ComputeDates.parse(to, 'to'),
          unit,
        );
        return ToolResult.ok(<String, Object?>{
          'value': value,
          'unit': unit,
          'zone': _offsetOf(from),
          'source': '$from → $to',
        });
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code);
      }
    },
  ),
  PhoneTool(
    spec: ToolSpec(
      name: PhoneToolNames.timeZoneConvert,
      family: PhoneToolFamilies.time,
      description: '时区换算：把同一瞬时换算到目标时区的墙上时间（IANA 名，如 Asia/Shanghai）。'
          '返回带偏移的 ISO 时间。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'date': param('string', '时刻，ISO-8601 带偏移'),
          'toZone': param('string', '目标时区（IANA 名，如 Asia/Shanghai）'),
          'fromZone': param('string', '源时区（IANA 名）；省略时取 date 自带偏移'),
        },
        required: const <String>['date', 'toZone'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String date = ToolArgs.needString(args, 'date');
      final String toZone = ToolArgs.needString(args, 'toZone');
      final String? fromZone = ToolArgs.optString(args, 'fromZone');
      _ensureTz();
      final tz.Location? target = _location(toZone);
      if (target == null) {
        return ToolResult.fail('bad_argument:toZone(未知时区「$toZone」)');
      }
      try {
        // 源时区：显式给了 IANA 名就按它解释墙上时间，否则信任 date 自带偏移。
        final DateTime instant;
        if (fromZone != null && fromZone.trim().isNotEmpty) {
          final tz.Location? source = _location(fromZone.trim());
          if (source == null) {
            return ToolResult.fail('bad_argument:fromZone(未知时区「$fromZone」)');
          }
          final DateTime wall = ComputeDates.parse(date, 'date');
          instant = tz.TZDateTime(
            source,
            wall.year,
            wall.month,
            wall.day,
            wall.hour,
            wall.minute,
            wall.second,
          ).toUtc();
        } else {
          instant = ComputeDates.parse(date, 'date');
        }
        final tz.TZDateTime shifted = tz.TZDateTime.from(instant, target);
        return ToolResult.ok(<String, Object?>{
          'value': _formatTz(shifted),
          'unit': 'instant',
          'zone': toZone,
          'source': date,
        });
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code);
      }
    },
  ),
  PhoneTool(
    spec: ToolSpec(
      name: PhoneToolNames.timeLogicalDay,
      family: PhoneToolFamilies.time,
      description: '逻辑日判定：凌晨若干点之前算「前一天」（如 cutoverHour=4 时 '
          '03:00 属于前一天）。返回逻辑日、物理日与是否回退。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'date': param('string', '时刻，ISO-8601 带偏移'),
          'cutoverHour': <String, Object?>{
            'type': 'integer',
            'description': '日界小时，0–23，默认 4',
          },
          'zone': param('string', '判定用的时区（IANA 名）；省略则用 date 自带偏移'),
        },
        required: const <String>['date'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String date = ToolArgs.needString(args, 'date');
      final int cutover = ToolArgs.optInt(args, 'cutoverHour') ?? 4;
      if (cutover < 0 || cutover > 23) {
        return const ToolResult.fail('bad_argument:cutoverHour(需 0–23)');
      }
      final String? zone = ToolArgs.optString(args, 'zone');
      try {
        DateTime wall = ComputeDates.parse(date, 'date');
        if (zone != null && zone.trim().isNotEmpty) {
          _ensureTz();
          final tz.Location? location = _location(zone.trim());
          if (location == null) {
            return ToolResult.fail('bad_argument:zone(未知时区「$zone」)');
          }
          final tz.TZDateTime shifted = tz.TZDateTime.from(wall, location);
          wall = DateTime.utc(
            shifted.year,
            shifted.month,
            shifted.day,
            shifted.hour,
            shifted.minute,
            shifted.second,
          );
        }
        final result = ComputeDates.logicalDay(wall, cutover, true, 'date');
        return ToolResult.ok(<String, Object?>{
          'value': result.logicalDate,
          'unit': 'day',
          'zone': zone?.trim().isNotEmpty == true ? zone!.trim() : _offsetOf(date),
          'source': date,
          'physicalDate': result.physicalDate,
          'rolledBack': result.rolledBack,
        });
      } on ComputeAbort catch (abort) {
        return ToolResult.fail(abort.code);
      }
    },
  ),
];

/// 取 IANA 时区；名字不认识返回 null（**不抛**：那是模型的参数错误）。
tz.Location? _location(String name) {
  try {
    return tz.getLocation(name);
  } on Object {
    return null;
  }
}

/// 带偏移的 ISO 串（`2026-11-12T09:00:00+08:00`）。
String _formatTz(tz.TZDateTime value) {
  final int minutes = value.timeZoneOffset.inMinutes;
  final String sign = minutes < 0 ? '-' : '+';
  final int abs = minutes.abs();
  final String hh = abs ~/ 60 < 10 ? '0${abs ~/ 60}' : '${abs ~/ 60}';
  final String mm = abs % 60 < 10 ? '0${abs % 60}' : '${abs % 60}';
  String two(int v) => v < 10 ? '0$v' : '$v';
  return '${value.year.toString().padLeft(4, '0')}-${two(value.month)}-${two(value.day)}'
      'T${two(value.hour)}:${two(value.minute)}:${two(value.second)}$sign$hh:$mm';
}

/// 从 ISO 串尾部取偏移（`+08:00` / `Z` / 无标记 → `local`）。
String _offsetOf(String iso) {
  final String text = iso.trim();
  if (text.endsWith('Z') || text.endsWith('z')) return 'UTC';
  final RegExpMatch? match = RegExp(
    r'([+-])(\d{2}):?(\d{2})$',
  ).firstMatch(text);
  if (match == null) return 'local';
  return '${match.group(1)}${match.group(2)}:${match.group(3)}';
}
