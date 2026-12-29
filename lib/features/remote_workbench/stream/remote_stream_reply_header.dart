part of 'remote_stream_bubbles.dart';

/// 固定留出真实点击面积，不让左右两项在扩展命中区互相抢手势。
/// 屏幕够宽时签名和动作共用一行；窄屏、大字优先状态和四个操作。
class _ReplyActions extends StatelessWidget {
  const _ReplyActions({required this.byline, required this.actions});
  final Widget byline;
  final List<Widget> actions;

  /// 一行放不下就均分成几行：四个动作在极窄屏排成 2+2，不留孤零零的一个。
  List<List<Widget>> _rows(double maxWidth, double side) {
    final int fit = (maxWidth / side)
        .floor()
        .clamp(1, actions.length)
        .toInt();
    final int rowCount = (actions.length / fit).ceil();
    final int perRow = (actions.length / rowCount).ceil();
    return <List<Widget>>[
      for (int i = 0; i < actions.length; i += perRow)
        actions.sublist(i, math.min(i + perRow, actions.length)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    const side = PartnerTheme.sizeTouchTarget;
    // 触区是 48 的方块，图形自己撑到 24：四个连排时图形边缘只剩 24 的留白，
    // 再紧就得缩触区、让相邻两项抢手势。留白用一块同色的圆石底托住，
    // 四键读成一个整体，而不是四团各自漂着的空白。
    Widget group(double maxWidth) => DecoratedBox(
      decoration: BoxDecoration(
        color: context.tokenColors.surfaceSunken,
        borderRadius: BorderRadius.circular(PartnerTheme.sizeTouchTarget / 2),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            for (final List<Widget> row in _rows(maxWidth, side))
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (final Widget action in row)
                    SizedBox.square(dimension: side, child: action),
                ],
              ),
          ],
        ),
      ),
    );
    return LayoutBuilder(
      builder: (context, box) {
        final reserve =
            MediaQuery.textScalerOf(context).scale(PartnerTypography.caption) *
                3 +
            RemoteEditorialTokens.noteGap;
        if (box.maxWidth < side * actions.length + reserve) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [byline, group(box.maxWidth)],
          );
        }
        return Row(
          children: [
            Expanded(child: byline),
            group(side * actions.length),
          ],
        );
      },
    );
  }
}

/// 操作行内仅占剩余空间；中断优先于增量，保留原始模型全名的可读语义。
class _ReplyByline extends StatelessWidget {
  const _ReplyByline({
    required this.model,
    required this.interrupted,
    required this.streaming,
  });
  final String? model;
  final bool interrupted;
  final bool streaming;
  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final state = interrupted
        ? '已中断'
        : streaming
        ? '生成中'
        : null;
    final title = model?.trim() ?? '';
    if (state == null && title.isEmpty) return const SizedBox.shrink();
    final style = RemoteEditorialTokens(tokens).note;
    return Row(
      children: [
        if (state != null) ...[
          Text(
            state,
            maxLines: 1,
            style: style.copyWith(
              color: tokens.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: RemoteEditorialTokens.noteGap),
        ],
        if (title.isNotEmpty)
          Expanded(
            child: Tooltip(
              message: title,
              excludeFromSemantics: true,
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
          ),
      ],
    );
  }
}
