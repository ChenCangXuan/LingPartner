part of 'partner_message_bubble.dart';

/// 流式临时气泡（W4 问题 C）。
///
/// 正文是**全量前缀**，每次回调整段替换，所以它不进消息列表——进了就会
/// 留下一串越来越长的重复气泡。终态一到（前缀置空）它自行消失，真正留在
/// 历史里的是终态那条。
class PartnerStreamingBubble extends StatelessWidget {
  const PartnerStreamingBubble({
    super.key,
    required this.message,
    required this.loadedPack,
    required this.labels,
    required this.screenWidth,
    this.contextMenuBuilder,
    this.onSelectionChanged,
    this.onQuote,
    this.onMore,
    this.onLinkTap,
    this.readAloudSourceId,
    this.readAloudSessionId,
  });

  /// 当前全量前缀（调用方按它临时构造一条 [PartnerMessage]）。
  final PartnerMessage message;

  /// 当前已加载的 pack。
  final LoadedPack? loadedPack;

  /// 语义标签来源。
  final PartnerPackManifest? labels;

  /// 气泡可用宽度。
  final double screenWidth;

  /// 长按菜单的挂载点（与终态气泡同一套）。
  final SelectableRegionContextMenuBuilder? contextMenuBuilder;

  /// 选区变化回调。
  final ValueChanged<SelectedContent?>? onSelectionChanged;

  final ValueChanged<String>? onQuote;
  final VoidCallback? onMore;
  final void Function(String url, String title)? onLinkTap;

  /// 长按菜单「朗读」的来源标识；为 `null` 时不出现该项。
  final String? readAloudSourceId;

  /// 朗读所属会话；切会话停播按它比对。
  final String? readAloudSessionId;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    // 同上：朗读/统一选择这条渲染路径同样要挡掉旧数据里的静默标记。
    final String displayText = stripTrailingSilentMarker(
      stripStatusBlocks(message.text),
    );
    final bool useUnifiedSelection = contextMenuBuilder == null;
    final Widget body = PartnerMarkdownBody(
      key: ValueKey<String>(
        'msg_body_${loadedPack?.assetRoot ?? ""}_${labels?.packId ?? ""}_${labels?.packVersion ?? ""}',
      ),
      text: displayText,
      messageKey: 'streaming',
      isStreaming: true,
      selectable: !useUnifiedSelection,
      emotionIds: projection.partnerEmotionIds(
        loadedPack: loadedPack,
        pack: labels,
      ),
      loaded: loadedPack,
      labels: labels,
      onSelectionChanged: useUnifiedSelection ? null : onSelectionChanged,
      contextMenuBuilder: useUnifiedSelection ? null : contextMenuBuilder,
      onLinkTap: onLinkTap,
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: PartnerChatMetrics.bubblePartnerMaxWidthFor(screenWidth),
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: PartnerChatMetrics.bubblePadH,
          vertical: PartnerChatMetrics.bubblePadV,
        ),
        decoration: smoothDecoration(
          color: tokens.bubblePartnerBg,
          radius: PartnerChatMetrics.bubbleRadius,
        ),
        child: useUnifiedSelection
            ? PartnerMessageSelection(
                text: displayText,
                live: true,
                onQuote: onQuote,
                onMore: onMore,
                readAloudSourceId: readAloudSourceId,
                readAloudSessionId: readAloudSessionId,
                child: body,
              )
            : body,
      ),
    );
  }
}
