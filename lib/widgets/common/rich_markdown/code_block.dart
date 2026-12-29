// 取材自 dsh-go@da7980270 app/lib/ui/chat/render/code_block.dart
// 许可：AGPL-3.0（见 docs/DSH_GO_LICENSE）
// 本仓适配：去掉 re_highlight 语法着色、diff 视图、mermaid 预览、边缘渐隐、流体动画、外溢转发与 l10n，只留语言标签栏、一键复制、横向滚动与行号
// 原文件 SPDX：MIT

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../app_overflow_menu.dart';
import '../app_tap_target.dart';
import '../app_toast.dart';
import 'code_syntax_highlighter.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 代码块标签栏认得的五档语言；其余按围栏原名显示，没写名字才归「纯文本」。
const String codePlainTextLabel = '纯文本';
const String codeDartLabel = 'dart';
const String codeJsonLabel = 'json';
const String codeShellLabel = 'shell';
const String codeSqlLabel = 'sql';
const String codeMermaidLabel = 'mermaid';

/// 判断围栏语言名是否为 Mermaid 图表块。
bool isMermaidCodeLanguage(String? language) =>
    (language?.trim().toLowerCase() ?? '') == codeMermaidLabel;

/// 围栏语言名到标签栏文案的归一化。
///
/// 认得的语言收成五档；认不得但确实写了名字的，原样显示——文档里写
/// `yaml`、`toml`、`ini` 时显示原名比一律压成「纯文本」有用。
String codeLanguageLabel(String? language) {
  final String raw = language?.trim() ?? '';
  final lower = raw.toLowerCase();
  switch (lower) {
    case 'dart':
    case 'flutter':
      return codeDartLabel;
    case 'json':
    case 'jsonc':
    case 'json5':
    case 'jsonl':
      return codeJsonLabel;
    case 'sh':
    case 'bash':
    case 'zsh':
    case 'fish':
    case 'shell':
    case 'console':
    case 'ps1':
    case 'pwsh':
    case 'powershell':
    case 'bat':
    case 'cmd':
    case 'batch':
      return codeShellLabel;
    case 'sql':
    case 'psql':
    case 'mysql':
    case 'postgresql':
    case 'sqlite':
      return codeSqlLabel;
    case 'mermaid':
      return codeMermaidLabel;
    default:
      return raw.isEmpty ? codePlainTextLabel : raw;
  }
}

/// 代码井：语言标签 + 复制键的标题条 + 横向滚动的等宽代码，可选行号。
///
/// 对话正文与远控文档预览共用这一份：着色走 [buildHighlightedCodeSpan]，
/// 语言标签按围栏原名显示（认得的语言归一化，认不得的原样显示），
/// 代码文本在 [SelectionArea] 里可长按选中。
///
/// 与上游的差别仍在交互面：不提供 diff 视图、边缘渐隐、自动换行开关与
/// 外溢转发——这些要么依赖本仓没有的依赖，要么属于上游消息流的交互。
class CodeBlock extends StatefulWidget {
  const CodeBlock({
    super.key,
    required this.code,
    this.language,
    this.showLineNumbers = false,
    this.firstLineNumber = 1,
    this.maxHeight,
    this.embedded = false,
    this.dense = false,
    this.onPreviewMermaid,
  });

  /// 原始代码，不做任何着色切分。
  final String code;

  /// 围栏上写的语言名，可为空。
  final String? language;

  final bool showLineNumbers;
  final int firstLineNumber;
  final double? maxHeight;

  /// 嵌在别的容器里：不画外框与标题条，只出代码。
  final bool embedded;

  /// 紧凑态：小一号字，左右内距收窄。
  final bool dense;

  /// 可选 Mermaid 图表渲染回调（当语言为 `mermaid` 且回调非空时在标题条右侧显示「渲染图表」按钮）。
  final void Function(String source)? onPreviewMermaid;

  /// 接进 [GptMarkdown.codeBuilder] 的适配器。
  static Widget markdown(
    BuildContext context,
    String name,
    String code,
    bool closed,
  ) => CodeBlock(
    code: code,
    language: name,
    showLineNumbers: true,
    embedded: true,
  );

  @override
  State<CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<CodeBlock> {
  bool _copied = false;

  /// 复制成功后图标原地闪成对勾再回退，同时给一条轻提示。
  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _trimmedCode));
    HapticFeedback.lightImpact();
    if (!mounted) return;
    setState(() => _copied = true);
    AppToast.show(context, message: '已复制', type: ToastType.hint);
    await Future<void>.delayed(PartnerChatMetrics.codeBlockCopiedHold);
    if (mounted) setState(() => _copied = false);
  }

  /// 复制的是原始代码：去掉流式追加带来的那个尾随换行，不含行号与标签。
  String get _trimmedCode {
    var code = widget.code;
    if (code.endsWith('\n')) code = code.substring(0, code.length - 1);
    return code;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final code = _trimmedCode;
    final style = TextStyle(
      fontFamily: PartnerTypography.fontFamilyMono,
      fontFamilyFallback: PartnerTypography.fontFamilyFallbackMono,
      fontSize: widget.dense
          ? PartnerTypography.caption
          : PartnerTypography.bodySmall,
      height: AppSpacing.textLineHeightCompact,
      color: tokens.textPrimary,
    );

    Widget body = Padding(
      padding: EdgeInsets.fromLTRB(
        widget.dense
            ? PartnerChatMetrics.codeBlockDensePad
            : PartnerChatMetrics.codeBlockBodyPadLeft,
        widget.dense
            ? PartnerChatMetrics.codeBlockDensePadTop
            : PartnerChatMetrics.codeBlockBodyPadTop,
        widget.dense
            ? PartnerChatMetrics.codeBlockDensePad
            : PartnerChatMetrics.codeBlockBodyPadRight,
        PartnerChatMetrics.codeBlockBodyPadBottom,
      ),
      // 着色只换颜色、不换字形度量，行高与换行位置与纯文本一致；
      // 外层 SelectionArea 让代码可以长按选中复制片段，而不是只能整块复制。
      child: SelectionArea(
        contextMenuBuilder: AppTextSelectionMenu.region,
        child: Text.rich(
          buildHighlightedCodeSpan(
            code,
            tokens: tokens,
            baseStyle: style,
            language: widget.language,
          ),
          style: style,
        ),
      ),
    );
    body = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: body,
    );

    if (widget.showLineNumbers) {
      final lineCount = '\n'.allMatches(code).length + 1;
      final gutter = List.generate(
        lineCount,
        (i) => '${widget.firstLineNumber + i}',
      ).join('\n');
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              widget.dense
                  ? PartnerChatMetrics.codeBlockDensePad
                  : PartnerChatMetrics.codeBlockGutterPadLeft,
              widget.dense
                  ? PartnerChatMetrics.codeBlockDensePadTop
                  : PartnerChatMetrics.codeBlockGutterPadTop,
              AppSpacing.none,
              PartnerChatMetrics.codeBlockGutterPadBottom,
            ),
            child: Text(
              gutter,
              textAlign: TextAlign.right,
              style: style.copyWith(
                color: tokens.textTertiary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Expanded(child: body),
        ],
      );
    }

    if (widget.maxHeight != null) {
      body = ConstrainedBox(
        constraints: BoxConstraints(maxHeight: widget.maxHeight!),
        child: SingleChildScrollView(child: body),
      );
    }

    if (widget.embedded) return body;

    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: PartnerChatMetrics.codeBlockMarginV,
      ),
      child: DecoratedBox(
        decoration: smoothDecoration(
          color: tokens.surfaceSunken,
          radius: PartnerChatMetrics.codeBlockRadius,
          borderColor: tokens.dividerLine,
          borderWidth: PartnerChatMetrics.codeBlockBorderWidth,
        ),
        child: ClipSmoothRect.circular(
          PartnerChatMetrics.codeBlockRadius,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              ColoredBox(
                color: tokens.surfaceCard,
                child: SizedBox(
                  height: PartnerChatMetrics.codeBlockHeaderHeight,
                  child: Row(
                    children: [
                      const SizedBox(
                        width: PartnerChatMetrics.codeBlockHeaderPadLeft,
                      ),
                      Expanded(
                        child: Text(
                          codeLanguageLabel(widget.language),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: PartnerTypography.monoLabel(
                            tokens.textSecondary,
                          ).copyWith(
                            fontSize: PartnerChatMetrics.codeBlockLabelFontSize,
                          ),
                        ),
                      ),
                      if (isMermaidCodeLanguage(widget.language) &&
                          widget.onPreviewMermaid != null &&
                          code.trim().isNotEmpty) ...<Widget>[
                        _MermaidPreviewButton(
                          onTap: () => widget.onPreviewMermaid!(code),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                      ],
                      _CopyButton(copied: _copied, onTap: _copy),
                      const SizedBox(
                        width: PartnerChatMetrics.codeBlockHeaderPadRight,
                      ),
                    ],
                  ),
                ),
              ),
              body,
            ],
          ),
        ),
      ),
    );
  }
}

class _MermaidPreviewButton extends StatelessWidget {
  const _MermaidPreviewButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return AppTapTarget(
      key: const ValueKey<String>('code_block_render_mermaid_button'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(PartnerChatMetrics.codeBlockRadius),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xs,
          vertical: AppSpacing.half,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              AppIcons.observation,
              size: PartnerChatMetrics.codeBlockCopyIconSize,
              color: tokens.primaryText,
            ),
            const SizedBox(width: AppSpacing.half),
            Text(
              '渲染图表',
              style: TextStyle(
                fontSize: PartnerChatMetrics.codeBlockLabelFontSize,
                fontWeight: FontWeight.w500,
                color: tokens.primaryText,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CopyButton extends StatelessWidget {
  const _CopyButton({required this.copied, required this.onTap});

  final bool copied;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return IconButton(
      onPressed: onTap,
      tooltip: copied ? '已复制' : '复制',
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(
        minWidth: PartnerChatMetrics.codeBlockHeaderButtonHeight,
        minHeight: PartnerChatMetrics.codeBlockHeaderButtonHeight,
      ),
      padding: const EdgeInsets.all(AppSpacing.none),
      icon: Icon(
        copied ? AppIcons.check : AppIcons.copy,
        size: PartnerChatMetrics.codeBlockCopyIconSize,
        color: copied ? tokens.primaryText : tokens.textSecondary,
      ),
    );
  }
}
