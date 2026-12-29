/// T5 记忆读写（契约 `02` §2.2.2B T5；对象类型与写链见 `04` 章）。
///
/// 两条不能含混的形状：
/// 1. **写只能提交候选，不能直达对象文件**（`04` §4.2.3、`03` §3.3.1：L1/L3 的
///    落盘由巩固管线负责）。所以这一族没有 `write_episode`——只有
///    [MemoryToolNames.submitCandidate]，返回的是**受理凭据**而不是已落库对象。
///    把「受理」当「已写入」汇报给用户，就是幻觉的起点。
/// 2. **检索默认只回摘要，摘要不进已读集合**（§12.15 W3）；改一个对象之前
///    要 `memory_read` 它。
library;

import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class MemoryToolNames {
  static const String search = 'memory_search';
  static const String read = 'memory_read';
  static const String submitCandidate = 'memory_submit_candidate';
}

/// 可提交的对象类型闭集（对齐 `lib/data/memory/memory_types.dart` 的 L3 六类）。
///
/// 这里自己列一份而不是 import 那个枚举：T5 是**候选提交口**，类型集合是契约面；
/// 巩固管线（04 包）接上后由它做终校验。两处都要改才算生效，正是 §4.1.1 的纪律。
const List<String> kMemoryL3Types = <String>[
  'work_context',
  'environment_fact',
  'episode',
  'impression_relation',
  'belief',
  'action_experience',
];

/// 构建 T5 族。
List<RouterTool> buildMemoryTools({
  required MemoryPort port,
  required ReadLedger ledger,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: MemoryToolNames.search,
          family: RouterToolFamilies.memory,
          description: '检索记忆（摘要 + 相关度 + 时间）。只读，且摘要不计入已读集合；'
              '要用某条对象做修改前先 memory_read。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'query': param('string', '检索词'),
              'types': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '限定类型：${kMemoryL3Types.join('|')}',
              },
              'limit': param('integer', '条数上限，默认 8'),
              'now': param('string', '时间衰减基准（ISO-8601；不给由端口取会话时刻）'),
            },
            required: const <String>['query'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final List<DomainRecord> hits = await port.searchMemory(
            query: ToolArgs.needStringNamed(args, 'query', 'query'),
            types: ToolArgs.optIds(args, 'types'),
            limit: ToolArgs.optInt(args, 'limit') ?? 8,
            now: ToolArgs.optIso(args, 'now'),
          );
          return ToolResult.ok(<String, Object?>{
            'hits': hits,
            'count': hits.length,
            'readMarked': false,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: MemoryToolNames.read,
          family: RouterToolFamilies.memory,
          description: '读心智对象全文（episode/belief/impression_relation/…）。'
              '读过的 id 进已读集合，是提交候选的前置。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'ids': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '对象 id（ep/bl/ir/wc/ef/ax 前缀）',
              },
            },
            required: const <String>['ids'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final List<String> ids = ToolArgs.needIds(args, 'ids');
          final List<DomainRecord> objects = <DomainRecord>[];
          final List<String> notFound = <String>[];
          for (final String id in ids) {
            final DomainRecord? object = await port.readMemoryObject(id);
            if (object == null) {
              notFound.add(id);
              continue;
            }
            objects.add(object);
            ledger.markRead(ReadDomains.memory, id);
          }
          return ToolResult.ok(<String, Object?>{
            'objects': objects,
            'count': objects.length,
            if (notFound.isNotEmpty) 'notFound': notFound,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: MemoryToolNames.submitCandidate,
          family: RouterToolFamilies.memory,
          description: '提交记忆候选给巩固管线（唯一可用的写记忆方式）。'
              '引用过的对象必须先 memory_read 过。返回受理凭据，不代表已落库。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'type': param('string', '对象类型：${kMemoryL3Types.join('|')}'),
              'payload': param('object', '对象字段（summary/body/confidence/sources…）'),
              'sources': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '引用的对象或业务记录 id',
              },
            },
            required: const <String>['type', 'payload'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String type = ToolArgs.needStringNamed(args, 'type', 'type');
          if (!kMemoryL3Types.contains(type)) {
            return ToolResult.fail(
              'bad_argument:type(可选 ${kMemoryL3Types.join('|')})',
            );
          }
          final DomainRecord payload = ToolArgs.needMap(args, 'payload');
          final List<String> sources = ToolArgs.optIds(args, 'sources');
          // 写须先读：引用了什么，就得读过什么（§12.15 W1/W2）。
          final WriteContext context = WriteContext(
            domain: ReadDomains.memory,
            targetIds: sources,
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: sources);
          if (refusal != null) return refusal;
          final DomainRecord receipt = await port.submitMemoryCandidate(
            type: type,
            payload: payload,
            sources: sources,
            context: context,
          );
          final bool persisted = receipt['persisted'] == true;
          return ToolResult.ok(<String, Object?>{
            'receipt': receipt,
            'persisted': persisted,
            'note': persisted
                ? '候选已真实落盘（status: candidate），待下一轮巩固核验转生效'
                : '候选暂未落盘；凭据不是已生效事实',
          });
        },
      ),
    ];
