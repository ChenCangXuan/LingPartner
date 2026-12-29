part of 'desktop_tool_conversation.dart';

extension _Reading on _SessionState {
  Widget _history() {
    final lines = _port.lines;
    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollMetricsNotification>(
          onNotification: (event) {
            if (event.depth == 0 && _scroll.hasClients) {
              _reading.onListMetrics(_scroll.position);
            }
            return false;
          },
          child: SelectionArea(
            contextMenuBuilder: AppTextSelectionMenu.region,
            child: CustomScrollView(
              key: const ValueKey('desktop.tool.history'),
              controller: _scroll,
              slivers: [
                if (lines.isEmpty && _asks.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Text(
                        !_connected
                            ? '暂无可查看的记录'
                            : _port.running
                            ? '等待${widget.name}返回进展'
                            : '还没有会话记录',
                        style: PartnerTypography.emptyDescription(
                          context.tokenColors.textSecondary,
                        ),
                      ),
                    ),
                  ),
                SliverList.builder(
                  itemCount: lines.length,
                  itemBuilder: (context, index) {
                    final line = lines[index];
                    final joined =
                        index > 0 && lines[index - 1].speaker == line.speaker;
                    return Padding(
                      padding: EdgeInsets.only(
                        top: joined ? AppSpacing.s1_5 : AppSpacing.lg,
                      ),
                      child: _Line(
                        line: line,
                        joined: joined,
                        name: widget.name,
                      ),
                    );
                  },
                ),
                SliverList.list(
                  children: [
                    for (final ask in _asks.values)
                      _RequestCard(
                        key: ObjectKey(ask),
                        name: widget.name,
                        ask: ask,
                        port: _port,
                        connected: _connected && widget.readOnlyReason == null,
                        beforeSubmit: widget.beforeSubmit,
                        current: () =>
                            widget.readOnlyReason == null && _current(ask),
                      ),
                  ],
                ),
                if (lines.isNotEmpty || _asks.isNotEmpty)
                  const SliverToBoxAdapter(
                    child: SizedBox(height: AppSpacing.md),
                  ),
              ],
            ),
          ),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          child: ValueListenableBuilder(
            valueListenable: _away,
            builder: (context, visible, _) => PartnerScrollToBottomButton(
              visible: visible,
              onTap: _reading.scrollToBottom,
            ),
          ),
        ),
      ],
    );
  }
}

/// 用户用原有气泡。执行端署工具名，输出与异常按原文展示，不赋予伙伴身份。
class _Line extends StatelessWidget {
  const _Line({required this.line, required this.name, required this.joined});
  final WorkToolLine line;
  final String name;
  final bool joined;

  Widget _body(BuildContext context) {
    final text = line.text;
    final style = PartnerTypography.chatBodyStyle(
      context.tokenColors.textPrimary,
    );
    // 格式化较长的答复和代码块。外部图片标记保留原文，阅读不会触发取图。
    if (text.contains('![') ||
        text.contains('<') ||
        !(text.contains('\n') || text.contains('`') || text.contains('**'))) {
      return Text(text, style: style);
    }
    return partnerRichMarkdownText(context, text, style: style);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final type = context.textTheme;
    switch (line.speaker) {
      case WorkToolSpeaker.user:
        return Align(
          alignment: Alignment.centerRight,
          child: LayoutBuilder(
            builder: (context, box) => Container(
              constraints: BoxConstraints(
                maxWidth: PartnerChatMetrics.bubbleMaxWidthFor(box.maxWidth)
                    .clamp(0.0, box.maxWidth),
              ),
              decoration: BoxDecoration(
                color: c.bubbleUserBg,
                borderRadius: PartnerChatMetrics.messageBubbleBorderRadius(
                  fromPartner: false,
                  seamAbove: joined,
                ),
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: PartnerChatMetrics.bubblePadH,
                vertical: PartnerChatMetrics.bubblePadV,
              ),
              child: Semantics(
                label: '你',
                child: Text(line.text, style: PartnerTypography.chatBody(c)),
              ),
            ),
          ),
        );
      case WorkToolSpeaker.assistant:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!joined) ...[
              Row(
                children: [
                  Icon(
                    AppIcons.terminal,
                    size: AppIconSize.sm,
                    color: c.primaryText,
                  ),
                  const SizedBox(width: AppSpacing.s1_5),
                  Expanded(
                    child: Text(
                      name,
                      style: type.labelMedium?.copyWith(
                        color: c.primaryText,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
            ],
            _body(context),
          ],
        );
      case WorkToolSpeaker.tool:
      case WorkToolSpeaker.failure:
      case WorkToolSpeaker.notice:
        final failed = line.speaker == WorkToolSpeaker.failure;
        final output = line.speaker == WorkToolSpeaker.tool;
        final color = failed ? c.statusError : c.textSecondary;
        return Container(
          decoration: BoxDecoration(
            color: failed
                ? c.statusErrorTint
                : output
                ? c.surfaceSunken
                : null,
            borderRadius: BorderRadius.circular(context.shape.radiusMd),
          ),
          padding: output || failed
              ? const EdgeInsets.all(AppSpacing.md)
              : EdgeInsets.zero,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                failed
                    ? AppIcons.error
                    : output
                    ? AppIcons.workspaceTerminal
                    : AppIcons.info,
                semanticLabel: failed
                    ? '执行失败'
                    : output
                    ? '工具输出'
                    : '提示',
                color: color,
                size: AppIconSize.sm,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  line.text,
                  style: output
                      ? type.bodySmall?.copyWith(
                          fontFamily: PartnerTypography.fontFamilyMono,
                          fontFamilyFallback:
                              PartnerTypography.fontFamilyFallbackMono,
                          color: color,
                          height: PartnerLayout.rowLeading,
                        )
                      : type.bodyMedium?.copyWith(color: color),
                ),
              ),
            ],
          ),
        );
    }
  }
}
