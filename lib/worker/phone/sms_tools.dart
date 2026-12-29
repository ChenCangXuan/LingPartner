/// 短信族（3 个工具，契约 `06` §6.3.2）。
///
/// ## 只读
///
/// 这一族**不发短信、不标已读、不删**。不是「暂未实现」，是设计边界：
/// 发短信是「以用户身份对外说话」，属于 `handoff` 该交还给人的动作
/// （`06` §6.5.2 的 `send` 一类）；标已读与删除改的是用户自己的收件箱状态，
/// 而 Worker 的职责是**读取并理解**，不是替用户收拾。
///
/// ## 为什么正文完整返回
///
/// `sms_read_thread` 返回整串完整正文而不是摘要——短信是短文本，一条 70 字的
/// 通知摘要往往正好丢掉「验证码 / 时间 / 金额」这几个真正有用的字。截断在这里
/// 省下的 token 远小于它造成的误判。
library;

import '../../router/tool_api.dart';
import '../../router/tools/tool_support.dart';
import '../local/local_tool.dart';
import 'phone_carrier.dart';
import 'phone_tool_families.dart';
import 'phone_tool_support.dart';

/// 构造短信三工具。
List<LocalTool> buildSmsTools({required PhoneCarrier carrier}) {
  return <LocalTool>[
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.smsList,
        family: PhoneToolFamilies.sms,
        description: '按时间倒序列出短信，返回完整正文。只读：不标已读、不删除。',
        parameters: toolParams(<String, Map<String, Object?>>{
          'limit': param('integer', '返回条数，1-100，默认 20'),
          'cursor': param('string', '上一页返回的 nextCursor'),
          'since': param('string', 'ISO-8601 时间，只返回该时刻之后的短信'),
        }),
      ),
      handler: (Map<String, Object?> args) async {
        final int limit = _limit(args, 20, 1, 100);
        return carrierResult(
          await carrier.smsList(
            limit: limit,
            cursor: ToolArgs.optString(args, 'cursor'),
            since: _iso(args, 'since'),
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.smsSearch,
        family: PhoneToolFamilies.sms,
        description: '按关键词搜短信正文（大小写不敏感的字面匹配），可按发件人与时间收窄。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'query': param('string', '关键词，1-200 字符'),
            'sender': param('string', '发件人号码或名称，最长 120 字符'),
            'since': param('string', 'ISO-8601 时间下界'),
            'until': param('string', 'ISO-8601 时间上界'),
            'limit': param('integer', '返回条数，1-100，默认 20'),
          },
          required: <String>['query'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String query = ToolArgs.needString(args, 'query');
        _checkLength(query, 'query', 1, 200);
        final String? sender = ToolArgs.optString(args, 'sender');
        if (sender != null) _checkLength(sender, 'sender', 1, 120);
        return carrierResult(
          await carrier.smsSearch(
            query: query,
            sender: sender,
            since: _iso(args, 'since'),
            until: _iso(args, 'until'),
            limit: _limit(args, 20, 1, 100),
          ),
        );
      },
    ),
    PhoneTool(
      spec: ToolSpec(
        name: PhoneToolNames.smsReadThread,
        family: PhoneToolFamilies.sms,
        description: '读一整串会话（同一 threadId）的短信，按时间正序，返回完整正文。',
        parameters: toolParams(
          <String, Map<String, Object?>>{
            'threadId': param('string', '会话 ID，前缀 thr_，取自 sms_list / sms_search 的返回'),
            'maxMessages': param('integer', '最多返回条数，1-200，默认 50'),
          },
          required: <String>['threadId'],
        ),
      ),
      handler: (Map<String, Object?> args) async {
        final String threadId = ToolArgs.needString(args, 'threadId');
        if (!threadId.startsWith('thr_')) {
          throw const ArgumentErrorLite(
            ToolErrorCodes.badArgument,
            'threadId 必须以前缀 thr_ 开头',
          );
        }
        return carrierResult(
          await carrier.smsReadThread(
            threadId: threadId,
            maxMessages: _limit(args, 50, 1, 200, key: 'maxMessages'),
          ),
        );
      },
    ),
  ];
}

/// 读条数参数。
///
/// [key] 必须与工具 spec 里声明的参数名逐字一致：sms_list / sms_search 声明
/// 的是 limit，sms_read_thread 声明的是 maxMessages。读错键的后果是参数
/// **静默失效**（永远回退 [fallback]），而报错文案又会指向一个调用方根本没
/// 传的键，模型据此纠正不了入参。
///
/// 越界**抛 bad_argument 而不是夹取**：夹取会把「你要 500 条」悄悄变成
/// 「给你 200 条」，模型以为自己拿到了全量。三个工具统一这个语义。
int _limit(
  Map<String, Object?> args,
  int fallback,
  int min,
  int max, {
  String key = 'limit',
}) {
  final int? raw = ToolArgs.optInt(args, key);
  if (raw == null) return fallback;
  if (raw < min || raw > max) {
    throw ArgumentErrorLite(ToolErrorCodes.badArgument, '$key 必须在 $min-$max');
  }
  return raw;
}

String? _iso(Map<String, Object?> args, String name) {
  final DateTime? at = ToolArgs.optIso(args, name);
  return at?.toUtc().toIso8601String();
}

void _checkLength(String value, String name, int min, int max) {
  if (value.length < min || value.length > max) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name 长度必须在 $min-$max',
    );
  }
}
