part of 'desktop_history.dart';

String _period(DateTime at, DateTime now) {
  final day = DateUtils.isSameDay(at, now)
      ? '今天'
      : DateUtils.isSameDay(at, DateTime(now.year, now.month, now.day - 1))
      ? '昨天'
      : formatDetailedMessageTimestamp(at).split(' ').first;
  final time = switch (at.hour) {
    < 6 => '凌晨',
    < 12 => '上午',
    < 18 => '下午',
    _ => '晚上',
  };
  return '$day · $time';
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    super.key,
    required this.entry,
    required this.name,
    required this.pattern,
    required this.onOpen,
    this.period,
  });

  final _Entry entry;
  final String name;
  final RegExp? pattern;
  final String? period;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final meta = context.textTheme.bodySmall?.copyWith(
      color: colors.textSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (period case final label?) AppSectionLabel(label),
        Semantics(
          button: true,
          hint: '查看原文',
          child: InkWell(
            borderRadius: BorderRadius.circular(context.shape.radiusLg),
            hoverColor: colors.iconHoverBg,
            onTap: onOpen,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.s2_5,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                [
                                  entry.fromPartner ? name : '我',
                                  ?entry.state,
                                ].join('  ·  '),
                                style: meta?.copyWith(
                                  color: entry.fromPartner
                                      ? colors.primaryText
                                      : colors.textSecondary,
                                  fontWeight: FontWeight.w600,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: AppSpacing.sm),
                            Text(
                              formatMessageTimestamp(entry.at, now: entry.at),
                              style: meta,
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        _excerpt(context),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: colors.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  // 先截取命中位置附近的文字，再交给两行预览。长消息末尾的命中也能看见。
  Widget _excerpt(BuildContext context) {
    final text = entry.text;
    final match = pattern?.firstMatch(text);
    final style = context.textTheme.bodyMedium?.copyWith(
      color: context.tokenColors.textPrimary,
    );
    String compact(String s) => s.replaceAll(RegExp(r'\s+'), ' ');
    String head(String s) => compact(s.characters.take(120).toString());
    if (match == null) {
      return Text(
        head(text),
        style: style,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      );
    }
    final before = text
        .substring(0, match.start)
        .characters
        .takeLast(8)
        .toString();
    return Text.rich(
      TextSpan(
        children: [
          if (before.length < match.start) const TextSpan(text: '…'),
          TextSpan(text: compact(before)),
          TextSpan(
            text: head(match.group(0)!),
            style: TextStyle(
              backgroundColor: context.tokenColors.primaryTint2,
              fontWeight: FontWeight.w600,
            ),
          ),
          TextSpan(text: head(text.substring(match.end))),
        ],
      ),
      style: style,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}
