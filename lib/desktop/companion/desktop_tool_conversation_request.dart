part of 'desktop_tool_conversation.dart';

// 同一连接重新打开阅读页时，未撤下的权限请求仍只能投递一次。
// 弱关联只记当前待处理的请求标识，不保留用户选择和正文。
final _decisions = Expando<Set<String>>();

// 端口可以刷新对象或原地更新选项。保存上次展示的完整题面，避免同号换题沿用旧决定。
WorkToolAsk _copyRequest(WorkToolAsk ask) => WorkToolAsk(
  id: ask.id,
  kind: ask.kind,
  title: ask.title,
  description: ask.description,
  options: List.unmodifiable(ask.options),
  acceptsText: ask.acceptsText,
);

bool _sameRequest(WorkToolAsk a, WorkToolAsk b) =>
    a.id == b.id &&
    a.kind == b.kind &&
    a.title == b.title &&
    a.description == b.description &&
    a.acceptsText == b.acceptsText &&
    listEquals(a.options, b.options);

class _RequestCard extends StatefulWidget {
  const _RequestCard({
    super.key,
    required this.name,
    required this.ask,
    required this.port,
    required this.connected,
    required this.current,
    this.beforeSubmit,
  });

  final String name;
  final WorkToolAsk ask;
  final WorkToolPort port;
  final bool connected;
  final bool Function() current;
  final Future<void> Function()? beforeSubmit;

  @override
  State<_RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends State<_RequestCard>
    with AutomaticKeepAliveClientMixin {
  final _text = TextEditingController();
  WorkToolOption? _choice;
  String? _sent, _error, _checkFailure;
  bool _sending = false;

  @override
  bool get wantKeepAlive => true;

  WorkToolAsk get _ask => widget.ask;
  bool get _permission => _ask.kind == WorkToolQuestion.permission;
  bool get _freeText => !_permission && _ask.acceptsText;
  bool get _locked =>
      _sending || _sent != null || (_permission && _error != null);

  String? get _unavailable {
    if (_ask.title.trim().isEmpty && _ask.description.trim().isEmpty) {
      return '缺少请求说明，请到工具中核对。';
    }
    if (_ask.options.isEmpty && !_freeText) {
      return _permission ? '工具没有提供审批选项，请到工具中处理。' : '请到工具中答复这个问题。';
    }
    final ids = <String>{}, labels = <String>{};
    for (final option in _ask.options) {
      final id = option.id.trim(), label = option.label.trim();
      if (id.isEmpty || label.isEmpty || !ids.add(id) || !labels.add(label)) {
        return '无法区分这些选项，请到工具中核对。';
      }
    }
    return null;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!mounted || _locked || !widget.connected || _unavailable != null) {
      return;
    }
    final choice = _choice;
    final text = choice == null && _freeText ? _text.text.trim() : null;
    if (choice == null &&
        (text == null || text.isEmpty || !_text.value.composing.isCollapsed)) {
      return;
    }
    if (!widget.current()) {
      setState(() => _error = '这项请求已变化，请核对工具中的最新内容。');
      return;
    }
    final check = widget.beforeSubmit;
    if (check != null) {
      setState(() {
        _checkFailure = null;
        _sending = true;
      });
      try {
        await check();
        if (!mounted) return;
        if (!widget.current()) {
          setState(() => _error = '这项请求已变化，请核对工具中的最新内容。');
          return;
        }
      } on Object catch (error) {
        // No decision has gone to the tool yet. Keep the choice so a
        // transient failed read can be retried after checking the task.
        if (mounted) {
          setState(() => _checkFailure = _message(error, '未能核对交办，尚未提交答复。'));
        }
        return;
      } finally {
        if (mounted) setState(() => _sending = false);
      }
    }
    if (_permission && !(_decisions[widget.port] ??= <String>{}).add(_ask.id)) {
      setState(() => _error = '这项决定已经尝试提交。');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      // 严格回传用户所选的原始标识。不得推断允许/拒绝、合并多题或用消息替代审批。
      await widget.port.answer(_ask.id, optionId: choice?.id, text: text);
      if (!mounted) return;
      setState(() => _sent = choice?.label ?? text);
    } catch (error) {
      if (!mounted) return;
      // 权限决定可能已送达，无法从异常判断终态。保留本题与决定，禁止重复回投。
      setState(() => _error = _message(error, '未能确认答复是否送达。'));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Widget _option(WorkToolOption option) {
    final selected = _choice == option;
    return PartnerActionRow(
      title: option.label,
      selected: selected,
      icon: selected ? AppIcons.checkCircle : AppIcons.uncheckedCircle,
      trailing: const SizedBox.shrink(),
      onTap: !widget.connected || _locked
          ? null
          : () {
              setState(() {
                _choice = selected ? null : option;
                _checkFailure = null;
                _error = null;
              });
            },
    );
  }

  Widget _controls() {
    final c = context.tokenColors;
    if (_unavailable case final message?) {
      return Text(
        message,
        style: context.textTheme.bodyMedium?.copyWith(color: c.textPrimary),
      );
    }
    if (_sent case final reply?) {
      return Semantics(
        liveRegion: true,
        child: Text(
          '已提交「$reply」，等待工具确认',
          style: context.textTheme.bodyMedium?.copyWith(color: c.primaryText),
        ),
      );
    }
    if (_permission &&
        !_sending &&
        _error == null &&
        (_decisions[widget.port]?.contains(_ask.id) ?? false)) {
      return Text(
        '这项决定已经尝试提交，请到工具中核对。',
        style: context.textTheme.bodyMedium?.copyWith(color: c.textSecondary),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final option in _ask.options) _option(option),
        if (_freeText && _choice == null)
          TextField(
            key: ValueKey('desktop.tool.reply.${_ask.id}'),
            contextMenuBuilder: AppTextSelectionMenu.editable,
            controller: _text,
            readOnly: _sending,
            minLines: 1,
            maxLines: 4,
            style: PartnerTypography.chatInput(c),
            decoration: InputDecoration(
              hintText: _ask.options.isEmpty ? '写下答复' : '或填写其他答案',
              isDense: true,
            ),
          ),
        if (_checkFailure case final message?) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            message,
            style: context.textTheme.bodyMedium?.copyWith(color: c.statusError),
          ),
        ],
        if (_error case final error?) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _permission ? '$error 请到工具中核对决定。' : error,
            style: context.textTheme.bodyMedium?.copyWith(color: c.statusError),
          ),
        ],
        if (!_permission || _error == null) ...[
          const SizedBox(height: AppSpacing.sm),
          Align(
            alignment: Alignment.centerRight,
            child: ValueListenableBuilder(
              valueListenable: _text,
              builder: (context, value, _) {
                final ready =
                    widget.connected &&
                    !_locked &&
                    (_choice != null ||
                        (_freeText &&
                            value.text.trim().isNotEmpty &&
                            value.composing.isCollapsed));
                return AppButton(
                  key: ValueKey('desktop.tool.submit.${_ask.id}'),
                  label: _sending
                      ? '正在提交'
                      : _permission
                      ? '提交决定'
                      : _error == null
                      ? '提交答复'
                      : '重试答复',
                  size: AppButtonSize.small,
                  onPressed: ready ? _submit : null,
                );
              },
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.tokenColors;
    final type = context.textTheme;
    final accent = _permission ? c.textPrimary : c.primaryText;
    return Container(
      margin: const EdgeInsets.only(top: AppSpacing.lg),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: _permission ? c.statusWarningTint : c.primaryTint1,
        borderRadius: BorderRadius.circular(context.shape.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                _permission ? AppIcons.securityAlert : AppIcons.help,
                size: AppIconSize.md,
                color: accent,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  _permission
                      ? '权限审批 · ${widget.name}'
                      : '需要答复 · ${widget.name}',
                  style: type.labelLarge?.copyWith(color: accent),
                ),
              ),
            ],
          ),
          if (_ask.title.trim().isNotEmpty) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              _ask.title,
              style: type.titleMedium?.copyWith(
                color: c.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          if (_ask.description.trim().isNotEmpty) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              _ask.description,
              style: type.bodyMedium?.copyWith(
                color: c.textPrimary,
                height: PartnerLayout.rowLeading,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          SelectionContainer.disabled(child: _controls()),
        ],
      ),
    );
  }
}
