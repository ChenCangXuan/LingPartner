/// 会话详情：执行轨迹标签、单轮轨迹卡与比例时间条。
part of '../remote_session_detail_page.dart';

extension _RemoteSessionDetailTraceTab on _RemoteSessionDetailPageState {
  Widget _buildTraceTab({required ValueChanged<TraceSpan> onOpenSpan}) {
    final List<TurnTrace> turns = widget.transcript.turns;
    if (turns.isEmpty) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.activity,
        title: '暂无执行轨迹',
        description: '对话开始后，每一轮模型思考、工具耗时与用量都会汇总在这里',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      itemCount: turns.length,
      separatorBuilder: (_, _) => const RemoteDivider(),
      itemBuilder: (BuildContext context, int index) {
        final TurnTrace turn = turns[turns.length - 1 - index];
        return _TurnTraceCard(turn: turn, onOpenSpan: onOpenSpan);
      },
    );
  }
}

/// 单轮执行轨迹卡：可折叠，含比例时间条与可下钻的单步列表。
class _TurnTraceCard extends StatefulWidget {
  const _TurnTraceCard({required this.turn, required this.onOpenSpan});

  final TurnTrace turn;
  final void Function(TraceSpan span) onOpenSpan;

  @override
  State<_TurnTraceCard> createState() => _TurnTraceCardState();
}

class _TurnTraceCardState extends State<_TurnTraceCard> {
  bool _expanded = true;

  String _formatDuration(Duration? d) {
    if (d == null) return '进行中';
    if (d.inMilliseconds < 1000) return '${d.inMilliseconds}ms';
    return '${(d.inMilliseconds / 1000).toStringAsFixed(1)}s';
  }

  String _buildCopyText() {
    final StringBuffer buffer = StringBuffer();
    buffer.writeln('第 ${widget.turn.turn} 轮执行');
    for (final TraceSpan span in widget.turn.spans) {
      buffer.writeln(
        '- ${_spanTitle(span)} · ${_formatDuration(span.duration)}',
      );
    }
    return buffer.toString();
  }

  static String _spanTitle(TraceSpan span) {
    return switch (span.kind) {
      TraceKind.model => '模型推理${span.model == null ? '' : ' · ${span.model}'}',
      TraceKind.tool => span.toolName ?? '工具执行',
      TraceKind.approval => '等待执行确认',
      TraceKind.question => '等待补充回答',
    };
  }

  /// 按轮次时长把各步画成比例段；模型步拆为首字与解码两段。
  List<_TimeSegment> _timeSegments(TurnTrace turn) {
    final DateTime start = turn.start;
    DateTime end = turn.end ?? DateTime.now();
    for (final TraceSpan span in turn.spans) {
      final DateTime? spanEnd = span.end;
      if (spanEnd != null && spanEnd.isAfter(end)) end = spanEnd;
    }
    final int totalMs = end.difference(start).inMilliseconds;
    if (totalMs <= 0) return const <_TimeSegment>[];
    final List<_TimeSegment> segments = <_TimeSegment>[];
    for (final TraceSpan span in turn.spans) {
      final int from = span.start.difference(start).inMilliseconds;
      final int to = (span.end ?? end).difference(start).inMilliseconds;
      if (span.kind == TraceKind.model && span.firstToken != null) {
        final int firstToken = span.firstToken!
            .difference(start)
            .inMilliseconds;
        segments.add(
          _TimeSegment(
            startFraction: from / totalMs,
            widthFraction: (firstToken - from) / totalMs,
            kind: span.kind,
          ),
        );
        segments.add(
          _TimeSegment(
            startFraction: firstToken / totalMs,
            widthFraction: (to - firstToken) / totalMs,
            kind: span.kind,
          ),
        );
      } else {
        segments.add(
          _TimeSegment(
            startFraction: from / totalMs,
            widthFraction: (to - from) / totalMs,
            kind: span.kind,
          ),
        );
      }
    }
    return segments;
  }

  Widget _buildTimeBar(PartnerTokenColors tokens) {
    final List<_TimeSegment> segments = _timeSegments(widget.turn);
    if (segments.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double width = constraints.maxWidth;
        final BorderRadius barRadius = BorderRadius.circular(
          context.shape.listItemRadius,
        );
        return SizedBox(
          height: AppSpacing.md,
          child: ClipSmoothRect(
            borderRadius: barRadius,
            child: Stack(
              children: <Widget>[
                // 全宽底槽（契约 §8.12g.4）：段条画在底槽上，读者才看得出
                // 每段相对整轮时长占了多少。段与段的间距是真实耗时，不改。
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: smoothDecoration(
                      color: tokens.surfaceSunken,
                      borderRadius: barRadius,
                    ),
                  ),
                ),
                for (final _TimeSegment segment in segments)
                  if (segment.widthFraction > 0)
                    Positioned(
                      left: width * segment.startFraction,
                      width: width * segment.widthFraction,
                      top: 0,
                      bottom: 0,
                      child: DecoratedBox(
                        decoration: smoothDecoration(
                          color: switch (segment.kind) {
                            TraceKind.model => tokens.primary,
                            TraceKind.tool => tokens.accent,
                            TraceKind.approval => tokens.textSecondary,
                            TraceKind.question => tokens.textTertiary,
                          },
                          borderRadius: barRadius,
                        ),
                      ),
                    ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TurnTrace turn = widget.turn;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          RemoteFoldHeader(
            title: '第 ${turn.turn} 轮执行',
            note: turn.running ? '进行中' : _formatDuration(turn.duration),
            expanded: _expanded,
            tooltip: _expanded ? '收起这一轮的明细' : '展开这一轮的明细',
            onTap: () => setState(() => _expanded = !_expanded),
          ),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              Text(
                '步骤 ${turn.steps}',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
              if (!turn.usage.isEmpty)
                Text(
                  '用量 ${turn.usage.input} 入 / ${turn.usage.output} 出',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
              if (turn.ttft != null)
                Text(
                  '首字 ${_formatDuration(turn.ttft)}',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
            ],
          ),
          if (_expanded) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            _buildTimeBar(tokens),
            const SizedBox(height: AppSpacing.xs),
            for (final TraceSpan span in turn.spans)
              MinTouchTarget(
                tooltip: '查看 ${_spanTitle(span)} 的详情',
                child: InkWell(
                  customBorder: SmoothRectangleBorder(
                    borderRadius: BorderRadius.circular(
                      context.shape.listItemRadius,
                    ),
                  ),
                  onTap: () => widget.onOpenSpan(span),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: PartnerTheme.sizeTouchTarget,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          switch (span.kind) {
                            TraceKind.model => AppIcons.aiSpark,
                            TraceKind.tool => AppIcons.toolbox,
                            TraceKind.approval => AppIcons.securityAlert,
                            TraceKind.question => AppIcons.help,
                          },
                          size: AppIconSize.xs,
                          color: span.failed
                              ? context.colorScheme.error
                              : tokens.primaryText,
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: Text(
                            _spanTitle(span),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodySmall,
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Text(
                          _formatDuration(span.duration),
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                label: '复制本轮轨迹',
                icon: AppIcons.copy,
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: _buildCopyText()));
                  AppToast.show(context, message: '已复制执行轨迹');
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 时间条上的一个比例段。
class _TimeSegment {
  const _TimeSegment({
    required this.startFraction,
    required this.widthFraction,
    required this.kind,
  });

  final double startFraction;
  final double widthFraction;
  final TraceKind kind;
}
