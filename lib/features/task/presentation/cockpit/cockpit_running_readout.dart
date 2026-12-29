part of 'cockpit_ask_and_mission_cards.dart';

/// Keeps the report's waiting label separate from the plan and from transport
/// activity. In particular, the parent can be waiting while its children work.
final class _RunningReadout {
  _RunningReadout(this.item);

  final RootMissionItem item;

  String get _reported => item.progressLabel.trim();
  String get _countLabel =>
      '已完成 ${item.planDoneCount}/${item.planTotalCount} 步';
  bool get hasProgress => item.planTotalCount > 0;

  bool get requested => item.isRunning && item.stopState == 'requested';

  bool get waitingForPerson =>
      !item.isTerminal &&
      (item.activity == 'waiting' ||
          item.hasPendingAsk ||
          item.childPendingAskCount > 0 ||
          item.latestReportState == 'waiting-human');

  bool get waitingForWork => !item.isTerminal && _reported.startsWith('等待');

  bool get hasWaitingState => waitingForPerson || waitingForWork;

  String get status {
    if (waitingForPerson) return '等你拍板';
    if (waitingForWork) return _reported;
    if (requested) return '已请求停止';
    if (_reported.isNotEmpty &&
        _reported != _countLabel &&
        _reported != '进行中') {
      return _reported;
    }
    if (item.isFailed) return '出错';
    if (item.isStoppedUnreported || item.stopState == 'stopped') return '已停下';
    if (item.isRunning) return '推进中';
    return _reported.isEmpty ? '状态未读取' : _reported;
  }

  String? get activeStep {
    // Working children, a handoff, a human prompt and a requested stop do
    // not make the last reported plan step active in the parent.
    if (!item.isRunning ||
        item.activity != 'working' ||
        hasWaitingState ||
        requested ||
        item.latestReportState != 'progress' ||
        item.isHandoffRerouted) {
      return null;
    }
    String? text;
    for (final step in item.planItems) {
      if (step.status != 'active') continue;
      final next = step.text.trim();
      if (next.isEmpty) continue;
      if (text != null) return null;
      text = next;
    }
    return text;
  }

  String? get focusLabel {
    if (!requested) return activeStep == null ? null : '当前一步';
    if (hasWaitingState) return '已请求停止';
    return '停止状态';
  }

  String? get focusText => requested ? '停止结果尚未确认' : activeStep;

  bool get showsPreviousProgress =>
      requested || hasWaitingState || !item.isRunning;
}

class _RunningStatus extends StatelessWidget {
  const _RunningStatus({required this.readout, required this.origin});

  final _RunningReadout readout;
  final String origin;

  @override
  Widget build(BuildContext context) {
    final item = readout.item;
    final ink = context.tokenColors;
    final bodyColor = item.isRead ? ink.readBodyColor : ink.textSecondary;
    final bool neutralWait =
        (readout.requested && !readout.waitingForPerson) ||
        (readout.waitingForWork && !readout.waitingForPerson);
    final statusColor = readout.waitingForPerson
        ? ink.primaryText
        : neutralWait
        ? ink.statusWarning
        : item.isFailed
        ? ink.statusError
        : item.isRunning
        ? ink.statusInfo
        : bodyColor;
    final Widget dot = neutralWait
        ? Opacity(
            opacity: item.isRead
                ? ActiveSessionPanelTokens.readStateTintOpacity
                : 1,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: ink.statusWarning,
                shape: BoxShape.circle,
              ),
              child: const SizedBox.square(
                dimension: CockpitCardTokens.actionStatusDotSize,
              ),
            ),
          )
        : CockpitStatusDot(
            status: readout.waitingForPerson
                ? MissionObjectiveStatus.awaitingUser
                : item.objectiveStatus,
            dimmed: item.isRead,
            size: CockpitCardTokens.actionStatusDotSize,
          );
    final TextStyle helper = PartnerTypography.cardTitle(
      ink,
      size: PartnerTypography.caption,
      weight: FontWeight.w400,
      color: bodyColor,
    );
    return Wrap(
      key: ValueKey<String>('cockpit_running_meta_${item.id}'),
      alignment: WrapAlignment.spaceBetween,
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                dot,
                const SizedBox(width: AppSpacing.s1_5),
                Flexible(
                  child: Text(
                    readout.status,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: helper.copyWith(
                      fontWeight: FontWeight.w500,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
            ),
            Text(origin, style: helper),
          ],
        ),
        if (item.childSessionCount > 0)
          Text('含 ${item.childSessionCount} 个子任务', style: helper),
      ],
    );
  }
}

class _RunningReadingBody extends StatelessWidget {
  const _RunningReadingBody({
    required this.readout,
    required this.objectiveOrSummary,
  });

  final _RunningReadout readout;
  final String objectiveOrSummary;

  @override
  Widget build(BuildContext context) {
    final item = readout.item;
    final ink = context.tokenColors;
    final focusText = readout.focusText;
    final hasFocus = focusText != null;
    final hasSummary = objectiveOrSummary.isNotEmpty;
    if (!hasFocus && !hasSummary && !readout.hasProgress) {
      return const SizedBox.shrink();
    }
    final summary = Text(
      objectiveOrSummary,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: PartnerTypography.bodySmall,
        color: item.isRead ? ink.readBodyColor : ink.textSecondary,
        height: AppSpacing.textLineHeightCompact,
      ),
    );
    final Widget? lead = focusText != null
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                readout.focusLabel!,
                style: TextStyle(
                  fontSize: PartnerTypography.label,
                  fontWeight: FontWeight.w500,
                  color: readout.requested
                      ? ink.statusWarning
                      : item.isRead
                      ? ink.readBodyColor
                      : ink.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.half),
              Text(
                focusText,
                key: ValueKey<String>('cockpit_running_focus_${item.id}'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: PartnerTypography.cardTitle(
                  ink,
                  size: readout.requested
                      ? PartnerTypography.bodySmall
                      : PartnerTypography.bodyMedium,
                  weight: readout.requested ? FontWeight.w500 : FontWeight.w600,
                  color: item.isRead ? ink.readTitleColor : ink.textPrimary,
                ),
              ),
            ],
          )
        : hasSummary
        ? summary
        : null;
    return Padding(
      padding: EdgeInsets.only(
        top: hasFocus
            ? AppSpacing.sm
            : readout.hasProgress && !readout.showsPreviousProgress
            ? AppSpacing.half
            : AppSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final bool useMargin =
                  constraints.maxWidth >= AppSpacing.space16 * 4 &&
                  MediaQuery.textScalerOf(context)
                          .scale(PartnerTypography.bodySmall) <=
                      PartnerTypography.bodyLarge;
              final progress = _RunningProgress(
                readout: readout,
                expandedLabel: hasFocus,
              );
              if (!readout.hasProgress) return lead!;
              if (lead == null) {
                return Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: progress,
                );
              }
              if (!useMargin) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    lead,
                    const SizedBox(height: AppSpacing.xs),
                    progress,
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: lead),
                  const SizedBox(width: AppSpacing.sm),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      border: BorderDirectional(
                        start: BorderSide(
                          color: ink.dividerSubtle,
                          width: AppSpacing.dividerWidth,
                        ),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(
                        start: AppSpacing.s2_5,
                      ),
                      child: SizedBox(
                        width: AppSpacing.space16,
                        child: progress,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
          if (hasFocus && hasSummary) ...[
            const SizedBox(height: AppSpacing.sm),
            summary,
          ],
        ],
      ),
    );
  }
}

class _RunningProgress extends StatelessWidget {
  const _RunningProgress({required this.readout, required this.expandedLabel});

  final _RunningReadout readout;
  final bool expandedLabel;

  static const int _maxDiscreteMarks = 4;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final item = readout.item;
    final visibleCaption = readout.showsPreviousProgress ? '上次进度' : '已完成';
    final total = item.planTotalCount;
    final done = item.planDoneCount;
    final fill = readout.showsPreviousProgress
        ? ink.textTertiary
        : SemanticColors.successOf(context);
    final small = TextStyle(
      fontSize: PartnerTypography.label,
      color: item.isRead ? ink.readBodyColor : ink.textSecondary,
    );
    return Semantics(
      excludeSemantics: true,
      label: '$visibleCaption，完成 $done 步，共 $total 步',
      child: Column(
        key: ValueKey<String>('cockpit_running_progress_${item.id}'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (expandedLabel || readout.showsPreviousProgress)
            Text(visibleCaption, style: small),
          Text.rich(
            TextSpan(
              text: '$done/$total',
              children: [TextSpan(text: ' 步', style: small)],
            ),
            style: PartnerTypography.cardTitle(
              ink,
              size: PartnerTypography.bodyLarge,
              color: item.isRead ? ink.readTitleColor : ink.textPrimary,
            ),
          ),
          // Without a reported focus, the compact active card needs only
          // the count; repeating it as marks adds a second reading line.
          if (expandedLabel || readout.showsPreviousProgress) ...[
            const SizedBox(height: AppSpacing.half),
            if (total <= _maxDiscreteMarks)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (int i = 0; i < total; i++) ...[
                    if (i != 0) const SizedBox(width: AppSpacing.s0_75),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: i < done ? fill : ink.dividerLine,
                        borderRadius: AppRadius.borderFull,
                      ),
                      child: const SizedBox(
                        width: AppSpacing.s2_5,
                        height: AppSpacing.half,
                      ),
                    ),
                  ],
                ],
              )
            else
              SizedBox(
                width: AppSpacing.space12,
                child: ClipSmoothRect(
                  borderRadius: AppRadius.borderFull,
                  child: LinearProgressIndicator(
                    value: (done / total).clamp(0.0, 1.0),
                    minHeight: AppSpacing.half,
                    backgroundColor: ink.dividerLine,
                    valueColor: AlwaysStoppedAnimation<Color>(fill),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class _RunningActions extends StatelessWidget {
  const _RunningActions({required this.collaboration, required this.stop});

  final List<Widget> collaboration;
  final Widget stop;

  @override
  Widget build(BuildContext context) {
    final bool separateWithRule =
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodySmall) <=
        PartnerTypography.bodyLarge;
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.sm,
      children: [
        Wrap(
          spacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: collaboration,
        ),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (separateWithRule) ...[
              SizedBox(
                height: AppSpacing.lg,
                child: VerticalDivider(
                  width: AppSpacing.dividerWidth,
                  thickness: AppSpacing.dividerWidth,
                  color: context.tokenColors.dividerLine,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
            ],
            Flexible(child: stop),
          ],
        ),
      ],
    );
  }
}
