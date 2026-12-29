/// 远控电脑对话流的工具返回结果块、参数块、失败原因行、改动差异预览与产物汇总卡。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../../../widgets/common/rich_markdown/code_block.dart';
import '../remote_long_text_page.dart';
import '../models/remote_diff_models.dart';
import 'remote_stream_bubbles.dart';
import 'remote_stream_empty_and_headers.dart';
import 'remote_stream_scroll_mechanics.dart';

import 'package:dshpartner/core/theme/smooth_corner.dart';
/// 工具返回结果：无重框浅底 + 限高滚动，超长给「查看全文」入口（支持划词引用回跳工作台）。
class RemoteToolResultBlock extends StatelessWidget {
  const RemoteToolResultBlock({
    super.key,
    required this.text,
    this.onQuote,
    this.workbenchRoute,
  });

  final String text;
  final ValueChanged<String>? onQuote;
  final Route<dynamic>? workbenchRoute;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteClippedText clipped = clipRemoteLongText(text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              '返回结果',
              style: TextStyle(
                fontSize: PartnerTypography.label,
                color: tokens.textSecondary,
              ),
            ),
            const Spacer(),
            if (clipped.truncated)
              MinTouchTarget(
                tooltip: '查看完整返回结果',
                child: GestureDetector(
                  onTap: () => unawaited(
                    openRemoteLongText(
                      context,
                      title: '返回结果',
                      text: text,
                      onQuote: onQuote,
                      workbenchRoute: workbenchRoute ?? ModalRoute.of(context),
                    ),
                  ),
                  child: Text(
                    '查看全文',
                    style: TextStyle(
                      fontSize: PartnerTypography.label,
                      color: tokens.primaryText,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        DecoratedBox(
          decoration: smoothDecoration(
            color: tokens.surfaceSunken.withValues(alpha: 0.45),
            radius: context.shape.listItemRadius,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: PartnerChatMetrics.remoteToolBlockMaxHeight,
            ),
            child: RemoteOverscrollForwarder(
              child: SingleChildScrollView(
                child: CodeBlock(code: clipped.text, dense: true, embedded: true),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 工具参数：无重框浅底，展开后展示。
class RemoteToolArgumentsBlock extends StatelessWidget {
  const RemoteToolArgumentsBlock({super.key, required this.arguments});

  final String arguments;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          '参数',
          style: TextStyle(
            fontSize: PartnerTypography.label,
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        DecoratedBox(
          decoration: smoothDecoration(
            color: tokens.surfaceSunken.withValues(alpha: 0.45),
            radius: context.shape.listItemRadius,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: PartnerChatMetrics.remoteToolBlockMaxHeight,
            ),
            child: RemoteOverscrollForwarder(
              child: SingleChildScrollView(
                child: CodeBlock(
                  code: arguments.trim(),
                  language: 'json',
                  dense: true,
                  embedded: true,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 工具失败原因：本地化后作主行，英文原文只作次要细节。
class RemoteToolFailureLine extends StatelessWidget {
  const RemoteToolFailureLine({super.key, required this.raw});

  final String raw;

  @override
  Widget build(BuildContext context) {
    final String localized = localizeRemoteSystemText(raw);
    final Widget label = Text(
      localized,
      style: TextStyle(
        fontSize: PartnerTypography.caption,
        color: SemanticColors.errorOf(context),
      ),
    );
    if (localized == raw || hasRemoteCjk(localized)) return label;
    return Tooltip(message: raw, child: label);
  }
}

/// 改动差异预览：默认前 24 行，可展开全部，限高滚动，文件头带一键「预览」入口。
class RemoteDiffPreviewBlock extends StatefulWidget {
  const RemoteDiffPreviewBlock({
    super.key,
    required this.diff,
    this.onPreviewFile,
  });

  final RemoteDiffBlock diff;
  final void Function(String filePath)? onPreviewFile;

  @override
  State<RemoteDiffPreviewBlock> createState() => _RemoteDiffPreviewBlockState();
}

class _RemoteDiffPreviewBlockState extends State<RemoteDiffPreviewBlock> {
  static const int _previewLines = 24;

  bool _expanded = false;

  Color _lineColor(PartnerTokenColors tokens, RemoteDiffLine line) {
    return switch (line.kind) {
      RemoteDiffLineKind.added => SemanticColors.successOf(context),
      RemoteDiffLineKind.removed => SemanticColors.errorOf(context),
      RemoteDiffLineKind.hunk => tokens.primaryText,
      RemoteDiffLineKind.context => tokens.textSecondary,
    };
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteDiffLine> all = widget.diff.lines;
    final List<RemoteDiffLine> visible = _expanded
        ? all
        : all.take(_previewLines).toList();
    final int hidden = all.length - visible.length;
    return Container(
      decoration: smoothDecoration(
        color: tokens.surfaceSunken.withValues(alpha: 0.55),
        radius: context.shape.listItemRadius,
      ),
      padding: const EdgeInsets.all(AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                '改动差异',
                style: TextStyle(
                  fontSize: PartnerTypography.label,
                  color: tokens.textSecondary,
                ),
              ),
              if (widget.diff.filePath != null) ...<Widget>[
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    widget.diff.filePath!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: PartnerTypography.monoLabel(tokens.textTertiary),
                  ),
                ),
                if (widget.onPreviewFile != null) ...<Widget>[
                  const SizedBox(width: AppSpacing.xs),
                  MinTouchTarget(
                    tooltip: '预览文件',
                    child: GestureDetector(
                      key: ValueKey<String>(
                        'remote.diff.inline.preview.${widget.diff.filePath}',
                      ),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onPreviewFile!(widget.diff.filePath!),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.xs,
                          vertical: AppSpacing.half,
                        ),
                        child: Text(
                          '预览',
                          style: TextStyle(
                            fontSize: PartnerTypography.label,
                            fontWeight: FontWeight.w600,
                            color: tokens.primaryText,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: PartnerChatMetrics.remoteToolBlockMaxHeight,
            ),
            child: RemoteOverscrollForwarder(
              child: SingleChildScrollView(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (final RemoteDiffLine line in visible)
                        Text(
                          line.text,
                          style: PartnerTypography.monoLabel(
                            _lineColor(tokens, line),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (hidden > 0)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: MinTouchTarget(
                tooltip: '展开全部改动',
                child: GestureDetector(
                  onTap: () => setState(() => _expanded = true),
                  child: Text(
                    '展开全部 ${all.length} 行（还有 $hidden 行）',
                    style: TextStyle(
                      fontSize: PartnerTypography.label,
                      color: tokens.primaryText,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 展开被 `smart_compact.v2` 截断的完整工具内容按钮（按需触发 `partner.session.readRawEvent`）。
class RemoteToolExpandButton extends StatefulWidget {
  const RemoteToolExpandButton({
    super.key,
    required this.info,
    required this.onExpand,
  });

  final RemoteTruncationInfo info;
  final Future<bool> Function(int seq) onExpand;

  @override
  State<RemoteToolExpandButton> createState() => _RemoteToolExpandButtonState();
}

class _RemoteToolExpandButtonState extends State<RemoteToolExpandButton> {
  bool _loading = false;

  Future<void> _handleTap() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      await widget.onExpand(widget.info.seq);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? sizeText = formatTruncationBytes(widget.info.fullBytes);
    final String label = _loading
        ? '正在加载完整内容…'
        : sizeText == null
        ? '展开完整内容'
        : '展开完整内容（约 $sizeText）';
    return MinTouchTarget(
      tooltip: '加载完整内容',
      child: GestureDetector(
        onTap: _loading ? null : () => unawaited(_handleTap()),
        child: Text(
          label,
          style: TextStyle(
            fontSize: PartnerTypography.label,
            color: _loading ? tokens.textTertiary : tokens.primaryText,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}


