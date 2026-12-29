/// 会话详情：改动文件差异分页标签与上下文用量标签。
part of '../remote_session_detail_page.dart';

extension _RemoteSessionDetailDiffContextTabs on _RemoteSessionDetailPageState {
  /// 本会话改动文件及每个文件最后改动的轮次。
  List<_ChangedEntry> _changedEntries() {
    final List<RemoteChangedFile> files = extractSessionChangedFiles(
      widget.transcript,
    );
    if (files.isEmpty) return const <_ChangedEntry>[];
    final Map<String, List<int>> seqByPath = <String, List<int>>{};
    int unnamed = 0;
    for (final ChatItem item in widget.transcript.items) {
      if (item is! ToolChatItem) continue;
      final List<RemoteDiffBlock> blocks = extractRemoteDiffs(
        item.meta,
        item.resultText,
      );
      for (final RemoteDiffBlock block in blocks) {
        final String raw = block.filePath?.trim() ?? '';
        final String key = raw.isEmpty ? '改动片段 ${++unnamed}' : raw;
        final int? seq = item.seq;
        if (seq == null) continue;
        seqByPath.putIfAbsent(key, () => <int>[]).add(seq);
      }
    }
    final List<TurnStartedEvent> starts =
        widget.transcript.events.whereType<TurnStartedEvent>().toList()..sort(
          (TurnStartedEvent a, TurnStartedEvent b) => a.seq.compareTo(b.seq),
        );
    return <_ChangedEntry>[
      for (final RemoteChangedFile file in files)
        _ChangedEntry(
          file: file,
          turn: _lastTurnFor(seqByPath[file.filePath] ?? const <int>[], starts),
        ),
    ];
  }

  /// 取该文件最后一次改动所处的轮次；会话没有轮次事件时返回 null。
  int? _lastTurnFor(List<int> seqs, List<TurnStartedEvent> starts) {
    if (starts.isEmpty || seqs.isEmpty) return null;
    int? best;
    for (final int seq in seqs) {
      int? turn;
      for (int i = 0; i < starts.length; i++) {
        final int lower = starts[i].seq;
        final int? upper = i + 1 < starts.length ? starts[i + 1].seq : null;
        if (seq >= lower && (upper == null || seq < upper)) {
          turn = starts[i].turn;
          break;
        }
      }
      if (turn != null && (best == null || turn > best)) best = turn;
    }
    return best;
  }

  Widget _buildChangesTab() {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<_ChangedEntry> entries = _changedEntries();
    if (entries.isEmpty) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.fileDiff,
        title: '本会话暂无代码改动记录',
        description: '当电脑端修改文件并返回差异对比时，会在这里按文件汇总展示',
      );
    }
    int added = 0;
    int removed = 0;
    for (final _ChangedEntry entry in entries) {
      added += entry.file.addedLines;
      removed += entry.file.removedLines;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
            vertical: AppSpacing.md,
          ),
          child: Row(
            children: <Widget>[
              Icon(
                AppIcons.fileDiff,
                size: AppIconSize.sm,
                color: tokens.primaryText,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  '${entries.length} 个文件',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              Text(
                '+$added',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: SemanticColors.successFor(context.tokenColors),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Text(
                '-$removed',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: context.colorScheme.error,
                ),
              ),
            ],
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
          child: RemoteDivider(),
        ),
        Expanded(
          child: PageView.builder(
            controller: _changesPageController,
            itemCount: entries.length,
            onPageChanged: (int index) {
              if (mounted) _updateState(() => _changesPage = index);
            },
            itemBuilder: (BuildContext context, int index) {
              final _ChangedEntry entry = entries[index];
              final RemoteChangedFile file = entry.file;
              return ListView(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.pageMargin,
                  AppSpacing.xs,
                  AppSpacing.pageMargin,
                  AppSpacing.xl,
                ),
                children: <Widget>[
                  _ChangedFileCard(
                    file: file,
                    turn: entry.turn,
                    onOpenFullFile: file.filePath.startsWith('改动片段')
                        ? null
                        : () => unawaited(_previewFile(file.filePath)),
                  ),
                ],
              );
            },
          ),
        ),
        SafeArea(
          top: false,
          minimum: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: _buildChangesPager(entries.length),
        ),
      ],
    );
  }

  Widget _buildChangesPager(int total) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (_changesPage > 0)
          AppButton(
            label: '上一页',
            icon: AppIcons.chevronLeft,
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => unawaited(
              _changesPageController.previousPage(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
              ),
            ),
          ),
        const SizedBox(width: AppSpacing.sm),
        Text(
          '${_changesPage + 1} / $total',
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        if (_changesPage < total - 1)
          AppButton(
            label: '下一页',
            icon: AppIcons.chevronRight,
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => unawaited(
              _changesPageController.nextPage(
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildContextTab() {
    final List<TurnTrace> all = widget.transcript.turns;
    if (all.isEmpty) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.gauge,
        title: '暂无上下文用量',
        description: '对话开始后，每轮的输入输出用量与缓存命中情况会汇总在这里',
      );
    }
    final List<TurnTrace> recent = all.length > 12
        ? all.sublist(all.length - 12)
        : all;
    // 输入与输出共用同一个分母（契约 §8.12g.3）：两个分母各算各的会让
    // 条长与数值相反，读者按条长读会读反。
    int maxUsage = 0;
    bool anyUsage = false;
    for (final TurnTrace turn in recent) {
      if (!turn.usage.isEmpty) anyUsage = true;
      if (turn.usage.input > maxUsage) maxUsage = turn.usage.input;
      if (turn.usage.output > maxUsage) maxUsage = turn.usage.output;
    }
    if (!anyUsage) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.gauge,
        title: '本会话暂无用量记录',
        description: '模型请求产生后，这里会显示最近十二轮的输入输出用量与缓存命中率',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      itemCount: recent.length,
      separatorBuilder: (_, _) => const RemoteDivider(),
      itemBuilder: (BuildContext context, int index) {
        final TurnTrace turn = recent[recent.length - 1 - index];
        return _ContextTurnCard(turn: turn, maxUsage: maxUsage);
      },
    );
  }
}

/// 改动文件及其最后改动轮次。
class _ChangedEntry {
  const _ChangedEntry({required this.file, this.turn});

  final RemoteChangedFile file;
  final int? turn;
}

/// 单个改动文件卡：显示路径、轮次归属与行级差异。
class _ChangedFileCard extends StatefulWidget {
  const _ChangedFileCard({
    required this.file,
    required this.turn,
    this.onOpenFullFile,
  });

  final RemoteChangedFile file;
  final int? turn;
  final VoidCallback? onOpenFullFile;

  @override
  State<_ChangedFileCard> createState() => _ChangedFileCardState();
}

class _ChangedFileCardState extends State<_ChangedFileCard> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteChangedFile file = widget.file;
    return RemotePaperItem(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                AppIcons.fileDiff,
                size: AppIconSize.sm,
                color: tokens.primaryText,
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      file.filePath,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        fontWeight: FontWeight.w600,
                        color: tokens.textPrimary,
                      ),
                    ),
                    if (widget.turn != null)
                      Text(
                        '最后改动于第 ${widget.turn} 轮',
                        style: TextStyle(
                          fontSize: PartnerTypography.caption,
                          color: tokens.textTertiary,
                        ),
                      ),
                  ],
                ),
              ),
              Text(
                '+${file.addedLines} / -${file.removedLines}',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Wrap(
            spacing: AppSpacing.sm,
            children: <Widget>[
              AppButton(
                label: _expanded ? '收起对比' : '展开对比',
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: () => setState(() => _expanded = !_expanded),
              ),
              if (widget.onOpenFullFile != null) ...<Widget>[
                AppButton(
                  label: '预览',
                  icon: AppIcons.observation,
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  onPressed: widget.onOpenFullFile,
                ),
              ],
            ],
          ),
          if (_expanded) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            for (final RemoteDiffBlock block in file.blocks)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: AppSpacing.xs),
                padding: const EdgeInsets.all(AppSpacing.sm),
                decoration: smoothDecoration(
                  // 卡内嵌块用 surfaceSunken（契约 §8.12g.11）：与页面底同色
                  // 的嵌块嵌在卡里等于没有嵌。
                  color: tokens.surfaceSunken,
                  radius: context.shape.listItemRadius,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    for (final RemoteDiffLine line in block.lines.take(40))
                      Text(
                        line.text,
                        style: TextStyle(
                          fontFamily: PartnerTypography.fontFamilyMono,
                          fontSize: PartnerTypography.caption,
                          color: switch (line.kind) {
                            RemoteDiffLineKind.added => tokens.statusSuccess,
                            RemoteDiffLineKind.removed =>
                              context.colorScheme.error,
                            RemoteDiffLineKind.hunk => tokens.primaryText,
                            RemoteDiffLineKind.context => tokens.textSecondary,
                          },
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// 上下文页单轮用量卡。
class _ContextTurnCard extends StatelessWidget {
  const _ContextTurnCard({required this.turn, required this.maxUsage});

  final TurnTrace turn;

  /// 输入与输出共用的分母（契约 §8.12g.3）。
  final int maxUsage;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TraceUsage usage = turn.usage;
    final double? hitRate = usage.isEmpty ? null : usage.cacheHitRate;
    return RemotePaperItem(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '第 ${turn.turn} 轮',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              if (hitRate != null)
                Text(
                  '缓存命中 ${(hitRate * 100).round()}%',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
            ],
          ),
          if (!usage.isEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            _usageBar(context, '输入', usage.input, maxUsage),
            const SizedBox(height: AppSpacing.xs),
            _usageBar(context, '输出', usage.output, maxUsage),
          ],
        ],
      ),
    );
  }

  /// 单条用量条：全宽底槽 + 条 + 定宽数字（契约 §8.12g.3）。
  ///
  /// 底槽让「短的那条」也看得出刻度在哪；数字定宽让多条条的尾端对齐。
  Widget _usageBar(BuildContext context, String label, int value, int max) {
    if (value <= 0) return const SizedBox.shrink();
    final PartnerTokenColors tokens = context.tokenColors;
    final double fraction = max <= 0 ? 0 : value / max;
    final BorderRadius radius = BorderRadius.circular(
      context.shape.listItemRadius,
    );
    return Row(
      children: <Widget>[
        SizedBox(
          width: AppSpacing.space12,
          child: Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textTertiary,
            ),
          ),
        ),
        Expanded(
          child: Container(
            height: AppSpacing.xs,
            decoration: smoothDecoration(
              color: tokens.surfaceSunken,
              borderRadius: radius,
            ),
            child: FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: fraction > 0 ? fraction : 0,
              child: Container(
                decoration: smoothDecoration(
                  color: tokens.primary,
                  borderRadius: radius,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        SizedBox(
          width: AppSpacing.space12,
          child: Text(
            '$value',
            maxLines: 1,
            textAlign: TextAlign.right,
            style: PartnerTypography.monoLabel(tokens.textSecondary)
                .copyWith(fontSize: PartnerTypography.caption),
          ),
        ),
      ],
    );
  }
}
