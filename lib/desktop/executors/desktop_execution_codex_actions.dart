part of 'desktop_execution_action_panel.dart';

/// Codex 线程的新回合、定向插话与当前回合停止。
class CodexThreadActions extends StatefulWidget {
  const CodexThreadActions({
    super.key,
    required this.runtime,
    required this.threadId,
    required this.onRefresh,
  });

  final DesktopExecutionRuntime runtime;
  final String threadId;
  final Future<void> Function() onRefresh;

  @override
  State<CodexThreadActions> createState() => _CodexThreadActionsState();
}

final class _CodexThreadActionsState extends State<CodexThreadActions> {
  final _controller = TextEditingController();
  String? _activeTurnId;
  bool _turnChecked = false;
  String? _busy;
  String? _notice;
  bool _noticeIsError = false;

  @override
  void initState() {
    super.initState();
    _loadActiveTurn(silent: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadActiveTurn({required bool silent}) async {
    try {
      final turn = await widget.runtime.codexActiveTurn(widget.threadId);
      if (!mounted) return;
      setState(() {
        _activeTurnId = turn;
        _turnChecked = true;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _activeTurnId = null;
        _turnChecked = false;
      });
      if (!silent) _showNotice(_humanCodexError(error), error: true);
    }
  }

  void _showNotice(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _notice = text;
      _noticeIsError = error;
    });
  }

  Future<void> _checkTurn() async {
    if (_busy != null) return;
    setState(() {
      _busy = 'check';
      _notice = null;
    });
    await _loadActiveTurn(silent: false);
    if (mounted) setState(() => _busy = null);
  }

  Future<void> _startTurn() async {
    if (_busy != null) return;
    final text = _controller.text.trim();
    if (text.isEmpty) {
      _showNotice('请输入要发送的内容。', error: true);
      return;
    }
    setState(() {
      _busy = 'start';
      _notice = null;
    });
    try {
      await widget.runtime.startCodexTurn(
        threadId: widget.threadId,
        text: text,
      );
      if (!mounted) return;
      _controller.clear();
      await _loadActiveTurn(silent: true);
      _showNotice('已发起新回合。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanCodexError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _steerTurn() async {
    if (_busy != null) return;
    final text = _controller.text.trim();
    if (text.isEmpty) {
      _showNotice('请输入要补充的内容。', error: true);
      return;
    }
    setState(() {
      _busy = 'steer';
      _notice = null;
    });
    try {
      final current = await widget.runtime.codexActiveTurn(widget.threadId);
      if (!mounted) return;
      if (current == null) {
        setState(() {
          _activeTurnId = null;
          _turnChecked = true;
        });
        _showNotice('当前没有进行中的回合，请改用发起新回合。', error: true);
        return;
      }
      await widget.runtime.steerCodexTurn(
        threadId: widget.threadId,
        text: text,
        expectedTurnId: current,
      );
      if (!mounted) return;
      _controller.clear();
      setState(() {
        _activeTurnId = current;
        _turnChecked = true;
      });
      _showNotice('已补充到当前回合。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      final changed =
          error is CodexAppServerFailure &&
          (error.code == 'steer-turn-changed' ||
              error.code == 'steer-rejected');
      if (changed) {
        await _loadActiveTurn(silent: true);
      }
      if (!mounted) return;
      _showNotice(_humanCodexError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _interruptTurn() async {
    if (_busy != null) return;
    setState(() {
      _busy = 'interrupt';
      _notice = null;
    });
    try {
      final current = await widget.runtime.codexActiveTurn(widget.threadId);
      if (!mounted) return;
      if (current == null) {
        setState(() {
          _activeTurnId = null;
          _turnChecked = true;
        });
        _showNotice('当前没有进行中的回合。', error: true);
        return;
      }
      final stopped = await widget.runtime.interruptCodexTurn(
        threadId: widget.threadId,
        turnId: current,
      );
      if (!mounted) return;
      await _loadActiveTurn(silent: true);
      _showNotice(stopped ? '本轮已停止。' : '已发出停止请求，尚未确认本轮结束。', error: !stopped);
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanCodexError(error), error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!widget.runtime.codexCanControl) return const SizedBox.shrink();
    final hasActiveTurn = _activeTurnId != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          AppInput(
            key: ValueKey<String>(
              'desktop.execution.codex.input.${widget.threadId}',
            ),
            controller: _controller,
            hint: '输入要发送到这条会话的内容',
            maxLines: 2,
          ),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              AppButton(
                key: ValueKey<String>(
                  'desktop.execution.codex.start.${widget.threadId}',
                ),
                label: '发起新回合',
                loading: _busy == 'start',
                loadingLabel: '正在发起',
                onPressed: _busy == null ? _startTurn : null,
              ),
              if (hasActiveTurn)
                AppButton(
                  key: ValueKey<String>(
                    'desktop.execution.codex.steer.${widget.threadId}',
                  ),
                  variant: AppButtonVariant.secondary,
                  label: '现在补充（插话）',
                  loading: _busy == 'steer',
                  loadingLabel: '正在补充',
                  onPressed: _busy == null ? _steerTurn : null,
                ),
              if (hasActiveTurn)
                AppButton(
                  key: ValueKey<String>(
                    'desktop.execution.codex.interrupt.${widget.threadId}',
                  ),
                  variant: AppButtonVariant.neutralText,
                  label: '停止本轮',
                  loading: _busy == 'interrupt',
                  loadingLabel: '正在请求停止',
                  onPressed: _busy == null ? _interruptTurn : null,
                ),
              AppButton(
                key: ValueKey<String>(
                  'desktop.execution.codex.check.${widget.threadId}',
                ),
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                label: '核对当前回合',
                loading: _busy == 'check',
                onPressed: _busy == null ? _checkTurn : null,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            _turnChecked
                ? hasActiveTurn
                      ? '当前有进行中的回合，补充会交给这个回合。'
                      : '当前没有进行中的回合。'
                : '当前回合状态尚未核对。',
            style: theme.textTheme.bodySmall,
          ),
          if (_notice case final notice?) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Text(
              notice,
              key: ValueKey<String>(
                'desktop.execution.codex.notice.${widget.threadId}',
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

/// Codex 服务端主动发来的审批与提问请求。
class CodexPendingRequestsPanel extends StatefulWidget {
  const CodexPendingRequestsPanel({
    super.key,
    required this.runtime,
    required this.onRefresh,
  });

  final DesktopExecutionRuntime runtime;
  final Future<void> Function() onRefresh;

  @override
  State<CodexPendingRequestsPanel> createState() =>
      _CodexPendingRequestsPanelState();
}

final class _CodexPendingRequestsPanelState
    extends State<CodexPendingRequestsPanel> {
  StreamSubscription<CodexServerRequest>? _subscription;
  final Map<String, TextEditingController> _controllers =
      <String, TextEditingController>{};
  String? _busyKey;
  String? _notice;
  bool _noticeIsError = false;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(covariant CodexPendingRequestsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.runtime, widget.runtime)) {
      _subscription?.cancel();
      _subscribe();
    }
  }

  void _subscribe() {
    _subscription = widget.runtime.codexRequestChanges.listen((_) {
      scheduleMicrotask(() {
        if (mounted) setState(() {});
      });
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  TextEditingController _controllerFor(String key) =>
      _controllers.putIfAbsent(key, TextEditingController.new);

  void _showNotice(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _notice = text;
      _noticeIsError = error;
    });
  }

  Future<void> _answerApproval(
    CodexServerRequest request, {
    required bool accept,
  }) async {
    if (_busyKey != null) return;
    setState(() {
      _busyKey = 'approval:${request.id}:$accept';
      _notice = null;
    });
    try {
      await widget.runtime.answerCodexApproval(
        requestId: request.id,
        accept: accept,
      );
      if (!mounted) return;
      _showNotice(accept ? '已允许这项操作。' : '已拒绝这项操作。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanCodexError(error), error: true);
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  Future<void> _submitQuestion(CodexServerRequest request) async {
    if (_busyKey != null) return;
    final entries = _questionEntries(request.params);
    if (entries.isEmpty) {
      _showNotice('这项请求没有可填写的回答项。', error: true);
      return;
    }
    final answers = <String, Object?>{};
    for (final entry in entries) {
      final key = '${request.id}:${entry.id}';
      final text = _controllerFor(key).text.trim();
      if (text.isEmpty) {
        _showNotice('请填写回答后再提交。', error: true);
        return;
      }
      answers[entry.id] = <String, Object?>{
        'answers': <String>[text],
      };
    }
    setState(() {
      _busyKey = 'question:${request.id}';
      _notice = null;
    });
    try {
      await widget.runtime.answerCodexQuestion(
        requestId: request.id,
        result: <String, Object?>{'answers': answers},
      );
      if (!mounted) return;
      _disposeControllersFor(request.id);
      _showNotice('回答已提交。');
      await widget.onRefresh();
    } on Object catch (error) {
      if (!mounted) return;
      _showNotice(_humanCodexError(error), error: true);
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  void _disposeControllersFor(Object requestId) {
    final prefix = '$requestId:';
    final keys = _controllers.keys
        .where((key) => key.startsWith(prefix))
        .toList(growable: false);
    for (final key in keys) {
      _controllers.remove(key)?.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!widget.runtime.codexCanControl) return const SizedBox.shrink();
    final requests = widget.runtime.pendingCodexRequests;
    if (requests.isEmpty && _notice == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (requests.isNotEmpty) ...<Widget>[
            Text('等待处理的请求', style: theme.textTheme.titleMedium),
            const SizedBox(height: AppSpacing.xs),
          ],
          if (_notice case final notice?) ...<Widget>[
            Text(
              notice,
              key: const ValueKey<String>(
                'desktop.execution.codex.requests.notice',
              ),
              style: _noticeIsError
                  ? TextStyle(color: theme.colorScheme.error)
                  : theme.textTheme.bodySmall,
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
          for (final request in requests)
            if (request.method.endsWith('/requestApproval'))
              _approvalCard(context, request)
            else if (request.method.contains('requestUserInput') ||
                request.method.contains('elicitation'))
              _questionCard(context, request)
            else
              Card(
                key: ValueKey<String>(
                  'desktop.execution.codex.request.${request.id}',
                ),
                margin: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.md),
                  child: Text(
                    '有一项请求当前还不能在这里处理，请刷新后查看。',
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
              ),
        ],
      ),
    );
  }

  Widget _approvalCard(BuildContext context, CodexServerRequest request) {
    final theme = Theme.of(context);
    final busyAllow = _busyKey == 'approval:${request.id}:true';
    final busyDeny = _busyKey == 'approval:${request.id}:false';
    return Card(
      key: ValueKey<String>('desktop.execution.codex.request.${request.id}'),
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('需要确认的操作', style: theme.textTheme.titleSmall),
            const SizedBox(height: AppSpacing.xs),
            Text(_approvalSummary(request), style: theme.textTheme.bodyMedium),
            const SizedBox(height: AppSpacing.xs),
            Text('允许后，这项操作会继续执行；拒绝后它不会执行。', style: theme.textTheme.bodySmall),
            const SizedBox(height: AppSpacing.sm),
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: <Widget>[
                AppButton(
                  key: ValueKey<String>(
                    'desktop.execution.codex.approval.allow.${request.id}',
                  ),
                  label: '允许',
                  loading: busyAllow,
                  onPressed: _busyKey == null
                      ? () => _answerApproval(request, accept: true)
                      : null,
                ),
                AppButton(
                  key: ValueKey<String>(
                    'desktop.execution.codex.approval.deny.${request.id}',
                  ),
                  variant: AppButtonVariant.neutralText,
                  label: '拒绝',
                  loading: busyDeny,
                  onPressed: _busyKey == null
                      ? () => _answerApproval(request, accept: false)
                      : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _questionCard(BuildContext context, CodexServerRequest request) {
    final theme = Theme.of(context);
    final entries = _questionEntries(request.params);
    final busy = _busyKey == 'question:${request.id}';
    return Card(
      key: ValueKey<String>('desktop.execution.codex.request.${request.id}'),
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('需要你的回答', style: theme.textTheme.titleSmall),
            const SizedBox(height: AppSpacing.sm),
            for (final entry in entries) ...<Widget>[
              Text(entry.text, style: theme.textTheme.bodyMedium),
              const SizedBox(height: AppSpacing.xs),
              AppInput(
                key: ValueKey<String>(
                  'desktop.execution.codex.question.input.'
                  '${request.id}.${entry.id}',
                ),
                controller: _controllerFor('${request.id}:${entry.id}'),
                hint: entry.options.isEmpty
                    ? '输入回答'
                    : '输入回答，可参考：${entry.options.join(' / ')}',
                maxLines: 2,
              ),
              const SizedBox(height: AppSpacing.sm),
            ],
            AppButton(
              key: ValueKey<String>(
                'desktop.execution.codex.question.submit.${request.id}',
              ),
              label: '提交回答',
              loading: busy,
              onPressed: _busyKey == null
                  ? () => _submitQuestion(request)
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}
