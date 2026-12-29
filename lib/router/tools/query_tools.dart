/// T3 查询（契约 `02` §2.2.2B T3：只读）。
///
/// 与 T1/T2 的读工具最大的区别是**摘要与全文的分界**（§12.15 W3）：
/// 查询默认回摘要，摘要**不进已读集合**；只有 `full: true` 才进。
/// 这条分界是刻意的上下文预算设计——改一条任务要看清 `parentTaskId`、
/// `siblingOrder`、`recurrence` 这些字段，而它们全不在摘要里（§12.15.2）。
/// 如果摘要也算读过，W1 就形同虚设。
library;

import 'dart:convert';

import '../../writechain/payload_hash.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class QueryToolNames {
  static const String tasks = 'query_tasks';
  static const String records = 'query_records';
  static const String listProgress = 'query_list_progress';
}

/// 查询条数上限。
///
/// 数值来自 §2.2.3 的边界：一次查询的结果要进模型上下文，300 条摘要已经
/// 远超一轮对话该容纳的量。超限由端口截断，这里只负责把它如实告诉模型。
///
/// **截断必须可见**（W3-2）：被上限截掉的条数不是「查不到」，而是「这次没
/// 取完」。回执带 `truncated` / `truncatedBytes` / `omittedReason` 三个键，
/// 模型才知道下一步该收窄条件，而不是断言「库里只有 300 条」。
const int kQueryLimitCeiling = 300;

/// 构建 T3 族。
List<RouterTool> buildQueryTools({
  required QueryPort port,
  required ReadLedger ledger,
}) => <RouterTool>[
  FnRouterTool(
    spec: ToolSpec(
      name: QueryToolNames.tasks,
      family: RouterToolFamilies.query,
      description:
          '按状态/日期/清单/分组/关键词查任务。默认返回摘要'
          '（摘要不算读过，改之前要用 task_read 或 full=true）。只读。',
      parameters: toolParams(<String, Map<String, Object?>>{
        'status': <String, Object?>{
          'type': 'array',
          'items': <String, Object?>{'type': 'string'},
          'description': 'todo | doing | done | cancelled',
        },
        'dueFrom': param('string', '截止日下界（ISO 日期）'),
        'dueTo': param('string', '截止日上界（ISO 日期）'),
        'listId': param('string', '清单 id'),
        'groupId': param('string', '分组 id'),
        'keyword': param('string', '标题/备注关键词'),
        'full': param('boolean', 'true 时返回全文并计入已读集合'),
        'limit': param('integer', '条数上限（默认 50，最多 $kQueryLimitCeiling）'),
      }),
    ),
    handler: (Map<String, Object?> args) async {
      final bool full = ToolArgs.optBool(args, 'full', false);
      final List<String> status = ToolArgs.optIds(args, 'status');
      final ({int requested, int applied, bool truncated}) limit = _limit(args);
      final DateTime? nowArg = ToolArgs.optIso(args, 'now');
      Future<List<DomainRecord>> load(int cap) => port.queryTasks(
        status: status.isEmpty ? null : status,
        dueFrom: ToolArgs.optString(args, 'dueFrom'),
        dueTo: ToolArgs.optString(args, 'dueTo'),
        listId: ToolArgs.optString(args, 'listId'),
        groupId: ToolArgs.optString(args, 'groupId'),
        keyword: ToolArgs.optString(args, 'keyword'),
        full: full,
        limit: cap,
        now: nowArg,
      );
      // 截断时先按**请求窗口**查一次拿全量，再按**上限**查回执。
      // 顺序不能反：端口若记录「最近一次 limit」，最后一次必须是夹紧后的值
      // （family_tools_test 盯的就是这条）；而全量那条只为算字节差，不进回执。
      List<DomainRecord>? fullRows;
      if (limit.truncated) {
        try {
          fullRows = await load(limit.requested);
        } catch (_) {
          fullRows = null;
        }
      }
      final List<DomainRecord> tasks = await load(limit.applied);
      // W3：只有全文查询才进已读集合。
      if (full) {
        ledger.markReadAll(
          ReadDomains.task,
          tasks.map((DomainRecord r) => '${r['id']}'),
        );
      }
      return ToolResult.ok(
        _withTruncation(
          <String, Object?>{
            'tasks': tasks,
            'count': tasks.length,
            'projection': full ? 'full' : 'summary',
            'readMarked': full && tasks.isNotEmpty,
          },
          limit,
          returned: tasks,
          fullRows: fullRows,
        ),
      );
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: QueryToolNames.records,
      family: RouterToolFamilies.query,
      description:
          '按类型/文件夹/全文关键词查记录。默认摘要；'
          'full=true 返回正文并计入已读。只读。',
      parameters: toolParams(<String, Map<String, Object?>>{
        'typeKey': param('string', '记录类型键'),
        'folder': param('string', '归档位'),
        'keyword': param('string', '全文关键词'),
        'createdFrom': param('string', '创建时间下界（ISO）'),
        'createdTo': param('string', '创建时间上界（ISO）'),
        'full': param('boolean', 'true 时返回正文并计入已读'),
        'limit': param('integer', '条数上限'),
      }),
    ),
    handler: (Map<String, Object?> args) async {
      final bool full = ToolArgs.optBool(args, 'full', false);
      final ({int requested, int applied, bool truncated}) limit = _limit(args);
      final String? typeKey = ToolArgs.optString(args, 'typeKey');
      final String? folder = ToolArgs.optString(args, 'folder');
      final String? keyword = ToolArgs.optString(args, 'keyword');
      final DateTime? createdFrom = ToolArgs.optIso(args, 'createdFrom');
      final DateTime? createdTo = ToolArgs.optIso(args, 'createdTo');
      Future<List<DomainRecord>> load(int cap) => port.queryRecords(
        typeKey: typeKey,
        folder: folder,
        keyword: keyword,
        full: full,
        limit: cap,
        createdFrom: createdFrom,
        createdTo: createdTo,
      );
      List<DomainRecord>? fullRows;
      if (limit.truncated) {
        try {
          fullRows = await load(limit.requested);
        } catch (_) {
          fullRows = null;
        }
      }
      final List<DomainRecord> records = await load(limit.applied);
      if (full) {
        ledger.markReadAll(
          ReadDomains.record,
          records.map((DomainRecord r) => '${r['id']}'),
        );
      }
      return ToolResult.ok(
        _withTruncation(
          <String, Object?>{
            'records': records,
            'count': records.length,
            'projection': full ? 'full' : 'summary',
            'readMarked': full && records.isNotEmpty,
          },
          limit,
          returned: records,
          fullRows: fullRows,
        ),
      );
    },
  ),
  FnRouterTool(
    spec: ToolSpec(
      name: QueryToolNames.listProgress,
      family: RouterToolFamilies.query,
      description: '按清单树聚合进度（完成数/总数/逾期数，含子清单）。只读。',
      parameters: toolParams(<String, Map<String, Object?>>{
        'rootListId': param('string', '从哪个清单起算；不给就按全树'),
        'depth': param('integer', '向下聚合层数，默认 3'),
        'now': param('string', '判逾期用的时刻（ISO；不给由端口取会话时刻）'),
      }),
    ),
    handler: (Map<String, Object?> args) async {
      final DomainRecord progress = await port.aggregateListProgress(
        rootListId: ToolArgs.optString(args, 'rootListId'),
        now: ToolArgs.optIso(args, 'now'),
        depth: ToolArgs.optInt(args, 'depth') ?? 3,
      );
      return ToolResult.ok(<String, Object?>{'progress': progress});
    },
  ),
];

/// 把截断信息并进查询回执（W3-2）。
///
/// 三键固定形状，**不引入 cursor / hasMore / nextCursor**：游标会把一次查询
/// 拆成多轮，而查询工具的上下文预算正是靠一次上限守住的——给游标等于让调用
/// 方绕过上限，最后仍然把 300 条之后的内容塞进上下文。
///
/// `truncatedBytes` 由**请求窗口内的完整结果**与**已返回结果**的规范 JSON
/// 字节差得出：被上限截掉的行确实没进回执，但它们在同一请求窗口里是可数的。
/// 全量只在真的截断时查一次（先查），查的是 `requested` 窗口；失败或字节差
/// 不可得时填 0，并把 `omittedReason` 改成
/// `limit_ceiling_bytes_unknown`——**不估、不猜**。
Map<String, Object?> _withTruncation(
  Map<String, Object?> payload,
  ({int requested, int applied, bool truncated}) limit, {
  required List<DomainRecord> returned,
  List<DomainRecord>? fullRows,
}) {
  int truncatedBytes = 0;
  String? omittedReason = limit.truncated ? 'limit_ceiling' : null;
  if (limit.truncated) {
    if (fullRows == null) {
      omittedReason = 'limit_ceiling_bytes_unknown';
    } else {
      final int totalBytes = utf8.encode(CanonicalJson.encode(fullRows)).length;
      final int returnedBytes = utf8
          .encode(CanonicalJson.encode(returned))
          .length;
      final int difference = totalBytes - returnedBytes;
      if (difference > 0) {
        truncatedBytes = difference;
      } else {
        omittedReason = 'limit_ceiling_bytes_unknown';
      }
    }
  }
  return <String, Object?>{
    ...payload,
    'truncated': limit.truncated,
    'truncatedBytes': truncatedBytes,
    'omittedReason': omittedReason,
  };
}

/// 解析并夹紧 `limit`，同时保留「要了多少 / 实际用多少 / 是否被上限截断」。
///
/// [truncated] 只看**请求数是否超过上限**，不看结果数：要 50 条而库里有 350
/// 条时回执是 `truncated=false`——那是调用方自己选的窗口，不是工具截断。
/// 非法 `limit`（<= 0 或非数字）继续抛 `badArgument`，不静默改成默认值。
({int requested, int applied, bool truncated}) _limit(
  Map<String, Object?> args,
) {
  final Object? value = args['limit'];
  final int? raw = ToolArgs.optInt(args, 'limit');
  if (value != null && raw == null) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'limit');
  }
  if (raw != null && raw <= 0) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'limit');
  }
  final int requested = raw ?? 50;
  final int applied = requested > kQueryLimitCeiling
      ? kQueryLimitCeiling
      : requested;
  return (
    requested: requested,
    applied: applied,
    truncated: requested > applied,
  );
}
