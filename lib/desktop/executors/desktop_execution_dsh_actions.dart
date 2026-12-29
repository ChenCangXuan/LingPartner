part of 'desktop_execution_action_panel.dart';

/// DSH 会话的排队发送、队列取消与整会话停止。
///
/// 这里只做已经核实来源上的普通排队，不冒充定向插话，也不提供只停一轮。
class DshThreadActions extends StatefulWidget {
  const DshThreadActions({
    super.key,
    required this.runtime,
    required this.sessionId,
    required this.title,
    required this.onRefresh,
  });

  final DesktopExecutionRuntime runtime;
  final String sessionId;
  final String title;
  final Future<void> Function() onRefresh;

  @override
  State<DshThreadActions> createState() => _DshThreadActionsState();
}

final class _DshThreadActionsState extends State<DshThreadActions> {
  final _controller = TextEditingController();
  List<DesktopQueuedPrompt> _queue = const <DesktopQueuedPrompt>[];
  bool _queueLoaded = false;
  String? _busy;
  String? _notice;
  bool _noticeIsError = false;

  @override
  void initState() {
    super.initState();
    _loadQueue();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadQueue() async {
    if (!widget.runtime.dshCanControl) return;
    try {
      final queue = await widget.runtime.refreshDshQueue(widget.sessionId);
      if (!mounted) return;
      setState(() {
        _queue = queue;
        _queueLoaded = true;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _queue = const <DesktopQueuedPrompt>[];
        _queueLoaded = true;
        _notice = _humanDshError(error);
        _noticeIsError = true;
      });
    }
  }

  void _showNotice(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _notice = text;
      _noticeIsError = error;
    });
  }

  Future<void> _refreshQueueQuietly() async {
    try {
      final queue = await widget.runtime.refreshDshQueue(widget.sessionId);
      if (!mounted) return;
      setState(() {
        _queue = queue;
        _queueLoaded = true;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _queue = const <DesktopQueuedPrompt>[];
        _queueLoaded = true;
      });
    }
  }

  Future<void> _sendQueued() async {
    if (_busy != null) return;
    final text = _controller.text.trim();
    if (text.isEmpty) {
      _showNotice('请输入要发送的内容。', error: true);
      return;
    }
    setState(() {
      _busy = 'queue';
      _notice = null;
    });
    try {
      await widget.runtime.queueDshPrompt(
        sessionId: widget.sessionId,
        text: text,
      );
      if (!mounted) return;
      _controller.clear();
      await _refreshQueueQuietly();
      _showNotice('已加入排队，会在当前工作结束后按顺序处理。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanDshError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _cancelQueued(DesktopQueuedPrompt item) async {
    if (_busy != null) return;
    setState(() {
      _busy = 'cancel:${item.id}';
      _notice = null;
    });
    try {
      await widget.runtime.removeDshQueuedPrompt(
        sessionId: widget.sessionId,
        itemId: item.id,
      );
      if (!mounted) return;
      await _refreshQueueQuietly();
      _showNotice('已取消这条排队内容。');
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanDshError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _stopWholeSession() async {
    if (_busy != null) return;
    final confirmed = await AppConfirmDialog.show(
      context,
      title: '停止整个会话？',
      content:
          '会停止「${widget.title}」整个会话的当前工作，不是只停一轮。'
          '已经开始的工具和文件改动不会因此撤回。',
      confirmLabel: '停止整个会话',
      cancelLabel: '保留会话',
      rootKey: const ValueKey<String>(
        'desktop.execution.dsh.stopConfirm',
      ),
      confirmKey: const ValueKey<String>(
        'desktop.execution.dsh.stopConfirm.confirm',
      ),
      cancelKey: const ValueKey<String>(
        'desktop.execution.dsh.stopConfirm.cancel',
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = 'stop';
      _notice = null;
    });
    try {
      await widget.runtime.cancelDshWholeSession(widget.sessionId);
      if (!mounted) return;
      await _refreshQueueQuietly();
      _showNotice('已请求停止整个会话，是否停下以实际状态为准。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanDshError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!widget.runtime.dshCanControl) return const SizedBox.shrink();
    final canCancelWhole = widget.runtime.dshCanCancelWholeSession;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('补充到这条会话', style: theme.textTheme.titleMedium),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '内容会排到当前工作结束后的轮次，不会打断正在进行的步骤。',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: AppSpacing.sm),
          AppInput(
            key: ValueKey<String>(
              'desktop.execution.dsh.input.${widget.sessionId}',
            ),
            controller: _controller,
            hint: '输入要排队发送的内容',
            maxLines: 2,
          ),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              AppButton(
                key: ValueKey<String>(
                  'desktop.execution.dsh.queue.${widget.sessionId}',
                ),
                label: '排队发送',
                loading: _busy == 'queue',
                loadingLabel: '正在排队',
                onPressed: _busy == null ? _sendQueued : null,
              ),
              if (canCancelWhole)
                AppButton(
                  key: ValueKey<String>(
                    'desktop.execution.dsh.stop.${widget.sessionId}',
                  ),
                  variant: AppButtonVariant.neutralText,
                  label: '停止当前会话',
                  loading: _busy == 'stop',
                  loadingLabel: '正在请求停止',
                  onPressed: _busy == null ? _stopWholeSession : null,
                ),
            ],
          ),
          if (canCancelWhole) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '停止会作用于整个会话，不是只停当前一轮。',
              style: theme.textTheme.bodySmall,
            ),
          ],
          if (_queueLoaded) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text('待发送队列', style: theme.textTheme.titleSmall),
            const SizedBox(height: AppSpacing.xs),
            if (_queue.isEmpty)
              Text('当前没有待发送内容。', style: theme.textTheme.bodySmall)
            else
              for (final item in _queue)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          item.text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      AppButton(
                        key: ValueKey<String>(
                          'desktop.execution.dsh.queue.cancel.'
                          '${widget.sessionId}.${item.id}',
                        ),
                        variant: AppButtonVariant.neutralText,
                        size: AppButtonSize.small,
                        label: '取消此项',
                        loading: _busy == 'cancel:${item.id}',
                        onPressed: _busy == null
                            ? () => _cancelQueued(item)
                            : null,
                      ),
                    ],
                  ),
                ),
          ],
          if (_notice case final notice?) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Text(
              notice,
              key: ValueKey<String>(
                'desktop.execution.dsh.notice.${widget.sessionId}',
              ),
              style: _noticeIsError
                  ? TextStyle(color: theme.colorScheme.error)
                  : theme.textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }
}
