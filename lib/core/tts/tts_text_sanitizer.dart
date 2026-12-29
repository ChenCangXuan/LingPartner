/// 朗读内容清洗（契约 `08` §8.20.2，计划 §三）。
///
/// 送进任何引擎合成之前都必须过这一层：思考过程、工具命令与输出、补丁、
/// 裸链接、Markdown 标记一律不能念出来。用户听到的应该是人话，不是日志。
///
/// ## 为什么清洗只做一次、且只有一份实现
///
/// 伙伴整轮正文、远控结论、长按点播三条路都调这里。分开写三份的结果是
/// 「同一条回复在伙伴页念得干净、在远控页念出 `+++ b/lib/x.dart`」——
/// 而用户只会记得「朗读有时候很吵」。
///
/// ## 折叠而不是逐字删
///
/// 代码块、表格、补丁删空之后会在句子里留下断口（「修复如下： 已验证。」），
/// 听起来像卡了一下。所以整块替换成一句人话占位，位置不变、句子仍然连得上。
///
/// ## 截断只在调用方显式要求时发生
///
/// 设计真源 §4.3 与契约 §8.20.2 的口径是「完整朗读，绝不截断」：
/// 「只播结论加卡点」是**内容筛选**，不是字数截断。所以 [maxChars] 默认
/// `null`，整段念完；只有调用方（例如某一屏的短摘要场景）
/// 显式传值才按句截断，且末尾仍不追加任何提示语。
library;

/// 卡点类型：这四类内容必须念出来（其余噪音一律静音）。
enum TtsBlockerKind {
  /// 需要用户批准的操作。
  approval,

  /// 需要用户回答的问题。
  question,

  /// 执行出错。
  error,

  /// 被中止或打断。
  aborted,
}

/// 内容清洗器。无状态，可安全复用与并发调用。
class TtsTextSanitizer {
  const TtsTextSanitizer({this.maxChars});

  /// 历史上被误当成默认值的字数上限。
  ///
  /// 保留常量只为兼容既有引用，**不再作为默认行为**：默认不截断。
  static const int defaultMaxChars = 600;

  /// 字数上限。`null`（默认）= 不截断，整段念完。
  final int? maxChars;

  /// 代码块占位句。
  static const String codePlaceholder = '这里有一段代码，请在屏幕上查看。';

  /// 表格占位句。
  static const String tablePlaceholder = '附带了一张表格，请在屏幕上查看。';

  /// 补丁占位句。
  static const String diffPlaceholder = '这里有一处改动，请在屏幕上查看。';

  /// 图片占位句。
  static const String imagePlaceholder = '附了一张图。';

  /// 出错句（清洗与卡点提醒共用同一句，避免两处说法不一致）。
  static const String errorSentence = '任务执行出错，请看屏幕';

  // ---- 正则一律 static const，避免每次调用重复编译 ----

  /// 成对出现的内部块（思考过程、工具调用、工具输出、结构化片段）。
  static final RegExp _pairedBlock = RegExp(
    r'<(think|thinking|reasoning|analysis|tool|tool_call|tool_result|tool_use|json|output|result)\b[^>]*>[\s\S]*?<\/\1\s*>',
    caseSensitive: false,
  );

  /// 围栏代码块（含未闭合的尾块）。
  static final RegExp _fence = RegExp(
    r'(^|\n)[ \t]*(?:`{3,}|~{3,})[^\n]*\n[\s\S]*?(?:(?:`{3,}|~{3,})[ \t]*(?=\n|$)|$)',
  );

  /// 行内代码反引号。
  static final RegExp _inlineCode = RegExp(r'`([^`\n]+)`');

  /// 数学块。
  static final RegExp _mathBlock = RegExp(r'\$\$[\s\S]*?\$\$');

  /// 图片标记 `![alt](url)`。
  static final RegExp _image = RegExp(r'!\[([^\]\n]*)\]\([^)\n]*\)');

  /// 链接标记 `[title](url)`。
  static final RegExp _link = RegExp(r'\[([^\]\n]+)\]\([^)\n]*\)');

  /// 裸 URL。
  static final RegExp _bareUrl = RegExp(
    r'''https?://[^\s<>()\[\]{}"'，。；、]+''',
  );

  /// 内部状态标签 `[[status:*]]` 等双中括号片段。
  static final RegExp _doubleBracket = RegExp(r'\[\[[^\]\n]*\]\]');

  /// 任意 XML/HTML 标签。
  static final RegExp _anyTag = RegExp(r'</?[a-zA-Z][\w:-]*(?:\s[^<>\n]*)?/?>');

  /// Windows 绝对路径。
  static final RegExp _winPath = RegExp(
    r'''[A-Za-z]:[\\/][^\s，。；：、,;:"'）)]+(?:[\\/][^\s，。；：、,;:"'）)]*)*''',
  );

  /// 以斜杠开头的多段路径（至少两段且有扩展名或三段的）。
  static final RegExp _posixPath = RegExp(
    r'(?<![\w:/.])/(?:[\w.-]+/){2,}[\w.-]+',
  );

  /// 加粗 / 斜体标记。
  static final RegExp _emphasis = RegExp(r'\*{1,3}([^*\n]+)\*{1,3}');
  static final RegExp _underscore = RegExp(r'(?<![\w])_{1,2}([^_\n]+)_{1,2}(?![\w])');

  /// 标题井号。
  static final RegExp _heading = RegExp(r'^[ \t]*#{1,6}[ \t]*', multiLine: true);

  /// 引用符号。
  static final RegExp _blockquote = RegExp(r'^[ \t]*>[ \t]?', multiLine: true);

  /// 分隔线。
  static final RegExp _hr = RegExp(
    r'^[ \t]*(?:-{3,}|\*{3,}|_{3,})[ \t]*$',
    multiLine: true,
  );

  /// 无序列表符号（`- ` / `* ` / `+ `）。
  static final RegExp _bullet = RegExp(r'^[ \t]*[-*+][ \t]+', multiLine: true);

  /// 有序列表符号。
  static final RegExp _numbered = RegExp(r'^[ \t]*\d+[.)][ \t]+', multiLine: true);

  /// 表格行。
  static final RegExp _tableRow = RegExp(r'^[ \t]*\|');

  /// 表格 / 补丁折叠后留下的残片（只剩分隔符，没有可念的字）。
  static final RegExp _tableResidue = RegExp(r'^[ \t]*[|:+\-\s]{2,}$');

  /// 补丁块起始行。
  static final RegExp _diffHead = RegExp(
    r'^[ \t]*(?:@@[ \t-]|diff --git |index [0-9a-f]{5,}\.\.[0-9a-f]+)',
  );

  /// 补丁行（块内连续消耗用）。
  static final RegExp _diffLine = RegExp(r'^(?:\+\+\+|---|\+|-(?!-))');

  /// 孤立的补丁头行：`+++ b/x` / `--- a/x`。
  static final RegExp _diffHeaderOnly = RegExp(r'^(?:\+\+\+ |--- )');

  /// 工具调用 / 工具输出的典型起头。
  ///
  /// 只认「词后紧跟冒号」与英文大写起头的强形态：中文句子里的「执行」
  /// 「返回」太常见，宽匹配会把「执行完成了三件事」整句吞掉。
  static final RegExp _toolLine = RegExp(
    r'^[ \t]*(?:调用|工具调用|命令|执行命令|工具|返回)[ \t]*[:：\s]',
    caseSensitive: false,
  );

  /// 行内出现「返回 {...}」这类工具输出尾巴：整行静音。
  static final RegExp _toolReturn = RegExp(r'返回\s*[\[{]');

  /// 英文工具名起头（`Tool: xxx` / `Command: xxx`）。
  static final RegExp _toolLineEn = RegExp(
    r'^[ \t]*(?:Tool|Call|Command|tool_call|function_call)[ \t]*[:：]',
    caseSensitive: false,
  );

  /// 纯 JSON 行（整行就是一个对象或数组）。
  static final RegExp _jsonLine = RegExp(r'^[ \t]*[\[{].*[\]}]\s*$', dotAll: true);

  /// 出错行（只在句首短前缀命中时才折叠，避免误伤正常叙述）。
  static final RegExp _errorLine = RegExp(
    r'^[^\n。！？]{0,24}(?:出错|失败|异常|错误|超时)[ \t]*[:：]',
  );

  /// 连续空白。
  static final RegExp _spaces = RegExp(r'[ \t\u00A0\u3000]+');

  /// 中文标点前的多余空格。
  static final RegExp _spaceBeforeCjkPunct = RegExp(r' +(?=[，。；：、！？）》」』])');

  /// 句末标点（截断用）。
  static const String _sentenceEnds = '。！？；!?;';

  /// 统一入口：清洗任意文本（伙伴正文、远控结论、长按点播都走这里）。
  String clean(String raw) => _sanitize(raw, stripQuotes: false);

  /// 助手正文入口。
  ///
  /// 与 [clean] 同一套规则，只多删一样东西：`> ` 引用块——
  /// 那是被引用的用户原话，助手正文里出现它说明模型在复述，不该念第二遍。
  String cleanAssistant(String raw) => _sanitize(raw, stripQuotes: true);

  /// 卡点短句：审批、提问、出错、中止各一句，供轮末即时提醒播报。
  String blockerPrompt(TtsBlockerKind kind) => switch (kind) {
    TtsBlockerKind.approval => '有一项操作需要你确认',
    TtsBlockerKind.question => '有一个问题需要你回答',
    TtsBlockerKind.error => errorSentence,
    TtsBlockerKind.aborted => '任务已中止',
  };

  // ---------------------------------------------------------------------------

  String _sanitize(String raw, {required bool stripQuotes}) {
    if (raw.isEmpty) return '';

    String text = raw
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        // U+FFFC 是伙伴侧的表情占位符，念出来只是「一个方块」。
        .replaceAll('\uFFFC', '')
        .replaceAll('\u200B', '');

    // 1. 成对内部块：思考过程、工具调用与输出、结构化片段整段消失。
    text = text.replaceAll(_pairedBlock, '\n');

    // 2. 数学块与图片：标记与源码都不念。
    text = text.replaceAll(_mathBlock, '\n');
    text = text.replaceAll(_image, imagePlaceholder);

    // 3. 围栏代码块折叠成一句占位。
    text = text.replaceAll(_fence, '\n$codePlaceholder\n');

    // 4. 内部标签、HTML/XML 标签、双中括号状态标记。
    text = text.replaceAll(_doubleBracket, '');
    text = text.replaceAll(_anyTag, '');

    // 5. 链接：留标题不留地址；裸地址直接删。
    text = text.replaceAllMapped(_link, (Match m) => m.group(1) ?? '');
    text = text.replaceAll(_bareUrl, '');

    // 6. 行内代码只留文字（短标识符念出来有意义）。
    text = text.replaceAllMapped(_inlineCode, (Match m) => m.group(1) ?? '');

    // 7. 逐行处理：表格、补丁、工具行、Markdown 标记。
    final List<String> lines = text.split('\n');
    final List<String> kept = <String>[];
    for (int i = 0; i < lines.length; i++) {
      final String line = lines[i];

      // 表格：连续以 `|` 开头的行合成一块，整块只念一句占位。
      if (_tableRow.hasMatch(line)) {
        int j = i;
        while (j + 1 < lines.length && _tableRow.hasMatch(lines[j + 1])) {
          j += 1;
        }
        kept.add(tablePlaceholder);
        i = j;
        continue;
      }

      // 补丁：从 @@ / diff --git 起吃到不再是补丁行为止。
      if (_diffHead.hasMatch(line)) {
        int j = i + 1;
        while (j < lines.length && _diffLine.hasMatch(lines[j])) {
          j += 1;
        }
        kept.add(diffPlaceholder);
        i = j - 1;
        continue;
      }

      // 孤立的补丁头行（没有 @@ 起始的残块）。只认强形态，
      // 免得把正文里以减号起头的普通句子当补丁吞掉。
      if (_diffHeaderOnly.hasMatch(line)) {
        if (!kept.contains(diffPlaceholder)) kept.add(diffPlaceholder);
        continue;
      }

      String out = line;

      // 工具命令与输出：整行静音（JSON、stdout、命令行）。
      if (_jsonLine.hasMatch(out) ||
          _toolLine.hasMatch(out) ||
          _toolLineEn.hasMatch(out) ||
          _toolReturn.hasMatch(out)) {
        continue;
      }

      if (stripQuotes) out = out.replaceAll(_blockquote, '');

      // 表格或补丁后面紧跟的残片（只有竖线、只有加减号）整行丢掉。
      if (_tableResidue.hasMatch(out)) continue;

      out = out
          .replaceAll(_hr, '')
          .replaceAll(_heading, '')
          .replaceAll(_bullet, '')
          .replaceAll(_numbered, '');

      // 出错行折叠成一句固定人话（不念堆栈、不念路径）。
      if (_errorLine.hasMatch(out)) {
        out = errorSentence;
      }

      // 绝对路径缩写为文件名。
      out = out.replaceAllMapped(_winPath, (Match m) {
        final String value = m.group(0) ?? '';
        final int cut = value.lastIndexOf(RegExp(r'[\\/]'));
        return cut >= 0 && cut + 1 < value.length
            ? value.substring(cut + 1)
            : '';
      });
      out = out.replaceAllMapped(_posixPath, (Match m) {
        final String value = m.group(0) ?? '';
        final int cut = value.lastIndexOf('/');
        return cut >= 0 && cut + 1 < value.length
            ? value.substring(cut + 1)
            : '';
      });

      // Markdown 强调标记：只去符号留文字。
      out = out
          .replaceAllMapped(_emphasis, (Match m) => m.group(1) ?? '')
          .replaceAllMapped(_underscore, (Match m) => m.group(1) ?? '');

      out = out.replaceAll(_spaces, ' ').trim();
      if (out.isEmpty) continue;

      // 相邻重复的占位句只留一句（连续三块代码听起来不该念三遍）。
      if (kept.isNotEmpty && kept.last == out && out.endsWith('。')) {
        if (out == codePlaceholder ||
            out == tablePlaceholder ||
            out == diffPlaceholder ||
            out == imagePlaceholder) {
          continue;
        }
      }
      kept.add(out);
    }

    String joined = _joinLines(kept);
    joined = joined
        .replaceAll(_spaces, ' ')
        .replaceAll(_spaceBeforeCjkPunct, '')
        .trim();
    return _truncate(joined);
  }

  /// 合并行：句末已带标点的行直接相接，英文词之间补一个空格。
  ///
  /// 为什么不一律用空格或一律用换行：中文句子被空格断开会在朗读里出现
  /// 不自然的停顿；而英文单词紧贴又会连成一个词。两种语料要分开处理。
  String _joinLines(List<String> lines) {
    if (lines.isEmpty) return '';
    final StringBuffer buffer = StringBuffer(lines.first);
    for (int i = 1; i < lines.length; i++) {
      final String prev = lines[i - 1];
      final String next = lines[i];
      final int prevLast = prev.isEmpty ? -1 : prev.codeUnitAt(prev.length - 1);
      final int nextFirst = next.isEmpty ? -1 : next.codeUnitAt(0);
      final bool prevEndsSentence =
          prevLast >= 0 && _sentenceEnds.contains(String.fromCharCode(prevLast));
      // 英文单词紧贴会连成一个词，中文紧贴才是自然的；两种语料分开处理。
      if (_isAsciiWordUnit(prevLast) && _isAsciiWordUnit(nextFirst)) {
        buffer.write(' ');
      } else if (!prevEndsSentence && _isAsciiWordUnit(nextFirst)) {
        buffer.write(' ');
      }
      buffer.write(next);
    }
    return buffer.toString();
  }

  static bool _isAsciiWordUnit(int code) =>
      (code >= 0x30 && code <= 0x39) ||
      (code >= 0x41 && code <= 0x5A) ||
      (code >= 0x61 && code <= 0x7A);

  /// 按句截断到 [maxChars]，不追加任何提示语。
  ///
  /// [maxChars] 为 `null` 时原样返回——完整朗读是默认口径。
  String _truncate(String text) {
    final int? limit = maxChars;
    if (limit == null || limit <= 0 || text.length <= limit) return text;
    final String head = text.substring(0, limit);
    int cut = -1;
    for (int i = head.length - 1; i >= 0; i--) {
      if (_sentenceEnds.contains(head[i])) {
        cut = i;
        break;
      }
    }
    // 找不到句末标点，或标点太靠前（截出来只剩半句）时按字数硬切。
    if (cut < limit ~/ 3) return head;
    return head.substring(0, cut + 1);
  }
}
