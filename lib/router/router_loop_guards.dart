part of 'router_loop.dart';

/// 合法静默标记（`02` §2.12.1；只认去首尾空白后精确相等）。
const String kSilentReplyMarker = '[[SILENT]]';

// 末步三联护栏的隐藏续推提醒：只追加到模型消息，不进历史、不进用户气泡。
const String _kPromiseNudge = '不要只口头答应。现在就执行用户要求的操作并给出结果；已经做过的不要重复。';
const String _kFakeToolNudge = '正文里的工具标签不是真正的工具调用。请直接调用可用工具完成请求，或如实说明没有工具。';
const String _kSilentRejectNudge = '这一轮必须正常作答，不要只回 [[SILENT]]；不要保持沉默。';
const String _kTruncatedNudge = '这一轮的回复被截断了。请重新完整回答一次，不要只给半句。';

/// 零宽字符类（规范文本里的伪工具标签可能夹一个 U+200B）。
///
/// **不写死带零宽的字面量**：真标签与夹了零宽的标签都必须能匹配上，
/// 否则「模型写了伪工具标签」这条护栏永远不触发（上一版的真缺陷）。
/// 源码里写的是转义序列，不是真的零宽字符。
const String _kZeroWidthClass = '[\u200B\u200C\u200D\uFEFF]';

/// 半角伪工具标签（开 / 闭），容忍零宽字符。
final RegExp _kFakeToolOpenRegExp = RegExp(
  '<$_kZeroWidthClass*tool_call$_kZeroWidthClass*>',
);
final RegExp _kFakeToolCloseRegExp = RegExp(
  '<$_kZeroWidthClass*/tool_call$_kZeroWidthClass*>',
);

/// 半角伪工具标签的整块（开标签到闭标签之间的正文一并去掉）。
final RegExp _kFakeToolBlockRegExp = RegExp(
  '<$_kZeroWidthClass*tool_call$_kZeroWidthClass*>'
  '[\\s\\S]*?'
  '<$_kZeroWidthClass*/tool_call$_kZeroWidthClass*>',
);

/// 全角伪工具标签（开 / 闭 / 整块），同样容忍零宽字符。
final RegExp _kFakeToolFullWidthOpenRegExp = RegExp(
  '＜$_kZeroWidthClass*tool_call$_kZeroWidthClass*＞',
);
final RegExp _kFakeToolFullWidthCloseRegExp = RegExp(
  '＜$_kZeroWidthClass*/tool_call$_kZeroWidthClass*＞',
);
final RegExp _kFakeToolFullWidthBlockRegExp = RegExp(
  '＜$_kZeroWidthClass*tool_call$_kZeroWidthClass*＞'
  '[\\s\\S]*?'
  '＜$_kZeroWidthClass*/tool_call$_kZeroWidthClass*＞',
);

/// `<function=...>` 形态的伪工具片段。
final RegExp _kFakeFunctionRegExp = RegExp(
  '<$_kZeroWidthClass*function=[^>\\n]*>?',
);

/// 「将要去做」的措辞（承诺干活的前半段）。
const String _kFutureIntentPattern =
    '我现在|我这就|我马上|我立刻|我接下来|我稍后|我待会|我回头|我去|我来|我会|我先'
    '|马上|稍后|待会|等会|等会儿|接下来|回头|等我|这就|一会儿';

/// 干活类动词（承诺干活的后半段）。
const String _kWorkVerbPattern =
    '查|查看|查询|检查|确认|安排|处理|执行|操作|运行|启动|打开|写入|修改|创建'
    '|生成|发送|提交|整理|分析|搜索|部署|修复|继续|跟进|核实|准备|更新|同步'
    '|下载|安装|做|弄|干|看看|看一下|看一眼';

/// 承诺干活正则：将要去做 + 干活动词，两者之间不许隔太多字。
///
/// 中间那段排除「是 / 的 / 不 / 没」：否则「接下来是分析报告」这类纯陈述
/// 会被当成承诺，护栏就会对着一句正经话追问「你倒是做啊」。
final RegExp _kPromiseWorkRegExp = RegExp(
  '(?:$_kFutureIntentPattern)'
  '[^。！？!?\\n的是不没]{0,10}?'
  '(?:$_kWorkVerbPattern)',
);

/// 完成态动词：已经做完的说法，不算「光答应不干活」。
final RegExp _kCompletionRegExp = RegExp(
  '查过了|查好了|查完了|看过了|看好了|安排好了|安排完了|处理好了|处理完了|'
  '做完了|做过了|做好了|弄好了|弄完了|搞定了|办好了|办妥了|办完了|'
  '完成了|已完成|已经完成|已经做好了|已经处理好了|已经安排好了|'
  '处理妥当|妥当了|搞好了|写好了|改好了|发好了|提交好了|建好了|生成好了|修好了|'
  '已(?:经)?(?:查看|查询|检查|确认|安排|处理|执行|操作|运行|启动|打开|写入|修改|创建'
  '|生成|发送|提交|整理|分析|搜索|部署|修复|跟进|核实|查|看|做)',
);

/// 是否需要「光答应不干活」的隐藏续推。
///
/// 判据三条（契约 `02` §2.12.1 护栏②）：回复 ≤240 字、不是完成态汇报、
/// 命中「将要去做」的措辞。工具调用为空由调用方判（本函数只看正文）。
bool _needsPromiseNudge(String reply) {
  final String trimmed = reply.trim();
  if (trimmed.runes.length > 240) return false;
  if (_kCompletionRegExp.hasMatch(trimmed)) return false;
  return _kPromiseWorkRegExp.hasMatch(trimmed);
}

/// 正文是否含纯文本伪工具标签（三种形态之一）。
bool _hasFakeToolTag(String reply) =>
    _kFakeToolOpenRegExp.hasMatch(reply) ||
    _kFakeToolFullWidthOpenRegExp.hasMatch(reply) ||
    _kFakeFunctionRegExp.hasMatch(reply);

/// 剥离正文里的纯文本伪工具标签，避免上屏露内部协议。
///
/// 先删成对出现的整块，再删落单的开 / 闭标签与 `<function=...>` 片段：
/// 只删整块会留下落单的闭标签，剥离后正文里仍能看见协议名。
String _stripFakeToolTags(String reply) {
  String out = reply;
  out = out.replaceAll(_kFakeToolBlockRegExp, '');
  out = out.replaceAll(_kFakeToolFullWidthBlockRegExp, '');
  out = out.replaceAll(_kFakeFunctionRegExp, '');
  out = out.replaceAll(_kFakeToolOpenRegExp, '');
  out = out.replaceAll(_kFakeToolCloseRegExp, '');
  out = out.replaceAll(_kFakeToolFullWidthOpenRegExp, '');
  out = out.replaceAll(_kFakeToolFullWidthCloseRegExp, '');
  return out.trim();
}

/// 结束原因是否表示「回复被截断」。
///
/// 形态兼容：大小写、下划线与连字符的差异都认（`length` / `max_tokens` /
/// `MAX_TOKENS` / `maxTokens` 都算截断）。
bool _isTruncatedFinish(String? reason) {
  if (reason == null) return false;
  final String norm = reason.trim().toLowerCase().replaceAll(
    RegExp('[^a-z]'),
    '',
  );
  return norm == 'length' || norm.contains('maxtoken');
}
