/// 会话详情：进度与长程目标视图及创建/编辑目标弹层。
part of '../remote_session_detail_page.dart';

extension _RemoteSessionDetailGoalTab on _RemoteSessionDetailPageState {
  Future<void> _refreshGoalProjection() async {
    _updateState(() => _loadingGoal = true);
    try {
      final SessionProjections? proj = await widget.gateway
          .loadSessionProjections(widget.sessionId);
      if (!mounted) return;
      _updateState(() {
        if (proj != null) {
          _goal = foldGoalProjection(proj, widget.transcript.events);
        }
        _loadingGoal = false;
      });
    } on Object {
      if (mounted) _updateState(() => _loadingGoal = false);
    }
  }

  Future<void> _openCreateOrEditGoalSheet({GoalSnapshot? existing}) async {
    await AppBottomSheet.show<void>(
      context,
      title: existing == null ? '新建长程目标' : '编辑当前目标',
      subtitle: '设定本会话的阶段目标与自动续跑轮次上限',
      child: _GoalEditorSheetBody(
        existing: existing,
        onSubmit: (String objective, int? rounds) {
          Navigator.of(context).pop();
          unawaited(
            _runGoalAction(() async {
              final GoalView view = existing == null
                  ? await widget.gateway.createGoal(
                      widget.sessionId,
                      objective,
                      maxGoalRounds: rounds,
                    )
                  : await widget.gateway.editGoal(
                      widget.sessionId,
                      existing.ref,
                      objective: objective,
                      maxGoalRounds: rounds,
                    );
              if (mounted) _updateState(() => _goal = view.projection);
            }, existing == null ? '已创建目标' : '已更新目标'),
          );
        },
      ),
    );
  }

  Future<void> _runGoalAction(
    Future<void> Function() action,
    String successMsg,
  ) async {
    if (_mutatingGoal) return;
    _updateState(() => _mutatingGoal = true);
    try {
      await action();
      if (mounted) {
        _updateState(() => _mutatingGoal = false);
        AppToast.show(context, message: successMsg, type: ToastType.success);
      }
    } on Object {
      if (mounted) {
        _updateState(() => _mutatingGoal = false);
        AppToast.show(context, message: '更新目标失败，请重试', type: ToastType.error);
      }
    }
  }

  Widget _buildProgressTab() {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<TodoItem> todos = widget.transcript.todos ?? const <TodoItem>[];
    if (_loadingGoal && _goal == null) {
      return const AppLoadingState(message: '正在读取目标');
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        if (todos.isNotEmpty) ...<Widget>[
          RemotePaperItem(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '待办事项（${todos.length}）',
                  style: TextStyle(
                    fontSize: PartnerTypography.titleMedium,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                for (final TodoItem todo in todos)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          todo.status == 'completed'
                              ? AppIcons.checkCircle
                              : todo.status == 'in_progress'
                              ? AppIcons.circleDot
                              : AppIcons.uncheckedCircle,
                          size: AppIconSize.sm,
                          color: todo.status == 'completed'
                              ? tokens.statusSuccess
                              : tokens.textTertiary,
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(
                          child: Text(
                            todo.content,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodyMedium,
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
        RemotePaperItem(
          divided: todos.isNotEmpty,
          child: _buildGoalBody(tokens),
        ),
      ],
    );
  }

  Widget _buildGoalBody(PartnerTokenColors tokens) {
    final GoalProjection? proj = _goal;
    if (proj == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '尚未设定长程目标',
            style: TextStyle(
              fontSize: PartnerTypography.titleMedium,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '为当前电脑会话建立清晰目标后，可随时暂停、恢复或标记完成。',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          if (widget.gateway.canChangeGoal) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            AppButton(
              label: '新建目标',
              icon: AppIcons.target,
              variant: AppButtonVariant.primary,
              width: AppButtonWidth.fill,
              onPressed: () => unawaited(_openCreateOrEditGoalSheet()),
            ),
          ],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            AppPill(
              label: _goalPhaseLabel(proj.goal.phase),
              tone: proj.goal.phase == GoalPhase.active
                  ? AppPillTone.primary
                  : AppPillTone.filterIdle,
            ),
            const Spacer(),
            Text(
              '已推进 ${proj.roundsStarted}/${proj.goal.maxGoalRounds} 轮',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          proj.goal.objective,
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: tokens.textPrimary,
          ),
        ),
        if (proj.goal.blockedReason != null) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            '受阻原因：${proj.goal.blockedReason!.message}',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: context.colorScheme.error,
            ),
          ),
        ],
        if (widget.gateway.canChangeGoal) ...<Widget>[
          const SizedBox(height: AppSpacing.lg),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: <Widget>[
              AppButton(
                label: '编辑',
                icon: AppIcons.edit,
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: _mutatingGoal
                    ? null
                    : () => unawaited(
                        _openCreateOrEditGoalSheet(existing: proj.goal),
                      ),
              ),
              if (proj.goal.phase == GoalPhase.active)
                AppButton(
                  label: '暂停',
                  icon: AppIcons.pause,
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  onPressed: _mutatingGoal
                      ? null
                      : () => unawaited(
                          _runGoalAction(() async {
                            final GoalView v = await widget.gateway.pauseGoal(
                              widget.sessionId,
                              proj.goal.ref,
                            );
                            if (mounted) {
                              _updateState(() => _goal = v.projection);
                            }
                          }, '已暂停目标'),
                        ),
                ),
              if (proj.goal.phase == GoalPhase.paused ||
                  proj.goal.phase == GoalPhase.blocked)
                AppButton(
                  label: '继续',
                  icon: AppIcons.play,
                  variant: AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  onPressed: _mutatingGoal
                      ? null
                      : () => unawaited(
                          _runGoalAction(() async {
                            final GoalView v = await widget.gateway.resumeGoal(
                              widget.sessionId,
                              proj.goal.ref,
                            );
                            if (mounted) {
                              _updateState(() => _goal = v.projection);
                            }
                          }, '已恢复目标'),
                        ),
                ),
              if (proj.goal.phase != GoalPhase.complete)
                AppButton(
                  label: '标记完成',
                  icon: AppIcons.check,
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  onPressed: _mutatingGoal
                      ? null
                      : () => unawaited(
                          _runGoalAction(() async {
                            final GoalView v = await widget.gateway
                                .completeGoal(widget.sessionId, proj.goal.ref);
                            if (mounted) {
                              _updateState(() => _goal = v.projection);
                            }
                          }, '已标记目标完成'),
                        ),
                ),
            ],
          ),
          // 破坏性入口靠分隔线，不靠颜色（契约 §8.12g.2）：红色只表不可恢复，
          // 且只在确认弹窗的最终执行按钮上。
          const SizedBox(height: AppSpacing.sm),
          Container(
            height: PartnerTheme.borderWidthThin,
            color: context.tokenColors.dividerLine,
          ),
          const SizedBox(height: AppSpacing.sm),
          AppButton(
            label: '清除目标',
            icon: AppIcons.delete,
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            onPressed: _mutatingGoal
                ? null
                : () => unawaited(
                    _runGoalAction(() async {
                      await widget.gateway.clearGoal(
                        widget.sessionId,
                        proj.goal.ref,
                      );
                      if (mounted) _updateState(() => _goal = null);
                    }, '已清除当前目标'),
                  ),
          ),
        ],
      ],
    );
  }
}

String _goalPhaseLabel(GoalPhase phase) {
  return switch (phase) {
    GoalPhase.active => '进行中',
    GoalPhase.paused => '已暂停',
    GoalPhase.blocked => '已受阻',
    GoalPhase.complete => '已完成',
  };
}

class _GoalEditorSheetBody extends StatefulWidget {
  const _GoalEditorSheetBody({required this.existing, required this.onSubmit});

  final GoalSnapshot? existing;
  final void Function(String objective, int? maxRounds) onSubmit;

  @override
  State<_GoalEditorSheetBody> createState() => _GoalEditorSheetBodyState();
}

class _GoalEditorSheetBodyState extends State<_GoalEditorSheetBody> {
  late final TextEditingController _objCtrl = TextEditingController(
    text: widget.existing?.objective ?? '',
  );
  late final TextEditingController _roundsCtrl = TextEditingController(
    text: widget.existing != null && widget.existing!.maxGoalRounds > 0
        ? '${widget.existing!.maxGoalRounds}'
        : '10',
  );

  @override
  void dispose() {
    _objCtrl.dispose();
    _roundsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          controller: _objCtrl,
          label: '目标描述',
          hint: '写清楚需要电脑最终达成的结果',
          maxLines: 4,
        ),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          controller: _roundsCtrl,
          label: '最大续跑轮次',
          hint: '例如 10',
          keyboardType: TextInputType.number,
        ),
        const SizedBox(height: AppSpacing.lg),
        RemoteTextSubmit(
          controller: _objCtrl,
          label: widget.existing == null ? '创建目标' : '保存修改',
          onSubmit: (objective) =>
              widget.onSubmit(objective, int.tryParse(_roundsCtrl.text.trim())),
        ),
      ],
    );
  }
}
