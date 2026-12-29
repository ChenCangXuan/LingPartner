// 本仓自有：富文本渲染入口（对话正文与笔记预览共用）。
//
// 上游 `markdown_body.dart` 把「流式修复 / 数学归一化 / 表格修补 / 分块 /
// 光标 / 节流」六件事散在一个 880 行的 StatefulWidget 里，且与上游主题、
// l10n、MathSource、DshUiBlock 深度耦合。本文件只保留其中与渲染有关、
// 不依赖上游私有件的那部分，做成一个可复用入口：
//
// 1. 流式：`StreamingMarkdownRepair` 补齐未闭合的行内标记，末尾插光标哨兵
//    `\uE000`，由 `StreamingCursor` 就地渲染成呼吸竖线；
// 2. 节流：`StreamPacer` 只按「少显示」的方式推进已显示字符数（绝不做
//    非前缀截断，否则半截 Markdown 会渲染错）；
// 3. 分块：正文超过 `PartnerChatMetrics.markdownBlockMinLength` 时交给
//    `MarkdownBlockSplit` 切成块，每块独立 `RepaintBoundary`，流式时只
//    重渲染最后一块；
// 4. 预处理：`normalizeMath` → `blankLineBeforeTables` → `boldTableHeaders`
//    与上游同序，保证表格与数学公式在流式半截状态下也不炸。
//
// 主题不在这里**自动**建：`GptMarkdown` 自检不到本仓主题（它整包走
// `material_ui`），所以调用方必须自己包一层 `GptMarkdownTheme`。本文件
// 末尾提供两个顶层公开件把这件事收成一份：
//
// - [partnerMarkdownThemeData]：全仓唯一的富文本主题口径；
// - [partnerRichMarkdownText]：主题 + 正文一句话装好，页面直接用这个。
//
// 逐页替换（W4-2）之后，页面侧不再各写一遍主题，也不会出现第二套口径。
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter/scheduler.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../app_overflow_menu.dart';
import 'code_block.dart';
import 'markdown_blocks.dart';
import 'markdown_split.dart';
import 'math_syntax.dart';
import 'stream_pacer.dart';
import 'stream_repair.dart';
import 'streaming_cursor.dart';
import 'table_syntax.dart';
import 'windows_markdown_paths.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 流式光标在正文里的占位符（私用区码点，正文不会出现）。
const String _cursorSentinel = '\uE000';

/// 节流发布的最小间隔：30 帧/秒，肉眼即连续。
const double _publishInterval = 1 / 30;

/// Markdown 正文：块序列 + 流式修复 + 光标 + 节流。
///
/// 只管「怎么把一串 Markdown 变成 Widget」；主题、字体、颜色由调用方通过
/// 外层 `GptMarkdownTheme` 与 [style] 给全。
class PartnerRichMarkdown extends StatefulWidget {
  /// 全局默认 Mermaid 围栏「渲染图表」打开器（由 `lib/app/` 启动期注入
  /// `RemoteFilePreviewLauncher.openMermaidPreview`，伙伴对话与远控流自动生效）。
  static void Function(BuildContext context, String source)?
  defaultMermaidPreviewOpener;

  const PartnerRichMarkdown({
    super.key,
    required this.data,
    this.selectable = false,
    this.streaming = false,
    this.showStreamingCursor = true,
    this.maxLines,
    this.style,
    this.semanticsLabel,
    this.inlinePatterns = const <InlinePattern>[],
    this.contextMenuBuilder,
    this.onSelectionChanged,
    this.onLinkTap,
    this.onPreviewMermaid,
    this.codeLineNumbers = true,
  });

  /// 原始 Markdown（未修复、未归一化）。
  final String data;

  /// 是否外层包 `SelectionArea`（对话气泡与笔记正文都要可选）。
  final bool selectable;

  /// 是否还在流式写入：为真时挂光标、做修复与节流；为假时原样渲染。
  final bool streaming;

  /// 是否在正文尾部挂呼吸竖线。远控工作台关掉它，改用单独的呼吸点，
  /// 免得正文里一根竖线与状态行一个点同时动。
  final bool showStreamingCursor;

  /// 非空时按行截断并补省略号（此时不切块）。
  final int? maxLines;

  /// 正文样式；空则取外层 `DefaultTextStyle`。
  final TextStyle? style;

  /// 非空时给整段加一个无障碍标签。
  final String? semanticsLabel;

  /// 行内自定义模式（表情等），原样透传给每一块。
  ///
  /// 顺序有意义：流式光标模式总排在最后，保证哨兵不被别的模式先吃掉。
  final List<InlinePattern> inlinePatterns;

  /// 长按选中文字后弹什么菜单。
  ///
  /// 为空时保持框架默认（系统那套「复制 / 全选」）；非空时由调用方自绘。
  /// 只有 [selectable] 为真才有意义。
  final SelectableRegionContextMenuBuilder? contextMenuBuilder;

  /// 选区变化回调（长按菜单要拿「用户选中的那段话」）。
  final ValueChanged<SelectedContent?>? onSelectionChanged;

  /// 点击 Markdown 链接回调（支持相对路径、绝对路径、`file:///`、Windows 盘符与裸 `name.ext`）。
  final void Function(String url, String title)? onLinkTap;

  /// 点击 `mermaid` 代码块右上角「渲染图表」按钮回调；为空时回落 [defaultMermaidPreviewOpener]。
  final void Function(String source)? onPreviewMermaid;

  /// 代码块是否显示行号。
  ///
  /// 对话正文与笔记里带行号便于引用；整篇文档预览里行号只是噪声，故可关。
  final bool codeLineNumbers;

  @override
  State<PartnerRichMarkdown> createState() => _PartnerRichMarkdownState();
}

class _PartnerRichMarkdownState extends State<PartnerRichMarkdown>
    with SingleTickerProviderStateMixin {
  /// `<details>/<summary>` 折叠块，交给 [MarkdownDisclosure]。
  static final Map<String, HtmlTag?> _htmlTags = <String, HtmlTag?>{
    'details': HtmlTag.block(MarkdownDisclosure.build),
    'summary': const HtmlTag.block(),
  };

  static final MarkdownHtml _markdownHtml = GptMarkdownConfig(
    htmlTags: _htmlTags,
  ).markdownHtml;

  final StreamPacer _pacer = StreamPacer();
  final StreamingMarkdownRepair _repair = StreamingMarkdownRepair();
  late final MarkdownBlockSplit _split = MarkdownBlockSplit(
    html: _markdownHtml,
    minLength: PartnerChatMetrics.markdownBlockMinLength,
  );
  late final Ticker _ticker = createTicker(_tick);

  /// 已显示到第几个字符（流式节流用）。
  int _shown = 0;

  /// 光标是否呼吸：只在「数据确实在增长」时为真。
  ///
  /// 首帧恒为 false——静态挂一次光标不该让 `pumpAndSettle` 永远等下去。
  bool _cursorAnimates = false;

  Duration _lastTick = Duration.zero;
  double _sincePublish = 0;

  /// 分块缓存：只重建文本变了的那一块。
  final List<_Block> _blocks = <_Block>[];
  TextStyle? _blockStyle;
  int _blockPatternCount = -1;
  bool _blockHasLinkTap = false;
  bool _blockHasMermaidPreview = false;

  @override
  void initState() {
    super.initState();
    _shown = widget.data.length;
    _pacer.reset(_shown);
  }

  @override
  void didUpdateWidget(PartnerRichMarkdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.streaming != oldWidget.streaming) {
      if (!widget.streaming) {
        _ticker.stop();
        _cursorAnimates = false;
      }
      _shown = widget.data.length;
      _pacer.reset(_shown);
      return;
    }
    if (widget.data == oldWidget.data) return;
    if (!widget.streaming) {
      _shown = widget.data.length;
      _pacer.reset(_shown);
      return;
    }
    if (!widget.data.startsWith(oldWidget.data)) {
      // 整段换了（重发、切换消息）：不追动画，直接显示全文。
      _shown = widget.data.length;
      _pacer.reset(_shown);
      return;
    }
    _cursorAnimates = true;
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _sincePublish = 0;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  void _tick(Duration elapsed) {
    final double seconds =
        (elapsed - _lastTick).inMicroseconds / Duration.microsecondsPerSecond;
    _lastTick = elapsed;
    _pacer.advance(seconds, widget.data.length);
    _sincePublish += seconds;
    final bool caughtUp = _pacer.caughtUp(widget.data.length);
    if (!caughtUp && _sincePublish < _publishInterval) return;
    _sincePublish = 0;
    if (!mounted) return;
    setState(() => _shown = _pacer.shown);
    if (caughtUp) {
      _ticker.stop();
      _lastTick = Duration.zero;
    }
  }

  /// 当前该显示的原始文本前缀（节流只少显示，绝不换内容）。
  String get _visibleData {
    final String data = widget.data;
    if (!widget.streaming || _shown >= data.length) return data;
    int end = _shown < 0 ? 0 : _shown;
    if (end > 0 && end < data.length) {
      final int unit = data.codeUnitAt(end);
      // 别把一个代理对切成两半，半个 emoji 会渲染成方块。
      if (unit >= 0xDC00 && unit <= 0xDFFF) end -= 1;
    }
    return data.substring(0, end);
  }

  /// 核心预处理：修复 → 数学归一化 → 表格修补。
  String _prepareCore(String text) {
    final String repaired = widget.streaming ? _repair.repair(text) : text;
    final String math = normalizeMath(repaired, streaming: widget.streaming);
    return boldTableHeaders(blankLineBeforeTables(math));
  }

  /// Windows 盘符反斜杠保护 → 修复 → 数学归一化 → 表格修补 → 流式补光标。
  String _prepare(String text) {
    final String protected = normalizeWindowsMarkdownPaths(
      text,
      prepare: _prepareCore,
      html: _markdownHtml,
    );
    final String prepared = _prepareCore(protected);
    return widget.streaming && widget.showStreamingCursor
        ? _withCursor(prepared)
        : prepared;
  }

  /// 把光标哨兵插到「读者会看到的下一个字符位置」。
  ///
  /// 末行是围栏或 `\]` 时另起一行（否则哨兵会被当成围栏内容）；末行是表格
  /// 行时插到最后一个 `|` 之前（否则会破坏单元格）；其余直接贴尾。
  String _withCursor(String text) {
    final int newline = text.lastIndexOf('\n');
    final String last = (newline == -1 ? text : text.substring(newline + 1)).trim();
    if (_fenceLine.hasMatch(last) || last.endsWith(r'\]')) {
      return '$text\n$_cursorSentinel';
    }
    if (last.startsWith('|')) {
      final int pipe = text.lastIndexOf('|');
      if (pipe > 0) {
        return '${text.substring(0, pipe).trimRight()} $_cursorSentinel ${text.substring(pipe)}';
      }
    }
    return '$text$_cursorSentinel';
  }

  static final RegExp _fenceLine = RegExp(r'^(?:>\s*)*(?:`{3,}|~{3,})\s*$');

  @override
  Widget build(BuildContext context) {
    final TextStyle style = widget.style ?? DefaultTextStyle.of(context).style;
    final String source = _prepare(_visibleData);
    if (source.isEmpty) return const SizedBox.shrink();

    Widget content = _content(context, source, style);

    final String? label = widget.semanticsLabel;
    if (label != null && label.isNotEmpty) {
      content = Semantics(label: label, container: true, child: content);
    }
    if (widget.selectable) {
      content = SelectionArea(
        contextMenuBuilder:
            widget.contextMenuBuilder ?? AppTextSelectionMenu.region,
        onSelectionChanged: widget.onSelectionChanged,
        child: content,
      );
    }
    return content;
  }

  Widget _content(BuildContext context, String source, TextStyle style) {
    final bool blocks =
        widget.maxLines == null &&
        (widget.streaming || source.length >= PartnerChatMetrics.markdownBlockMinLength);
    if (!blocks) {
      final bool live = widget.streaming;
      return _markdown(
        context,
        source,
        style,
        live: live,
        patterns: _patterns(live: live),
      );
    }
    return _blocked(context, source, style);
  }

  Widget _blocked(BuildContext context, String source, TextStyle style) {
    final List<String> texts = _split.update(source);
    final bool hasLinkTap = widget.onLinkTap != null;
    final bool hasMermaidPreview =
        widget.onPreviewMermaid != null ||
        PartnerRichMarkdown.defaultMermaidPreviewOpener != null;
    if (_blockStyle != style ||
        _blockPatternCount != widget.inlinePatterns.length ||
        _blockHasLinkTap != hasLinkTap ||
        _blockHasMermaidPreview != hasMermaidPreview) {
      _blocks.clear();
      _blockStyle = style;
      _blockPatternCount = widget.inlinePatterns.length;
      _blockHasLinkTap = hasLinkTap;
      _blockHasMermaidPreview = hasMermaidPreview;
    }
    for (int i = 0; i < texts.length; i++) {
      final bool live = widget.streaming && i == texts.length - 1;
      if (i < _blocks.length && _blocks[i].text == texts[i] && _blocks[i].live == live) {
        continue;
      }
      final _Block block = _Block(
        text: texts[i],
        live: live,
        child: RepaintBoundary(
          child: _markdown(
            context,
            texts[i],
            style,
            live: live,
            patterns: _patterns(live: live),
          ),
        ),
      );
      if (i < _blocks.length) {
        _blocks[i] = block;
      } else {
        _blocks.add(block);
      }
    }
    if (_blocks.length > texts.length) {
      _blocks.removeRange(texts.length, _blocks.length);
    }
    if (_blocks.length == 1) return _blocks.first.child;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: PartnerChatMetrics.markdownBlockSpacing,
      children: <Widget>[for (final _Block block in _blocks) block.child],
    );
  }

  Widget _markdown(
    BuildContext context,
    String text,
    TextStyle style, {
    required bool live,
    required List<InlinePattern> patterns,
  }) {
    return GptMarkdown(
      text,
      style: style,
      followLinkColor: false,
      textDirection: Directionality.of(context),
      isStreaming: live,
      inlinePatterns: patterns,
      htmlTags: _htmlTags,
      codeBuilder: _code,
      headingBuilder: _heading,
      checkboxBuilder: _checkbox,
      orderedListBuilder: MarkdownLists.ordered,
      unOrderedListBuilder: MarkdownLists.unordered,
      onLinkTap: widget.onLinkTap,
      maxLines: widget.maxLines,
      overflow: widget.maxLines == null ? null : TextOverflow.ellipsis,
    );
  }

  List<InlinePattern> _patterns({required bool live}) {
    if (!live) return widget.inlinePatterns;
    return <InlinePattern>[...widget.inlinePatterns, _cursorPattern];
  }

  late final InlinePattern _cursorPattern = InlinePattern(
    pattern: RegExp(_cursorSentinel),
    builder: (BuildContext context, RegExpMatch match, TextStyle style) =>
        _cursorSpan(style),
  );

  WidgetSpan _cursorSpan(TextStyle style) {
    final double fontSize = style.fontSize ?? PartnerTypography.bodyLarge;
    final double lineHeight =
        fontSize * (style.height ?? AppSpacing.textLineHeightRelaxed);
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: AppSpacing.half),
        child: RepaintBoundary(
          child: StreamingCursor(
            height: lineHeight * PartnerChatMetrics.streamingCursorHeightEm,
            animate: _cursorAnimates,
          ),
        ),
      ),
    );
  }

  Widget _code(BuildContext context, String name, String code, bool closed) {
    final String language = name.trim();
    final String body = code.replaceAll(_cursorSentinel, '');
    if (language == pendingMathLanguage) return _PendingMath(code: body);
    final void Function(String source)? explicitMermaid =
        widget.onPreviewMermaid;
    final void Function(BuildContext context, String source)? defaultMermaid =
        PartnerRichMarkdown.defaultMermaidPreviewOpener;
    final void Function(String source)? effectiveMermaid =
        explicitMermaid ??
        (defaultMermaid == null
            ? null
            : (String source) => defaultMermaid(context, source));
    return CodeBlock(
      code: body,
      language: language.isEmpty ? null : language,
      showLineNumbers: widget.codeLineNumbers,
      onPreviewMermaid: effectiveMermaid,
    );
  }

  Widget _heading(
    BuildContext context,
    int level,
    Widget content,
    HeadingStyle style,
  ) {
    return Semantics(header: true, container: true, child: content);
  }

  Widget _checkbox(
    BuildContext context,
    bool checked,
    Widget content,
    CheckboxStyle style,
  ) {
    final tokens = context.tokenColors;
    return TaskBox(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        textBaseline: TextBaseline.alphabetic,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        children: <Widget>[
          Text.rich(
            TextSpan(
              children: <InlineSpan>[
                WidgetSpan(
                  alignment: PlaceholderAlignment.middle,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(end: TaskBox.gap),
                    child: Icon(
                      checked ? AppIcons.checkSquare : AppIcons.uncheckedSquare,
                      size: TaskBox.size,
                      color: checked ? tokens.primaryText : tokens.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Flexible(child: content),
        ],
      ),
    );
  }
}

/// 一块已渲染好的正文（文本 + 是否流式 + Widget），供缓存比对。
class _Block {
  const _Block({required this.text, required this.live, required this.child});

  final String text;
  final bool live;
  final Widget child;
}

/// 全仓唯一的富文本主题口径（对话正文、笔记预览、卡片正文、更新说明共用）。
///
/// 传进来的 [body] 决定行内代码的缩放比例：正文改字号时行内代码跟着走。
/// 其余字号、间距、描边一律取设计令牌，**不要**在页面里另建一套。
GptMarkdownThemeData partnerMarkdownThemeData(
  BuildContext context,
  TextStyle body,
) {
  final PartnerTokenColors tokens = context.tokenColors;
  final ThemeData theme = Theme.of(context);

  // 六级标题的档差：h1..h4 靠字号拉开，h5/h6 字号已到正文量级，
  // 改用次级色区分——六级全同字号会让读者看不出层级，全同颜色也一样。
  TextStyle heading(double size, {Color? color}) => TextStyle(
    fontSize: size,
    fontWeight: FontWeight.w600,
    height: AppSpacing.textLineHeightRelaxed,
    color: color ?? tokens.textPrimary,
    leadingDistribution: TextLeadingDistribution.even,
  );
  // 行内代码按正文字号的比例缩放，正文改字号时它跟着走。
  final double bodySize =
      body.fontSize ?? PartnerTypography.chatBodyStyle(tokens.textPrimary).fontSize!;
  return GptMarkdownThemeData(
    brightness: theme.brightness,
    h1: heading(PartnerTypography.h3),
    h2: heading(PartnerTypography.titleLarge),
    h3: heading(PartnerTypography.titleMedium),
    h4: heading(PartnerTypography.bodyMedium),
    h5: heading(PartnerTypography.bodyMedium, color: tokens.textSecondary),
    h6: heading(PartnerTypography.bodySmall, color: tokens.textSecondary),
    hrLineThickness: AppSpacing.hairline,
    hrLineColor: tokens.dividerLine,
    hrLinePadding: const EdgeInsets.symmetric(
      vertical: PartnerChatMetrics.blockSpacing,
    ),
    linkColor: tokens.primaryText,
    linkHoverColor: tokens.primaryHover,
    autoAddDividerLineAfterH1: false,
    inlineCode: InlineCodeStyle(
      fontFamily: PartnerTypography.fontFamilyMono,
      fontFamilyFallback: PartnerTypography.fontFamilyFallbackMono,
      fontSizeFactor: PartnerChatMetrics.inlineCodeFontSize / bodySize,
      color: tokens.textPrimary,
      backgroundColor: tokens.surfaceSunken,
      borderColor: tokens.dividerLine,
      borderWidth: AppSpacing.hairline,
      borderRadius: Radius.circular(PartnerChatMetrics.inlineCodeRadius),
      padding: const EdgeInsets.symmetric(
        horizontal: PartnerChatMetrics.inlineCodePadH,
        vertical: PartnerChatMetrics.inlineCodePadV,
      ),
    ),
    styleSheet: GptMarkdownStyleSheet(
      // 段落间距与原生轻量层同一个度量。
      blockSpacing: PartnerChatMetrics.paragraphSpacing,
      hr: HrStyle(
        thickness: AppSpacing.hairline,
        color: tokens.dividerLine,
        padding: const EdgeInsets.symmetric(
          vertical: PartnerChatMetrics.blockSpacing,
        ),
      ),
      link: LinkStyle(
        color: tokens.primaryText,
        hoverColor: tokens.primaryHover,
        decoration: TextDecoration.underline,
        decorationThickness: AppSpacing.hairline,
      ),
      blockQuote: BlockQuoteStyle(
        barWidth: AppSpacing.half,
        barColor: tokens.borderStrong,
        barRadius: Radius.circular(PartnerChatMetrics.inlineCodeRadius),
        textStyle: TextStyle(color: tokens.textSecondary),
      ),
      list: ListStyle(
        bulletColor: tokens.textSecondary,
        bulletSize: AppSpacing.xs,
        indent: PartnerChatMetrics.listIndent,
        gapAfterMarker: PartnerChatMetrics.listBulletGap,
      ),
      table: TableStyle(
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.hairline,
        // 1.4.0 的表头与隔行是矩形填充，不跟圆角裁剪；给圆角会露方形色块。
        borderRadius: Radius.zero,
        cellPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        headerBackground: tokens.surfaceSunken,
        rowStripeColor: tokens.surfaceCard,
        overflow: TableOverflow.scroll,
      ),
    ),
  );
}

/// 一段 Markdown 正文：主题 + [PartnerRichMarkdown] 一次装好。
///
/// 页面侧只用这一个入口，不要在页面里再包 `GptMarkdownTheme`。
///
/// - [style] 为正文样式；空则取外层 `DefaultTextStyle`，主题的行内代码
///   缩放也按这个字号算；
/// - [selectable] 为真时外层包 `SelectionArea`（**不是** `SelectableText`）；
/// - [maxLines] 非空时按行截断补省略号；
/// - [inlinePatterns] 原样透传（表情等行内占位）；
/// - [key] 落在返回的那一层上，供既有按稳定键寻址的用例（如
///   `AutomationKeys.notesEditorPreview`）在替换后继续命中。
///
/// 空串或纯空白直接返回 `SizedBox.shrink()`，不建主题。
Widget partnerRichMarkdownText(
  BuildContext context,
  String data, {
  Key? key,
  bool selectable = false,
  int? maxLines,
  TextStyle? style,
  List<InlinePattern> inlinePatterns = const <InlinePattern>[],
  void Function(String url, String title)? onLinkTap,
  void Function(String source)? onPreviewMermaid,
  bool codeLineNumbers = true,
}) {
  if (data.trim().isEmpty) return const SizedBox.shrink();
  final TextStyle body = style ?? DefaultTextStyle.of(context).style;
  return GptMarkdownTheme(
    key: key,
    gptThemeData: partnerMarkdownThemeData(context, body),
    child: PartnerRichMarkdown(
      data: data,
      selectable: selectable,
      maxLines: maxLines,
      style: style,
      inlinePatterns: inlinePatterns,
      onLinkTap: onLinkTap,
      onPreviewMermaid: onPreviewMermaid,
      codeLineNumbers: codeLineNumbers,
    ),
  );
}

/// 流式中未闭合的数学块：先按等宽原文显示，闭合后由 gpt_markdown 接管。
class _PendingMath extends StatelessWidget {
  const _PendingMath({required this.code});

  final String code;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: PartnerChatMetrics.codeBlockMarginV,
      ),
      child: Text(
        code,
        style: TextStyle(
          fontFamily: PartnerTypography.fontFamilyMono,
          fontFamilyFallback: PartnerTypography.fontFamilyFallbackMono,
          fontSize: PartnerTypography.bodySmall,
          height: AppSpacing.textLineHeightRelaxed,
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}
