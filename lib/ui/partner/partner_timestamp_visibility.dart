part of 'partner_message_list.dart';

extension _TimestampAnchor on PartnerMessageListState {
  Widget _buildTimestampAnchor(
    BuildContext context, {
    required int index,
    required PartnerMessage message,
    required DateTime createdAt,
  }) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String key = _anchorKey(message);
    final MessageTimestampDetailLevel level =
        _timestampLevels[key] ?? MessageTimestampDetailLevel.compact;
    final DateTime? now = widget.timestampNowProvider?.call();
    final String label = formatTimestampForLevel(createdAt, level, now: now);
    final bool expanded = level != MessageTimestampDetailLevel.compact;
    final Duration switchDuration = MotionHelper.effectiveDuration(
      context,
      PartnerMessageListState._timestampSwitchDuration,
    );
    return Padding(
      padding: EdgeInsets.only(
        top: index > 0 ? AppSpacing.md : AppSpacing.xs,
        bottom: AppSpacing.sm,
      ),
      child: _PartnerTimestampVisibility(
        scroll: index == 0 && widget.quickOverlay
            ? widget.scrollController
            : null,
        child: Center(
          child: Semantics(
            button: true,
            label: '消息时间 $label，轻触切换详略，长按查看精确到秒',
            child: GestureDetector(
              key: ValueKey<String>('chat_timestamp_anchor_$index'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _toggleTimestampDetail(message),
              onLongPress: () => _toggleTimestampPrecise(message),
              child: AnimatedContainer(
                duration: switchDuration,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.xs,
                ),
                decoration: smoothDecoration(
                  color: expanded ? tokens.pillFilterBg : Colors.transparent,
                  borderRadius: AppRadius.borderFull,
                ),
                child: AnimatedSwitcher(
                  duration: switchDuration,
                  child: Text(
                    label,
                    key: ValueKey<String>('${level.name}_$label'),
                    style: PartnerTypography.monoNum(
                      expanded ? tokens.textSecondary : tokens.textTertiary,
                      size: PartnerTypography.label,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 首条消息的日期从名牌正下方开始。上滑后若继续居中显示，名牌会把
/// 日期截成两段。单独淡出这行字，保留其高度和原来的正文渐隐。
class _PartnerTimestampVisibility extends StatelessWidget {
  const _PartnerTimestampVisibility({
    required this.scroll,
    required this.child,
  });

  final ScrollController? scroll;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final controller = scroll;
    if (controller == null) return child;
    return AnimatedBuilder(
      animation: controller,
      child: child,
      builder: (context, child) {
        final position = controller.positions.length == 1
            ? controller.position
            : null;
        final offset = position != null && position.hasPixels
            ? position.pixels
            : 0.0;
        final opacity =
            1 - ((offset - AppSpacing.xs) / AppSpacing.md).clamp(0.0, 1.0);
        return IgnorePointer(
          ignoring: opacity == 0,
          child: Opacity(opacity: opacity, child: child),
        );
      },
    );
  }
}
