/// 对话页的一条消息气泡（P3 笔 5a 从页面拆出）。
///
/// 只做渲染：确认卡与工作线状态条通过回调上抛，长按菜单的入口
/// （[PartnerMarkdownBody] 的 `contextMenuBuilder`）由调用方给，
/// 因为「哪条消息被选中、是否改用系统工具条」是页面级单例状态。
library;

import 'package:flutter/material.dart';

import 'partner_chat_files.dart';

import 'package:flutter/rendering.dart' show SelectedContent;

import '../../core/extensions/context_extension.dart';
import '../../core/partner/pack_manifest.dart' show PartnerPackManifest;
import '../../core/partner/present_result.dart';
import '../../core/partner/session_entry_projection.dart' as projection;
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/cockpit_tokens.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../present/pack_loader.dart' show LoadedPack;
import '../../router/status_tag.dart' show stripStatusBlocks;
import '../../router/text_sanitize.dart' show stripTrailingSilentMarker;
import '../../widgets/common/confirm_card_view.dart';
import 'partner_todo_preview.dart' show PartnerTodoEdit;
import '../../widgets/common/day_index.dart';
import '../../widgets/common/inline_quote_card.dart';
import '../../widgets/common/story_art.dart';
import '../../widgets/common/story_art_scope.dart';
import '../partner_write_flow.dart' show ConfirmCardPhase, ConfirmCardState;
import 'partner_present_cards.dart';
import 'partner_chat_view_models.dart';
import 'partner_context_anchor.dart';
import 'partner_collection.dart';
import 'partner_delivery_message.dart';
import 'partner_mixed_delivery.dart';
import 'partner_image_preview_page.dart';
import 'partner_markdown_body.dart';
import 'partner_message_list.dart' show PartnerMessageHighlightScope;
import 'partner_message_selection.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'partner_message_receipts.dart';
part 'partner_streaming_bubble.dart';

/// 一条对话气泡（2026-11-22 W2，方案 §3.3）。
///
/// 圆角是**按接缝收**的：同一方连发时，相邻两条之间那一侧只留
/// [PartnerChatMetrics.bubbleSeamRadius]（8），其余三边仍是常规 20——
/// 视觉上连成一段话。伙伴气泡收左侧，用户气泡镜像到右侧。
///
/// 参数里没有「选中的文字」：选区归属与原生工具条开关是页面级单例，
/// 页面把它包进 contextMenuBuilder 一起传下来，长按那一刻现读，
/// 不在气泡里另存一份。
class PartnerMessageBubble extends StatelessWidget {
  const PartnerMessageBubble({
    super.key,
    required this.message,
    required this.loadedPack,
    required this.labels,
    required this.screenWidth,
    required this.onConfirmCard,
    required this.onCancelCard,
    this.onSized,
    this.onTapContextAnchor,
    this.onOpenResult,
    this.openCollection,
    this.openRemoteCollection,
    this.canOpenCollection,
    this.receiptAction,
    this.todoEdit,
    this.seamAbove = false,
    this.seamBelow = false,
    this.contextMenuBuilder,
    this.onSelectionChanged,
    this.onQuote,
    this.onJumpToQuotedMessage,
    this.onMore,
    this.onLinkTap,
    this.highlighted = false,
    this.readAloudSourceId,
    this.readAloudSessionId,
  });

  /// 这一条消息。
  final PartnerMessage message;

  /// 当前已加载的 pack（表情字形拿路径）。
  final LoadedPack? loadedPack;

  /// 语义标签来源（表情字形的无障碍标签）。
  final PartnerPackManifest? labels;

  /// 气泡可用宽度（快捷浮窗下要扣掉两侧留白并封顶）。
  final double screenWidth;

  /// 确认卡的两个动作（实现留在页面）。
  final ValueChanged<String> onConfirmCard;
  final ValueChanged<String> onCancelCard;
  final PartnerTodoEdit? todoEdit;

  /// 布局变化后的可选补滚钩子。
  final VoidCallback? onSized;

  /// 点击消息内嵌事项引用头回调。
  final ValueChanged<PartnerContextAnchor>? onTapContextAnchor;
  final ValueChanged<PresentResult>? onOpenResult;
  final CollectionOpen? openCollection;
  final RemoteCollectionOpen? openRemoteCollection;
  final bool Function(CollectionOriginal)? canOpenCollection;
  final Widget? receiptAction;

  /// 上一条是否同方（同方则该侧圆角收成接缝档）。
  final bool seamAbove;

  /// 下一条是否同方。
  final bool seamBelow;

  /// 长按菜单的挂载点（页面给，见类注释）。
  final SelectableRegionContextMenuBuilder? contextMenuBuilder;

  /// 选区变化回调（页面据此记「这段字属于哪条消息」）。
  final ValueChanged<SelectedContent?>? onSelectionChanged;

  /// 合一浮动菜单「引用」回调（插入蓝色内联引用芯片）。
  final ValueChanged<String>? onQuote;

  /// 气泡内联引用卡「定位原消息」回调：传出被引用的原文片段。
  ///
  /// 整条回复已退役（统一为引用），它只承载「点引用卡滚回被引原消息」。
  final ValueChanged<String>? onJumpToQuotedMessage;

  /// 浮动菜单「更多」回调。
  final VoidCallback? onMore;

  /// 点击 Markdown 链接回调。
  final void Function(String url, String title)? onLinkTap;

  /// 定位滚回后的短暂呼吸高亮态。
  final bool highlighted;

  /// 长按菜单「朗读」的来源标识；为 `null` 时不出现该项。
  final String? readAloudSourceId;

  /// 朗读所属会话；切会话停播按它比对。
  final String? readAloudSessionId;

  @override
  Widget build(BuildContext context) {
    if (message case final PartnerDeliveryMessage group) {
      return _mixedDelivery(group);
    }
    final bool fromPartner = message.fromPartner;
    final PartnerTokenColors tokens = context.tokenColors;
    final double bubbleMaxWidth = fromPartner
        ? PartnerChatMetrics.bubblePartnerMaxWidthFor(screenWidth)
        : PartnerChatMetrics.bubbleMaxWidthFor(screenWidth);
    // 显示层兜底：历史里已经落库的正文可能带着模型追加的 `[[SILENT]]` 尾巴，
    // 落库侧已经拦住了新数据，这一道只管把旧脏数据也显示干净。
    final String displayText = stripTrailingSilentMarker(
      stripStatusBlocks(message.text),
    );
    final PartnerContextAnchor? anchor = message.contextAnchor;
    final results = message.presented;
    final desktopReceipt =
        onTapContextAnchor != null &&
        results.isNotEmpty &&
        results.every((item) => item.source == PresentSource.desktop);
    final ValueChanged<PresentResult>? open =
        onOpenResult ??
        (desktopReceipt
            ? (item) => _openDesktopResult(item, onTapContextAnchor!)
            : null);
    final present = open != null && results.isNotEmpty;
    final cards = message.effectiveCards;
    final collection =
        fromPartner &&
            cards.isEmpty &&
            results.isEmpty &&
            message.attachments.isEmpty &&
            anchor == null
        ? message.collection
        : null;
    // 一条清单只需要一个底面。暂停后保留原来的阅读列和状态，
    // 有其他正文、附件或提案时仍按普通消息顺序展示。
    final batch = cards.length == 1 ? cards.single.todoBatch : null;
    final listOnly =
        fromPartner &&
        batch != null &&
        (cards.single.phase == ConfirmCardPhase.pending ||
            cards.single.phase == ConfirmCardPhase.confirming) &&
        anchor == null &&
        message.attachments.isEmpty &&
        !present;
    final taskReceipt =
        fromPartner &&
        present &&
        displayText.trim().isNotEmpty &&
        cards.isEmpty &&
        anchor == null &&
        message.attachments.isEmpty &&
        results.every(
          (item) =>
              item.kind == PresentKind.task &&
              item.available &&
              item.source != PresentSource.phone,
        );
    final bool isHighlighted =
        highlighted ||
        PartnerMessageHighlightScope.isHighlighted(
          context,
          message.stableTimestampKey,
        );
    final BorderRadius bubbleBorderRadius =
        PartnerChatMetrics.messageBubbleBorderRadius(
          fromPartner: fromPartner,
          seamAbove: seamAbove,
          seamBelow: seamBelow,
        );
    final Widget bubbleBox = Align(
      alignment: fromPartner ? Alignment.centerLeft : Alignment.centerRight,
      child: Container(
        constraints: BoxConstraints(maxWidth: bubbleMaxWidth),
        padding: taskReceipt || collection != null
            ? EdgeInsets.zero
            : const EdgeInsets.symmetric(
                horizontal: PartnerChatMetrics.bubblePadH,
                vertical: PartnerChatMetrics.bubblePadV,
              ),
        decoration: smoothDecoration(
          color: taskReceipt || collection != null
              ? Colors.transparent
              : fromPartner
              ? tokens.bubblePartnerBg
              : tokens.bubbleUserBg,
          borderRadius: bubbleBorderRadius,
          borderColor: isHighlighted ? tokens.chartAccentBlue : null,
          borderWidth: isHighlighted ? 2.0 : 0.0,
          shadows: isHighlighted
              ? <BoxShadow>[
                  BoxShadow(
                    color: tokens.chartAccentBlue.withValues(alpha: 0.24),
                    blurRadius: 14,
                    spreadRadius: 1,
                  ),
                ]
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (anchor != null &&
                !(desktopReceipt &&
                    results.any((r) => r.id == anchor.targetId)))
              _buildContextAnchorHeader(
                context,
                tokens,
                anchor,
                hasFollowingContent:
                    message.attachments.isNotEmpty ||
                    displayText.trim().isNotEmpty,
              ),
            if (message.attachments.isNotEmpty)
              _buildAttachments(context, tokens),
            if (collection != null)
              collectionCard(
                collection,
                onConfirmCard,
                onCancelCard,
                canOpenCollection,
                openCollection,
                openRemoteCollection,
              )
            else if (taskReceipt)
              Row(
                children: [
                  Icon(
                    AppIcons.checkCircleBold,
                    size: AppIconSize.md,
                    color: tokens.statusSuccess,
                  ),
                  const SizedBox(width: AppSpacing.s1_5),
                  Expanded(child: _buildBody(context, text: displayText)),
                  ?receiptAction,
                ],
              )
            else if (receiptAction case final action?)
              Row(
                children: [
                  Expanded(child: _buildBody(context, text: displayText)),
                  action,
                ],
              )
            else if (displayText.trim().isNotEmpty ||
                !listOnly && message.attachments.isEmpty)
              _buildBody(context, text: displayText),
            if (open != null && results.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.sm),
                child: PartnerPresentCards(
                  results: results,
                  onOpen: open,
                  failed: _unfinishedCount(cards),
                  receiptInHeading: taskReceipt,
                ),
              ),
            for (final ConfirmCardState card in cards)
              if (!present ||
                  card.results.isEmpty ||
                  card.phase != ConfirmCardPhase.committed)
                Padding(
                  padding: listOnly
                      ? EdgeInsets.zero
                      : const EdgeInsets.only(top: AppSpacing.sm),
                  child: ConfirmCardView(
                    embedded: listOnly,
                    edit: message.effectiveCards.length == 1 ? todoEdit : null,
                    card: card,
                    onConfirm: () => onConfirmCard(card.planId),
                    onCancel: () => onCancelCard(card.planId),
                  ),
                ),
          ],
        ),
      ),
    );
    final delivery = message.workFiles;
    if (delivery == null || !fromPartner) return bubbleBox;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        bubbleBox,
        PartnerChatFiles(key: ValueKey(delivery), delivery: delivery),
      ],
    );
  }

  Widget _buildContextAnchorHeader(
    BuildContext context,
    PartnerTokenColors tokens,
    PartnerContextAnchor anchor, {
    required bool hasFollowingContent,
  }) {
    final BorderRadius headerRadius = BorderRadius.circular(
      ContextAnchorChipTokens.inlineBubbleRadius,
    );
    final BorderRadius barRadius = BorderRadius.circular(
      ContextAnchorChipTokens.accentBarRadius,
    );
    final plain = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(
          width: ContextAnchorChipTokens.accentBarWidth,
          height: ContextAnchorChipTokens.accentBarHeight,
          decoration: BoxDecoration(
            color: tokens.primary,
            borderRadius: barRadius,
          ),
        ),
        const SizedBox(width: ContextAnchorChipTokens.gap),
        Flexible(
          child: Text(
            '${anchor.badgeLabel} · ${anchor.title}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              fontWeight: FontWeight.w500,
              color: tokens.textSecondary,
            ),
          ),
        ),
      ],
    );
    final Widget header = Container(
      padding: const EdgeInsets.symmetric(
        horizontal: ContextAnchorChipTokens.inlinePadH,
        vertical: ContextAnchorChipTokens.inlinePadV,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard.withValues(alpha: 0.72),
        borderRadius: headerRadius,
        borderColor: tokens.borderHairline,
        borderWidth: ContextAnchorChipTokens.borderWidth,
      ),
      child:
          anchor.kind == PartnerContextAnchorKind.task &&
              onTapContextAnchor != null &&
              message.createdAt != null
          ? _taskReference(anchor, tokens, plain)
          : plain,
    );
    return Padding(
      padding: EdgeInsets.only(
        bottom: hasFollowingContent ? AppSpacing.xs : AppSpacing.none,
      ),
      child: GestureDetector(
        key: ValueKey<String>('bubble_context_anchor_${anchor.targetId}'),
        onTap: onTapContextAnchor == null
            ? null
            : () => onTapContextAnchor!(anchor),
        child: header,
      ),
    );
  }

  Widget _taskReference(
    PartnerContextAnchor anchor,
    PartnerTokenColors tokens,
    Widget plain,
  ) {
    final scope = StoryArtScope.shared;
    return ListenableBuilder(
      listenable: scope,
      child: plain,
      builder: (context, child) {
        final task = scope.taskFor(context, anchor.targetId);
        if (task == null ||
            anchor.title != task.title ||
            message.createdAt!.isBefore(task.createdAt)) {
          return child!;
        }
        final when = task.plannedStart!.toLocal();
        final title = PartnerTypography.cardTitle(
          tokens,
          size: PartnerTypography.bodySmall,
        );
        final String statusText = task.status == 'completed' ? '已完成' : '待完成';
        final time =
            '${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}';
        final caption = PartnerTypography.monoNum(
          tokens.textSecondary,
          size: PartnerTypography.caption,
        );
        return LayoutBuilder(
          builder: (context, box) {
            final room =
                box.maxWidth - AppSpacing.xxl - AppSpacing.sm - AppIconSize.sm;
            final withImage = room - StoryArt.quoteSize.width - AppSpacing.sm;
            // 为时刻保留五个字位，避免字体加载后同一引用在两种日期排版间跳动。
            final timeColumn =
                MediaQuery.textScalerOf(context)
                    .scale(PartnerTypography.caption) *
                time.length;
            if (room < timeColumn ||
                !StoryArtScope.fits(context, time, caption, room) ||
                !StoryArtScope.fits(context, anchor.title, title, room) ||
                !StoryArtScope.fits(context, statusText, caption, room)) {
              return Semantics(
                label: anchor.badgeLabel,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(anchor.title, style: title),
                    Text('${when.month}月${when.day}日', style: caption),
                    Text(time, style: caption),
                    Text(statusText, style: caption),
                  ],
                ),
              );
            }
            final motif = scope.weekArt(context, task);
            final draw =
                motif != null &&
                StoryArtScope.fits(context, anchor.title, title, withImage) &&
                StoryArtScope.fits(context, time, caption, withImage) &&
                StoryArtScope.fits(context, statusText, caption, withImage);
            return Semantics(
              label: anchor.badgeLabel,
              child: Row(
                children: [
                  SizedBox(
                    width: AppSpacing.xxl,
                    child: DayIndex(
                      date: when,
                      layout: DayIndexLayout.checklist,
                      foreground: tokens.textPrimary,
                      caption: '${when.month}月',
                      captionStyle: caption,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          anchor.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: title,
                        ),
                        Text(time, style: caption),
                        Text(statusText, style: caption),
                      ],
                    ),
                  ),
                  if (draw) ...[
                    const SizedBox(width: AppSpacing.sm),
                    SizedBox.fromSize(
                      size: StoryArt.quoteSize,
                      child: StoryArt(motif),
                    ),
                  ],
                  Icon(
                    AppIcons.chevronRight,
                    color: tokens.textTertiary,
                    size: AppIconSize.sm,
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required String text,
    bool streaming = false,
  }) {
    final String stableMessageKey = streaming
        ? 'streaming'
        : '${message.createdAt?.microsecondsSinceEpoch ?? 0}:${message.fromPartner}:${message.kind.name}';
    final bool useUnifiedSelection = contextMenuBuilder == null;
    final Set<String> emotionIds = projection.partnerEmotionIds(
      loadedPack: loadedPack,
      pack: labels,
    );

    Widget buildMarkdownSegment(String segmentText, {String suffix = ''}) {
      return PartnerMarkdownBody(
        key: ValueKey<String>(
          'msg_body_${loadedPack?.assetRoot ?? ""}_${labels?.packId ?? ""}_${labels?.packVersion ?? ""}$suffix',
        ),
        text: segmentText,
        messageKey: '$stableMessageKey$suffix',
        isStreaming: streaming,
        selectable: !useUnifiedSelection,
        emotionIds: emotionIds,
        loaded: loadedPack,
        labels: labels,
        onSelectionChanged: useUnifiedSelection ? null : onSelectionChanged,
        contextMenuBuilder: useUnifiedSelection ? null : contextMenuBuilder,
        onLinkTap: onLinkTap,
      );
    }

    Widget content;
    if (!message.fromPartner) {
      final List<BubbleContentSegment> segments = parseBubbleQuoteSegments(
        text,
      );
      final bool hasInlineQuote = segments.any(
        (BubbleContentSegment s) => s is BubbleQuoteSegment,
      );
      if (hasInlineQuote) {
        content = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (int i = 0; i < segments.length; i++)
              Padding(
                padding: EdgeInsets.only(
                  top: i == 0 ? AppSpacing.none : AppSpacing.xs,
                ),
                child: switch (segments[i]) {
                  BubbleQuoteSegment(:final String quote) =>
                    SelectionContainer.disabled(
                      // 伙伴对话页轻点即滚回并高亮被引原消息，不再插入「引用原文」弹窗。
                      child: InlineQuoteCard(
                        quote: quote,
                        onTap: onJumpToQuotedMessage == null
                            ? null
                            : () => onJumpToQuotedMessage!(quote),
                      ),
                    ),
                  BubbleTextSegment(:final String text) => buildMarkdownSegment(
                    text,
                    suffix: '_seg_$i',
                  ),
                },
              ),
          ],
        );
      } else {
        content = buildMarkdownSegment(text);
      }
    } else {
      content = buildMarkdownSegment(text);
    }

    if (!useUnifiedSelection) return content;
    return PartnerMessageSelection(
      text: text,
      live: streaming,
      onQuote: onQuote,
      onMore: onMore,
      readAloudSourceId: readAloudSourceId,
      readAloudSessionId: readAloudSessionId,
      child: content,
    );
  }

  Widget _buildAttachments(BuildContext context, PartnerTokenColors tokens) {
    final List<PartnerPreviewImage> previewImages = <PartnerPreviewImage>[
      for (final PartnerMessageAttachment att in message.attachments)
        if (att.isImage && att.bytes != null)
          PartnerPreviewImage(bytes: att.bytes!, name: att.name),
    ];
    int imageCursor = 0;
    return Padding(
      padding: EdgeInsets.only(
        bottom: message.text.trim().isNotEmpty ? AppSpacing.xs : 0,
      ),
      child: Wrap(
        spacing: AppSpacing.xs,
        runSpacing: AppSpacing.xs,
        children: <Widget>[
          for (final PartnerMessageAttachment att in message.attachments)
            if (att.isImage && att.bytes != null)
              Builder(
                builder: (BuildContext itemContext) {
                  final int previewIndex = imageCursor++;
                  return GestureDetector(
                    onTap: () => PartnerImagePreviewPage.open(
                      itemContext,
                      images: previewImages,
                      initialIndex: previewIndex,
                    ),
                    child: ClipSmoothRect(
                      borderRadius: BorderRadius.circular(AppRadius.panelLg),
                      child: Image.memory(
                        att.bytes!,
                        width: PartnerChatMetrics.bubbleImagePreviewSize,
                        height: PartnerChatMetrics.bubbleImagePreviewSize,
                        fit: BoxFit.cover,
                        cacheWidth:
                            (PartnerChatMetrics.bubbleImagePreviewSize * 3)
                                .round(),
                      ),
                    ),
                  );
                },
              )
            else
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.xs,
                ),
                decoration: smoothDecoration(
                  color: tokens.surfaceRaised.withValues(alpha: 0.72),
                  radius: AppRadius.sm,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      AppIcons.fileText,
                      size: AppIconSize.sm,
                      color: tokens.textSecondary,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: PartnerChatMetrics.bubbleFileNameMaxWidth,
                      ),
                      child: Text(
                        att.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: tokens.bubbleTextPrimary),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}
