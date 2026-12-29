/// T15 上下文工作台工具族（契约 `docs/spec/06-工具面.md` §6.2.10；V1.3-W6b）。
///
/// 四件工具把「代际内的工作上下文压缩」暴露给模型：
/// `compress` / `decompress` / `search_context` / `acp_status`。
///
/// 纪律（与 `check_layering.py` / `router_surface_test.dart` 对齐）：
/// - 纯 Dart 零 IO（不引 `dart:io` / `dart:isolate` / `dart:mirrors`，不出现 Timer/StreamController）；
/// - 工具 `description` 全为编译期恒定常量，**严禁**写入动态 token/块数/时间状态，
///   否则会令每一次请求的 `toolSchemas` 哈希发生变化并击穿整代前缀缓存。
library;

import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// T15 上下文工具名常量（唯一真源）。
abstract final class ContextToolNames {
  static const String compress = 'compress';
  static const String decompress = 'decompress';
  static const String searchContext = 'search_context';
  static const String acpStatus = 'acp_status';
}

/// 检索算法允许值闭集（`06` §6.2.10：本轮只保 BM25 与精确子串）。
const List<String> kContextSearchAlgorithms = <String>['bm25', 'substring'];

/// 检索范围允许值闭集。
const List<String> kContextSearchScopes = <String>['all', 'blocks', 'originals'];

/// 检索排序允许值闭集。
const List<String> kContextSearchOrders = <String>['relevance', 'newest', 'oldest'];

/// T15 上下文端口：由路由/会话运行时实现，工具层不直接碰数据库或磁盘。
abstract class ContextPort {
  Future<DomainRecord> compress({
    int? startSeq,
    int? endSeq,
    String? startId,
    String? endId,
    required String summary,
    String? topic,
    List<String> refs = const <String>[],
  });

  Future<DomainRecord> decompress({
    required String blockId,
    List<String> refs = const <String>[],
    bool full = false,
    String? cursor,
  });

  Future<DomainRecord> searchContext({
    required String query,
    int? limit,
    String? scope,
    String? algorithm,
    String? order,
    String? cursor,
  });

  Future<DomainRecord> acpStatus();
}

/// 未接通端口的诚实占位（统一抛 `no_port:T15`）。
class AbsentContextPort implements ContextPort {
  const AbsentContextPort();

  Never _absent() => throw const DomainFailure('no_port:T15');

  @override
  Future<DomainRecord> compress({
    int? startSeq,
    int? endSeq,
    String? startId,
    String? endId,
    required String summary,
    String? topic,
    List<String> refs = const <String>[],
  }) => _absent();

  @override
  Future<DomainRecord> decompress({
    required String blockId,
    List<String> refs = const <String>[],
    bool full = false,
    String? cursor,
  }) => _absent();

  @override
  Future<DomainRecord> searchContext({
    required String query,
    int? limit,
    String? scope,
    String? algorithm,
    String? order,
    String? cursor,
  }) => _absent();

  @override
  Future<DomainRecord> acpStatus() => _absent();
}

/// 组装 T15 四工具。所有 `description` 与参数 Schema 均锁为恒定常量。
List<RouterTool> buildContextTools({required ContextPort port}) => <RouterTool>[
  FnRouterTool(
    spec: ToolSpec(
      name: ContextToolNames.compress,
      family: RouterToolFamilies.context,
      description:
          '将当前会话代际内指定区间（startSeq..endSeq 或 startId..endId）的已发生消息压缩成中文工作摘要块，'
          '不修改底层不可变历史。区间不得劈开工具调用与结果、不得劈开推理对，严禁覆盖人格禁折区。',
      parameters: toolParams(<String, Map<String, Object?>>{
        'startSeq': param('integer', '起始事件号（与 endSeq 成对使用，须落在本代际内）'),
        'endSeq': param('integer', '结束事件号（含）'),
        'startId': param('string', '起始消息标签（mNNNNN）或块标签（bN）'),
        'endId': param('string', '结束消息标签（mNNNNN）或块标签（bN）'),
        'summary': param('string', '简体中文压缩摘要正文，须保留人名、专名、数字、日期与未结事项'),
        'content': param('string', '摘要正文别名（兼容 content 字段）'),
        'topic': param('string', '可选主题行（不超过 80 字）'),
        'refs': <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{'type': 'string'},
          'description': '可选要锚定的消息引用标签列表',
        },
      }),
    ),
    handler: (Map<String, Object?> args) async {
      final int? startSeq = ToolArgs.optInt(args, 'startSeq');
      final int? endSeq = ToolArgs.optInt(args, 'endSeq');
      final String? startId =
          ToolArgs.optString(args, 'startId') ??
          ToolArgs.optString(args, 'start');
      final String? endId =
          ToolArgs.optString(args, 'endId') ?? ToolArgs.optString(args, 'end');
      final bool hasSeqRange = startSeq != null && endSeq != null;
      final bool hasIdRange = startId != null && endId != null;
      if (!hasSeqRange && !hasIdRange) {
        if (startSeq == null && startId == null) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.missingArgument,
            'startSeq/startId',
          );
        }
        throw const ArgumentErrorLite(
          ToolErrorCodes.missingArgument,
          'endSeq/endId',
        );
      }
      final String? summaryRaw =
          ToolArgs.optString(args, 'summary') ??
          ToolArgs.optString(args, 'content');
      if (summaryRaw == null || summaryRaw.trim().isEmpty) {
        throw const ArgumentErrorLite(
          ToolErrorCodes.missingArgument,
          'summary',
        );
      }
      final DomainRecord result = await port.compress(
        startSeq: startSeq,
        endSeq: endSeq,
        startId: startId,
        endId: endId,
        summary: summaryRaw,
        topic: ToolArgs.optString(args, 'topic'),
        refs: ToolArgs.optIds(args, 'refs'),
      );
      return ToolResult.ok(result);
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: ContextToolNames.decompress,
      family: RouterToolFamilies.context,
      description: '按块 id（bN）或引用标签无损展开被压缩的原始对话条目，绝不凭摘要猜测细节。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'blockId': param('string', '目标压缩块 id（形如 b1 或数字 1）'),
          'refs': <String, Object?>{
            'type': 'array',
            'items': <String, Object?>{'type': 'string'},
            'description': '可选仅展开指定的消息引用列表（mNNNNN）',
          },
          'full': param('boolean', '为 true 时展开该块涵盖的全部原始条目正文'),
          'cursor': param('string', '分页游标（由上一次返回的 nextCursor 原样传入）'),
        },
        required: const <String>['blockId'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final List<String> refs = ToolArgs.optIds(args, 'refs');
      final String? blockId = ToolArgs.optString(args, 'blockId');
      if (blockId == null && refs.isEmpty) {
        throw const ArgumentErrorLite(
          ToolErrorCodes.missingArgument,
          'blockId',
        );
      }
      final DomainRecord result = await port.decompress(
        blockId: blockId ?? '',
        refs: refs,
        full: ToolArgs.optBool(args, 'full', false),
        cursor: ToolArgs.optString(args, 'cursor'),
      );
      return ToolResult.ok(result);
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: ContextToolNames.searchContext,
      family: RouterToolFamilies.context,
      description:
          '在全量历史原始对话与压缩摘要块中检索细节（支持 BM25 与精确子串、相关性/最新/最早排序；短原文命中直接附带完整正文 text 与 complete=true）。',
      parameters: toolParams(
        <String, Map<String, Object?>>{
          'query': param('string', '检索关键词或精确短语（如编号、数字或专名）'),
          'limit': param('integer', '最多返回条数（1–50，默认 10；越界报错）'),
          'scope': <String, Object?>{
            'type': 'string',
            'enum': kContextSearchScopes,
            'description': '检索范围：all / blocks / originals',
          },
          'algorithm': <String, Object?>{
            'type': 'string',
            'enum': kContextSearchAlgorithms,
            'description': '检索算法：bm25 或 substring',
          },
          'order': <String, Object?>{
            'type': 'string',
            'enum': kContextSearchOrders,
            'description': '排序方式：relevance（默认相关性）/ newest（最新优先）/ oldest（最早优先）',
          },
          'cursor': param('string', '分页游标'),
        },
        required: const <String>['query'],
      ),
    ),
    handler: (Map<String, Object?> args) async {
      final String query = ToolArgs.needStringNamed(args, 'query', 'query');
      final int? limit = ToolArgs.optInt(args, 'limit');
      if (limit != null && (limit < 1 || limit > 50)) {
        throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'limit(1..50)');
      }
      final String? scope = ToolArgs.optEnum(
        args,
        'scope',
        kContextSearchScopes,
        null,
      );
      final String? algorithm = ToolArgs.optEnum(
        args,
        'algorithm',
        kContextSearchAlgorithms,
        null,
      );
      final String? order = ToolArgs.optEnum(
        args,
        'order',
        kContextSearchOrders,
        null,
      );
      final DomainRecord result = await port.searchContext(
        query: query,
        limit: limit,
        scope: scope,
        algorithm: algorithm,
        order: order,
        cursor: ToolArgs.optString(args, 'cursor'),
      );
      return ToolResult.ok(result);
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: ContextToolNames.acpStatus,
      family: RouterToolFamilies.context,
      description: '只读报告当前会话代际的压缩状态：活跃块数、已用/有效窗口、阈值与系统前缀缓存稳定性。',
      parameters: toolParams(const <String, Map<String, Object?>>{}),
    ),
    handler: (Map<String, Object?> _) async {
      final DomainRecord result = await port.acpStatus();
      return ToolResult.ok(result);
    },
  ),
];
