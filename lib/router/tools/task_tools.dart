/// T1 任务读写（契约 `02` §2.2.2B T1；写须先读按 `12` §12.15）。
///
/// 这一族的存在就是 RW-23 的落点：「记一条任务」「改日期」「查今天有什么」
/// 全部由 Router 自己做完，`assignments` 表零新增。判据在 `02` §2.2.2A 的判例表里。
///
/// 三个不肯含糊的形状：
/// - **读与写分开成不同工具**：读才进已读集合，写只校验已读集合。合成一个
///   「upsert」就没法表达 W1（先读全文才许改）。
/// - **批量逐条校验**（W2）：一条没读过整体拒，不部分执行。
/// - **软删**：端口只写 `deletedAt`，审计链要能回答「这条去哪了」。
library;

import '../../business/logical_day.dart';
import '../session_rotation.dart' show PartnerActivityClock;
import '../tool_api.dart';
import 'domain_ports.dart';
import 'time_tools.dart';
import 'tool_support.dart';

/// 任务族的稳定工具名（进闭集，改名即破坏历史 transcript）。
abstract final class TaskToolNames {
  static const String read = 'task_read';
  static const String create = 'task_create';
  static const String update = 'task_update';
  static const String delete = 'task_delete';
  static const String move = 'task_move';
  static const String setParent = 'task_set_parent';
  static const String reorder = 'task_reorder';
}

/// 构建 T1 族。
List<RouterTool> buildTaskTools({
  required TaskPort port,
  required ReadLedger ledger,
  ClockPort clock = const SystemClockPort(),
  LogicalDaySettings Function()? settingsReader,
  DateTime? Function()? lastUserActivityReader,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.read,
          family: RouterToolFamilies.taskCrud,
          description: '读任务全文（单条或一批）。这是修改的前置条件：'
              '没读过的任务不许改。读过的 id 进入已读集合，同一会话内长期有效。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'ids': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '任务 id 列表，或单个 id 字符串',
              },
            },
            required: const <String>['ids'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final List<String> ids = ToolArgs.needIds(args, 'ids');
          final List<DomainRecord> found = await port.readTasks(ids);
          // 只把真实读到的记进已读集合：不存在的 id 不该被「已读」掩护过去。
          ledger.markReadAll(
            ReadDomains.task,
            found.map((DomainRecord r) => '${r['id']}'),
          );
          final List<String> notFound = <String>[
            for (final String id in ids)
              if (!found.any((DomainRecord r) => '${r['id']}' == id)) id,
          ];
          return ToolResult.ok(<String, Object?>{
            'tasks': found,
            'count': found.length,
            if (notFound.isNotEmpty) 'notFound': notFound,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.create,
          family: RouterToolFamilies.taskCrud,
          description: '新建一条任务。写回返回 status: pending_confirmation，壳会把确认卡挂在'
              '本条回复下方、由用户点了才算数；你只需把这件事说清楚，不要说成已经建好了。'
              '新增不需要先读（§12.15 W4）。\n'
              '**时间必须先取基准**：先调 time_now，用它的 todayDate / localIso8601 拼时刻，'
              '不许凭记忆、也不许拿历史消息上的时间标签推算。plannedStart / plannedEnd '
              '必须是**带时区偏移**的 ISO-8601 字符串，形状如 2026-11-30T17:30:00+08:00'
              '（偏移就用 time_now 返回的 offsetMinutes 换算出来，本地时区 +08:00 即该形状）。\n'
              '**「今晚 5:30 提醒我做饭」这类要的是「某时刻提醒」：把 plannedStart 设成那一刻即可，'
              '提醒由 plannedStart 派生，不需要另填提醒字段**；用户给了时长再补 plannedEnd。\n'
              'fields 里只认这些键（多传未知键会被拒，键名照抄）：\n'
              '- title：必填，说清要做什么（「做饭」），不要把时间塞进标题；\n'
              '- content：备注正文，放用户原话里的补充要求，别把 title 原样复述一遍；\n'
              '- plannedStart：开始/提醒时刻，带偏移 ISO-8601，提醒就由它派生；\n'
              '- plannedEnd：结束时刻，带偏移 ISO-8601，可省；\n'
              '- status：pending（待办）或 completed（已完成），默认 pending；\n'
              '- priority：low / medium / high，可省；\n'
              '- listId / parentTaskId：目标清单 id、父任务 id，须是已有 id；\n'
              '- siblingOrder：兄弟之间的排序小数，可省；\n'
              '- recurrence：循环规则串，可省。\n'
              '返回 proposalId 与 status；pending_confirmation 是等待确认，不是已落库。'
              '若返回里含 humanTime 与 lateNightConfirmationHint，回复须直接采用人话日期与星期，'
              '并附上「按你还没睡算的」提示；若返回 needs_confirmation，须先向用户开口确认后再传 confirmed=true。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'fields': param('object', '任务字段'),
              'confirmed': param('boolean', '深夜异常跨度（<1h 或 >30h）经用户确认后传 true'),
            },
            required: const <String>['fields'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DomainRecord fields = ToolArgs.needMap(args, 'fields');
          ToolArgs.requireNonEmptyString(fields, 'title', 'fields.title');
          final bool confirmed = ToolArgs.optBool(args, 'confirmed', false);
          final Object? plannedRaw = fields['plannedStart'] ?? fields['dueAt'];
          final DateTime? planned = plannedRaw is String
              ? DateTime.tryParse(plannedRaw)
              : null;
          final DateTime now = clock.nowUtc().toUtc();
          final DateTime? plannedUtc = planned?.toUtc();
          final bool looksStale = plannedUtc != null &&
              plannedUtc.isBefore(now.subtract(const Duration(hours: 24))) &&
              plannedUtc.isAfter(now.subtract(const Duration(days: 14)));
          if (looksStale) {
            return ToolResult.softFail(
              'bad_argument:plannedStart',
              <String, Object?>{
                ...timeNowPayload(clock),
                'plannedStart': plannedRaw,
                'hint': 'plannedStart 比现在早超过 24 小时，多半是把历史消息上的'
                    '旧日期当成了今天；先调用 time_now，用 todayDate / localIso8601 '
                    '重拼后再试。本次没有创建任何任务。',
              },
            );
          }
          final ({LateNightScheduleCheck check, Duration delta})? timeCheck =
              _evaluateScheduleTime(
                planned: planned,
                clock: clock,
                settingsReader: settingsReader,
                lastUserActivityReader: lastUserActivityReader,
              );
          if (timeCheck != null &&
              timeCheck.check.requiresAskBeforeWrite &&
              !confirmed) {
            return ToolResult.softFail(
              'needs_confirmation:late_night_time',
              <String, Object?>{
                'status': 'needs_confirmation',
                'requiresAskBeforeWrite': true,
                'reason': timeCheck.check.askBeforeWriteReason,
                'humanTime': timeCheck.check.humanTime,
                'deltaMinutes': timeCheck.delta.inMinutes,
                if (timeCheck.check.confirmationHint != null)
                  'lateNightConfirmationHint': timeCheck.check.confirmationHint,
                'hint': '深夜窗口内推算出的目标时刻距现在过近（<1小时）或过远（>30小时），'
                    '先向用户确认具体日期与时刻，用户确认后再带 confirmed=true 写入。',
              },
            );
          }
          final DomainRecord created = await port.createTask(
            fields,
            context: WriteContext.forCreate(ReadDomains.task, ledger),
          );
          if (timeCheck == null) return ToolResult.ok(created);
          return ToolResult.ok(<String, Object?>{
            ...created,
            'humanTime': timeCheck.check.humanTime,
            if (timeCheck.check.confirmationHint != null)
              'lateNightConfirmationHint': timeCheck.check.confirmationHint,
            'lateNight': timeCheck.check.lateNight,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.update,
          family: RouterToolFamilies.taskCrud,
          description: '改一条任务（补丁形状：只给要改的字段，没给的保持原样）。'
              '**必须先用 task_read 读过该任务**，否则拒（must-read-first）；改时间前先调 time_now。\n'
              'patch 里可认的键：title / content / plannedStart / plannedEnd / status'
              '（pending 待办、completed 已完成）/ priority（low / medium / high）/ listId /'
              'parentTaskId / siblingOrder / recurrence。plannedStart / plannedEnd 用带时区偏移的'
              'ISO-8601（如 2026-12-01T07:50:00+08:00），改提醒时刻就改 plannedStart。\n'
              '改 status 为 completed 时壳补完成时间，改回 pending 会清掉；未知键会被拒。'
              '返回 status: pending_confirmation，等用户点确认。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '任务 id'),
              'patch': param('object', '要改的字段'),
              'confirmed': param('boolean', '深夜异常跨度（<1h 或 >30h）经用户确认后传 true'),
            },
            required: const <String>['id', 'patch'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final DomainRecord patch = ToolArgs.needMap(args, 'patch');
          final bool confirmed = ToolArgs.optBool(args, 'confirmed', false);
          final WriteContext context = WriteContext(
            domain: ReadDomains.task,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          final Object? plannedRaw = patch['plannedStart'] ?? patch['dueAt'];
          final DateTime? planned = plannedRaw is String
              ? DateTime.tryParse(plannedRaw)
              : null;
          final ({LateNightScheduleCheck check, Duration delta})? timeCheck =
              _evaluateScheduleTime(
                planned: planned,
                clock: clock,
                settingsReader: settingsReader,
                lastUserActivityReader: lastUserActivityReader,
              );
          if (timeCheck != null &&
              timeCheck.check.requiresAskBeforeWrite &&
              !confirmed) {
            return ToolResult.softFail(
              'needs_confirmation:late_night_time',
              <String, Object?>{
                'status': 'needs_confirmation',
                'requiresAskBeforeWrite': true,
                'reason': timeCheck.check.askBeforeWriteReason,
                'humanTime': timeCheck.check.humanTime,
                'deltaMinutes': timeCheck.delta.inMinutes,
                if (timeCheck.check.confirmationHint != null)
                  'lateNightConfirmationHint': timeCheck.check.confirmationHint,
                'hint': '深夜窗口内推算出的目标时刻距现在过近（<1小时）或过远（>30小时），'
                    '先向用户确认具体日期与时刻，用户确认后再带 confirmed=true 修改。',
              },
            );
          }
          final DomainRecord updated = await port.updateTask(
            id,
            patch,
            context: context,
          );
          if (timeCheck == null) return ToolResult.ok(updated);
          return ToolResult.ok(<String, Object?>{
            ...updated,
            'humanTime': timeCheck.check.humanTime,
            if (timeCheck.check.confirmationHint != null)
              'lateNightConfirmationHint': timeCheck.check.confirmationHint,
            'lateNight': timeCheck.check.lateNight,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.delete,
          family: RouterToolFamilies.taskCrud,
          description: '删除任务（软删：写 deletedAt，之后查不到但审计里还在）。同样要求先读过。'
              '返回 status: pending_confirmation，等用户在确认卡上点确认才算删掉；说给用户时别'
              '说成已删除。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '任务 id'),
            },
            required: const <String>['id'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final WriteContext context = WriteContext(
            domain: ReadDomains.task,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          final DomainRecord result = await port.deleteTask(
            id,
            context: context,
          );
          return ToolResult.ok(result);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.move,
          family: RouterToolFamilies.taskCrud,
          description: '移动任务到别的清单/分组，或改它在兄弟间的顺序。要求先读过。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '任务 id'),
              'toListId': param('string', '目标清单 id'),
              'toGroupId': param('string', '目标分组 id'),
              'sortOrder': param('integer', '目标顺序号'),
            },
            required: const <String>['id'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final WriteContext context = WriteContext(
            domain: ReadDomains.task,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          final DomainRecord moved = await port.moveTask(
            id,
            toListId: ToolArgs.optString(args, 'toListId'),
            toGroupId: ToolArgs.optString(args, 'toGroupId'),
            sortOrder: ToolArgs.optInt(args, 'sortOrder'),
            context: context,
          );
          return ToolResult.ok(moved);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.setParent,
          family: RouterToolFamilies.taskCrud,
          description: '改父子关系（parentTaskId 传 null/空串表示解除）。要求先读过。'
              '端口负责拦环。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '任务 id'),
              'parentTaskId': param('string', '新父任务 id；空表示升到顶层'),
            },
            required: const <String>['id'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final String? parent = ToolArgs.optString(args, 'parentTaskId');
          final WriteContext context = WriteContext(
            domain: ReadDomains.task,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          final DomainRecord updated = await port.setTaskParent(
            id,
            parent,
            context: context,
          );
          return ToolResult.ok(updated);
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: TaskToolNames.reorder,
          family: RouterToolFamilies.taskCrud,
          description: '按给定顺序整段重排一个清单里的任务。'
              '一次给全有序 id（逐条改会有顺序竞态）。要求每条都先读过。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'listId': param('string', '清单 id'),
              'ids': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '目标顺序的任务 id 列表',
              },
            },
            required: const <String>['listId', 'ids'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String listId = ToolArgs.needStringNamed(args, 'listId', 'listId');
          final List<String> ids = ToolArgs.needIds(args, 'ids');
          if (ids.length > WriteContext.maxBatchWrites) {
            return ToolResult.fail(
              '${ToolErrorCodes.batchOverLimit}(本次 ${ids.length} 条)',
            );
          }
          final WriteContext context = WriteContext(
            domain: ReadDomains.task,
            targetIds: ids,
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: ids);
          if (refusal != null) return refusal;
          final DomainRecord result = await port.reorderTasks(
            listId,
            ids,
            context: context,
          );
          return ToolResult.ok(result);
        },
      ),
    ];

({LateNightScheduleCheck check, Duration delta})? _evaluateScheduleTime({
  required DateTime? planned,
  required ClockPort clock,
  LogicalDaySettings Function()? settingsReader,
  DateTime? Function()? lastUserActivityReader,
}) {
  if (planned == null) return null;
  final int offset = clock.defaultOffsetMinutes();
  final DateTime nowWall = _wallAtOffset(clock.nowUtc(), offset);
  final DateTime targetWall = _wallAtOffset(planned, offset);
  final LogicalDaySettings settings =
      settingsReader?.call() ?? LogicalDay.currentSettings;
  final DateTime? lastActivity = lastUserActivityReader != null
      ? lastUserActivityReader()
      : PartnerActivityClock.shared.lastActivityAt;
  final DateTime? lastActivityWall =
      lastActivity == null ? null : _wallAtOffset(lastActivity, offset);
  final bool awake = LogicalDay.inferAwakeSinceEvening(
    now: nowWall,
    lastUserActivityAt: lastActivityWall,
    settings: settings,
  );
  final LateNightScheduleCheck check = LogicalDay.checkLateNightSchedule(
    now: nowWall,
    target: targetWall,
    awakeSinceEvening: awake,
    settings: settings,
  );
  return (check: check, delta: targetWall.difference(nowWall));
}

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
