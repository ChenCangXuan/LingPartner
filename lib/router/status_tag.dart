/// 伙伴的动态短状态标签 `[[status:短语]]` / `<status:短语>` / `[status:短语]`（契约 `08` §8.4.4）。
///
/// 状态条要「原地更新、不追加气泡」，就得有一个**行内、可剥除、不脏正文**的
/// 承载物；提示词里讲一遍规矩，模型在换动作时插一块，前端流式剥掉、单独渲染成
/// 状态条。本文件只做纯 Dart 逻辑——不碰 IO、不 import flutter，好单测也好移植。
///
/// 两条边界：
/// - 同时兼容剥离双中括号 `[[status:…]]`、尖括号 `<status:…>` 与单中括号 `[status:…]`，
///   彻底杜绝模型写歪括号导致状态标签裸露进气泡；`[[SILENT]]`、`[[emo:id]]` 一律原样保留；
/// - 配套 [StatusPhraseDebouncer] 实现 `300ms` 防抖与 `800ms` 最短驻留，消除席位短句高频闪烁。
library;

import 'dart:async';
import 'dart:convert';

/// 块本体：同时匹配 `[[status:短语]]`、`<status:短语>` 与 `[status:短语]`。
///
/// 容三件事，都是模型真会写歪的：
/// - 全角冒号 `：`；
/// - 冒号与短语前后多打的空白；
/// - 短语尾巴带句号、逗号、省略号。
///
/// 短语不跨行：跨行的块几乎一定是块没闭合，按块内处理反而吞掉正文。
final RegExp kStatusBlockPattern = RegExp(
  r'(?:\[\[\s*status\s*[:：]\s*([^\[\]\n]*?)\s*\]\]|'
  r'<\s*status\s*[:：]\s*([^<>\n]*?)\s*>|'
  r'\[\s*status\s*[:：]\s*([^\[\]\n]*?)\s*\])',
  caseSensitive: false,
);

String? _matchPhrase(Match match) =>
    match.group(1) ?? match.group(2) ?? match.group(3);

/// 未闭合前缀检测：流式传输时扣住半截 `[status:...` 或 `<status:...`，避免闪字。
final RegExp _kPendingSingleBracketStatus = RegExp(
  r'\[\s*(?:s(?:t(?:a(?:t(?:u(?:s(?:\s*(?:[:：][^\[\]\n]*)?)?)?)?)?)?)?)?$',
  caseSensitive: false,
);
final RegExp _kPendingAngleStatus = RegExp(
  r'<\s*(?:s(?:t(?:a(?:t(?:u(?:s(?:\s*(?:[:：][^<>\n]*)?)?)?)?)?)?)?)?$',
  caseSensitive: false,
);

/// 短语两端要剥掉的标点：句读、冒号、省略号、叹问、连号。
///
/// 只在**两端**剥，中间的不动——`看-a` 不会变成 `看a`。
const Set<int> _phraseEdgePunctuation = <int>{
  0x3002, // 。
  0xFF0E, // ．
  0x002E, // .
  0xFF0C, // ，
  0x002C, // ,
  0x3001, // 、
  0xFF1B, // ；
  0x003B, // ;
  0xFF1A, // ：
  0x003A, // :
  0x2026, // …
  0xFF01, // ！
  0x0021, // !
  0xFF1F, // ？
  0x003F, // ?
  0x002D, // -
  0x2014, // —
};

/// 短语硬上限：7 个字。状态条是一行附注，再长就挤掉正文。
const int kStatusPhraseMaxCodePoints = 7;

/// 席位状态短句默认防抖窗口（300ms）。
const Duration kStatusPhraseDebounce = Duration(milliseconds: 300);

/// 席位状态短句默认最短驻留时长（800ms）。
const Duration kStatusPhraseMinDwell = Duration(milliseconds: 800);

String _trimEdgePunctuation(String text) {
  int start = 0;
  int end = text.length;
  while (start < end && _phraseEdgePunctuation.contains(text.codeUnitAt(start))) {
    start++;
  }
  while (end > start && _phraseEdgePunctuation.contains(text.codeUnitAt(end - 1))) {
    end--;
  }
  return text.substring(start, end);
}

/// 把块的原始短语收成一个能上屏的短语；收不出东西返回 null。
///
/// 去首尾空白与标点、按 rune 截到 [maxCodePoints]，空串一律 null——状态条上
/// 宁可暂时没有词，也不要一个空的词位。
String? normalizeStatusPhrase(
  String? raw, {
  int maxCodePoints = kStatusPhraseMaxCodePoints,
}) {
  if (raw == null || maxCodePoints <= 0) return null;
  String text = raw.trim();
  for (int i = 0; i < 3; i++) {
    final String next = _trimEdgePunctuation(text).trim();
    if (next == text) break;
    text = next;
  }
  if (text.isEmpty) return null;
  final List<int> runes = text.runes.toList(growable: false);
  if (runes.length > maxCodePoints) {
    text = String.fromCharCodes(runes.take(maxCodePoints)).trim();
  }
  text = _trimEdgePunctuation(text).trim();
  return text.isEmpty ? null : text;
}

/// 正文里**最后一处**块给出的短语；没有块返回 null。
///
/// 取最后一处是因为报文可能攒了几块才发过来，越靠后越新。
String? latestStatusIn(String text) {
  String? phrase;
  for (final Match match in kStatusBlockPattern.allMatches(text)) {
    phrase = normalizeStatusPhrase(_matchPhrase(match)) ?? phrase;
  }
  return phrase;
}

/// 剥掉正文里所有状态块（`[[status:…]]` / `<status:…>` / `[status:…]`），得到纯净正文。
///
/// - 整行只剩块(可有空白)时连行一起删——不删的话每块都留一个空行；
/// - 行内块就地剪掉，顺手收掉剪出来的双空格与行尾空白；
/// - 幂等：剥过的串再剥一次不变(没有块可剥)。
///
/// **不碰** `[[SILENT]]`、`[[emo:id]]`。
String stripStatusBlocks(String text) {
  if (text.isEmpty || (!text.contains('[') && !text.contains('<'))) {
    return text;
  }
  final List<String> out = <String>[];
  for (final String line in text.split('\n')) {
    final List<Match> matches =
        kStatusBlockPattern.allMatches(line).toList(growable: false);
    if (matches.isEmpty) {
      out.add(line);
      continue;
    }
    final bool crlf = line.endsWith('\r');
    String cleaned = crlf ? line.substring(0, line.length - 1) : line;
    while (kStatusBlockPattern.hasMatch(cleaned)) {
      final Match match = kStatusBlockPattern.firstMatch(cleaned)!;
      final String head = cleaned.substring(0, match.start);
      final String tail = cleaned.substring(match.end);
      final bool headBlank = head.trim().isEmpty;
      final bool tailBlank = tail.trim().isEmpty;
      if (headBlank && tailBlank) {
        cleaned = '';
      } else if (headBlank) {
        cleaned = tail.trimLeft();
      } else if (tailBlank) {
        cleaned = head.trimRight();
      } else {
        final String left = head.replaceAll(RegExp(r'[ \t]+$'), '');
        final String right = tail.replaceAll(RegExp(r'^[ \t]+'), '');
        final bool gap =
            left.length != head.length || right.length != tail.length;
        cleaned = gap ? '$left $right' : '$left$right';
      }
      if (cleaned.isEmpty) break;
    }
    if (cleaned.trim().isEmpty) continue;
    out.add(crlf ? '$cleaned\r' : cleaned);
  }
  return out.join('\n');
}

/// 流式增量：给定上一帧已发的可见文本与这一帧的累计全量，算出这一帧的可见部分。
///
/// 未闭合的块一个字都不显示——否则用户会先看到 `[[stat` / `<stat` / `[stat` 再看到它消失。
///
/// 返回的 [visible] 是**整帧的可见前缀**(不是增量)：调用方拿它跟上一帧比长度、
/// 只发多出来的那截即可。真出现可见文本变短时守住 [previous]，宁可多留一帧也不回退闪字。
///
/// [phrase] 只取已闭合的块；块内的半截短语先不上，闭合了才上。
({String visible, String? phrase, bool inBlock}) scanStatusDelta(
  String previous,
  String full,
) {
  int afterLast = 0;
  String? phrase;
  final Iterable<Match> matches = kStatusBlockPattern.allMatches(full);
  if (matches.isNotEmpty) {
    final Match last = matches.last;
    afterLast = last.end;
    phrase = normalizeStatusPhrase(_matchPhrase(last));
  }

  int cut = full.length;
  bool inBlock = false;
  final String rest = full.substring(afterLast);
  final int openDouble = rest.lastIndexOf('[[');
  if (openDouble >= 0 && !rest.substring(openDouble + 2).contains(']]')) {
    inBlock = true;
    cut = afterLast + openDouble;
  } else {
    final Match? pendingSingle = _kPendingSingleBracketStatus.firstMatch(rest);
    final Match? pendingAngle = _kPendingAngleStatus.firstMatch(rest);
    int? pendingStart;
    if (pendingSingle != null) {
      pendingStart = pendingSingle.start;
    }
    if (pendingAngle != null &&
        (pendingStart == null || pendingAngle.start < pendingStart)) {
      pendingStart = pendingAngle.start;
    }
    if (pendingStart != null) {
      inBlock = true;
      cut = afterLast + pendingStart;
    }
  }

  String visible = stripStatusBlocks(full.substring(0, cut));
  if (previous.isNotEmpty && visible.length < previous.length) {
    visible = previous;
  }
  return (visible: visible, phrase: phrase, inBlock: inBlock);
}

/// 席位阶段短句防抖与最短驻留控制器（`300ms` 防抖 + `800ms` 最短驻留）。
///
/// - 首次状态到来或显式清空（首字到达 / 回合结束）立即生效；
/// - 状态切换在驻留窗口内合并为最新短语，到期一次性切换，彻底消除快速工具轮次下的文字闪烁。
class StatusPhraseDebouncer {
  StatusPhraseDebouncer({
    required this.onEmit,
    this.debounce = kStatusPhraseDebounce,
    this.minDwell = kStatusPhraseMinDwell,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final void Function(String? phrase) onEmit;
  final Duration debounce;
  final Duration minDwell;
  final DateTime Function() _clock;

  Timer? _timer;
  String? _emitted;
  DateTime? _emittedAt;
  String? _pending;

  /// 最近一次已正式输出的短语。
  String? get current => _emitted;

  /// 是否存在等待切换的挂起短语。
  bool get hasPending => _pending != null;

  /// 推入一条新的短语。传入 null 等同 [clear]。
  void push(String? rawPhrase) {
    if (rawPhrase == null) {
      clear();
      return;
    }
    final String? normalized = normalizeStatusPhrase(rawPhrase);
    if (normalized == null) return;
    if (_emitted == null) {
      _timer?.cancel();
      _timer = null;
      _pending = null;
      _emitNow(normalized);
      return;
    }
    if (normalized == _emitted && _pending == null) return;
    _pending = normalized;
    _timer?.cancel();
    final DateTime now = _clock();
    final Duration elapsed =
        _emittedAt == null ? minDwell : now.difference(_emittedAt!);
    final Duration dwellRemain =
        elapsed < minDwell ? (minDwell - elapsed) : Duration.zero;
    final Duration delay = dwellRemain > debounce ? dwellRemain : debounce;
    if (delay <= Duration.zero) {
      flush();
      return;
    }
    _timer = Timer(delay, flush);
  }

  /// 立即清空状态位（首字吐出、回合结束或用户取消时零延迟收起）。
  void clear() {
    _timer?.cancel();
    _timer = null;
    _pending = null;
    _emittedAt = null;
    if (_emitted != null) {
      _emitted = null;
      onEmit(null);
    } else {
      onEmit(null);
    }
  }

  /// 立刻冲刷当前挂起短语（定时器回调与确定性测试共用）。
  void flush() {
    _timer?.cancel();
    _timer = null;
    final String? next = _pending;
    _pending = null;
    if (next == null || next == _emitted) return;
    _emitNow(next);
  }

  void _emitNow(String phrase) {
    _emitted = phrase;
    _emittedAt = _clock();
    onEmit(phrase);
  }

  /// 释放挂起定时器。
  void dispose() {
    _timer?.cancel();
    _timer = null;
    _pending = null;
  }
}

/// 工具名翻成谓语短语；全部 ≤7 字，**不出现「正在调用」「处理中」**。
///
/// 状态条要说人话：`create_assignment` 是「派考勤」不是「正在调用工具」。
/// 参数里能取到标题就取前 6 个字(连同「派」「写」正好 7 字)，取不到退成类别词。
String toolStatusPhrase(String toolName, {String? argumentsJson}) {
  final String name = toolName.trim();
  switch (name) {
    case 'create_assignment':
      final String? title = _assignmentTitleIn(argumentsJson);
      return title == null ? '派活' : '派$title';
    case 'send_assignment_request':
      return '追发指令';
    case 'stop_assignment':
      return '停下任务';
    case 'stop_all_assignments':
      return '停全部任务';
    case 'list_assignments':
      return '看任务列表';
    case 'inspect_assignment':
      return '查任务进度';
    case 'review_assignment':
      return '核对成果';
    case 'archive_assignment':
      return '归档任务';
    case 'answer_host_question':
      return '回电脑提问';
    case 'record_create':
      final String? title = _assignmentTitleIn(argumentsJson);
      return title == null ? '写记录' : '写$title';
    case 'record_update':
      final String? title = _assignmentTitleIn(argumentsJson);
      return title == null ? '改记录' : '写$title';
    case 'record_read':
    case 'query_records':
      return '翻笔记记录';
    case 'query_tasks':
      return '查待办事项';
    case 'query_list_progress':
      return '看任务进度';
    case 'read_session':
      return '看会话记录';
    case 'list_all_sessions':
      return '查电脑会话';
  }
  if (name.startsWith('task_')) return '理任务清单';
  if (name.startsWith('memory_')) return '翻记忆库';
  if (name.startsWith('routine_')) return '排例行事项';
  return '在做';
}

/// 从工具参数 JSON 里取标题前 6 个字；参数不是 JSON、字段不是串、串为空都给 null。
String? _assignmentTitleIn(String? argumentsJson) {
  if (argumentsJson == null || argumentsJson.trim().isEmpty) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(argumentsJson);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) return null;
  final Object? title = decoded['title'];
  if (title is! String) return null;
  return normalizeStatusPhrase(title, maxCodePoints: 6);
}

/// 后台收件箱事件(伙伴自己派出去的活回来了)翻成短语。
String agentEventPhrase(Object event) {
  final String token = _eventKindName(event).toLowerCase();
  if (token.contains('terminal') ||
      token.contains('completed') ||
      token.contains('failed')) {
    return '看电脑汇报';
  }
  if (token.contains('progress') || token.contains('observation')) {
    return '看电脑进展';
  }
  if (token.contains('approval') || token.contains('question')) {
    return '看电脑提问';
  }
  return '看提醒';
}

String _eventKindName(Object event) {
  if (event is Enum) return event.name;
  try {
    final Object? kind = (event as dynamic).kind;
    if (kind is Enum) return kind.name;
    if (kind is String && kind.isNotEmpty) return kind;
  } catch (_) {
    // 没有 kind 字段：退回类型名，够用了
  }
  return event.runtimeType.toString();
}

/// 流断了、等重连时的状态词。
const String kStatusRetryPhrase = '信号有点卡';

/// 想事情但还没开口时的状态词。
const String kStatusThinkingPhrase = '琢磨中';

/// 起跑、还没连上时的状态词。
const String kStatusConnectingPhrase = '想一下';

/// 系统提示词附录：`[[status:短语]]` 的**唯一**说明(契约 `08` §8.4.4)。
const String kStatusTagAppendix = '''

## 动态短状态

开工、或换一件事的时候，在正文里插一个行内块 `[[status:短语]]`，例如 `[[status:看考勤会话]]`。

- 短语最多 7 个字，不加标点、不加省略号；
- 写具体在做什么，把工具名翻成人话，不带「正在」二字；
- 块可以自己占一行，也可以夹在正文里，正文照常写；
- 同一件事的后续步骤不必重复插。
''';
