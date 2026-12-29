// 本仓自有：把一段 Markdown 压成单行纯文本摘要（列表卡片、搜索结果等用）。
//
// 只做「剥壳」，不做完整解析：目标是让 `maxLines: 2` 的列表行里看到的是
// 人话，而不是 `**加粗**` 与 `[链接](https://…)`。因此这里故意不依赖
// `gpt_markdown` 的 AST——摘要只需要字符串，走一遍正则比建 Widget 便宜
// 三个数量级，也能在 `build` 之外（数据层、列表构造时）调用。
library;

/// 表格分隔行（`| --- | :-: |`）。
final RegExp _tableDelimiter = RegExp(r'^[ \t]*\|?[ \t:|-]*-[ \t:|-]*\|?[ \t]*$');

/// HTML 标签（含自闭合）。
final RegExp _htmlTag = RegExp(r'<[^>]{1,200}>');

/// 图片：`![alt](url)` → `alt`。
final RegExp _image = RegExp(r'!\[([^\]]*)\]\([^)]*\)');

/// 链接：`[label](url)` → `label`。
final RegExp _link = RegExp(r'\[([^\]]*)\]\([^)]*\)');

/// 表情与双链标记：`[[emo:happy]]` / `[[双链笔记]]` 整段去掉。
final RegExp _bracketMark = RegExp(r'\[\[[^\]]{0,64}\]\]');

/// 行首块级标记：标题井号、引用、列表符号、有序编号。
final RegExp _linePrefix = RegExp(r'^[ \t]*(?:>+[ \t]*)*(?:#{1,6}[ \t]+|[-*+][ \t]+|\d{1,9}[.)][ \t]+)');

/// 围栏行的三个及以上反引号或波浪号。
final RegExp _fence = RegExp(r'(?:`{3,}|~{3,})[^\n]*');

/// 连续空白（含全角空格与制表）。
final RegExp _spaces = RegExp(r'[ \t\u3000]+');

/// 把 Markdown 压成一行纯文本。
///
/// 只剥「壳」：强调符号、行首块标记、围栏、图片与链接的 URL、表格分隔行、
/// HTML 标签、`[[…]]` 标记；**不改写文字本身**，也不做换行排版。
/// 返回值不含 `\n`、`\r`，连续空白已压成单个半角空格。
String stripMarkdownForPreview(String source) {
  if (source.isEmpty) return '';
  final List<String> kept = <String>[];
  for (final String raw in source.split('\n')) {
    final String line = raw.replaceAll('\r', '');
    if (_fence.hasMatch(line) && line.trimLeft().startsWith(RegExp(r'[`~]'))) {
      // 围栏行整行丢（内容行照常留）。
      continue;
    }
    if (_tableDelimiter.hasMatch(line) && line.contains('-')) continue;
    kept.add(line.replaceFirst(_linePrefix, ''));
  }
  String text = kept.join(' ');
  text = text.replaceAll(_fence, ' ');
  text = text.replaceAllMapped(_image, (Match m) => m.group(1) ?? '');
  text = text.replaceAllMapped(_link, (Match m) => m.group(1) ?? '');
  text = text.replaceAll(_bracketMark, '');
  text = text.replaceAll(_htmlTag, '');
  // 行内强调符号：先长后短，避免 `***` 被拆成两轮。
  text = text
      .replaceAll('**', '')
      .replaceAll('__', '')
      .replaceAll('~~', '')
      .replaceAll('*', '')
      .replaceAll('_', '')
      .replaceAll('`', '');
  text = text.replaceAll(_spaces, ' ');
  return text.trim();
}
