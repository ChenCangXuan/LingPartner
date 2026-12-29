/// 远控电脑对话流的用户/助手消息气泡、图片预览、长文本裁剪、动作行与多版本回复切换器。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import 'package:gpt_markdown/gpt_markdown.dart'
    show GptMarkdownTheme, GptMarkdownThemeData, InlinePattern;

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_chat_metrics.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../ui/partner/partner_read_aloud_action.dart';
import '../../../widgets/common/app_pill.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/inline_quote_card.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../models/remote_file_preview_request.dart';
import '../models/remote_reply_versions.dart';
import '../models/remote_turn_artifacts.dart';
import '../remote_tool_fold_card.dart';
import 'remote_markdown_paths.dart';
import 'remote_message_selection.dart';
import 'remote_stream_live_dot.dart';
import 'remote_user_bubble_image.dart';

export 'remote_stream_clip.dart';
export 'remote_user_bubble_image.dart' show RemoteUserBubbleImage;
part 'remote_stream_reply_header.dart';

/// 轮末四键的图形尺寸：图形自己撑住 48dp 触区的多半，四个连排才读成一组，
/// 而不是四个各自漂在透明留白里的大按钮。触区仍由 MinTouchTarget 兜到 48dp。
const double _kReplyGlyph = AppIconSize.xxl;

/// User bubble using the shared chat geometry and sender-side seams.
/// 附件胶囊与正文 `@file` 胶囊均支持一键点击打开预览。
class RemoteUserMessageBubble extends StatelessWidget {
  const RemoteUserMessageBubble({
    super.key,
    required this.text,
    required this.images,
    required this.files,
    this.sessionId = '',
    this.hostId = '',
    this.cwd,
    this.seamAbove = false,
    this.seamBelow = false,
    this.sending = false,
    this.timestamp,
    this.imageLoader,
    this.localImageBytes = const <String, Uint8List>{},
    this.onOpenFilePreview,
    this.onQuote,
    this.onJumpToQuote,
  });

  final String text;
  final List<ImageAttachment> images;
  final List<FileAttachment> files;
  final String sessionId;
  final String hostId;
  final String? cwd;
  final bool seamAbove;
  final bool seamBelow;
  final bool sending;
  final DateTime? timestamp;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final Map<String, Uint8List> localImageBytes;
  final RemoteOpenFilePreview? onOpenFilePreview;
  final ValueChanged<String>? onQuote;
  final ValueChanged<String>? onJumpToQuote;

  void _openPreview(BuildContext context, String rawPath, String label) {
    final RemoteOpenFilePreview? opener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    if (opener == null) return;
    final String resolved =
        resolveRemoteMarkdownFilePath(rawPath, cwd: cwd) ?? rawPath;
    unawaited(
      opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: sessionId,
          hostId: hostId,
          path: resolved,
          displayName: label,
          label: label,
          mimeType: remoteArtifactMimeOf(resolved),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String body = text.trim();
    final List<String> atRefs = extractRemoteAtFileReferences(body);
    final Set<String> attachedNames = <String>{
      for (final FileAttachment f in files)
        if (f.name != null && f.name!.trim().isNotEmpty) f.name!.trim(),
    };
    final List<String> extraAtRefs = <String>[
      for (final String ref in atRefs)
        if (!attachedNames.contains(ref) &&
            !attachedNames.contains(remoteArtifactBaseName(ref)))
          ref,
    ];
    final RemoteOpenFilePreview? effectiveOpener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    final List<BubbleContentSegment> segments = parseBubbleQuoteSegments(body);
    final bool hasQuotes = segments.any(
      (BubbleContentSegment s) => s is BubbleQuoteSegment,
    );
    final bool hasCapsules =
        images.isNotEmpty || files.isNotEmpty || extraAtRefs.isNotEmpty;
    // 朗读来源标识：会话 + 这一条自己的时间戳（乐观回显还没有序号，
    // 用时间戳保证同一条在重排后仍然认得出是「正在念的那条」）。
    final String readAloudSourceId = remoteReadAloudSourceId(
      sessionId,
      'u${timestamp?.microsecondsSinceEpoch ?? body.hashCode}',
    );

    Widget buildBodyContent() {
      if (body.isEmpty) return const SizedBox.shrink();
      final Widget bodyWidget = hasQuotes
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (int i = 0; i < segments.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: AppSpacing.xs),
                  switch (segments[i]) {
                    BubbleQuoteSegment(:final String quote) => InlineQuoteCard(
                      quote: quote,
                      onJumpToSource: onJumpToQuote == null
                          ? null
                          : () => onJumpToQuote!(quote),
                    ),
                    BubbleTextSegment(:final String text) => Text(
                      text,
                      style: PartnerTypography.chatBody(tokens),
                    ),
                  },
                ],
              ],
            )
          : Text(body, style: PartnerTypography.chatBody(tokens));
      return RemoteMessageSelection(
        text: body,
        onQuote: onQuote,
        onMore: () => unawaited(
          showRemoteMessageMoreSheet(
            context,
            text: body,
            timestamp: timestamp,
            onQuote: onQuote,
            readAloudSourceId: readAloudSourceId,
            readAloudSessionId: sessionId,
          ),
        ),
        readAloudSourceId: readAloudSourceId,
        readAloudSessionId: sessionId,
        child: bodyWidget,
      );
    }

    final Widget bubble = Align(
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: PartnerChatMetrics.remoteBubbleMaxWidthFor(
            MediaQuery.sizeOf(context).width,
          ),
        ),
        child: Container(
          decoration: smoothDecoration(
            color: tokens.bubbleUserBg,
            borderRadius: PartnerChatMetrics.messageBubbleBorderRadius(
              fromPartner: false,
              seamAbove: seamAbove,
              seamBelow: seamBelow,
            ),
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: PartnerChatMetrics.bubblePadH,
            vertical: PartnerChatMetrics.bubblePadV,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (body.isNotEmpty) buildBodyContent(),
              if (hasCapsules)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Wrap(
                    spacing: AppSpacing.xs,
                    runSpacing: AppSpacing.xs,
                    children: <Widget>[
                      for (final ImageAttachment image in images)
                        RemoteUserBubbleImage(
                          attachment: image,
                          loader: imageLoader,
                          initialBytes: localImageBytes[image.attachmentId],
                        ),
                      for (final FileAttachment file in files)
                        _RemoteFileCapsule(
                          key: ValueKey<String>(
                            'remote.user.file.${file.name ?? file.attachmentId ?? 'file'}',
                          ),
                          label:
                              scopedUploadDisplayName(file.name ?? '') ??
                              (file.name ?? '文件附件'),
                          onTap:
                              effectiveOpener == null ||
                                  (file.name ?? file.attachmentId ?? '').isEmpty
                              ? null
                              : () => _openPreview(
                                  context,
                                  file.name ?? file.attachmentId ?? '',
                                  file.name ?? '文件附件',
                                ),
                        ),
                      for (final String ref in extraAtRefs)
                        _RemoteFileCapsule(
                          key: ValueKey<String>('remote.user.at_file.$ref'),
                          label: formatRemoteCapsuleLabel(ref),
                          onTap: effectiveOpener == null
                              ? null
                              : () => _openPreview(
                                  context,
                                  ref,
                                  scopedUploadDisplayName(ref) ??
                                      remoteArtifactBaseName(ref),
                                ),
                        ),
                    ],
                  ),
                ),
              if (sending)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      ExcludeSemantics(
                        child: Icon(
                          AppIcons.clock,
                          size: AppIconSize.xxs,
                          color: tokens.textTertiary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Text(
                        '正在送出…',
                        style: TextStyle(
                          fontSize: PartnerTypography.label,
                          color: tokens.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    return bubble;
  }
}

class _RemoteFileCapsule extends StatelessWidget {
  const _RemoteFileCapsule({super.key, required this.label, this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Widget pill = AppPill(
      label: label,
      icon: AppIcons.fileText,
      tone: AppPillTone.primary,
    );
    if (onTap == null) return pill;
    return Semantics(
      button: true,
      label: '预览 $label',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: pill,
      ),
    );
  }
}

/// 助手消息：无框裸排，动作行恰好四项；流式期间由 [RemoteHeldSelectables] 延后选区注册；
/// 接入 Windows 反斜杠保护与五类 Markdown 路径直览；多版本时原地渲染 `< 1 / N >` 切换器。
class RemoteAssistantMessageCard extends StatelessWidget {
  const RemoteAssistantMessageCard({
    super.key,
    required this.item,
    required this.feedback,
    required this.onToggleFeedback,
    required this.onCopy,
    this.sessionId = '',
    this.hostId = '',
    this.cwd,
    this.onRegenerate,
    this.onQuote,
    this.onQuoteText,
    this.onFork,
    this.onOpenFilePreview,
    this.verifyBarePath,
    this.versionSelection,
    this.onSwitchReplyVersion,
  });

  final AssistantChatItem item;
  final MessageFeedback? feedback;
  final ValueChanged<FeedbackRating> onToggleFeedback;
  final VoidCallback onCopy;
  final String sessionId;
  final String hostId;
  final String? cwd;
  final VoidCallback? onRegenerate;
  final VoidCallback? onQuote;
  final ValueChanged<String>? onQuoteText;
  final VoidCallback? onFork;
  final RemoteOpenFilePreview? onOpenFilePreview;
  final Future<bool> Function(String path)? verifyBarePath;
  final RemoteReplyVersionSelection? versionSelection;
  final Future<void> Function(String sessionId)? onSwitchReplyVersion;

  Future<void> _handlePathTap(
    BuildContext context,
    String resolvedPath,
    String label, {
    required bool isBare,
  }) async {
    final RemoteOpenFilePreview? opener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    if (opener == null) return;
    if (isBare && verifyBarePath != null) {
      final bool exists = await verifyBarePath!(resolvedPath);
      if (!context.mounted) return;
      if (!exists) {
        AppToast.show(context, message: '未在电脑工作区找到 $label');
        return;
      }
    }
    await opener(
      context,
      RemoteFilePreviewRequest(
        sessionId: sessionId,
        hostId: hostId,
        path: resolvedPath,
        displayName: remoteArtifactBaseName(resolvedPath),
        label: label,
        mimeType: remoteArtifactMimeOf(resolvedPath),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final AssistantChatItem item = this.item;
    final bool hasReasoning = item.reasoning.trim().isNotEmpty;
    final bool hasText = item.text.trim().isNotEmpty;
    final TextStyle bodyStyle = PartnerTypography.chatBody(tokens);
    final GptMarkdownThemeData mdTheme = partnerMarkdownThemeData(
      context,
      bodyStyle,
    );
    final RemoteOpenFilePreview? effectiveOpener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    final String normalizedText = hasText
        ? normalizeRemoteWindowsMarkdownPaths(item.text)
        : '';
    final List<InlinePattern> pathPatterns =
        (!item.streaming && hasText && effectiveOpener != null)
        ? buildRemoteMarkdownPathPatterns(
            tokens: tokens,
            cwd: cwd,
            onTapPath:
                (String resolvedPath, String label, {required bool isBare}) =>
                    unawaited(
                      _handlePathTap(
                        context,
                        resolvedPath,
                        label,
                        isBare: isBare,
                      ),
                    ),
          )
        : const <InlinePattern>[];

    final ValueChanged<String>? effectiveQuoteText =
        onQuoteText ?? (onQuote == null ? null : (String _) => onQuote!());
    // 引用载荷：正文优先，纯非文本态（只有思考过程加工具卡）退到思考过程，
    // 保证流式期与无正文的一轮都还能把内容引用回输入框。
    final String quotePayload = hasText ? item.text : item.reasoning;
    final bool canQuote =
        effectiveQuoteText != null && quotePayload.trim().isNotEmpty;
    // 朗读来源标识：会话 + 这一条的唯一键（草稿态用 `d<attemptId>`，
    // 落定后换成 `a<seq>`，同一条在同一态里始终稳定）。
    final String readAloudSourceId = remoteReadAloudSourceId(
      sessionId,
      item.key,
    );

    final Widget card = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (hasReasoning) ...<Widget>[
          RemoteToolFoldCard(
            storageKey: 'remote_fold_reasoning:${item.key}',
            title: item.streaming ? '思考中' : '思考过程',
            icon: AppIcons.aiSpark,
            iconColor: item.streaming
                ? tokens.primaryText
                : tokens.textTertiary,
            quietStyle: true,
            child: RemoteMessageSelection(
              text: item.reasoning,
              live: item.streaming,
              onQuote: effectiveQuoteText,
              onMore: () => unawaited(
                showRemoteMessageMoreSheet(
                  context,
                  text: item.reasoning,
                  timestamp: item.time,
                  onQuote: effectiveQuoteText,
                  readAloudSourceId: '$readAloudSourceId:reasoning',
                  readAloudSessionId: sessionId,
                ),
              ),
              // 思考过程单独一个标识：念正文与念思考是两条不同的声音，
              // 共用标识会让「停止」按错对象。
              readAloudSourceId: '$readAloudSourceId:reasoning',
              readAloudSessionId: sessionId,
              child: Text(
                item.reasoning,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (hasText)
          RemoteMessageSelection(
            text: item.text,
            live: item.streaming,
            onQuote: effectiveQuoteText,
            onMore: () => unawaited(
              showRemoteMessageMoreSheet(
                context,
                text: item.text,
                timestamp: item.time,
                onQuote: effectiveQuoteText,
                readAloudSourceId: readAloudSourceId,
                readAloudSessionId: sessionId,
              ),
            ),
            readAloudSourceId: readAloudSourceId,
            readAloudSessionId: sessionId,
            child: GptMarkdownTheme(
              gptThemeData: mdTheme,
              child: PartnerRichMarkdown(
                data: normalizedText,
                style: bodyStyle,
                selectable: false,
                streaming: item.streaming,
                // 运行反馈只在折叠行与尾部一处，正文里不再挂竖线光标。
                showStreamingCursor: false,
                inlinePatterns: pathPatterns,
              ),
            ),
          ),
        // 正在增长时的唯一动效：尾部一个轻柔呼吸点，没有多余的字。
        if (item.streaming && hasText)
          RemoteStreamingTail(pulseToken: item.text.length),
        // 四项动作只在电脑确实允许分支的轮末出现：中间说明、工具之后的后续步骤、
        // 错误结束、未结束的轮次都不给这一行，免得点了才知道不行。
        if (!item.streaming &&
            onFork != null &&
            (hasText || hasReasoning || item.interrupted))
          _ReplyActions(
            byline: _ReplyByline(
              model: item.model,
              interrupted: item.interrupted,
              streaming: item.streaming,
            ),
            actions: [
              RemoteMiniIconButton(
                tooltip: '复制',
                icon: AppIcons.copy,
                size: _kReplyGlyph,
                onTap: item.streaming ? null : onCopy,
              ),
              RemoteMiniIconButton(
                tooltip: '重新回答',
                icon: AppIcons.refresh,
                size: _kReplyGlyph,
                onTap: item.streaming ? null : onRegenerate,
              ),
              RemoteMiniIconButton(
                tooltip: '引用',
                icon: AppIcons.quote,
                size: _kReplyGlyph,
                onTap: canQuote ? () => effectiveQuoteText(quotePayload) : null,
              ),
              RemoteMiniIconButton(
                tooltip: '分支',
                icon: AppIcons.gitBranch,
                size: _kReplyGlyph,
                onTap: item.streaming ? null : onFork,
              ),
            ],
          ),
        if (!item.streaming &&
            versionSelection != null &&
            versionSelection!.total > 1 &&
            onSwitchReplyVersion != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: RemoteReplyVersionSwitcher(
              selection: versionSelection!,
              onSwitch: onSwitchReplyVersion!,
            ),
          ),
      ],
    );
    return card;
  }
}

/// 原地多版本回复切换器 `< 1 / N >`。
class RemoteReplyVersionSwitcher extends StatelessWidget {
  const RemoteReplyVersionSwitcher({
    super.key,
    required this.selection,
    required this.onSwitch,
  });

  final RemoteReplyVersionSelection selection;
  final Future<void> Function(String sessionId) onSwitch;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      key: const ValueKey<String>('remote.reply.version_switcher'),
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        RemoteMiniIconButton(
          tooltip: '上一版本',
          icon: AppIcons.chevronLeft,
          onTap: selection.hasPrevious
              ? () => unawaited(onSwitch(selection.previous!.sessionId))
              : null,
        ),
        Text(
          '${selection.index + 1} / ${selection.total}',
          style: PartnerTypography.monoNum(
            tokens.textSecondary,
            size: PartnerTypography.label,
            weight: FontWeight.w500,
          ),
        ),
        RemoteMiniIconButton(
          tooltip: '下一版本',
          icon: AppIcons.chevronRight,
          onTap: selection.hasNext
              ? () => unawaited(onSwitch(selection.next!.sessionId))
              : null,
        ),
      ],
    );
  }
}

/// 动作行小图标钮：一律套最小触控目标，保证 48dp 可点。
///
/// [size] 只改图形本身，不动 48dp 触区：同组几个动作靠图形撑满触区来收拢留白，
/// 不靠缩触区换紧凑。
class RemoteMiniIconButton extends StatelessWidget {
  const RemoteMiniIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onTap,
    this.size = AppIconSize.sm,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return MinTouchTarget(
      tooltip: tooltip,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xs),
          child: Icon(
            icon,
            size: size,
            color: onTap == null
                ? tokens.textTertiary.withValues(alpha: 0.4)
                : tokens.textSecondary,
          ),
        ),
      ),
    );
  }
}
