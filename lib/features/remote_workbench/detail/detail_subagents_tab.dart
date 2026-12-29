/// 会话详情：子代理/派发与插件计划标签及子智能体指示弹层。
part of '../remote_session_detail_page.dart';

extension _RemoteSessionDetailSubagentsTab on _RemoteSessionDetailPageState {
  Future<void> _refreshSubagents() async {
    _updateState(() {
      _loadingSubagents = true;
      _subagentsError = null;
    });
    try {
      final List<SubagentCatalogEntry> list = await widget.gateway
          .listSubagents(widget.sessionId);
      final SessionProjections? proj = await widget.gateway
          .loadSessionProjections(widget.sessionId)
          .catchError((Object _) => null);
      if (!mounted) return;
      _updateState(() {
        _subagents = list;
        _team = proj?.agentTeam ?? _team;
        _loadingSubagents = false;
      });
      _syncCapabilities();
    } on Object {
      if (!mounted) return;
      _updateState(() {
        _loadingSubagents = false;
        _subagentsError = '读取协作子智能体列表失败';
      });
    }
  }

  Future<void> _promptSubagentDialog(SubagentCatalogEntry child) async {
    await AppBottomSheet.show<void>(
      context,
      title: '向子智能体发送指示',
      subtitle: child.label ?? child.id,
      child: _SubagentPromptSheetBody(
        onSubmit: (String text) {
          Navigator.of(context).pop();
          unawaited(_sendSubagentPrompt(child, text));
        },
      ),
    );
  }

  Future<void> _sendSubagentPrompt(
    SubagentCatalogEntry child,
    String text,
  ) async {
    try {
      await widget.gateway.promptSubagent(
        SubagentAddress(
          parentSessionId: widget.sessionId,
          childSessionId: child.id,
          mode: child.mode,
        ),
        text,
      );
      if (mounted) {
        AppToast.show(context, message: '已向子智能体发送指示', type: ToastType.success);
      }
    } on Object {
      if (mounted) {
        AppToast.show(
          context,
          message: '发送失败，请确认子智能体支持继续对话',
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _interruptSubagent(SubagentCatalogEntry child) async {
    try {
      await widget.gateway.interruptSubagent(
        SubagentAddress(
          parentSessionId: widget.sessionId,
          childSessionId: child.id,
          mode: child.mode,
        ),
      );
      if (mounted) {
        AppToast.show(
          context,
          message: '已请求打断子智能体当前轮次',
          type: ToastType.success,
        );
      }
    } on Object {
      if (mounted) {
        AppToast.show(context, message: '打断操作未成功', type: ToastType.error);
      }
    }
  }

  Widget _buildSubagentsTab() {
    final PartnerTokenColors tokens = context.tokenColors;
    if (_loadingSubagents && _subagents.isEmpty && _team == null) {
      return const AppLoadingState(message: '正在读取子代理列表');
    }
    if (_subagentsError != null && _subagents.isEmpty) {
      return AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.users,
        title: _subagentsError!,
        description: '请稍后重试刷新',
      );
    }
    if (_subagents.isEmpty &&
        (_team == null || (_team!.members.isEmpty && _team!.tasks.isEmpty))) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.gitBranch,
        title: '当前会话暂无派生子智能体',
        description: '当电脑端拆分子任务并行执行时，会在这里显示协作进度并支持发送指示',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.xs,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        for (final (i, child) in _subagents.indexed)
          RemotePaperItem(
            divided: i > 0,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        child.label ?? child.id,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: FontWeight.w600,
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                    AppPill(label: _subagentModeLabel(child.mode)),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  child.id,
                  style: PartnerTypography.monoLabel(tokens.textTertiary)
                      .copyWith(fontSize: PartnerTypography.caption),
                ),
                if (child.mode == SubagentMode.continuable) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  Wrap(
                    spacing: AppSpacing.sm,
                    children: <Widget>[
                      AppButton(
                        label: '发送指示',
                        icon: AppIcons.send,
                        variant: AppButtonVariant.neutralText,
                        size: AppButtonSize.small,
                        onPressed: () =>
                            unawaited(_promptSubagentDialog(child)),
                      ),
                      AppButton(
                        label: '打断轮次',
                        icon: AppIcons.uncheckedSquare,
                        variant: AppButtonVariant.neutralText,
                        size: AppButtonSize.small,
                        onPressed: () => unawaited(_interruptSubagent(child)),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        if (_team != null && _team!.tasks.isNotEmpty) ...<Widget>[
          if (_subagents.isNotEmpty) const SizedBox(height: AppSpacing.md),
          Text(
            '协作任务板',
            style: TextStyle(
              fontSize: PartnerTypography.titleMedium,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          for (final (i, task) in _team!.tasks.indexed)
            RemotePaperItem(
              divided: i > 0,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      task.subject,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  AppPill(label: _teamTaskStatusLabel(task.status)),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildPluginsTab() {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<SessionLogEvent> events = widget.transcript.events
        .where(
          (SessionLogEvent e) =>
              _pluginEventTypes.contains(e.type) ||
              _pluginEventPrefixes.any(e.type.startsWith),
        )
        .toList();
    if (events.isEmpty) {
      return const AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.puzzle,
        title: '本会话暂无插件计划',
        description: '当电脑端在会话中下发插件相关计划时，会在这里展示来源与载荷',
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      itemCount: events.length,
      separatorBuilder: (_, _) => const RemoteDivider(),
      itemBuilder: (BuildContext context, int index) {
        final SessionLogEvent event = events[index];
        final List<MapEntry<Object?, Object?>> entries = event.data.entries
            .take(6)
            .toList();
        return RemotePaperItem(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    AppIcons.puzzle,
                    size: AppIconSize.sm,
                    color: tokens.primaryText,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      event.type,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        fontWeight: FontWeight.w600,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  Text(
                    '#${event.seq}',
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: tokens.textTertiary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              for (final MapEntry<Object?, Object?> entry in entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                  // 布尔值用语义色（契约 §8.12g.6）：键名保持中性色不变，
                  // 值按真 / 假分开，让「这一项通过」不用读字面才认得出。
                  child: Text.rich(
                    TextSpan(
                      children: <InlineSpan>[
                        TextSpan(
                          text: '${entry.key}: ',
                          style: TextStyle(color: tokens.textSecondary),
                        ),
                        TextSpan(
                          text: '${entry.value}',
                          style: TextStyle(
                            color: switch (entry.value) {
                              true => SemanticColors.successOf(context),
                              false => tokens.textTertiary,
                              _ => tokens.textSecondary,
                            },
                          ),
                        ),
                      ],
                    ),
                    style: TextStyle(
                      fontFamily: PartnerTypography.fontFamilyMono,
                      fontSize: PartnerTypography.caption,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

String _subagentModeLabel(SubagentMode mode) {
  return switch (mode) {
    SubagentMode.continuable => '可续对话',
    SubagentMode.oneShot => '一次性',
    SubagentMode.external => '外部执行',
    SubagentMode.unknown => '子任务',
  };
}

String _teamTaskStatusLabel(String status) {
  return switch (status) {
    'completed' => '已完成',
    'in_progress' => '进行中',
    _ => '待处理',
  };
}

class _SubagentPromptSheetBody extends StatefulWidget {
  const _SubagentPromptSheetBody({required this.onSubmit});

  final void Function(String text) onSubmit;

  @override
  State<_SubagentPromptSheetBody> createState() =>
      _SubagentPromptSheetBodyState();
}

class _SubagentPromptSheetBodyState extends State<_SubagentPromptSheetBody> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          controller: _ctrl,
          label: '补充说明或继续指示',
          hint: '输入要发送给该子智能体的下一条指令',
          maxLines: 3,
        ),
        const SizedBox(height: AppSpacing.md),
        RemoteTextSubmit(
          controller: _ctrl,
          label: '发送指示',
          icon: AppIcons.send,
          onSubmit: widget.onSubmit,
        ),
      ],
    );
  }
}
