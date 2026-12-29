/// 代码/纯文本渐进分页预览与 Markdown 文档预览面板（YAML Front Matter + 相对图片 + Mermaid 入口）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../stream/remote_markdown_paths.dart'
    show buildRemoteMarkdownPathPatterns;
import 'remote_file_preview_error.dart' show describeRemotePreviewError;
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_toast.dart';
import 'code_syntax_highlighter.dart';
import 'html_svg_mermaid_preview.dart';
import 'image_snapshots.dart';
import 'preview_format_classifier.dart';

/// 代码与纯文本渐进分页直览面板（首屏 500 行，按需步进至 3,000 行，基于 `re_highlight` 分块语法高亮与行号）。
class TextCodePreviewPane extends StatefulWidget {
  const TextCodePreviewPane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    this.initialLocalFile,
    this.revision = 0,
    this.initialLineLimit = 500,
    this.stepLines = 500,
    this.maxDisplayLines = 3000,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final File? initialLocalFile;
  final int revision;
  final int initialLineLimit;
  final int stepLines;
  final int maxDisplayLines;

  @override
  State<TextCodePreviewPane> createState() => _TextCodePreviewPaneState();
}

class _TextCodePreviewPaneState extends State<TextCodePreviewPane> {
  static const int _kMaxTextBytes = 2 * 1024 * 1024;
  static const int _kChunkLines = 50;

  bool _loading = true;
  String? _errorText;
  List<String> _lines = const <String>[];
  late int _visibleLines = widget.initialLineLimit;
  bool _byteTruncated = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant TextCodePreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) {
      unawaited(_load(forceRemote: true));
    }
  }

  Future<void> _load({bool forceRemote = false}) async {
    setState(() {
      _loading = true;
      _errorText = null;
    });
    try {
      final Uint8List bytes;
      bool truncated = false;
      if (!forceRemote && widget.initialLocalFile != null) {
        final int len = await widget.initialLocalFile!.length();
        if (len > _kMaxTextBytes) {
          final RandomAccessFile raf = await widget.initialLocalFile!.open();
          try {
            bytes = await raf.read(_kMaxTextBytes);
          } finally {
            await raf.close();
          }
          truncated = true;
        } else {
          bytes = await widget.initialLocalFile!.readAsBytes();
        }
      } else {
        final RemoteFileStat info = await widget.client.stat(
          widget.sessionId,
          widget.path,
        );
        final int? total = info.bytes;
        truncated = total != null && total > _kMaxTextBytes;
        bytes = await widget.client.readRange(
          widget.sessionId,
          widget.path,
          offset: 0,
          length: total == null
              ? _kMaxTextBytes
              : math.min(total, _kMaxTextBytes),
        );
      }
      final String text = utf8
          .decode(bytes, allowMalformed: true)
          .replaceAll('\r\n', '\n');
      if (!mounted) return;
      setState(() {
        _lines = text.split('\n');
        _byteTruncated = truncated;
        _visibleLines = widget.initialLineLimit;
        _loading = false;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = describeRemotePreviewError(
          error,
          fallback: '文本内容读取失败，请检查电脑连接后重试。',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    if (_loading) {
      return const AppLoadingState(message: '正在读取文本');
    }
    if (_errorText != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.fileCode,
            title: '无法读取文本',
            description: _errorText!,
            primaryActionLabel: '重新加载',
            onPrimaryAction: _load,
          ),
        ),
      );
    }

    final int cappedTotal = math.min(_lines.length, widget.maxDisplayLines);
    final int shown = math.min(_visibleLines, cappedTotal);
    final bool hasMoreInCap = shown < cappedTotal;
    final bool cappedBeyondLimit =
        _lines.length > widget.maxDisplayLines || _byteTruncated;
    const double codeLineHeight = 1.48;
    final TextStyle monoStyle = PartnerTypography.monoLabel(tokens.textPrimary)
        .copyWith(height: codeLineHeight);
    final TextStyle gutterStyle =
        PartnerTypography.monoLabel(tokens.textTertiary).copyWith(
          height: codeLineHeight,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        );
    final String? highlightLanguage = previewLanguageForPath(widget.path);
    final int chunkCount = shown == 0 ? 0 : ((shown - 1) ~/ _kChunkLines) + 1;

    return Column(
      children: <Widget>[
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: tokens.surfaceRaised,
            border: Border(bottom: BorderSide(color: tokens.dividerSubtle)),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Wrap(
                  spacing: AppSpacing.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      '已显示 $shown / ${_lines.length} 行',
                      style: PartnerTypography.metricLabel.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                    if (highlightLanguage != null)
                      Text(
                        highlightLanguage,
                        style: PartnerTypography.monoLabel(tokens.textTertiary),
                      ),
                  ],
                ),
              ),
              AppButton(
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                icon: AppIcons.copy,
                label: '复制',
                onPressed: () {
                  final String slice = _lines.take(shown).join('\n');
                  Clipboard.setData(ClipboardData(text: slice));
                  AppToast.show(context, message: '已复制当前显示内容');
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.sm,
            ),
            itemCount:
                chunkCount + ((hasMoreInCap || cappedBeyondLimit) ? 1 : 0),
            itemBuilder: (BuildContext context, int index) {
              if (index == chunkCount) {
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: AppSpacing.md,
                    horizontal: AppSpacing.sm,
                  ),
                  child: Column(
                    children: <Widget>[
                      if (hasMoreInCap)
                        AppButton(
                          variant: AppButtonVariant.secondary,
                          label:
                              '继续加载 ${math.min(widget.stepLines, cappedTotal - shown)} 行',
                          onPressed: () => setState(() {
                            _visibleLines = math.min(
                              _visibleLines + widget.stepLines,
                              widget.maxDisplayLines,
                            );
                          }),
                        ),
                      if (!hasMoreInCap && cappedBeyondLimit)
                        Text(
                          '已达到单页展示上限（${widget.maxDisplayLines} 行），完整内容请保存后查阅。',
                          textAlign: TextAlign.center,
                          style: PartnerTypography.metricLabel.copyWith(
                            color: tokens.textTertiary,
                          ),
                        ),
                    ],
                  ),
                );
              }
              final int startLine = index * _kChunkLines;
              final int endLine = math.min(startLine + _kChunkLines, shown);
              final String chunkCode = _lines
                  .sublist(startLine, endLine)
                  .join('\n');
              final String gutter = List<String>.generate(
                endLine - startLine,
                (int offset) => '${startLine + offset + 1}',
              ).join('\n');
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: AppSpacing.space12,
                    child: Text(
                      gutter,
                      textAlign: TextAlign.right,
                      style: gutterStyle,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SelectableText.rich(
                        buildHighlightedCodeSpan(
                          chunkCode,
                          tokens: tokens,
                          baseStyle: monoStyle,
                          language: highlightLanguage,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Markdown 文档预览面板（YAML Front Matter 元数据卡 + Mermaid 渲染图表按钮 + 同目录相对图片隧道拉取）。
class MarkdownPreviewPane extends StatefulWidget {
  const MarkdownPreviewPane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    required this.hostId,
    this.turn = 0,
    this.revision = 0,
    this.initialLocalFile,
    this.imageSnapshots,
    this.onOpenMermaid,
    this.onOpenLinkedFile,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final String hostId;
  final int turn;
  final int revision;
  final File? initialLocalFile;
  final ImageSnapshots? imageSnapshots;
  final ValueChanged<String>? onOpenMermaid;

  /// 正文里出现的相对路径与裸文件名被点开时回调，参数为已解析的路径。
  ///
  /// [isBare] 为真表示正文里只写了文件名（没带目录），上层需要先确认远端
  /// 确实有这个文件再打开，否则随便一个形似文件名的词都会跳预览。
  final void Function(String resolvedPath, {required bool isBare})?
  onOpenLinkedFile;

  @override
  State<MarkdownPreviewPane> createState() => _MarkdownPreviewPaneState();
}

class _MarkdownPreviewPaneState extends State<MarkdownPreviewPane> {
  static const int _kMaxMarkdownBytes = 2 * 1024 * 1024;
  static const double _kMarkdownLineHeight = AppSpacing.textLineHeightRelaxed;
  static final RegExp _kMdImageRe = RegExp(r'!\[([^\]]*)\]\(([^)\s]+)\)');

  bool _loading = true;
  String? _errorText;
  Map<String, String> _frontMatter = const <String, String>{};
  String _body = '';
  List<({String alt, String resolvedPath})> _relativeImages =
      const <({String alt, String resolvedPath})>[];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant MarkdownPreviewPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revision != widget.revision) {
      unawaited(_load(forceRemote: true));
    }
  }

  Future<void> _load({bool forceRemote = false}) async {
    setState(() {
      _loading = true;
      _errorText = null;
    });
    try {
      final Uint8List bytes = (!forceRemote && widget.initialLocalFile != null)
          ? await widget.initialLocalFile!.readAsBytes()
          : await widget.client.readWholeBytes(
              widget.sessionId,
              widget.path,
              maxBytes: _kMaxMarkdownBytes,
            );
      final String raw = utf8.decode(bytes, allowMalformed: true);
      final ({Map<String, String> metadata, String body}) split =
          stripYamlFrontMatter(raw);
      final List<({String alt, String resolvedPath})> relImages =
          _extractRelativeImages(split.body, widget.path);
      if (!mounted) return;
      setState(() {
        _frontMatter = split.metadata;
        _body = split.body;
        _relativeImages = relImages;
        _loading = false;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = describeRemotePreviewError(
          error,
          fallback: '文档加载失败，请检查电脑连接后重试。',
        );
      });
    }
  }

  static List<({String alt, String resolvedPath})> _extractRelativeImages(
    String markdown,
    String docPath,
  ) {
    final String normalizedDoc = docPath.replaceAll('\\', '/');
    final int slash = normalizedDoc.lastIndexOf('/');
    final String baseDir = slash >= 0 ? normalizedDoc.substring(0, slash) : '';
    final List<({String alt, String resolvedPath})> out =
        <({String alt, String resolvedPath})>[];
    final Set<String> seen = <String>{};
    for (final RegExpMatch m in _kMdImageRe.allMatches(markdown)) {
      final String alt = (m.group(1) ?? '').trim();
      final String target = (m.group(2) ?? '').trim();
      if (target.isEmpty ||
          target.startsWith('http://') ||
          target.startsWith('https://') ||
          target.startsWith('data:')) {
        continue;
      }
      final String joined =
          target.startsWith('/') || (target.length >= 2 && target[1] == ':')
          ? target
          : (baseDir.isEmpty ? target : '$baseDir/$target');
      if (seen.add(joined)) {
        out.add((alt: alt, resolvedPath: joined));
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double radiusMd = PaletteShape.of(context).radiusMd;
    if (_loading) {
      return const AppLoadingState(message: '正在读取文档');
    }
    if (_errorText != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.fileText,
            title: '文档暂时无法预览',
            description: _errorText!,
            primaryActionLabel: '重新加载',
            onPrimaryAction: _load,
          ),
        ),
      );
    }

    return ListView(
      // 与资料库笔记预览同一留白：正文左右 16，长文档读起来不贴边。
      padding: const EdgeInsets.all(AppSpacing.lg),
      children: <Widget>[
        if (_frontMatter.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: AppSpacing.md),
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: BoxDecoration(
              color: tokens.surfaceCard,
              borderRadius: BorderRadius.circular(radiusMd),
              border: Border.all(color: tokens.dividerLine),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '文档信息',
                  style: PartnerTypography.metricLabel.copyWith(
                    color: tokens.textTertiary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                for (final MapEntry<String, String> kv in _frontMatter.entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.half,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: AppSpacing.space16 + AppSpacing.xl,
                          child: Text(
                            kv.key,
                            style: PartnerTypography.metricLabel.copyWith(
                              color: tokens.textSecondary,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            kv.value,
                            style: PartnerTypography.metricLabel.copyWith(
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        // 与资料库笔记、对话正文共用同一套富文本口径：主题、标题档差、
        // 段落间距、行内代码、列表与表格样式全部取设计令牌。
        partnerRichMarkdownText(
          context,
          _body,
          selectable: true,
          codeLineNumbers: false,
          style: PartnerTypography.fieldValue.copyWith(
            color: tokens.textPrimary,
            fontSize: PartnerTypography.bodyMedium,
            height: _kMarkdownLineHeight,
          ),
          onPreviewMermaid: (String source) => _openMermaid(context, source),
          // 文档里的相对路径与裸文件名直接可点：与对话正文同一套识别口径，
          // 认不出是本地文件的外链交给系统浏览器，不在这里吞掉。
          inlinePatterns: buildRemoteMarkdownPathPatterns(
            tokens: tokens,
            cwd: previewParentDir(widget.path),
            onTapPath:
                (String resolvedPath, String label, {required bool isBare}) {
                  widget.onOpenLinkedFile?.call(resolvedPath, isBare: isBare);
                },
          ),
        ),
        if (_relativeImages.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.lg),
          Text(
            '文档附带图片',
            style: PartnerTypography.metricLabel.copyWith(
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          for (final ({String alt, String resolvedPath}) item
              in _relativeImages)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.md),
              child: _MarkdownTunnelImageCard(
                client: widget.client,
                snapshots: widget.imageSnapshots ?? ImageSnapshots.shared,
                hostId: widget.hostId,
                sessionId: widget.sessionId,
                turn: widget.turn,
                path: item.resolvedPath,
                caption: item.alt.isEmpty
                    ? previewBaseName(item.resolvedPath)
                    : item.alt,
              ),
            ),
        ],
      ],
    );
  }

  void _openMermaid(BuildContext context, String source) {
    final String trimmed = source.trim();
    if (trimmed.isEmpty) return;
    if (widget.onOpenMermaid != null) {
      widget.onOpenMermaid!(trimmed);
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => MermaidPreviewPage(source: trimmed),
        ),
      );
    }
  }
}

class _MarkdownTunnelImageCard extends StatefulWidget {
  const _MarkdownTunnelImageCard({
    required this.client,
    required this.snapshots,
    required this.hostId,
    required this.sessionId,
    required this.turn,
    required this.path,
    required this.caption,
  });

  final RemoteFilePreviewClient client;
  final ImageSnapshots snapshots;
  final String hostId;
  final String sessionId;
  final int turn;
  final String path;
  final String caption;

  @override
  State<_MarkdownTunnelImageCard> createState() =>
      _MarkdownTunnelImageCardState();
}

class _MarkdownTunnelImageCardState extends State<_MarkdownTunnelImageCard> {
  File? _file;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final File file = await widget.snapshots.get(
        host: widget.hostId,
        sessionId: widget.sessionId,
        turn: widget.turn,
        path: widget.path,
        load: () => widget.client.readWholeBytes(
          widget.sessionId,
          widget.path,
          maxBytes: ImageSnapshots.kDefaultSingleImageMaxBytes,
        ),
      );
      if (!mounted) return;
      setState(() => _file = file);
    } on Object {
      if (!mounted) return;
      setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double radiusMd = PaletteShape.of(context).radiusMd;
    return Container(
      decoration: BoxDecoration(
        color: tokens.surfaceCard,
        borderRadius: BorderRadius.circular(radiusMd),
        border: Border.all(color: tokens.dividerLine),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_file != null)
            Image.file(_file!, fit: BoxFit.contain)
          else if (_failed)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Text(
                '图片暂时无法加载',
                textAlign: TextAlign.center,
                style: PartnerTypography.metricLabel.copyWith(
                  color: tokens.textTertiary,
                ),
              ),
            )
          else
            const SizedBox(
              height: AppSpacing.space16 + AppSpacing.space12,
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Text(
              widget.caption,
              style: PartnerTypography.metricLabel.copyWith(
                color: tokens.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
