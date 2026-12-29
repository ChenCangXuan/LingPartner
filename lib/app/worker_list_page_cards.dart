part of 'worker_list_page.dart';

extension _WorkerListCards on _WorkerListPageState {
  AppInfoPillTone _boardTone(BoardItem item) {
    if (item.cancelled || item.muted) return AppInfoPillTone.secondary;
    if (item.group == WorkGroup.history) return AppInfoPillTone.primary;
    if (item.group == WorkGroup.risk) return AppInfoPillTone.error;
    if (item.group == WorkGroup.decisions) return AppInfoPillTone.warning;
    return AppInfoPillTone.success;
  }

  Widget _buildWorkCard(BuildContext context, BoardItem item) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      key: ValueKey<String>('workCard-${item.key.workId}'),
      inset: AppCardInset.none,
      onTap: () => unawaited(_openWork(item)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.xs,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      AppInfoPill(
                        label: workerBoardStatusLabel(item),
                        tone: _boardTone(item),
                      ),
                      if (item.workspace?.trim().isNotEmpty ?? false)
                        AppInfoPill(
                          label: item.workspace!.trim(),
                          tone: AppInfoPillTone.secondary,
                        ),
                      if (item.missing > 0)
                        AppInfoPill(
                          label: '缺 ${item.missing} 项',
                          tone: AppInfoPillTone.warning,
                        ),
                      if (item.rejected > 0)
                        AppInfoPill(
                          label: '退回 ${item.rejected} 项',
                          tone: AppInfoPillTone.error,
                        ),
                      if (item.questions > 0)
                        AppInfoPill(
                          label: '待答 ${item.questions}',
                          tone: AppInfoPillTone.warning,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  formatWorkerClock(item.updatedAt.toLocal()),
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.label,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: PartnerTypography.cardTitle(
                tokens,
                size: PartnerTypography.bodyLarge,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _emptyHintFor(MissionBoardFilter filter) => switch (filter) {
    MissionBoardFilter.all => '${PartnerCopy.pronoun}还没有派过手机或电脑上的活',
    MissionBoardFilter.pendingReview => '当前没有新交付成果',
    MissionBoardFilter.running => '当前没有进行中的任务',
    MissionBoardFilter.done => '当前没有已完成的任务记录',
    MissionBoardFilter.muted => '当前没有隐藏的任务卡片',
  };

  SegmentItem<MissionBoardFilter> _buildFilterSegment(
    MissionBoardFilter filter,
  ) {
    final int count = _countForFilter(filter);
    return SegmentItem<MissionBoardFilter>(
      value: filter,
      label: filter.label,
      count: count > 0 ? count : null,
      statefulLabelBuilder:
          (
            BuildContext context,
            String label,
            int? segCount,
            bool isSelected,
          ) {
            final PartnerTokenColors tokens = context.tokenColors;
            final Color textColor = isSelected
                ? tokens.textPrimary
                : tokens.textSecondary;
            return Row(
              key: ValueKey<String>('missionFilter-${filter.name}'),
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  label,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                    color: textColor,
                  ),
                ),
                if (segCount != null && segCount > 0) ...<Widget>[
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    '$segCount',
                    style: PartnerTypography.monoNum(
                      isSelected ? tokens.primaryText : tokens.textTertiary,
                      size: PartnerTypography.caption,
                      weight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            );
          },
    );
  }

  Widget _buildMissionCard(BuildContext context, RootMissionItem item) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color warningColor = SemanticColors.warningOf(context);
    final bool muting = _mutingIds.contains(item.id);
    final bool expanded = _expandedIds.contains(item.id);
    final bool emphasizeStatus = item.isPendingReview || item.hasPendingAsk;
    final String subtitleText =
        item.workpad.hasMeaningfulObjective &&
            item.workpad.objective != item.title
        ? '目标：${item.workpad.objective}'
        : item.summary;

    return AppCard(
      key: ValueKey<String>('missionCard-${item.id}'),
      inset: AppCardInset.none,
      onTap: () => unawaited(_openDetail(item)),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                CockpitStatusDot(
                  status: item.objectiveStatus,
                  dimmed: item.isRead,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.xs,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      AppInfoPill(
                        icon: item.isRemote
                            ? AppIcons.monitor
                            : AppIcons.smartphone,
                        label: item.isRemote ? '电脑端' : '手机本机',
                        tone: AppInfoPillTone.secondary,
                      ),
                      AppInfoPill(
                        label: item.progressLabel,
                        tone: item.isFailed
                            ? AppInfoPillTone.error
                            : (emphasizeStatus
                                  ? AppInfoPillTone.warning
                                  : (item.isRunning
                                        ? AppInfoPillTone.success
                                        : AppInfoPillTone.primary)),
                      ),
                      if (item.childSessionCount > 0)
                        AppInfoPill(
                          icon: AppIcons.gitBranch,
                          label: '子任务 ${item.childSessionCount}',
                          tone: AppInfoPillTone.tertiary,
                        ),
                      if (item.childPendingAskCount > 0)
                        AppInfoPill(
                          label: '待答 ${item.childPendingAskCount}',
                          tone: AppInfoPillTone.warning,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  formatWorkerClock(item.updatedAt.toLocal()),
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.label,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: PartnerTypography.cardTitle(
                tokens,
                size: PartnerTypography.bodyLarge,
              ),
            ),
            if (subtitleText.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                subtitleText.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ],
            if (item.proof.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Wrap(
                spacing: AppSpacing.s1_5,
                runSpacing: AppSpacing.s1_5,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  for (final ProofItem p in item.proof.take(3))
                    ProofBadgeChip(proof: p),
                  if (item.proof.length > 3)
                    AppInfoPill(
                      label: '+${item.proof.length - 3} 项凭证',
                      tone: AppInfoPillTone.tertiary,
                    ),
                ],
              ),
            ],
            if (item.hasPendingAsk && item.mutedOnBoard) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Row(
                children: <Widget>[
                  Icon(
                    AppIcons.error,
                    size: AppIconSize.xs,
                    color: warningColor,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      '此任务存在待处理审批，已自动透出到待处理提醒',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: warningColor,
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (expanded)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs),
                child: Text(
                  '最近更新 ${formatWorkerClock(item.updatedAt.toLocal())}'
                  '${item.isRemote ? ' · 电脑端工作' : ' · 手机本机工作'}',
                  key: ValueKey<String>('missionExpanded-${item.id}'),
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textTertiary,
                  ),
                ),
              ),
            const SizedBox(height: AppSpacing.sm),
            Divider(
              height: AppSpacing.hairline,
              thickness: AppSpacing.dividerWidth,
              color: tokens.dividerSubtle,
            ),
            const SizedBox(height: AppSpacing.xs),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                AppButton(
                  key: ValueKey<String>('missionExpand-${item.id}'),
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  icon: expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                  label: expanded ? '收起' : '展开',
                  onPressed: () => _toggleExpanded(item.id),
                ),
                AppTapTarget(
                  borderRadius: BorderRadius.circular(context.shape.button),
                  onTap: () => _openPartner(item.toContextAnchor()),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                      vertical: AppSpacing.half,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          AppIcons.aiSpark,
                          size: AppIconSize.xs,
                          color: tokens.primaryText,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Text(
                          '问伙伴',
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            fontWeight: FontWeight.w500,
                            color: tokens.primaryText,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  label: item.mutedOnBoard ? '恢复看板显示' : '不在看板显示',
                  loading: muting,
                  onPressed: muting
                      ? null
                      : () => unawaited(_toggleMuted(item)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
