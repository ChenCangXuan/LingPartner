/// 文件族（3 个工具，契约 `06` §6.3.6）。
///
/// ## 三个 root，没有第四个
///
/// `downloads`（公共下载目录）/ `documents`（用户选定的文档树）/ `safTree`（额外
/// 目录树）。**没有 `workspace`**：工作区在宿主侧，手机 `supportsUplink == false`，
/// 在这里开一个「工作区」根只会让人以为手机能看到宿主的文件。
///
/// ## 不走 `READ_EXTERNAL_STORAGE`
///
/// 文档类走 SAF（`ACTION_OPEN_DOCUMENT_TREE` + `takePersistableUriPermission`），
/// 因为「用户选过哪个目录」这件事本身就是授权范围；用存储权限一刀切等于把整个
/// 外部存储交出去。没选过目录时回 `permission_revoked:saf` 并提示重新选择，
/// **不回落**到别的根——回落会让模型以为读到了它没被允许读的东西。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 允许的文件根（闭集三项）。
const List<String> kFileRoots = <String>['downloads', 'documents', 'safTree'];

/// 构造文件三工具。
List<LocalTool> buildFileTools({required PhoneCarrier carrier}) {
  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.fileList,
        family: PhoneToolFamilies.file,
        description: '列出一个文件根下的文件。不接受任意绝对路径，不写文件。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'root': <String, Object?>{
            'type': 'string',
            'description': '文件根，默认 downloads',
            'enum': kFileRoots,
          },
          'cursor': param('string', '上一页返回的 nextCursor'),
          'limit': param('integer', '返回条数，1-100，默认 20'),
          'extensions': <String, Object?>{
            'type': 'array',
            'description': '只返回这些扩展名（不带点），最多 20 个',
            'items': <String, Object?>{'type': 'string'},
          },
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final String root = _root(args);
        final List<String>? extensions = _extensions(args);
        return carrierResult(
          await carrier.fileList(
            root: root,
            cursor: ToolArgs.optString(args, 'cursor'),
            limit: _limit(args, 20, 100),
            extensions: extensions,
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.fileRead,
        family: PhoneToolFamilies.file,
        description: '读一个文件的正文（按字符截断）。fileId 内含根信息，不必另传 root。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'fileId': param('string', '文件 ID，前缀 fil_，取自 file_list / file_search'),
            'maxChars': param('integer', '最多返回字符数，1-20000，默认 4000'),
            'encoding': param('string', '文本编码，默认 utf-8'),
          },
          required: <String>['fileId'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String fileId = ToolArgs.needString(args, 'fileId');
        if (!fileId.startsWith('fil_')) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'fileId 必须以前缀 fil_ 开头',
          );
        }
        final int maxChars = ToolArgs.optInt(args, 'maxChars') ?? 4000;
        if (maxChars < 1 || maxChars > 20000) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'maxChars 必须在 1-20000',
          );
        }
        return carrierResult(
          await carrier.fileRead(
            fileId: fileId,
            maxChars: maxChars,
            encoding: ToolArgs.optString(args, 'encoding') ?? 'utf-8',
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.fileSearch,
        family: PhoneToolFamilies.file,
        description: '按文件名搜文件；contentSearch 为真时连正文一起搜（慢，需显式开）。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'query': param('string', '关键词，1-200 字符'),
            'root': <String, Object?>{
              'type': 'string',
              'description': '限定文件根；省略表示三个根都搜',
              'enum': kFileRoots,
            },
            'contentSearch': param('boolean', '是否搜正文，默认 false'),
            'limit': param('integer', '返回条数，1-100，默认 20'),
          },
          required: <String>['query'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String query = ToolArgs.needString(args, 'query');
        if (query.length > 200) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'query 最长 200 字符',
          );
        }
        final String? root = args['root'] == null ? null : _root(args);
        return carrierResult(
          await carrier.fileSearch(
            query: query,
            root: root,
            contentSearch: ToolArgs.optBool(args, 'contentSearch', false),
            limit: _limit(args, 20, 100),
          ),
        );
      },
    ),
  ];
}

String _root(Map<String, Object?> args) {
  final String root = ToolArgs.optEnum(args, 'root', kFileRoots, 'downloads')!;
  return root;
}

List<String>? _extensions(Map<String, Object?> args) {
  final Object? raw = args['extensions'];
  if (raw == null) return null;
  final List<Object?> list = ToolArgs.needList(args, 'extensions');
  if (list.length > 20) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'extensions 最多 20 个',
    );
  }
  return <String>[
    for (final Object? item in list)
      if (item is String && item.isNotEmpty)
        item.startsWith('.') ? item.substring(1) : item,
  ];
}

int _limit(Map<String, Object?> args, int fallback, int max) {
  final int? raw = ToolArgs.optInt(args, 'limit');
  if (raw == null) return fallback;
  if (raw < 1 || raw > max) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'limit 必须在 1-$max',
    );
  }
  return raw;
}
