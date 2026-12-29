/// T11 重复任务工具面（契约 docs/spec/06-工具面.md §6.2.4 的 T11 表）。
///
/// 四个工具：routine_create / routine_list / routine_cancel / routine_run_now。
///
/// 三条口径（与既有族一致的取舍，理由写在这里，免得以后被当成疏漏）：
///
/// 1. **routine_list 对每条摘要调 ledger.markRead(ReadDomains.routine, id)**
///    ——这是对「摘要调用方不许用 markRead」的**有意偏离**。T11 没有单项读
///    工具（族里只有 create / list / cancel / run_now），若列表摘要不落已读
///    集合，routine_cancel 的 must-read-first 就永远不可达：模型永远先撞上
///    未读拒绝，连取消一个自己刚列出来的重复任务都做不到。这与 task_list /
///    person_list 的「摘要不进已读」是故意相反的两套纪律，不是笔误。
/// 2. **本文件不产生任何时间副作用**：定时器的落盘与触发一律在 lib/present/
///    一侧，工具层只做参数校验与端口调用。工具层自己起定时器，等于 Router
///    侧多了一份运行态，重启即丢。
/// 3. **rrule 不在工具层解析**：形状与稳定码在 lib/core/domain/routine/
///    rrule.dart，工具层把字符串原样交给端口；端口抛
///    DomainFailure('bad_argument', 'rrule_*') 时由 FnRouterTool 转成
///    bad_argument:<码>，工具层不重复实现一套解析（两套解析必然漂移）。
library;

import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// T11 重复任务端口（工具面唯一取数面）。
///
/// 端口返回的都是记录映射，不把数据层的行对象泄进模型上下文。
abstract class RoutinePort {
  /// 建一条重复任务。
  Future<DomainRecord> create({
    required String title,
    required String prompt,
    required String rrule,
    required String target,
    required bool enabled,
  });

  /// 列重复任务（游标分页）。
  Future<DomainRecord> list({
    required bool activeOnly,
    required int limit,
    String? cursor,
  });

  /// 取消一条重复任务。
  Future<DomainRecord> cancel(String routineId, {String? reason});

  /// 立刻跑一次重复任务。
  Future<DomainRecord> runNow(String routineId, {int? maxGoalRounds});

  /// 当前时刻（缺省「今天」时取它）。
  ///
  /// 挂在端口上而不是在工具层直接读系统时钟：否则「现在几点」这条判据
  /// 没法测，测试只能跟着机器时区漂。
  DateTime now();
}

/// 未接端口时的缺席实现：每个方法一律抛 no_port:T11。
///
/// 不返回空列表：空列表会被读成「没有重复任务」，而事实是「这一侧没接上」。
final class AbsentRoutinePort implements RoutinePort {
  const AbsentRoutinePort();

  Never _absent() => throw const DomainFailure('no_port:T11');

  @override
  Future<DomainRecord> create({
    required String title,
    required String prompt,
    required String rrule,
    required String target,
    required bool enabled,
  }) =>
      _absent();

  @override
  Future<DomainRecord> list({
    required bool activeOnly,
    required int limit,
    String? cursor,
  }) =>
      _absent();

  @override
  Future<DomainRecord> cancel(String routineId, {String? reason}) => _absent();

  @override
  Future<DomainRecord> runNow(String routineId, {int? maxGoalRounds}) =>
      _absent();

  @override
  DateTime now() => _absent();
}

/// T11 的四个工具名（稳定，改名即破坏历史 transcript 的兼容性）。
abstract final class RoutineToolNames {
  static const String create = 'routine_create';
  static const String list = 'routine_list';
  static const String cancel = 'routine_cancel';
  static const String runNow = 'routine_run_now';
}

/// 重复任务的投递目标闭集（契约 06 §6.2.4）。
const List<String> kRoutineTargets = <String>['this_session', 'new_once', 'new'];

/// 重复任务 id 前缀。
const String kRoutineIdPrefix = 'rtn_';

/// title 长度上限。
const int kRoutineMaxTitleChars = 120;

/// prompt 长度上限。
const int kRoutineMaxPromptChars = 4096;

/// reason 长度上限。
const int kRoutineMaxReasonChars = 200;

/// routineId 长度上限。
const int kRoutineMaxIdChars = 80;

/// 列表默认条数。
const int kRoutineListDefaultLimit = 20;

/// 列表硬上限（越界即 bad_argument，不夹取）。
const int kRoutineListMaxLimit = 100;

/// run_now 的 maxGoalRounds 上下限。
const int kRoutineMaxGoalRoundsMin = 1;
const int kRoutineMaxGoalRoundsMax = 50;

/// 构建 T11 族（四个工具）。
List<RouterTool> buildRoutineTools({
  required RoutinePort port,
  required ReadLedger ledger,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: RoutineToolNames.create,
          family: RouterToolFamilies.routine,
          description:
              '新建一条重复任务（定时提醒/例行公事）：标题、提示词、两行 rrule、投递目标。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'title': param(
                'string',
                '任务标题，1–$kRoutineMaxTitleChars 字符（按字符数算）',
              ),
              'prompt': param(
                'string',
                '每次触发时交给伙伴的提示词，1–$kRoutineMaxPromptChars 字符',
              ),
              'rrule': param(
                'string',
                '两行重复规则：第一行 DTSTART（ISO 8601 带偏移，如 '
                    '2026-11-16T09:00:00+08:00），第二行 RRULE（如 '
                    'RRULE:FREQ=WEEKLY;BYDAY=MO,WE;COUNT=20）',
              ),
              'target': <String, Object?>{
                'type': 'string',
                'enum': kRoutineTargets,
                'description': '投递目标：this_session（当前会话） | new_once（每次新会话） | new（每次新会话，可并行）',
              },
              'enabled': param('boolean', '是否立即启用，默认 true'),
            },
            required: const <String>['title', 'prompt', 'rrule', 'target'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String title = _boundedText(
            args,
            'title',
            min: 1,
            max: kRoutineMaxTitleChars,
          );
          final String prompt = _boundedText(
            args,
            'prompt',
            min: 1,
            max: kRoutineMaxPromptChars,
          );
          // rrule 原样交端口：解析规则只有一套（在领域层），工具层再解析一遍
          // 就多一个会漂移的口径。
          final String rrule = ToolArgs.needString(args, 'rrule');
          final String target = ToolArgs.needEnum(args, 'target', kRoutineTargets);
          final bool enabled = ToolArgs.optBool(args, 'enabled', true);
          final DomainRecord record = await port.create(
            title: title,
            prompt: prompt,
            rrule: rrule,
            target: target,
            enabled: enabled,
          );
          return ToolResult.ok(<String, Object?>{
            'routineId': record['routineId'],
            'nextOccurrenceUtc': record['nextOccurrenceUtc'],
            'nextOccurrenceLocal': record['nextOccurrenceLocal'],
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RoutineToolNames.list,
          family: RouterToolFamilies.routine,
          description: '列重复任务（默认只列启用中的），支持游标分页。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'activeOnly': param('boolean', '只列启用中的，默认 true'),
              'limit': param(
                'integer',
                '条数上限 1–$kRoutineListMaxLimit，默认 $kRoutineListDefaultLimit',
              ),
              'cursor': param('string', '上一页的 nextCursor（原样回传）'),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final bool activeOnly = ToolArgs.optBool(args, 'activeOnly', true);
          final int limit = _boundedInt(
            args,
            'limit',
            min: 1,
            max: kRoutineListMaxLimit,
            fallback: kRoutineListDefaultLimit,
          );
          final String? cursor = _cursorToken(args);
          final DomainRecord record = await port.list(
            activeOnly: activeOnly,
            limit: limit,
            cursor: cursor,
          );
          final Object? rawItems = record['routines'];
          final List<Object?> items =
              rawItems is List<Object?> ? rawItems : const <Object?>[];
          final List<Map<String, Object?>> routines = <Map<String, Object?>>[];
          for (final Object? item in items) {
            if (item is! Map) continue;
            final String routineId = item['routineId']?.toString() ?? '';
            if (routineId.isEmpty) continue;
            // 有意偏离：列表摘要落已读集合（见文件头第 1 条）。
            // T11 没有单项读工具，不标已读则 cancel 的 must-read-first 永不可达。
            ledger.markRead(ReadDomains.routine, routineId);
            routines.add(<String, Object?>{
              'routineId': routineId,
              'title': item['title'],
              'rrule': item['rrule'],
              'target': item['target'],
              'active': item['active'],
              'nextOccurrenceUtc': item['nextOccurrenceUtc'],
            });
          }
          return ToolResult.ok(<String, Object?>{
            'routines': routines,
            'nextCursor': record['nextCursor'],
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RoutineToolNames.cancel,
          family: RouterToolFamilies.routine,
          description: '取消一条重复任务（取消后不再按 rrule 触发）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'routineId': param('string', '重复任务 id（rtn_ 前缀）'),
              'reason': param(
                'string',
                '取消原因，≤$kRoutineMaxReasonChars 字符',
              ),
            },
            required: const <String>['routineId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String routineId = _routineId(args);
          final String? reason = ToolArgs.optString(args, 'reason');
          if (reason != null && reason.runes.length > kRoutineMaxReasonChars) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'reason');
          }
          final WriteContext context = WriteContext(
            domain: ReadDomains.routine,
            targetIds: <String>[routineId],
            ledger: ledger,
          );
          final ToolResult? blocked =
              guardWrite(context: context, ids: <String>[routineId]);
          if (blocked != null) return blocked;
          final DomainRecord record = await port.cancel(routineId, reason: reason);
          return ToolResult.ok(<String, Object?>{
            'routineId': routineId,
            'active': false,
            'cancelledAt': record['cancelledAt'] ??
                port.now().toUtc().toIso8601String(),
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RoutineToolNames.runNow,
          family: RouterToolFamilies.routine,
          description: '立刻跑一次重复任务（不等下一次触发时刻）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'routineId': param('string', '重复任务 id（rtn_ 前缀）'),
              'maxGoalRounds': param(
                'integer',
                '执行轮次上限 $kRoutineMaxGoalRoundsMin–$kRoutineMaxGoalRoundsMax'
                    '（越界即 bad_argument；不给则沿用 Worker 默认 12）',
              ),
            },
            required: const <String>['routineId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String routineId = _routineId(args);
          final int? maxGoalRounds = ToolArgs.optInt(args, 'maxGoalRounds');
          if (maxGoalRounds != null &&
              (maxGoalRounds < kRoutineMaxGoalRoundsMin ||
                  maxGoalRounds > kRoutineMaxGoalRoundsMax)) {
            throw const ArgumentErrorLite(
              ToolErrorCodes.badArgument,
              'maxGoalRounds',
            );
          }
          // 校验过就**真下传**：调用方明确要了 20 轮，落地时却按 12 轮跑，
          // 是把这个参数变成谎话。范围外的值不夹取（夹取会把「我要 200 轮」
          // 悄悄改成 50 轮，调用方以为生效了）。
          //
          // 不给（null）时**不补默认值**：Worker 侧默认 12 是它自己的事，
          // 这里补一个 12 会让「没提要求」与「要求 12 轮」变成同一件事。
          final DomainRecord record = await port.runNow(
            routineId,
            maxGoalRounds: maxGoalRounds,
          );
          return ToolResult.ok(<String, Object?>{
            'runId': record['runId'],
            'routineId': routineId,
            'state': record['state'],
          });
        },
      ),
    ];

/// 有界文本：按字符（rune）计数，越界一律 bad_argument，不夹取。
///
/// 按 rune 计数而不按字节：中文标题按字节算会差三倍，「120 字」的契约会被
/// 悄悄缩成 40 字。
String _boundedText(
  Map<String, Object?> args,
  String name, {
  required int min,
  required int max,
}) {
  final String raw = ToolArgs.needString(args, name);
  final int length = raw.runes.length;
  if (length < min || length > max) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
  }
  return raw;
}

/// 有界整数：越界一律 bad_argument，不夹取。
int _boundedInt(
  Map<String, Object?> args,
  String name, {
  required int min,
  required int max,
  required int fallback,
}) {
  final int? raw = ToolArgs.optInt(args, name);
  if (raw == null) return fallback;
  if (raw < min || raw > max) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, name);
  }
  return raw;
}

/// 游标：不透明串，形态是 o:<已取条数>；非法即 bad_argument。
String? _cursorToken(Map<String, Object?> args) {
  final String? cursor = ToolArgs.optString(args, 'cursor');
  if (cursor == null) return null;
  if (!RegExp(r'^o:\d+$').hasMatch(cursor)) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'cursor');
  }
  return cursor;
}

/// 重复任务 id：rtn_ 前缀，长度有界。
String _routineId(Map<String, Object?> args) {
  final String raw = ToolArgs.needString(args, 'routineId');
  if (raw.runes.length > kRoutineMaxIdChars) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'routineId');
  }
  if (!raw.startsWith(kRoutineIdPrefix)) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'routineId');
  }
  return raw;
}
