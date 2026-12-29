
/// L0 出厂锚点的只读视图（界面只读，永不写回）。
///
/// 解析复用 PersonaPromptParser，本文件只做一件事：把已经校验过的正文
/// 切成可展示的段落。切段是纯函数、确定性，不引入第二套解析逻辑。
library;

import 'persona_prompt.dart';

/// 正文里一段带标题的内容。
class L0AnchorSection {
  const L0AnchorSection({required this.title, required this.body});

  final String title;
  final String body;
}

/// L0 锚点的完整只读视图。
class L0AnchorView {
  const L0AnchorView({
    required this.personaKey,
    required this.fingerprint,
    required this.charCount,
    required this.sections,
    required this.rawContent,
  });

  final String personaKey;
  final String fingerprint;
  final int charCount;
  final List<L0AnchorSection> sections;
  final String rawContent;
}

/// 读取结果：成功带 view，失败带 failure，两者互斥。
class L0AnchorReadResult {
  const L0AnchorReadResult.success(L0AnchorView this.view) : failure = null;
  const L0AnchorReadResult.failure(PersonaParseFailure this.failure)
    : view = null;

  final L0AnchorView? view;
  final PersonaParseFailure? failure;

  bool get ok => view != null;
  String get code => failure?.name ?? 'ok';
}

/// 六档失败原因的人话翻译（不含异常原文与正文）。
String l0AnchorFailureWord(PersonaParseFailure failure) => switch (failure) {
  PersonaParseFailure.missing => '还没读到人格资产文件',
  PersonaParseFailure.malformed => '人格资产文件格式读不懂',
  PersonaParseFailure.noContent => '人格资产里没有正文',
  PersonaParseFailure.moduleMismatch => '这份人格资产不是给当前伙伴的',
  PersonaParseFailure.wrongPromptType => '人格资产的类型不对',
  PersonaParseFailure.keyMismatch => '人格资产里写的是另一个伙伴',
};

/// L0 锚点读取器。只读资产，不写回。
final class L0AnchorReader {
  const L0AnchorReader({required this.readAsset});

  final Future<String?> Function(String path) readAsset;

  Future<L0AnchorReadResult> read(String personaKey) async {
    final PersonaParseResult result = await PersonaPromptParser.parse(
      personaKey: personaKey,
      readAsset: readAsset,
    );
    final PersonaPrompt? prompt = result.prompt;
    if (prompt == null) {
      return L0AnchorReadResult.failure(result.failure!);
    }
    return L0AnchorReadResult.success(
      L0AnchorView(
        personaKey: prompt.personaKey,
        fingerprint: prompt.fingerprint,
        charCount: prompt.charCount,
        sections: _splitSections(prompt.content),
        rawContent: prompt.content,
      ),
    );
  }
}

/// 短标题整行（含结尾全角冒号）的字符上限。
///
/// 生产资产里最长的一行连同冒号正好二十个字符；再长就会把一句普通正文
/// 误判成标题，所以此处按字符数设硬上界。
const int _shortTitleMaxChars = 20;

final RegExp _markdownHeading = RegExp(r'^\s*#{2,3}\s');

/// 三层切段：Markdown 标题优先，其次短标题行，最后整段兜底。
List<L0AnchorSection> _splitSections(String content) {
  final List<String> lines = content.split('\n');
  final List<L0AnchorSection> fromMarkdown = _splitBy(
    lines,
    isHeading: _isMarkdownHeading,
    titleOf: _markdownTitleOf,
  );
  if (fromMarkdown.isNotEmpty) return fromMarkdown;

  final List<L0AnchorSection> fromShortTitles = _splitBy(
    lines,
    isHeading: _isShortTitle,
    titleOf: _shortTitleOf,
  );
  if (fromShortTitles.isNotEmpty) return fromShortTitles;

  return <L0AnchorSection>[
    L0AnchorSection(title: '人格底色', body: content),
  ];
}

/// 按标题行切段：标题自身不进正文；第一个标题前的非空行归入「开头」段。
List<L0AnchorSection> _splitBy(
  List<String> lines, {
  required bool Function(String line) isHeading,
  required String Function(String line) titleOf,
}) {
  final List<L0AnchorSection> out = <L0AnchorSection>[];
  String? currentTitle;
  final List<String> bodyLines = <String>[];
  bool sawHeading = false;

  void flush() {
    final String body = _trimBlankEdges(bodyLines).join('\n');
    if (body.isNotEmpty) {
      out.add(L0AnchorSection(title: currentTitle ?? '开头', body: body));
    }
    bodyLines.clear();
  }

  for (final String line in lines) {
    if (isHeading(line)) {
      sawHeading = true;
      flush();
      currentTitle = titleOf(line);
    } else {
      bodyLines.add(line);
    }
  }
  flush();
  return sawHeading ? out : <L0AnchorSection>[];
}

bool _isMarkdownHeading(String line) => _markdownHeading.hasMatch(line);

String _markdownTitleOf(String line) =>
    line.trimLeft().replaceFirst(RegExp(r'^#{2,3}\s*'), '').trim();

bool _isShortTitle(String line) {
  final String text = line.trim();
  if (text.isEmpty || text.length > _shortTitleMaxChars) return false;
  if (!text.endsWith('：')) return false;
  if (text.startsWith('- ')) return false;
  return true;
}

String _shortTitleOf(String line) {
  final String text = line.trim();
  return text.substring(0, text.length - 1);
}

/// 去掉首尾空行，行内缩进原样保留。
List<String> _trimBlankEdges(List<String> lines) {
  int start = 0;
  int end = lines.length;
  while (start < end && lines[start].trim().isEmpty) {
    start++;
  }
  while (end > start && lines[end - 1].trim().isEmpty) {
    end--;
  }
  return lines.sublist(start, end);
}
