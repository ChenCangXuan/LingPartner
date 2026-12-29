/// Windows 盘符路径反斜杠保护与 Markdown 文件链接目标识别（§2.2 #5，双端共享）。
///
/// Markdown 规范会把链接目标中紧邻 ASCII 标点前的 `\` 当转义符吃掉（例如
/// `C:\Projects\_notes\file.md` 中的 `\_`），导致路径失真、文件无法打开。
/// 本模块在进入 `GptMarkdown` 之前仅对真实 Markdown 链接/图片目标里的 Windows
/// 盘符路径将易被吞掉的反斜杠编码为 `&#92;`，正文与代码块中的反斜杠一字不动；
/// 并提供通用的本地文件路径链接判定与规范化入口供 `onLinkTap` 直览预览复用。
library;

import 'package:gpt_markdown/plusparse/entities.dart' show decodeEntities;
import 'package:gpt_markdown/plusparse/plusparse.dart';
import 'package:gpt_markdown/plusparse/scanner.dart' show isAsciiPunctuation;

final RegExp _driveTarget = RegExp(r'\][(:][ \t]*<?[A-Za-z]:\\');
final RegExp _destinationStart = RegExp(
  r'(?:\[((?:\\[^\r\n]|[^\[\]\\\r\n]){1,999})\]:|\]\()[ \t]*(<)?[A-Za-z]:\\',
);

const List<String> _ambiguousSeparators = <String>[
  r'\\',
  r'\$',
  r'\`',
  r'\]',
  r'\)',
];

final RegExp _invalidFilename = RegExp(r'[<>:"|?*\x00-\x1f]');

/// 快速预检：文本是否可能包含 Windows 盘符 Markdown 链接目标。
bool mayContainWindowsMarkdownTarget(String text) =>
    text.contains(r':\') && _driveTarget.hasMatch(text);

/// 保护 Markdown 链接与图片目标中的 Windows 路径反斜杠，防被 Markdown 解析器吃掉。
///
/// 通过探针占位 + `Plusparse` 语法树反查确认目标确实落在真实链接/图片槽位中，
/// 确保普通正文、行内代码与围栏代码块中的反斜杠完全不受影响。
String normalizeWindowsMarkdownPaths(
  String text, {
  required String Function(String) prepare,
  MarkdownHtml? html,
}) {
  if (!mayContainWindowsMarkdownTarget(text)) return text;
  final String directory = 'dshwindowsmarkdownprobe${text.length}x';
  if (decodeEntities(text).contains(directory)) return text;
  final StringBuffer probe = StringBuffer();
  final List<
    ({int start, int end, String path, String marked, String? reference})
  >
  candidates =
      <
        ({int start, int end, String path, String marked, String? reference})
      >[];
  int copied = 0;
  final List<RegExpMatch> starts = _destinationStart.allMatches(text).toList();
  for (int index = 0; index < starts.length; index++) {
    final RegExpMatch match = starts[index];
    final int limit =
        index + 1 < starts.length ? starts[index + 1].start : text.length;
    final int start = match.end - 3;
    final bool angle = match[2] != null;
    int depth = 0;
    int end = match.end;
    while (end < limit) {
      final int c = text.codeUnitAt(end);
      if (c == 10 || c == 13) break;
      if (angle) {
        if (c == 60 || c == 62) break;
      } else {
        if (c <= 32 || (c == 41 && depth == 0)) break;
        if (c == 40) depth++;
        if (c == 41) depth--;
      }
      end++;
    }
    if (end == limit && limit < text.length) continue;
    if (depth != 0 ||
        (angle && !text.startsWith('>', end)) ||
        (match[1] == null && end == text.length)) {
      continue;
    }
    final String raw = text.substring(start, end);
    if (raw.endsWith(r'\') || _ambiguousSeparators.any(raw.contains)) continue;
    if (_invalidFilename.hasMatch(raw.substring(3))) continue;
    final String path = raw.replaceAllMapped(
      r'\',
      (Match slash) =>
          isAsciiPunctuation(raw.codeUnitAt(slash.end)) ? '&#92;' : r'\',
    );
    if (path == raw) continue;
    final String marked =
        '${path.substring(0, 2)}/$directory${candidates.length}${path.substring(2)}';
    candidates.add((
      start: start,
      end: end,
      path: path,
      marked: decodeEntities(marked),
      reference: match[1],
    ));
    probe.write(text.substring(copied, start));
    probe.write(marked);
    copied = end;
  }
  if (candidates.isEmpty) return text;
  probe.write(text.substring(copied));
  final String markdown = prepare(probe.toString());
  final MarkdownDefinitions definitions = MarkdownDefinitions.collect(
    markdown,
    html: html,
  );
  final MdDocument document = Plusparse.parse(
    markdown,
    definitions: definitions,
    html: html,
  );
  final Set<String> targets = _linkTargets(document);
  final StringBuffer result = StringBuffer();
  copied = 0;
  for (final candidate in candidates) {
    final String? reference = candidate.reference;
    if (!targets.contains(candidate.marked) &&
        (reference == null ||
            definitions.link(reference)?.url != candidate.marked)) {
      continue;
    }
    result.write(text.substring(copied, candidate.start));
    result.write(candidate.path);
    copied = candidate.end;
  }
  if (copied == 0) return text;
  result.write(text.substring(copied));
  return result.toString();
}

/// 识别 Markdown 链接目标的类型（网页 / 相对路径 / 绝对路径 / file:/// / Windows 盘符 / 裸文件名）。
enum MarkdownLinkKind {
  web,
  fileUri,
  windowsPath,
  absolutePath,
  relativePath,
  bareFilename,
  other,
}

final RegExp _webScheme = RegExp(r'^https?://', caseSensitive: false);
final RegExp _otherScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final RegExp _windowsDrive = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _bareFile = RegExp(
  r'^[^\\/\s<>:"|?*]+\.[A-Za-z0-9]{1,12}(?:#L\d+(?:-L?\d+)?)?$',
);

/// 分类 [rawHref]，便于上层（远控工作台预览、笔记资料库等）按类型分发。
MarkdownLinkKind classifyMarkdownLink(String rawHref) {
  final String href = rawHref.trim();
  if (href.isEmpty) return MarkdownLinkKind.other;
  if (_webScheme.hasMatch(href)) return MarkdownLinkKind.web;
  if (href.toLowerCase().startsWith('file://')) return MarkdownLinkKind.fileUri;
  if (_windowsDrive.hasMatch(href)) return MarkdownLinkKind.windowsPath;
  if (href.startsWith('/')) return MarkdownLinkKind.absolutePath;
  if (_otherScheme.hasMatch(href)) return MarkdownLinkKind.other;
  if (href.contains('/') || href.contains(r'\')) {
    return MarkdownLinkKind.relativePath;
  }
  if (_bareFile.hasMatch(href)) return MarkdownLinkKind.bareFilename;
  return MarkdownLinkKind.other;
}

/// 将 `file:///` 或带 `#L10` 锚点的文件路径链接解析为干净路径（保留 Windows 盘符格式）。
String stripMarkdownFileLink(String rawHref) {
  String href = rawHref.trim();
  final int hashIndex = href.indexOf('#');
  if (hashIndex >= 0) {
    href = href.substring(0, hashIndex);
  }
  if (href.toLowerCase().startsWith('file:///')) {
    href = Uri.decodeFull(href.substring('file:///'.length));
    // POSIX `file:///home/...` 去掉前导斜杠会丢失根 `/`；Windows `file:///D:/...` 保留盘符。
    if (!_windowsDrive.hasMatch(href) && !href.startsWith('/')) {
      href = '/$href';
    }
  } else if (href.toLowerCase().startsWith('file://')) {
    href = Uri.decodeFull(href.substring('file://'.length));
  }
  return href;
}

Set<String> _linkTargets(MdDocument document) {
  final Set<String> targets = <String>{};
  final List<MdNode> pending = <MdNode>[...document.children];
  while (pending.isNotEmpty) {
    switch (pending.removeLast()) {
      case MdImage(:final String url):
        targets.add(url);
      case MdLink(:final String url, :final bool autolink, :final List<MdNode> children):
        if (!autolink) targets.add(url);
        pending.addAll(children);
      case MdParagraph(:final List<MdNode> children) ||
          MdHeading(:final List<MdNode> children) ||
          MdBlockQuote(:final List<MdNode> children) ||
          MdBold(:final List<MdNode> children) ||
          MdItalic(:final List<MdNode> children) ||
          MdStrike(:final List<MdNode> children) ||
          MdUnderline(:final List<MdNode> children) ||
          MdSuperscript(:final List<MdNode> children) ||
          MdSubscript(:final List<MdNode> children) ||
          MdHighlight(:final List<MdNode> children) ||
          MdCheckbox(:final List<MdNode> children) ||
          MdRadio(:final List<MdNode> children) ||
          MdCustomBlock(data: HtmlElementData(:final List<MdNode> children)):
        pending.addAll(children);
      case MdUnorderedList(:final List<MdListItem> items) ||
          MdOrderedList(:final List<MdListItem> items):
        for (final MdListItem item in items) {
          pending.addAll(item.children);
        }
      case MdTable(:final MdTableRow header, :final List<MdTableRow> rows):
        for (final MdTableRow row in <MdTableRow>[header, ...rows]) {
          for (final MdTableCell cell in row.cells) {
            pending.addAll(cell.content);
          }
        }
      case MdFootnoteDefinitions(:final footnotes):
        for (final note in footnotes) {
          pending.addAll(note.children);
        }
      default:
        break;
    }
  }
  return targets;
}
