/// T13 日记工具面（契约 docs/spec/06-工具面.md §6.2.6 的 run_diary 表）。
///
/// 一个工具：run_diary。
///
/// 为什么 Router 侧只调端口、不跑巩固管线本身：
/// 巩固管线是人格层（L1/L4）的**唯一写入方**——它读证据、算结论、写人格层、
/// 落证据引用。把它塞进 Router 的工具层，Router 就多了一份能改人格层的
/// 执行面，架构红线「L1/L4 仅巩固管线写」当场被绕过，而且 Router 一重启，
/// 跑到一半的管线状态就没了。所以工具层只做参数校验与转交，管线本体在
/// lib/worker/ 一侧，工具层不 import 它、也不在本文件里复刻它。
library;

import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// T13 日记端口（工具面唯一取数面）。
abstract class DiaryPort {
  /// 跑一次日记（按日期取当日记录并巩固）。
  Future<DomainRecord> run({
    required String date,
    required List<String> sources,
    required bool force,
  });
}

/// 未接端口时的缺席实现：一律抛 no_port:T13。
///
/// 不返回空日记：空日记会被读成「那天没有记录」，而事实是「这一侧没接上」。
final class AbsentDiaryPort implements DiaryPort {
  const AbsentDiaryPort();

  Never _absent() => throw const DomainFailure('no_port:T13');

  @override
  Future<DomainRecord> run({
    required String date,
    required List<String> sources,
    required bool force,
  }) =>
      _absent();
}

/// T13 的日记工具名（稳定，改名即破坏历史 transcript 的兼容性）。
abstract final class DiaryToolNames {
  static const String runDiary = 'run_diary';
}

/// 日记可选来源条数上限（契约 06 §6.2.6）。
const int kDiaryMaxSources = 20;

/// 构建 T13 的日记工具。
List<RouterTool> buildDiaryTools({required DiaryPort port}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: DiaryToolNames.runDiary,
          family: RouterToolFamilies.portrait,
          description:
              '跑一次日记：按日期取当日记录并巩固，返回条目 id、来源 id 与是否无变化。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'date': param(
                'string',
                '日记日期：日期部分 YYYY-MM-DD，整串带偏移（如 2026-11-16T00:00:00Z 或 2026-11-16T00:00:00+08:00），必填',
              ),
              'sources': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '参与巩固的来源 id 列表，≤$kDiaryMaxSources 条，元素非空',
              },
              'force': param('boolean', '内容没变也重跑一次巩固，默认 false'),
            },
            required: const <String>['date'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String date = ToolArgs.needString(args, 'date');
          // 日期必须带偏移：日记按哪一天归档取决于时区，裸日期会随运行机器
          // 的时区换日子。
          if (!_isOffsetDate(date)) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'date');
          }
          final List<String> sources = _sources(args);
          final bool force = ToolArgs.optBool(args, 'force', false);
          final DomainRecord record = await port.run(
            date: date,
            sources: sources,
            force: force,
          );
          return ToolResult.ok(<String, Object?>{
            'diaryId': record['diaryId'],
            'date': date,
            'entryIds': _stringList(record['entryIds']),
            'sourceIds': _stringList(record['sourceIds']),
            'unchanged': record['unchanged'] ?? false,
          });
        },
      ),
    ];

/// 日期必须是 YYYY-MM-DD 且带偏移（Z 或 ±HH:MM），且能解析成时刻。
bool _isOffsetDate(String raw) {
  // 日期部分必须是 YYYY-MM-DD，整串必须带偏移（Z 或 ±HH:MM）。时间部分可有可无，
  // 但 Dart 的 DateTime.tryParse 解析不出「裸日期 + 偏移」（2026-11-16Z 会返回
  // null），所以带偏移又必须能解析，实际合法形态是带时刻的那种：
  // 2026-11-16T00:00:00Z / 2026-11-16T00:00:00+08:00。
  final bool shaped = RegExp(
    r'^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2})?)?(Z|[+-]\d{2}:\d{2})$',
  ).hasMatch(raw);
  if (!shaped) return false;
  return DateTime.tryParse(raw) != null;
}

/// 来源 id 列表：条数有上界，元素非空（经 [ToolArgs.stringListArg] 自动解包 JSON 数组串）。
List<String> _sources(Map<String, Object?> args) {
  final List<String> out = ToolArgs.stringListArg(args, 'sources');
  if (out.length > kDiaryMaxSources) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'sources');
  }
  return out;
}

/// 记录里的 id 列表字段（缺省空列表）。
List<String> _stringList(Object? raw) {
  if (raw is! List<Object?>) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? element in raw) {
    if (element == null) continue;
    out.add(element.toString());
  }
  return out;
}
