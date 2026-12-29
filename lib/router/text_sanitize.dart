/// 给用户看的正文清洗（纯函数，零 IO）。
///
/// 为什么要在这里掐：内核给模型看的每条历史消息都带引用标签
/// （`m00119 17:24:11 正文`），模型会把这些编号当成内容照抄进回复。
/// 路由附录里早就有「不许把内部引用号写进正文」的禁令，但禁令治不了
/// 照抄——提示词再加一句只是把责任再推给模型一次。真正能保证的是
/// 出站路径：assistant 正文入窗口前过一遍本函数，界面与历史投影用的是
/// 同一份文本，于是用户永远看不到内核行标签与收件箱注入段头。
///
/// ## 2026-12-02 撤回「工具名 / 字段名 / 失败码 / 异常名置空」
///
/// 2026-11-30 曾把 `_toolFieldToken` 与 `_exceptionToken` 直接替换成空串，
/// 实测在排障与对话场景造成严重副作用：工具名（`create_assignment` /
/// `inspect_assignment` / `send_assignment_request`）、字段名（`outcome` /
/// `dispatchFailureCode`）与失败码（`host-unreachable` / `delivery-failed`）
/// 被静默删空，正文出现 `** 的返回**`、`: created`、`: ` 与表格错位空洞，
/// 且连历史窗口一起被写脏，直接吞掉排障最关键的线索。
///
/// 原则：**绝不做置空式敏感词删词**；正文清洗仅剥离纯粹的内核/收件箱注入
/// 外壳（行首 `m00119 17:24:11` 标签、内部行 id `tsk_`/`rec_`/`plan-`、
/// 收件箱 `## 立即`/`## 摘要` 段头与 `[worker_report_*]` 前缀），工具名、
/// 诊断字段、错误码与异常类名一律原样保留。
library;

import 'router_loop.dart' show kSilentReplyMarker;

/// 引用号形态：内核消息编号 + 三类内部 id。
const String _refPattern =
    r'(?:m\d{4,7}|tsk_[A-Za-z0-9_]+|rec_[A-Za-z0-9_-]+|plan-[A-Za-z0-9_-]+)';

final RegExp _refToken = RegExp(_refPattern);

/// 行首整段标签：引用号 + 可选钟点，连同包裹的括号一起删。
final RegExp _lineTag = RegExp(
  '^[ \\t]*[【\\[（(]?[ \\t]*$_refPattern'
  r'(?:[ \t]+\d{1,2}:\d{2}(?::\d{2})?)?[ \t]*[】\]）)]?[ \t]*',
);

/// 中文标点前多出来的空格（删编号留下的）。
final RegExp _spaceBeforePunct = RegExp(r'[ \t]+(?=[，。；：、！？）」』】])');

/// 两个汉字之间多出来的空格（编号夹在中文里被删后留下的）。
///
/// 只收汉字相邻的空格：英文单词之间的空格是有意义的，不能碰。
final RegExp _spaceBetweenHan = RegExp(
  r'([\u4e00-\u9fff])[ \t]+(?=[\u4e00-\u9fff])',
);

/// 收件箱注入的内部条目标签（`[worker_report_terminal/completed]`）：删标签、
/// 留正文；只认真实内部前缀，正文里的 [error] 等标签必须保留。
final RegExp _inboxTag = RegExp(
  r'^[ \t]*(?:[-*][ \t]+)?\[(?:worker_report|host_ask|attention)_[^\]]*\][ \t]*(?!\()',
);

/// 句子收尾标点：标记紧跟在这些字符后面时，视为「说完一句再附协议标记」。
const String _sentenceEndChars = '。！？；…～!?;.~';

/// 标记前面允许出现的分隔符（说明它是独立追加的协议尾巴，不是正文内容）。
bool _precedesProtocolMarker(String prefix) {
  // 只有空白：整段就是标记，按静默处理。
  if (prefix.trim().isEmpty) return true;
  final String last = prefix.substring(prefix.length - 1);
  // 独占一行或前有空白的标记：协议尾巴。
  if (last == '\n' || last == '\r') return true;
  // 句末标点之后的标记：说完一句再附标记，仍是协议尾巴。
  if (_sentenceEndChars.contains(last)) return true;
  // 反引号与各种右引号：正文在引用这串标记，不能剥。
  if ('`"\'」』）)]}】》'.contains(last)) return false;
  // 其余（尤其以空格相隔的「只包含 [[SILENT]]」）按讨论处理，不剥。
  return false;
}

/// 剥掉正文末尾的 [kSilentReplyMarker]。
///
/// 判静默（`RouterLoop.run`）只认「正文去空白后精确等于标记」，模型把标记
/// 追加在长正文尾部时判据不成立，整段（含标记）会当正文落库并在气泡里原样
/// 显示。这里补的是落库前的剥除，不改静默判据——「正文 + 标记」仍然是
/// 正常回复，不是静默轮。
///
/// 只处理**整段正文最末尾**的那一个标记，且要求它前面是换行或句末标点；
/// 正文中间、以及被空格隔开的「讨论这串标记」的写法一律不动。
String stripTrailingSilentMarker(String text) {
  if (text.isEmpty || !text.contains(kSilentReplyMarker)) return text;
  String out = text.trimRight();
  // 反复剥：模型偶尔会连写两行标记。
  while (out.endsWith(kSilentReplyMarker)) {
    final String prefix = out.substring(0, out.length - kSilentReplyMarker.length);
    if (!_precedesProtocolMarker(prefix)) break;
    out = prefix.trimRight();
  }
  // 整段只有标记：剥完是空串，调用方按空正文处理。
  return out;
}

/// 清洗：只剥离内核引用标签与收件箱注入外壳、尾部静默标记、收空格、
/// 压连续空行，其余一字不动。
String sanitizeUserFacingText(String text) {
  if (text.isEmpty) return text;
  text = stripTrailingSilentMarker(text);
  if (text.isEmpty) return text;
  final List<String> out = <String>[];
  for (final String raw in text.split('\n')) {
    String line = raw.replaceFirst(_lineTag, '');
    line = line.replaceFirst(_inboxTag, '');
    line = line.trimRight();
    if (_refToken.hasMatch(line)) {
      line = line.replaceAll(_refToken, '');
      line = line.replaceAll(RegExp(r'[ \t]{2,}'), ' ');
      line = line.replaceAll(_spaceBeforePunct, '');
      line = line.replaceAllMapped(_spaceBetweenHan, (Match m) => m.group(1)!);
      line = line.trimLeft();
    }
    if (line.isEmpty && out.isNotEmpty && out.last.isEmpty) continue;
    out.add(line);
  }
  return out.join('\n').trim();
}
