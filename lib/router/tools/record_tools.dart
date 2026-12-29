/// T2 记录读写（契约 `02` §2.2.2B T2；写须先读按 `12` §12.15）。
///
/// 记录是**全局实体**（C2/D5：表上没有 persona 列），所以这一族也不带 persona 参数。
/// 「按类型/文件夹读写」落在字段上：`typeKey` 决定 schemaJson 校验，
/// `folder` 是归档位；两者在 T3 查询侧过滤，这里只负责写入形状正确。
library;

import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

abstract final class RecordToolNames {
  static const String read = 'record_read';
  static const String create = 'record_create';
  static const String update = 'record_update';
  static const String delete = 'record_delete';
  static const String types = 'record_types_read';
}

/// 构建 T2 族。
List<RouterTool> buildRecordTools({
  required RecordPort port,
  required ReadLedger ledger,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: RecordToolNames.read,
          family: RouterToolFamilies.recordCrud,
          description: '读记录全文（单条或一批）。改之前必须读过；'
              'T3 查询默认返回摘要，摘要不算读过（§12.15 W3）。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'ids': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '记录 id 列表，或单个 id 字符串',
              },
            },
            required: const <String>['ids'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final List<String> ids = ToolArgs.needIds(args, 'ids');
          final List<DomainRecord> found = await port.readRecords(ids);
          ledger.markReadAll(
            ReadDomains.record,
            found.map((DomainRecord r) => '${r['id']}'),
          );
          final List<String> notFound = <String>[
            for (final String id in ids)
              if (!found.any((DomainRecord r) => '${r['id']}' == id)) id,
          ];
          return ToolResult.ok(<String, Object?>{
            'records': found,
            'count': found.length,
            if (notFound.isNotEmpty) 'notFound': notFound,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RecordToolNames.types,
          family: RouterToolFamilies.recordCrud,
          description: '读记录类型清单及其 schemaJson（写记录前该看这个）。只读。',
          parameters: toolParams(<String, Map<String, Object?>>{}),
        ),
        handler: (Map<String, Object?> args) async {
          final List<DomainRecord> types = await port.readRecordTypes();
          return ToolResult.ok(<String, Object?>{
            'types': types,
            'count': types.length,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RecordToolNames.create,
          family: RouterToolFamilies.recordCrud,
          description: '新建一条记录。字段：typeKey 与 title 必填；'
              'bodyMd / fields / folder 可选。新增不需要先读。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'fields': param('object', '记录字段'),
            },
            required: const <String>['fields'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final DomainRecord fields = ToolArgs.needMap(args, 'fields');
          ToolArgs.requireNonEmptyString(fields, 'typeKey', 'fields.typeKey');
          ToolArgs.requireNonEmptyString(fields, 'title', 'fields.title');
          final DomainRecord created = await port.createRecord(
            fields,
            context: WriteContext.forCreate(ReadDomains.record, ledger),
          );
          return ToolResult.ok(<String, Object?>{'record': created});
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RecordToolNames.update,
          family: RouterToolFamilies.recordCrud,
          description: '改一条记录（补丁形状）。必须先 record_read 读过。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '记录 id'),
              'patch': param('object', '要改的字段'),
            },
            required: const <String>['id', 'patch'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final DomainRecord patch = ToolArgs.needMap(args, 'patch');
          final WriteContext context = WriteContext(
            domain: ReadDomains.record,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          final DomainRecord updated = await port.updateRecord(
            id,
            patch,
            context: context,
          );
          return ToolResult.ok(<String, Object?>{'record': updated});
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: RecordToolNames.delete,
          family: RouterToolFamilies.recordCrud,
          description: '删除记录（软删）。要求先读过。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'id': param('string', '记录 id'),
            },
            required: const <String>['id'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String id = ToolArgs.needStringNamed(args, 'id', 'id');
          final WriteContext context = WriteContext(
            domain: ReadDomains.record,
            targetIds: <String>[id],
            ledger: ledger,
          );
          final ToolResult? refusal = guardWrite(context: context, ids: <String>[id]);
          if (refusal != null) return refusal;
          await port.deleteRecord(id, context: context);
          return ToolResult.ok(<String, Object?>{'deleted': id});
        },
      ),
    ];
