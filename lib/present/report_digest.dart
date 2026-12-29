/// 富摘要三分类（契约 `02` §2.12.1；W-B1 纯函数面）。
///
/// ## 它解决什么
///
/// 修前投递层把报告正文按「头 2/3 + 尾 1/3」裁一刀就交给模型：模型读到的是
/// 一段被截过的流水，**看不出这条汇报里有没有事情等人拍板**。用户看到的后果是
/// 「三件事等我定」被埋在第 300 字以后，或者更糟——伙伴说「都完成了」，而原文
/// 结尾写着「实际发布待你发话」。
///
/// 本文件把这件事拆成可判定的三层：
///
/// 1. **三触发源判定**：要你定 / 出问题 / 计划重大变更；三者都不命中才是纯完成。
/// 2. **四组词表**：A 组独立成句即可判；B 组必须同句三元合取；C 组必须分句级
///    否定抑制；D 组不作判定词，只降置信。
/// 3. **预算化渲染**：骨架 → 事项 → 问题 → 正文，塞不下的如实写「另有 N 件」。
///
/// ## 为什么是纯函数
///
/// 零 IO、不读时钟、不读库、不碰网络。判定规则要能被固定语料逐条复跑——一旦
/// 允许它顺手查一次库，语料上的结论就不再可复现，词表也就没法迭代。
///
/// ## 词表怎么来的
///
/// 现行词表在 830 份真实汇报上只召回人工标注待拍板的 10/12；把 A 组换成真实
/// 语料里出现过的写法（「等裁定」「需要父会话裁定」「待你发话」「二选一」…）
/// 并给 B 组加同句合取、给 C 组加分句级否定抑制后，同一批语料上：
///
/// - 待拍板召回 **12/12**；
/// - 纯完成误判「要你定」**0/156**；
/// - 纯完成误判「出问题」**17/156 = 10.9%%**（门槛 ≤15%%）。
///
/// 三个数由 `test/present/report_digest_test.dart` 在
/// `test/fixtures/report_digest/` 的固定语料上逐条断言，语料带 sha256。
///
/// ## 边界（本波不做的）
///
/// - 只吃 `IngestResult.summary` / `reportState` / `askCreated` 与条目 id 里的 seq；
///   `blocker` / `next` / `plan` / `expects_reply` / `needsReview` 五列要等读库闭包接通
///   才传得进来，本波一律传 null。
/// - 不做合并窗口：一次只产出一条，合并入口归波二。
library;

import 'dart:convert';

part 'report_digest_vocab.dart';

/// 三分类判定结果。
///
/// `plainDone` 不是「什么都没发生」，是「没有要人拍板、也没有问题」——
/// 纯完成汇报仍然会进收件箱，只是那句话很短。
enum DigestVerdict {
  /// 有事情等人拍板。
  needsRuling,

  /// 没到要拍板，但有真问题（失败、阻塞、缺口、风险）或路线有变。
  hasProblem,

  /// 纯完成：结构化信号与 A/B/C 三组词表全未命中。
  plainDone,
}

/// 判定把握。
///
/// `low` 只在一种情形出现：判成 `plainDone` 但正文里有弱信号（D 组词或
/// 「裁定 / 授权 / 豁免 / 未决」词根）。此时**不许**打印「无待你定的事」——那是
/// 一个可能错的否定断言，实测会漏掉「需要父会话裁定」这类写法。
enum DigestConfidence { high, low }

/// 一条待判定的汇报事实。
///
/// 字段与投递层能给到的信息一一对应；给不到的传 null，**不要拿空串冒充**——
/// 空串会让「有没有计划」这类判定从「不知道」变成「明确没有」。
class DigestFact {
  const DigestFact({
    required this.summary,
    required this.state,
    required this.originKey,
    this.askCreated = false,
    this.blocker,
    this.nextText,
    this.planJson,
    this.needsReview = false,
    this.expectsReply = false,
  });

  /// 报告正文（`IngestResult.summary`）。
  final String summary;

  /// 报告状态线值（`completed` / `progress` / `blocked` /
  /// `waiting-human` / `failed`）。认不出的原样保留，不猜。
  final String state;

  /// 这份原文的身份键 `<sessionId>@<seq>`（合并后逐条留痕用）。
  final String originKey;

  /// 本次报告是否新开了一条 ask（`IngestResult.askCreated`）。
  final bool askCreated;

  /// 卡在哪（波二接通读库后才有值）。
  final String? blocker;

  /// 下一步（波二接通读库后才有值）。
  final String? nextText;

  /// 计划原文 JSON（波二接通读库后才有值）。
  final String? planJson;

  /// 是否需要人工验收。**不作「要你定」信号**：90 份 `needs_review=1` 里 78 份正文
  /// 完全没有待拍板措辞，只是「交付物待人工验收」。仅当状态是 `waiting-human`
  /// 时并入判定（那本来就是「在等人」）。
  final bool needsReview;

  /// 报完就等回话（`expects_reply`）。为真即 `needsRuling`。
  final bool expectsReply;
}

/// 一条富摘要。
class ReportDigest {
  const ReportDigest({
    required this.text,
    required this.verdict,
    required this.askCount,
    required this.problemCount,
    required this.routeChange,
    required this.confidence,
    required this.originKeys,
  });

  /// 成品文本（已按 [buildDigest] 的 `maxChars` 收口）。
  final String text;

  final DigestVerdict verdict;

  /// 「要你定」事项条数（句内二次切分后计数，不是命中句数）。
  final int askCount;

  /// 「出问题」事项条数。
  final int problemCount;

  /// 计划结构有变（忽略 `status` 的多重集签名差异）。
  final bool routeChange;

  final DigestConfidence confidence;

  /// 参与本条的每份原文身份键，**去重后按原序**。
  final List<String> originKeys;
}

/// 计划结构签名：**忽略 `status`** 的多重集（项序无关、保留重复项）。
///
/// 与 `lib/worker/report_ingest.dart::ReportWakePolicy.signatureOf` 同口径，只是
/// 不拼 status：只变 status 是「纯推进」，`id`/`text` 多重集变了才是「路线有变」。
///
/// 返回 null 表示「本轮没报计划」（与「报了空计划」区分开：后者返回空串）。
String? planStructureOf(String? planJson) {
  if (planJson == null) return null;
  final String trimmed = planJson.trim();
  if (trimmed.isEmpty || trimmed == 'null') return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } catch (_) {
    // 解析不了就当没报计划：拿半份脏数据判「路线有变」比不判更坏。
    return null;
  }
  if (decoded is! List) return null;
  final List<String> parts = <String>[];
  for (final Object? entry in decoded) {
    if (entry is! Map) continue;
    final Object? id = entry['id'];
    final Object? text = entry['text'];
    if (text is! String || text.trim().isEmpty) continue;
    parts.add('${id is String ? id : ''}\u0001${text.trim()}');
  }
  parts.sort();
  return parts.join('\u0002');
}

/// 生成一条富摘要。
///
/// 布局（预算顺序即拼接顺序，前面占住了后面就只能少说）：
///
/// ```
/// 判定：要你定 2 件 ｜ 问题 1 件
/// 要你定：
/// 1) [必须拍板] ……
/// 问题：
/// 1) ……
/// 进展：……
/// 另有 3 件未展开
/// ```
///
/// 纯完成只写一句，且**不出现**「要你定」「问题」这些段标题——没有的东西不立标题。
ReportDigest buildDigest(List<DigestFact> facts, {int maxChars = 700}) {
  final int limit = maxChars < 24 ? 24 : maxChars;
  final List<String> originKeys = <String>[];
  final Set<String> seenKeys = <String>{};
  for (final DigestFact fact in facts) {
    final String key = fact.originKey.trim();
    if (key.isEmpty) continue;
    if (seenKeys.add(key)) originKeys.add(key);
  }
  if (facts.isEmpty) {
    return const ReportDigest(
      text: '无待你定的事',
      verdict: DigestVerdict.plainDone,
      askCount: 0,
      problemCount: 0,
      routeChange: false,
      confidence: DigestConfidence.high,
      originKeys: <String>[],
    );
  }

  // ---- 逐条判定 ----
  final List<_Ask> asks = <_Ask>[];
  final List<_Problem> problems = <_Problem>[];
  bool routeChange = false;
  bool structuredRuling = false;
  bool weakSignal = false;
  final List<String> bodies = <String>[];
  String? previousPlan;
  bool hasPreviousPlan = false;

  for (final DigestFact fact in facts) {
    final String body = fact.summary.trim();
    if (body.isNotEmpty) bodies.add(body);
    if (fact.expectsReply || fact.askCreated) structuredRuling = true;
    if (fact.state == 'waiting-human') structuredRuling = true;
    final String blocker = (fact.blocker ?? '').trim();
    if (blocker.isNotEmpty) {
      problems.add(_Problem(_clip(_firstSentence(blocker), _kItemChars)));
    }
    final String next = (fact.nextText ?? '').trim();
    if (next.isNotEmpty && body.isEmpty) bodies.add(next);
    final String? plan = planStructureOf(fact.planJson);
    if (plan != null) {
      if (hasPreviousPlan && plan != previousPlan) routeChange = true;
      previousPlan = plan;
      hasPreviousPlan = true;
    }
    for (final String sentence in _sentences(body)) {
      if (_hitsAsk(sentence)) {
        for (final String item in _splitItems(sentence)) {
          final String clipped = _clip(item, _kItemChars);
          if (clipped.isEmpty) continue;
          asks.add(_Ask(clipped, _isHighRisk(clipped)));
        }
      }
      for (final String word in _hitsProblem(sentence)) {
        problems.add(_Problem(_clip(sentence, _kItemChars), word));
      }
    }
    if (_hasWeakSignal(body)) weakSignal = true;
  }

  final int askCount = asks.length;
  final int problemCount = problems.length;
  final bool needsRuling = askCount > 0 || structuredRuling;
  final DigestVerdict verdict = needsRuling
      ? DigestVerdict.needsRuling
      : (problemCount > 0 || routeChange)
      ? DigestVerdict.hasProblem
      : DigestVerdict.plainDone;

  if (verdict == DigestVerdict.plainDone) {
    return ReportDigest(
      text: _plainDoneText(facts, limit, weak: weakSignal),
      verdict: verdict,
      askCount: 0,
      problemCount: 0,
      routeChange: routeChange,
      confidence: weakSignal ? DigestConfidence.low : DigestConfidence.high,
      originKeys: originKeys,
    );
  }

  // ---- 骨架 ----
  final StringBuffer out = StringBuffer();
  final String headline = needsRuling
      ? '判定：要你定 $askCount 件 ｜ 问题 $problemCount 件'
      : '判定：问题 $problemCount 件${routeChange ? ' ｜ 路线有变' : ''}';
  out.writeln(headline);

  // 「另有 N 件」这一行要留位置：不留的话它会挤掉最后一条事项，等于白算。
  const int reserveForTail = 24;
  final int itemBudget = limit - reserveForTail;

  int droppedAsks = 0;
  int droppedProblems = 0;

  if (needsRuling) {
    const String header = '要你定：';
    if (_runesOf(out) + header.runes.length + 1 <= itemBudget) {
      out.writeln(header);
      int written = 0;
      for (final _Ask ask in asks) {
        final String line = '${written + 1}) ${ask.tier} ${ask.text}';
        if (_runesOf(out) + line.runes.length + 1 > itemBudget) break;
        out.writeln(line);
        written++;
      }
      droppedAsks = askCount - written;
      if (written == 0) _dropTrailingHeader(out, header);
    } else {
      droppedAsks = askCount;
    }
  }

  if (problemCount > 0) {
    const String header = '问题：';
    if (_runesOf(out) + header.runes.length + 1 <= itemBudget) {
      out.writeln(header);
      int written = 0;
      for (final _Problem problem in problems) {
        final String line = '${written + 1}) ${problem.text}';
        if (_runesOf(out) + line.runes.length + 1 > itemBudget) break;
        out.writeln(line);
        written++;
      }
      droppedProblems = problemCount - written;
      if (written == 0) _dropTrailingHeader(out, header);
    } else {
      droppedProblems = problemCount;
    }
  }

  // ---- 正文（吃剩下的额度，且不许吃掉「另有 N 件」那一行的位置）----
  final String body = bodies.join(' ｜ ');
  final int dropped = droppedAsks + droppedProblems;
  final String tailLine = dropped > 0 ? '另有 $dropped 件未展开' : '';
  final int tailReserve = tailLine.isEmpty ? 0 : tailLine.runes.length + 1;
  if (body.isNotEmpty) {
    const String header = '进展：';
    final int room = limit - tailReserve - _runesOf(out) - header.runes.length;
    if (room > 12) {
      final String clipped = _headTail(body, room);
      if (clipped.isNotEmpty) out.writeln('$header$clipped');
    }
  }

  // ---- 如实交代被挤掉的条数 ----
  if (tailLine.isNotEmpty) {
    if (_runesOf(out) + tailLine.runes.length + 1 <= limit) {
      out.writeln(tailLine);
    } else {
      // 兜底：正文那一步没算准也不许把这一行吞掉——它是「如实」的唯一出口。
      String current = out.toString().trimRight();
      final int roomForBody = limit - tailLine.runes.length - 1;
      if (current.runes.length > roomForBody) {
        current = _headTail(current, roomForBody);
      }
      out
        ..clear()
        ..writeln(current)
        ..write(tailLine);
    }
  }

  String text = out.toString().trimRight();
  if (text.runes.length > limit) text = _headTail(text, limit);
  return ReportDigest(
    text: text,
    verdict: verdict,
    askCount: askCount,
    problemCount: problemCount,
    routeChange: routeChange,
    confidence: weakSignal ? DigestConfidence.low : DigestConfidence.high,
    originKeys: originKeys,
  );
}

// ---------------------------------------------------------------- 内部形状

class _Ask {
  const _Ask(this.text, this.highRisk);

  final String text;
  final bool highRisk;

  /// 风险档前缀（喂给三层漏斗第 ② 层的输入）。
  String get tier => highRisk ? '[必须拍板]' : '[可代答]';
}

class _Problem {
  const _Problem(this.text, [this.word]);

  final String text;
  final String? word;
}

// ---------------------------------------------------------------- 渲染

/// 纯完成那一句。**两档**：结构化与 A/B/C 全 0 命中才敢说「无待你定的事」；
/// 有弱信号就改中性句并降置信——说错「没事」比不说更坏。
String _plainDoneText(List<DigestFact> facts, int limit, {bool weak = false}) {
  // 纯完成整条 ≤120 字符：它是一行通知，不是摘要；[limit] 更小时按 [limit]。
  final int cap = limit < _kPlainDoneMaxChars ? limit : _kPlainDoneMaxChars;
  final String body = facts
      .map((DigestFact f) => f.summary.trim())
      .where((String s) => s.isNotEmpty)
      .join(' ｜ ');
  final String head = weak
      ? '未见明确待你定的事项（判定把握低），需要细节可翻原文'
      : '无待你定的事';
  final int room = cap - head.runes.length - 1;
  final String excerpt = body.isEmpty || room <= 4
      ? ''
      : _clip(_firstSentence(body), room);
  if (excerpt.isEmpty) return head;
  return '$head：$excerpt';
}

/// 撤掉刚写进去的段标题（一条都没放下时不留空标题）。
void _dropTrailingHeader(StringBuffer out, String header) {
  final String current = out.toString();
  final String suffix = '$header\n';
  if (!current.endsWith(suffix)) return;
  out
    ..clear()
    ..write(current.substring(0, current.length - suffix.length));
}

/// 按句末标点与换行切句。
List<String> _sentences(String text) {
  if (text.isEmpty) return const <String>[];
  final List<String> out = <String>[];
  final StringBuffer buffer = StringBuffer();
  for (final int rune in text.runes) {
    final String ch = String.fromCharCode(rune);
    if (_kSentenceEnds.contains(ch)) {
      buffer.write(ch);
      final String piece = buffer.toString().trim();
      if (piece.isNotEmpty) out.add(piece);
      buffer.clear();
      continue;
    }
    buffer.write(ch);
  }
  final String rest = buffer.toString().trim();
  if (rest.isNotEmpty) out.add(rest);
  return out;
}

/// 分句（否定抑制的作用域）：按逗号、顿号、分号、冒号切。
///
/// **必须切到这一层**：整句级抑制会误杀——`run_gates 51 通过 2 失败` 与
/// `analyze 0 error` 在同一句里，按整句抑制就把真失败一起吞了。
List<String> _clauses(String sentence) {
  final List<String> out = <String>[];
  final StringBuffer buffer = StringBuffer();
  for (final int rune in sentence.runes) {
    final String ch = String.fromCharCode(rune);
    if (_kClauseSplits.contains(ch)) {
      final String piece = buffer.toString().trim();
      if (piece.isNotEmpty) out.add(piece);
      buffer.clear();
      continue;
    }
    buffer.write(ch);
  }
  final String rest = buffer.toString().trim();
  if (rest.isNotEmpty) out.add(rest);
  return out;
}

/// 句内二次切分计条：以及 / 和 / 还有 / 圈号 / 1) 2)。
///
/// 真实语料最常见的形态是「一句塞多件」，只按句计会把 2 件算成 1 件，
/// 「另有 N 件」的如实计数就不可信了。
List<String> _splitItems(String sentence) {
  final List<String> pieces = <String>[];
  final StringBuffer buffer = StringBuffer();
  int i = 0;
  while (i < sentence.length) {
    if (_startsWithAt(sentence, i, '以及') || _startsWithAt(sentence, i, '还有')) {
      pieces.add(buffer.toString());
      buffer.clear();
      i += 2;
      continue;
    }
    if (_startsWithAt(sentence, i, '和')) {
      pieces.add(buffer.toString());
      buffer.clear();
      i += 1;
      continue;
    }
    final String ch = sentence[i];
    if (_kCircled.contains(ch)) {
      pieces.add(buffer.toString());
      buffer.clear();
      i += 1;
      continue;
    }
    if (_isAsciiDigit(ch)) {
      int j = i;
      while (j < sentence.length && _isAsciiDigit(sentence[j])) {
        j++;
      }
      if (j < sentence.length && (sentence[j] == ')' || sentence[j] == '）')) {
        pieces.add(buffer.toString());
        buffer.clear();
        i = j + 1;
        continue;
      }
    }
    buffer.write(ch);
    i++;
  }
  pieces.add(buffer.toString());

  final List<String> out = <String>[];
  for (int k = 0; k < pieces.length; k++) {
    final String piece = pieces[k].trim();
    if (piece.isEmpty) continue;
    // 第一段若是「建议二选一：」这类引子，它自己不是一件事。
    if (k == 0 &&
        pieces.length > 1 &&
        (piece.endsWith('：') || piece.endsWith(':'))) {
      continue;
    }
    out.add(piece);
  }
  return out.isEmpty ? <String>[sentence.trim()] : out;
}

bool _startsWithAt(String text, int index, String needle) {
  if (index + needle.length > text.length) return false;
  return text.startsWith(needle, index);
}

bool _isAsciiDigit(String ch) {
  if (ch.length != 1) return false;
  final int code = ch.codeUnitAt(0);
  return code >= 0x30 && code <= 0x39;
}

// ---------------------------------------------------------------- 判定

/// A 组（独立成句即可判）或 B 组（同句三元合取）命中。
bool _hitsAsk(String sentence) {
  for (final String word in _kAskStrong) {
    if (!sentence.contains(word)) continue;
    // 「已裁定 / 裁定已到」是完成态；但「待裁定段全部重写」这类仍是在说未决，
    // 所以只在词本身不是未决词面时才被完成态抑制。
    if (_kAskDone.any(sentence.contains) && !_kAskSurvives.contains(word)) {
      continue;
    }
    return true;
  }
  for (final String clause in _clauses(sentence)) {
    if (_kAskBExclude.any(clause.contains)) continue;
    if (!_kAskModal.any(clause.contains)) continue;
    if (!_kAskObject.any(clause.contains)) continue;
    if (!_kAskAction.any(clause.contains)) continue;
    return true;
  }
  return false;
}

/// C 组命中（**分句级**否定抑制）。
List<String> _hitsProblem(String sentence) {
  final List<String> out = <String>[];
  for (final MapEntry<String, List<String>> entry in _kProblemWords.entries) {
    if (!sentence.contains(entry.key)) continue;
    for (final String clause in _clauses(sentence)) {
      if (!clause.contains(entry.key)) continue;
      if (entry.value.any(clause.contains)) continue;
      out.add(entry.key);
      break;
    }
  }
  return out;
}

/// 弱信号：D 组词或「裁定 / 授权 / 豁免 / 未决」词根。命中即降置信、改中性句。
bool _hasWeakSignal(String body) {
  if (body.isEmpty) return false;
  for (final String word in _kWeakWords) {
    if (body.contains(word)) return true;
  }
  return false;
}

/// 高风险词面：命中即必须拍板（与三层漏斗第 ① 层同源）。
bool _isHighRisk(String item) => _kHighRisk.any(item.contains);

// ---------------------------------------------------------------- 文本工具

/// 缓冲区当前字符数（runes 口径，与预算同一把尺子）。
int _runesOf(StringBuffer buffer) => buffer.toString().runes.length;

/// 截到 [maxRunes] 个字符（runes），不做头尾保留——单条事项只要开头够说清。
String _clip(String text, int maxRunes) {
  final String trimmed = text.trim();
  if (trimmed.runes.length <= maxRunes) return trimmed;
  final List<int> runes = trimmed.runes.toList(growable: false);
  return String.fromCharCodes(runes.sublist(0, maxRunes)).trimRight();
}

/// 头 2/3 + 尾 1/3（runes 口径，中间记略去多少字）。
///
/// **标记本身也算长度**：省略标记是额外加的，不预留就会稳定超出上限十几字
/// （与 [truncateHeadTail] 的调用方要自己扣 `_richMarkerReserve` 是同一个坑）。
String _headTail(String text, int maxRunes) {
  if (maxRunes <= 0) return '';
  final List<int> runes = text.runes.toList(growable: false);
  if (runes.length <= maxRunes) return text;
  // 标记的最长形态：'…（略去 ' + N 位数字 + ' 字符）'。
  final int markerRoom = 9 + runes.length.toString().length;
  int budget = maxRunes - markerRoom;
  int reserve = markerRoom;
  if (budget < 8) {
    // 额度连标记都放不下：宁可不写标记，也要守住上限。
    budget = maxRunes;
    reserve = 0;
  }
  int head = (budget * 2) ~/ 3;
  int tail = budget - head;
  int omitted = runes.length - budget;
  String marker = reserve == 0 ? '' : '…（略去 $omitted 字符）';
  String out =
      '${String.fromCharCodes(runes.sublist(0, head))}'
      '$marker'
      '${String.fromCharCodes(runes.sublist(runes.length - tail))}';
  // 兜底：实际标记短于预留时不吃亏，长于预留时把尾巴削回去。
  while (out.runes.length > maxRunes && tail > 0) {
    tail--;
    out =
        '${String.fromCharCodes(runes.sublist(0, head))}'
        '$marker'
        '${String.fromCharCodes(runes.sublist(runes.length - tail))}';
  }
  return out;
}

/// 第一句（按句末标点切；切不出就整段）。
String _firstSentence(String text) {
  final List<String> list = _sentences(text);
  return list.isEmpty ? text.trim() : list.first;
}
