part of 'desktop_window_execution_page.dart';

final class _ProviderCard extends StatelessWidget {
  const _ProviderCard({
    super.key,
    required this.provider,
    required this.filter,
    required this.onReview,
    required this.canReview,
    required this.runtime,
    required this.onRefresh,
    required this.codexThreadFactsOf,
    required this.onContinueCodexThread,
    required this.readLocalCodexConversation,
    required this.continuingThreads,
    required this.continueNotices,
  });

  final DesktopExecutionProvider provider;
  final String filter;
  final Future<void> Function(String)? onReview;
  final bool Function(String)? canReview;
  final DesktopExecutionRuntime runtime;
  final Future<void> Function() onRefresh;
  final DesktopCodexThreadFacts? Function(String threadId)? codexThreadFactsOf;
  final void Function(String threadId)? onContinueCodexThread;
  final DesktopLocalConversationReader? readLocalCodexConversation;
  final Set<String> continuingThreads;
  final Map<String, String> continueNotices;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = provider.provider == ExecutionProvider.dsh ? 'DSH' : 'Codex';
    final canControl =
        provider.canControl &&
        (provider.provider == ExecutionProvider.dsh
            ? runtime.dshCanControl
            : runtime.codexCanControl);
    final factsByThread = <String, DesktopCodexThreadFacts>{};
    final usesCodexFacts =
        provider.provider == ExecutionProvider.codex &&
        codexThreadFactsOf != null;
    if (usesCodexFacts) {
      for (final thread in provider.threads) {
        final facts = codexThreadFactsOf!(thread.thread);
        if (facts != null) factsByThread[thread.thread] = facts;
      }
    }
    bool canOperate(DesktopExecutionThread thread) {
      if (provider.provider != ExecutionProvider.codex) return canControl;
      final facts = factsByThread[thread.thread];
      if (!usesCodexFacts) return canControl;
      return facts != null && canControl && facts.isManaged;
    }

    bool canContinue(DesktopExecutionThread thread) {
      if (provider.provider != ExecutionProvider.codex) return false;
      final facts = factsByThread[thread.thread];
      if (facts == null) return false;
      final decision = DesktopCodexThreadPolicy.evaluate(
        facts: facts,
        running: thread.running,
        status: thread.status,
      );
      return decision.canOfferContinue && onContinueCodexThread != null;
    }

    bool canReadConversation(DesktopExecutionThread thread) {
      if (provider.provider != ExecutionProvider.codex) return false;
      if (readLocalCodexConversation == null) return false;
      final facts = factsByThread[thread.thread];
      return facts != null &&
          facts.isExternal &&
          facts.localConversationReadable;
    }

    final hasControlledThread = provider.threads.any(canOperate);
    final connectedLabel = usesCodexFacts
        ? '已连接'
        : canControl
        ? '来源已就绪，可操作'
        : '只读已就绪';
    final status = switch (provider.status) {
      DesktopExecutionProviderStatus.connected => (
        connectedLabel,
        '来源已核实，可查看 ${provider.threads.length} 条会话。',
      ),
      DesktopExecutionProviderStatus.unavailable => (
        '当前不可用',
        '来源曾经存在，但这次没有可核实的连接。',
      ),
      DesktopExecutionProviderStatus.unknown => (
        '状态未知',
        _unknownReason(provider.reason),
      ),
      DesktopExecutionProviderStatus.blocked => (
        '暂未开放',
        _blockedReason(provider.reason),
      ),
    };
    final String? capabilityNote;
    if (provider.provider == ExecutionProvider.dsh && canControl) {
      capabilityNote = '可把内容排到这条会话的后续轮次，或停止整个会话；不能只停当前一轮，也不能定向插话。';
    } else if (provider.provider == ExecutionProvider.codex &&
        !usesCodexFacts &&
        canControl) {
      capabilityNote = '可发起新回合、向进行中的回合补充或停止本轮；应答只对仍待处理的请求生效。';
    } else if (!usesCodexFacts ||
        provider.status != DesktopExecutionProviderStatus.connected) {
      capabilityNote = '精确停轮、定向插话和无法确认归属的审批不会在这里提供。';
    } else {
      capabilityNote = null;
    }
    bool matches(DesktopExecutionThread item) {
      if (filter.isEmpty || label.toLowerCase().contains(filter)) return true;
      final directory = factsByThread[item.thread]?.directoryLabel
          ?.replaceAll(r'\', '/')
          .split('/')
          .last;
      return item.title.toLowerCase().contains(filter) ||
          (directory?.toLowerCase().contains(filter) ?? false);
    }

    final visible = provider.threads.where(matches).length;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(child: Text(label, style: theme.textTheme.titleLarge)),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  status.$1,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              filter.isNotEmpty && provider.canRead
                  ? '共 ${provider.threads.length} 条会话，显示 $visible 条'
                  : status.$2,
              style: theme.textTheme.bodyMedium,
            ),
            if (capabilityNote case final note?) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Text(
                note,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            if (provider.provider == ExecutionProvider.dsh &&
                provider.status == DesktopExecutionProviderStatus.connected &&
                !runtime.dshCanControl)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs),
                child: Text(
                  '写入授权未开启，当前只能查看。',
                  key: const ValueKey<String>(
                    'desktop.execution.dsh.writeGrantOff',
                  ),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            if (provider.provider == ExecutionProvider.codex &&
                canControl &&
                (!usesCodexFacts || hasControlledThread))
              CodexPendingRequestsPanel(runtime: runtime, onRefresh: onRefresh),
            if (filter.isNotEmpty && visible == 0 && provider.canRead)
              const Padding(
                padding: EdgeInsets.only(top: AppSpacing.md),
                child: Text('没有匹配的会话'),
              ),
            // Filtering must not dispose running conversations or their drafts.
            for (final thread in provider.threads)
              Offstage(
                key: ValueKey((provider.provider, thread.thread)),
                offstage: !matches(thread),
                child: ExcludeFocus(
                  excluding: !matches(thread),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Divider(height: AppSpacing.xxl),
                      _threadTile(
                        context,
                        thread,
                        factsByThread[thread.thread],
                        operable: canOperate(thread),
                        continuable: canContinue(thread),
                        readableLocally: canReadConversation(thread),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _threadTile(
    BuildContext context,
    DesktopExecutionThread thread,
    DesktopCodexThreadFacts? facts, {
    required bool operable,
    required bool continuable,
    required bool readableLocally,
  }) {
    final theme = Theme.of(context);
    final externalPanel =
        provider.provider == ExecutionProvider.codex &&
        facts != null &&
        facts.isExternal;
    final unverified =
        provider.provider == ExecutionProvider.codex &&
        codexThreadFactsOf != null &&
        facts == null;
    final reviewable =
        externalPanel &&
        readableLocally &&
        thread.running != true &&
        !continuable &&
        onReview != null &&
        canReview?.call(thread.thread) == true;
    final notice = continueNotices[thread.thread];
    if (externalPanel && onReview != null && !continuable && readableLocally) {
      final reason = thread.running == true
          ? '正在运行 · 仅查看'
          : reviewable
          ? '继续时文件只读'
          : facts.resumeBlocker == null
          ? '仅查看'
          : DesktopCodexThreadPolicy.reason(facts.resumeBlocker!);
      final directory = facts.directoryLabel
          ?.replaceAll(r'\', '/')
          .split('/')
          .last;
      final heading = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            thread.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            [?directory, ?facts.modelLabel, reason].join('  ·  '),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (notice != null)
            Text(
              notice,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
        ],
      );
      final actions = _codexThreadActions(
        context,
        thread,
        continuable: false,
        readableLocally: true,
        reviewable: reviewable,
      );
      return LayoutBuilder(
        builder: (context, box) {
          if (box.maxWidth < 760) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                heading,
                const SizedBox(height: AppSpacing.md),
                actions,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: heading),
              const SizedBox(width: AppSpacing.lg),
              actions,
            ],
          );
        },
      );
    }
    final trailing = facts == null
        ? (operable && !unverified ? '可操作' : '仅查看')
        : facts.isManaged
        ? (operable ? '可操作' : '仅查看')
        : continuable
        ? '可继续'
        : '仅查看';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Text(
                thread.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Text(
              trailing,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          thread.running == true ? '正在运行' : _statusLabel(thread.status),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        if (facts != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: CodexThreadFacts(
              facts: facts,
              running: thread.running,
              status: thread.status,
              operable: operable,
              canContinue: continuable,
            ),
          ),
        if (unverified)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: Text(
              '尚未核实原会话，当前只能查看。',
              key: ValueKey<String>(
                'desktop.execution.codex.reason.${thread.thread}',
              ),
              style: theme.textTheme.bodyMedium,
            ),
          ),
        if (provider.provider == ExecutionProvider.codex)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: _codexThreadActions(
              context,
              thread,
              continuable: continuable,
              readableLocally: readableLocally,
              reviewable: false,
            ),
          ),
        if (externalPanel)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: CodexExternalThreadPanel(
              key: ValueKey<String>(
                'desktop.execution.codex.external.${thread.thread}',
              ),
              threadId: thread.thread,
              facts: facts,
              running: thread.running,
              status: thread.status,
              hasContinueEntry: continuable,
            ),
          ),
        if (unverified)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              '可以先查看活动记录，或重新核对后再试。',
              key: ValueKey<String>(
                'desktop.execution.codex.next.${thread.thread}',
              ),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (notice != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(
              notice,
              key: ValueKey<String>(
                'desktop.execution.codex.continueNotice.${thread.thread}',
              ),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        if (operable && provider.provider == ExecutionProvider.dsh)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: DshThreadActions(
              key: ValueKey<String>(
                'desktop.execution.dsh.actions.${thread.thread}',
              ),
              runtime: runtime,
              sessionId: thread.thread,
              title: thread.title,
              onRefresh: onRefresh,
            ),
          ),
        if (operable && provider.provider == ExecutionProvider.codex)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: CodexThreadActions(
              key: ValueKey<String>(
                'desktop.execution.codex.actions.${thread.thread}',
              ),
              runtime: runtime,
              threadId: thread.thread,
              onRefresh: onRefresh,
            ),
          ),
      ],
    );
  }

  Widget _codexThreadActions(
    BuildContext context,
    DesktopExecutionThread thread, {
    required bool continuable,
    required bool readableLocally,
    required bool reviewable,
  }) {
    final busy = continuingThreads.contains(thread.thread);
    return Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      children: <Widget>[
        AppButton(
          key: ValueKey<String>(
            'desktop.execution.codex.activity.${thread.thread}',
          ),
          variant: readableLocally
              ? AppButtonVariant.neutralText
              : AppButtonVariant.secondary,
          label: '活动记录',
          size: AppButtonSize.small,
          onPressed: () {
            unawaited(
              showCodexConversationReader(
                context,
                runtime: runtime,
                threadId: thread.thread,
                threadTitle: thread.title,
              ),
            );
          },
        ),
        if (readableLocally)
          AppButton(
            key: ValueKey<String>(
              'desktop.execution.codex.conversation.${thread.thread}',
            ),
            variant: reviewable
                ? AppButtonVariant.neutralText
                : AppButtonVariant.secondary,
            size: AppButtonSize.small,
            label: '查看对话',
            onPressed: () {
              unawaited(
                showCodexConversationReader(
                  context,
                  runtime: runtime,
                  threadId: thread.thread,
                  threadTitle: thread.title,
                  readLocalCodexConversation: readLocalCodexConversation,
                ),
              );
            },
          ),
        if (reviewable)
          AppButton(
            key: ValueKey('desktop.execution.codex.review.${thread.thread}'),
            label: '核对并继续',
            size: AppButtonSize.small,
            variant: AppButtonVariant.secondary,
            loading: busy,
            loadingLabel: '正在核对',
            onPressed: busy ? null : () => onReview!(thread.thread),
          ),
        if (continuable)
          AppButton(
            key: ValueKey<String>(
              'desktop.execution.codex.continue.${thread.thread}',
            ),
            label: '授权并继续',
            loading: busy,
            loadingLabel: '正在接手',
            onPressed: busy
                ? null
                : () {
                    onContinueCodexThread?.call(thread.thread);
                  },
          ),
      ],
    );
  }
}

String _unknownReason(String reason) => switch (reason) {
  'dsh-service-not-provided' => '尚未取得可核实的 DSH 服务，不能判断是否在运行。',
  'dsh-generation-changed' => '连接在核对时发生变化，不能沿用旧状态。',
  'codex-trusted-transport-unavailable' => '没有取得可信的 Codex 标准流，不能判断是否在运行。',
  'codex-transport-unavailable' => 'Codex 连接未能建立，不能判断是否在运行。',
  'request-timeout' => '来源没有及时回应，当前状态未知。',
  _ => '来源没有给出可核实的当前状态。',
};

String _blockedReason(String reason) => switch (reason) {
  'codex-trusted-launch-not-configured' =>
    '当前版本没有可信的 Codex 启动位置，正式构建不会按名称或工作目录启动。',
  'unsupported-protocol' => '当前来源协议不能证明兼容，已停止接入。',
  'unauthorized-thread' ||
  'unauthorized' ||
  'authorization-revoked' => '当前来源没有允许这次访问。',
  'runtime-closed' => '执行来源已经关闭。',
  _ => '当前条件不足以安全开放执行来源。',
};

String _statusLabel(TimelineStatus status) => switch (status) {
  TimelineStatus.idle => '空闲',
  TimelineStatus.active ||
  TimelineStatus.streaming ||
  TimelineStatus.pending ||
  TimelineStatus.running => '正在运行',
  TimelineStatus.awaitingApproval || TimelineStatus.awaitingInput => '等待处理',
  TimelineStatus.completed || TimelineStatus.succeeded => '已完成',
  TimelineStatus.failed => '上次未完成',
  TimelineStatus.rejected => '未获允许',
  TimelineStatus.cancelled || TimelineStatus.interrupted => '已停止',
  TimelineStatus.updated => '已更新',
  TimelineStatus.unknown => '状态未知',
};
