/// 双端共用的多段内联蓝色引用芯片编辑器控制器（支柱六第 2 条）。
///
/// 借鉴 `dsh-go` 的 `MentionTextController` + `composer_quote.dart` 架构：
/// - 每次点击「引用」在当前光标处向 `.text` 插入由 Unicode 私有区成对分隔符
///   （[kInlineQuoteStart] / [kInlineQuoteEnd]）包裹的完整原文；
/// - 视觉上首字符通过 `WidgetSpan` 渲染为不可点入内部的蓝色圆角芯片
///   `❝ 选中文字单行预览... ×`，其余字符零宽隐藏，光标与选区经 `_snap` 吸附
///   到芯片外侧，退格或点 `×` 整枚原子删除；
/// - 草稿持久化、跨页展开、切换会话与复制粘贴均直接携带自包含原文，零外部内存字典；
/// - 内置 [looksLikeBytes] 拦截 Android 将复制图片以含 `\u0000` 字节流误粘进输入框；
/// - 仅在发送时调用 [serializeForSend] 将全部内联引用按序转为标准 Markdown 引用块
///   （多行逐行加 `> `，原文含代码围栏时自动以更长围栏包裹）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';

/// 内联引用载荷起始分隔符（Unicode 私有区，避让流式光标哨兵 `\uE000`）。
const String kInlineQuoteStart = '\uE001';

/// 内联引用载荷结束分隔符（Unicode 私有区）。
const String kInlineQuoteEnd = '\uE002';

/// 单段引用最大字符数（按 Unicode rune 计数），超长末尾补 `…`。
const int kMaxInlineQuoteLength = 1200;

/// 检测粘贴内容是否疑似二进制字节流（图片等二进制头含 NUL `\u0000`）。
bool looksLikeBytes(String text) => text.contains('\u0000');

/// 截掉二进制字节误粘前缀（保留 NUL / U+FFFD 之前原本合法的可读头）。
String typedBeforeBytes(String text) {
  final int nul = text.indexOf('\u0000');
  String head = nul < 0 ? text : text.substring(0, nul);
  final int undecodable = head.indexOf('\ufffd');
  if (undecodable >= 0) head = head.substring(0, undecodable);
  return head.replaceFirst(RegExp(r'[\x00-\x1f]+$'), '').trimRight();
}

/// 规整引用原文：统一换行、去掉行尾空白、压缩连续空行、剔除私用区定界符并截断至上限。
String normalizeInlineQuote(String raw) {
  String text = raw
      .replaceAll(kInlineQuoteStart, '')
      .replaceAll(kInlineQuoteEnd, '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(RegExp(r'[ \t]+\n'), '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  if (text.runes.length > kMaxInlineQuoteLength) {
    text =
        '${String.fromCharCodes(text.runes.take(kMaxInlineQuoteLength)).trimRight()}…';
  }
  return text;
}

/// 芯片单行预览文案：剥离常见 Markdown 标记并折叠空白。
String inlineQuotePreviewLine(String quote) => quote
    .replaceAll(
      RegExp(r'^\s{0,3}(#{1,6}|>+|[-*+]|\d+[.)])\s+', multiLine: true),
      '',
    )
    .replaceAll(RegExp(r'\*\*|__|`+|~~'), '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// 把一段引用原文格式化为标准 Markdown 引用块。
///
/// 多行逐行加 `> `（空行写裸 `>` 保证块不断裂）；原文含代码围栏（反引号或波浪号）
/// 时，在外层用比内部最长反引号串多 1 个反引号的围栏包裹后再加 `> `，避免破坏外层渲染。
String formatMarkdownBlockquote(String quote) {
  final String normalized = normalizeInlineQuote(quote);
  if (normalized.isEmpty) return '';
  final bool hasFence = RegExp(
    r'^\s*(?:`{3,}|~{3,})',
    multiLine: true,
  ).hasMatch(normalized);
  String payload = normalized;
  if (hasFence) {
    int longestBackticks = 2;
    for (final RegExpMatch match in RegExp(r'`+').allMatches(normalized)) {
      final int len = match.end - match.start;
      if (len > longestBackticks) longestBackticks = len;
    }
    final String outerFence = '`' * (longestBackticks + 1);
    payload = '$outerFence\n$normalized\n$outerFence';
  }
  return <String>[
    for (final String line in payload.split('\n'))
      line.isEmpty ? '>' : '> $line',
  ].join('\n');
}

/// 一枚内联引用芯片在草稿文本中的区间与完整原文。
@immutable
class InlineQuoteSpan {
  const InlineQuoteSpan({
    required this.start,
    required this.end,
    required this.quote,
  });

  /// 包含起始定界符 [kInlineQuoteStart] 的起始偏移。
  final int start;

  /// 包含结束定界符 [kInlineQuoteEnd] 之后的结束偏移（左闭右开）。
  final int end;

  /// 引用原文（不含首尾定界符）。
  final String quote;

  int get length => end - start;

  String get preview => inlineQuotePreviewLine(quote);

  InlineQuoteSpan shifted(int delta) =>
      InlineQuoteSpan(start: start + delta, end: end + delta, quote: quote);
}

/// 从自包含草稿文本中解析全部有序内联引用区间。
List<InlineQuoteSpan> parseInlineQuoteSpans(String text) {
  if (!text.contains(kInlineQuoteStart)) return const <InlineQuoteSpan>[];
  final List<InlineQuoteSpan> out = <InlineQuoteSpan>[];
  int cursor = 0;
  while (cursor < text.length) {
    final int open = text.indexOf(kInlineQuoteStart, cursor);
    if (open < 0) break;
    final int close = text.indexOf(kInlineQuoteEnd, open + 1);
    if (close < 0) break;
    final String body = text.substring(open + 1, close);
    if (body.isNotEmpty) {
      out.add(InlineQuoteSpan(start: open, end: close + 1, quote: body));
    }
    cursor = close + 1;
  }
  return out;
}

/// 将含私有区引用芯片的草稿文本序列化为标准 Markdown 发送文本。
///
/// 支持同一轮任意位置多段引用与分段追问，保持原顺序不变。
String serializeInlineQuotesForSend(String draftText) {
  final List<InlineQuoteSpan> spans = parseInlineQuoteSpans(draftText);
  if (spans.isEmpty) return draftText.trim();

  final List<String> blocks = <String>[];
  int cursor = 0;

  void appendPlain(String segment) {
    final String trimmed = segment.trim();
    if (trimmed.isNotEmpty) blocks.add(trimmed);
  }

  for (final InlineQuoteSpan span in spans) {
    appendPlain(draftText.substring(cursor, span.start));
    final String quoted = formatMarkdownBlockquote(span.quote);
    if (quoted.isNotEmpty) blocks.add(quoted);
    cursor = span.end;
  }
  appendPlain(draftText.substring(cursor));
  return blocks.join('\n\n').trim();
}

/// 去除私有区完整载荷、把芯片缩为短占位词后的展示文本（供多行高度估算）。
String previewComposerDisplayText(String draftText) {
  final List<InlineQuoteSpan> spans = parseInlineQuoteSpans(draftText);
  if (spans.isEmpty) return draftText;
  final StringBuffer out = StringBuffer();
  int cursor = 0;
  for (final InlineQuoteSpan span in spans) {
    out.write(draftText.substring(cursor, span.start));
    out.write('❝ ${span.preview}');
    cursor = span.end;
  }
  out.write(draftText.substring(cursor));
  return out.toString();
}

/// 双端共用的多段内联蓝色引用芯片编辑器控制器。
class QuoteAwareTextEditingController extends TextEditingController {
  QuoteAwareTextEditingController({super.text}) {
    _quotes = parseInlineQuoteSpans(text);
  }

  static const double _kHiddenTextMetric = 0.001;
  static final RegExp _hiddenQuoteHardBreak = RegExp(r'[\r\n]');

  static const TextStyle _hiddenQuotePayloadStyle = TextStyle(
    fontSize: _kHiddenTextMetric,
    height: _kHiddenTextMetric,
    letterSpacing: AppSpacing.none,
    color: Colors.transparent,
  );

  List<InlineQuoteSpan> _quotes = const <InlineQuoteSpan>[];

  /// 当前草稿中包含的全部内联引用芯片（按位置升序）。
  List<InlineQuoteSpan> get quotes => List<InlineQuoteSpan>.unmodifiable(_quotes);

  /// 当前草稿是否包含至少一枚内联引用芯片。
  bool get hasQuotes => _quotes.isNotEmpty;

  /// 当前草稿是否具备可发送的有效内容（纯引用或文字均可发送）。
  bool get hasMeaningfulContent => serializeForSend().isNotEmpty;

  /// 供多行估算使用的轻量预览文本。
  String get displayPreviewText => previewComposerDisplayText(text);

  /// 序列化为发送给模型或电脑宿主的标准 Markdown 文本。
  String serializeForSend() => serializeInlineQuotesForSend(text);

  /// 在当前光标处（或指定偏移 [at]）插入一枚自包含内联引用芯片。
  ///
  /// 返回是否成功插入（空文本或纯空白返回 false）。
  bool insertQuote(String rawQuote, {int? at}) {
    final String normalized = normalizeInlineQuote(rawQuote);
    if (normalized.isEmpty) return false;
    final String current = value.text;
    int offset = at ??
        (value.selection.isValid ? value.selection.extentOffset : current.length);
    offset = offset.clamp(0, current.length);
    // 若落点在已有芯片内部，吸附到该芯片外侧，绝不破坏已有芯片。
    for (final InlineQuoteSpan q in _quotes) {
      if (q.start < offset && offset < q.end) {
        offset = q.end;
        break;
      }
    }
    final int replaceStart =
        value.selection.isValid && at == null && !value.selection.isCollapsed
            ? _snapOffset(value.selection.start, forward: false)
            : offset;
    final int replaceEnd =
        value.selection.isValid && at == null && !value.selection.isCollapsed
            ? _snapOffset(value.selection.end, forward: true)
            : offset;
    final String token = '$kInlineQuoteStart$normalized$kInlineQuoteEnd';
    final bool needLeadingSpace =
        replaceStart > 0 && !_isWhitespace(current.codeUnitAt(replaceStart - 1));
    final bool hasTrailingSpace =
        replaceEnd < current.length &&
        _isWhitespace(current.codeUnitAt(replaceEnd));
    final String insertion =
        '${needLeadingSpace ? ' ' : ''}$token${hasTrailingSpace ? '' : ' '}';
    final String nextText = current.replaceRange(
      replaceStart,
      replaceEnd,
      insertion,
    );
    final int nextCaret =
        replaceStart + insertion.length + (hasTrailingSpace ? 1 : 0);
    _quotes = parseInlineQuoteSpans(nextText);
    super.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(
        offset: nextCaret.clamp(0, nextText.length),
      ),
    );
    return true;
  }

  /// 按下标原子删除引用芯片。
  void removeQuoteAt(int index) {
    if (index < 0 || index >= _quotes.length) return;
    removeQuote(_quotes[index]);
  }

  /// 原子删除指定引用芯片（点击芯片右侧 `×` 时调用）。
  void removeQuote(InlineQuoteSpan target) {
    final String current = value.text;
    if (target.start < 0 || target.end > current.length) {
      _quotes = parseInlineQuoteSpans(current);
      return;
    }
    int removeEnd = target.end;
    if (removeEnd < current.length && current.codeUnitAt(removeEnd) == 0x20) {
      removeEnd += 1;
    }
    final String nextText = current.replaceRange(target.start, removeEnd, '');
    _quotes = parseInlineQuoteSpans(nextText);
    super.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(
        offset: target.start.clamp(0, nextText.length),
      ),
    );
  }

  @override
  set value(TextEditingValue next) {
    final TextEditingValue prev = super.value;

    // 拦截 Android 图片/二进制剪贴板被当文本误粘（含 NUL 字节）。
    if (looksLikeBytes(next.text) && !looksLikeBytes(prev.text)) {
      final (int start, int end, String inserted) = _diff(prev, next);
      if (looksLikeBytes(inserted)) {
        final String cleanHead = typedBeforeBytes(inserted);
        if (cleanHead.isEmpty) {
          super.value = prev;
          return;
        }
        final String sanitized = prev.text.replaceRange(start, end, cleanHead);
        _quotes = parseInlineQuoteSpans(sanitized);
        super.value = TextEditingValue(
          text: sanitized,
          selection: _snap(
            prev.selection,
            TextSelection.collapsed(offset: start + cleanHead.length),
          ),
        );
        return;
      }
      super.value = prev;
      return;
    }

    if (next.text == prev.text) {
      super.value = next.copyWith(
        selection: _snap(prev.selection, next.selection),
      );
      return;
    }

    // 代码直接赋值（如草稿恢复、快聊展开、切会话）：原样接收并解析全部芯片。
    if (!next.selection.isValid) {
      _quotes = parseInlineQuoteSpans(next.text);
      super.value = next;
      return;
    }

    int start;
    int end;
    String inserted;
    (start, end, inserted) = _diff(prev, next);
    bool widened = false;
    for (final InlineQuoteSpan q in _quotes) {
      if (start == end) {
        // 在芯片内部键入字符 → 自动落到芯片后侧。
        if (q.start < start && start < q.end) {
          start = end = q.end;
          widened = true;
        }
      } else if (q.start < end && start < q.end && (q.start < start || q.end > end)) {
        // 退格/删词触及芯片任意部分 → 整枚芯片原子删除。
        start = math.min(start, q.start);
        end = math.max(end, q.end);
        widened = true;
      }
    }

    final String nextText =
        widened ? prev.text.replaceRange(start, end, inserted) : next.text;
    _quotes = parseInlineQuoteSpans(nextText);
    final TextSelection rawSelection = widened
        ? TextSelection.collapsed(
            offset: (start + inserted.length).clamp(0, nextText.length),
          )
        : next.selection;
    super.value = TextEditingValue(
      text: nextText,
      selection: _snap(prev.selection, rawSelection),
      composing: widened ? TextRange.empty : next.composing,
    );
  }

  int _snapOffset(int offset, {required bool forward}) {
    for (final InlineQuoteSpan q in _quotes) {
      if (q.start < offset && offset < q.end) {
        return forward ? q.end : q.start;
      }
    }
    return offset;
  }

  /// 将落入任何引用芯片内部的光标或选区端点吸附到芯片外侧。
  TextSelection _snap(TextSelection prev, TextSelection selection) {
    if (!selection.isValid || _quotes.isEmpty) return selection;
    if (selection.isCollapsed) {
      final int offset = selection.baseOffset;
      final bool stepLeft =
          prev.isValid && prev.isCollapsed && prev.baseOffset > offset;
      final int snapped = _snapOffset(offset, forward: !stepLeft);
      return snapped == offset
          ? selection
          : TextSelection.collapsed(
              offset: snapped,
              affinity: selection.affinity,
            );
    }
    final int start = _snapOffset(selection.start, forward: false);
    final int end = _snapOffset(selection.end, forward: true);
    if (start == selection.start && end == selection.end) return selection;
    return selection.baseOffset <= selection.extentOffset
        ? selection.copyWith(baseOffset: start, extentOffset: end)
        : selection.copyWith(baseOffset: end, extentOffset: start);
  }

  static (int, int, String) _diff(TextEditingValue a, TextEditingValue b) {
    final String x = a.text;
    final String y = b.text;
    final int shorter = math.min(x.length, y.length);
    int p = 0;
    while (p < shorter && x.codeUnitAt(p) == y.codeUnitAt(p)) {
      p++;
    }
    int s = 0;
    final int maxS = shorter - p;
    while (s < maxS &&
        x.codeUnitAt(x.length - 1 - s) == y.codeUnitAt(y.length - 1 - s)) {
      s++;
    }
    return (p, x.length - s, y.substring(p, y.length - s));
  }

  static bool _isWhitespace(int unit) =>
      unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0x3000;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final String current = text;
    final TextRange composing =
        withComposing && value.isComposingRangeValid
            ? value.composing
            : TextRange.empty;
    if (_quotes.isEmpty && !composing.isValid) {
      return TextSpan(style: style, text: current);
    }

    final List<InlineSpan> children = <InlineSpan>[];

    void emitPlain(int from, int to) {
      if (from >= to) return;
      if (!composing.isValid || composing.end <= from || composing.start >= to) {
        children.add(TextSpan(text: current.substring(from, to)));
        return;
      }
      final int cStart = math.max(from, composing.start);
      final int cEnd = math.min(to, composing.end);
      if (from < cStart) {
        children.add(TextSpan(text: current.substring(from, cStart)));
      }
      children.add(
        TextSpan(
          text: current.substring(cStart, cEnd),
          style: const TextStyle(decoration: TextDecoration.underline),
        ),
      );
      if (cEnd < to) {
        children.add(TextSpan(text: current.substring(cEnd, to)));
      }
    }

    int cursor = 0;
    for (final InlineQuoteSpan q in _quotes) {
      if (q.start < cursor || q.end > current.length) continue;
      emitPlain(cursor, q.start);
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: _InlineQuoteChip(
            preview: q.preview,
            onRemove: () => removeQuote(q),
          ),
        ),
      );
      if (q.length > 1) {
        children.add(
          TextSpan(
            // Hide hard breaks in the painted payload too. One word joiner
            // per UTF-16 unit keeps caret offsets (including CRLF) aligned
            // with the unchanged draft. Plain user text still wraps normally.
            text: current
                .substring(q.start + 1, q.end)
                .replaceAll(_hiddenQuoteHardBreak, '\u2060'),
            style: _hiddenQuotePayloadStyle,
          ),
        );
      }
      cursor = q.end;
    }
    emitPlain(cursor, current.length);
    return TextSpan(style: style, children: children);
  }
}

/// 输入框内的蓝色圆角引用芯片：`❝ 单行预览... ×`。
class _InlineQuoteChip extends StatelessWidget {
  const _InlineQuoteChip({
    required this.preview,
    required this.onRemove,
  });

  final String preview;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color accent = tokens.chartAccentBlue;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.half,
        vertical: AppSpacing.half,
      ),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 220),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.sm,
          AppSpacing.half,
          AppSpacing.xs,
          AppSpacing.half,
        ),
        decoration: smoothDecoration(
          color: accent.withValues(alpha: 0.12),
          radius: AppRadius.panel,
          borderColor: accent.withValues(alpha: 0.30),
          borderWidth: AppSpacing.hairline,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              '❝',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                preview,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  fontWeight: FontWeight.w500,
                  color: tokens.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Semantics(
              button: true,
              label: '移除这段引用',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onRemove,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.half),
                  child: Icon(
                    AppIcons.close,
                    size: AppIconSize.xs,
                    color: accent,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
