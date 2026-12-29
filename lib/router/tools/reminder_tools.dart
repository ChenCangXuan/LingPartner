/// T4 提醒排程（契约 `02` §2.2.2B T4；求值规则见 `12` §12.4）。
///
/// 写入口已整体让位给任务与伙伴设置存储，本族只留两个只读工具：
/// `reminder_read_schedule` 与 `reminder_plan`。
/// `reminder_plan` 输出时补充人话日期星期与深夜歧义提示，便于确认。
library;

import '../../business/logical_day.dart';
import '../session_rotation.dart' show PartnerActivityClock;
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class ReminderToolNames {
  static const String readSchedule = 'reminder_read_schedule';
  static const String plan = 'reminder_plan';
}

/// 构建 T4 族。
List<RouterTool> buildReminderTools({
  required ReminderPort port,
  required ReadLedger ledger,
  ClockPort clock = const SystemClockPort(),
  LogicalDaySettings Function()? settingsReader,
  DateTime? Function()? lastUserActivityReader,
}) => <RouterTool>[
  FnRouterTool(
    spec: ToolSpec(
      name: ReminderToolNames.readSchedule,
      family: RouterToolFamilies.reminder,
      description: '读当前排程（已投与待投的槽）。只读。'
          '槽的形状：{at, taskId?, channel, taskIds}。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'from': param('string', '窗口起点（ISO-8601，必填——时钟由调用方给）'),
          'to': param('string', '窗口终点（ISO-8601）'),
          'taskId': param('string', '只看某条任务'),
        },
        required: const <String>['from', 'to'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final List<DomainRecord> slots = await port.readSchedule(
        fromIso: ToolArgs.needStringNamed(args, 'from', 'from'),
        toIso: ToolArgs.needStringNamed(args, 'to', 'to'),
        taskId: ToolArgs.optString(args, 'taskId'),
      );
      return ToolResult.ok(<String, Object?>{
        'slots': slots,
        'count': slots.length,
      });
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: ReminderToolNames.plan,
      family: RouterToolFamilies.reminder,
      description: '用求值器算这几个任务会产出的排程槽（不落库，用来看后果）。'
          '改提醒之前先 plan 一次，是 §12.4「模型不指挥排程」的正面用法。只读。'
          '返回的每个槽附带 humanTime（绝对日期+星期+相对时长），深夜歧义时附带 lateNightConfirmationHint 与 requiresAskBeforeWrite。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'ids': <String, Object?>{
            'type': 'array',
            'items': <String, Object?>{'type': 'string'},
            'description': '任务 id 列表',
          },
          'from': param('string', '窗口起点（ISO-8601）'),
          'to': param('string', '窗口终点（ISO-8601）'),
        },
        required: const <String>['ids', 'from', 'to'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final List<String> ids = ToolArgs.needIds(args, 'ids');
      final List<DomainRecord> rawSlots = await port.planOccurrences(
        taskIds: ids,
        fromIso: ToolArgs.needStringNamed(args, 'from', 'from'),
        toIso: ToolArgs.needStringNamed(args, 'to', 'to'),
      );
      final int offset = clock.defaultOffsetMinutes();
      final DateTime nowWall = _wallAtOffset(clock.nowUtc(), offset);
      final DateTime? lastActivity = lastUserActivityReader != null
          ? lastUserActivityReader()
          : PartnerActivityClock.shared.lastActivityAt;
      final DateTime? lastActivityWall =
          lastActivity == null ? null : _wallAtOffset(lastActivity, offset);
      final LogicalDaySettings settings =
          settingsReader?.call() ?? LogicalDay.currentSettings;

      final bool awake = LogicalDay.inferAwakeSinceEvening(
        now: nowWall,
        lastUserActivityAt: lastActivityWall,
        settings: settings,
      );

      final List<DomainRecord> enriched = <DomainRecord>[];
      for (final DomainRecord slot in rawSlots) {
        final Object? atRaw = slot['at'];
        final DateTime? parsed = atRaw is String ? DateTime.tryParse(atRaw) : null;
        if (parsed == null) {
          enriched.add(slot);
          continue;
        }
        final LateNightScheduleCheck check = LogicalDay.checkLateNightSchedule(
          now: nowWall,
          target: _wallAtOffset(parsed, offset),
          awakeSinceEvening: awake,
          settings: settings,
        );
        enriched.add(<String, Object?>{
          ...slot,
          'humanTime': check.humanTime,
          if (check.confirmationHint != null)
            'lateNightConfirmationHint': check.confirmationHint,
          if (check.requiresAskBeforeWrite) 'requiresAskBeforeWrite': true,
          if (check.askBeforeWriteReason != null)
            'askReason': check.askBeforeWriteReason,
        });
      }
      return ToolResult.ok(<String, Object?>{
        'slots': enriched,
        'count': enriched.length,
        'planned': false,
      });
    },
  ),
];

DateTime _wallAtOffset(DateTime dt, int offsetMinutes) {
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
