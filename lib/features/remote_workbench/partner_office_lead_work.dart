part of 'partner_office.dart';

String _workStatus(OfficeData work) => switch (work['state']) {
  'running' => '正在执行',
  'submitted' => '已提交，等待开始',
  'sending' || 'starting' => '等待接单',
  'waiting' => '等你确认',
  'answered' => '待验收',
  'accepted' => '已验收',
  'stopped' => '已停止',
  'failed' => '执行失败',
  _ => '结果待核实',
};

extension _LeadWorkActions on _ThreadState {
  Future<void> _openWork(OfficeData work) async {
    final id = work['id'];
    if (id is! String || _busy) return;
    await _openExecution(id: id);
  }

  Future<void> _decide(String action, [OfficeData? work]) async {
    if (_busy || _cached || _operation != null || _row == null) return;
    final original = _input.text;
    final companion = activeCompanionNotifier.value.activeProfile;
    final rev = _row!['revision'];
    final payload = await AppCenterDialog.showBuilder<OfficeData>(
      context,
      builder: (_) => _LeadWorkForm(
        intent: action,
        request: widget.request,
        root: widget.root,
        name: widget.lead!.name,
        initial: action == 'delegate' ? original : '',
        work: work,
        persona: companion,
        profile: (widget.root['leads'] as List? ?? const [])
            .whereType<OfficeData>()
            .where((entry) => entry['id'] == widget.lead!.id)
            .firstOrNull,
      ),
    );
    if (!mounted || payload == null || _busy || _operation != null) return;
    if (rev != _row?['revision'] ||
        activeCompanionNotifier.value.activePersonaKey !=
            companion.personaKey ||
        work != null && work['personaId'] != companion.personaKey) {
      _actionError('对话或接收汇报的伙伴已变化，请重新核对。');
      return;
    }
    await _act(
      'send',
      answer: payload,
      clearInput: action == 'delegate' && _input.text == original,
    );
  }

  bool get _reporting =>
      (widget.root['leads'] as List? ?? const [])
          .whereType<OfficeData>()
          .where((l) => l['id'] == widget.lead?.id)
          .firstOrNull?['reportEnabled'] !=
      false;
  Future<void> _viewReport(OfficeData work) async {
    if (work['personaId'] != activeCompanionNotifier.value.activePersonaKey) {
      _actionError('请切换到原来接收汇报的伙伴查看。');
      return;
    }
    try {
      final reply = await _call(
        widget.request,
        _command({
          'action': 'read',
          'request': jsonEncode({
            'intent': 'reply',
            'workId': work['id'],
            'messageId': work['messageId'],
            'personaId': work['personaId'],
          }),
        }),
      );
      if (!mounted) return;
      if (reply['workId'] != work['id'] ||
          reply['messageId'] != work['messageId'] ||
          reply['root'] != widget.root['rootId'] ||
          reply['id'] != widget.lead?.id ||
          reply['personaId'] != work['personaId'] ||
          reply['personaId'] !=
              activeCompanionNotifier.value.activePersonaKey ||
          reply['replyText'] is! String) {
        throw const OfficeProblem('没有核对到原回复，请到伙伴对话里查看。');
      }
      await AppCenterDialog.showWithTitle<void>(
        context,
        title: activeCompanionNotifier.value.activeProfile.displayName,
        subtitle: reply['truncated'] == true ? '回复节选 · 完整消息在伙伴对话中' : null,
        child: SelectableText(reply['replyText'] as String),
      );
    } catch (e) {
      if (mounted) _actionError(_notice(e));
    }
  }

  Widget _card(OfficeData work) {
    final id = work['id'];
    final persona = work['personaId'];
    final recipient = persona is String
        ? activeCompanionNotifier.value.profileFor(persona).displayName
        : null;
    final accepted = work['accepted'] == true;
    final reviewing = const {
      'waiting',
      'reviewing',
    }.contains(work['reviewState']);
    final canReview =
        work['state'] == 'answered' &&
        work['live'] == true &&
        !accepted &&
        !reviewing;
    final enabled =
        !_busy && !_cached && _operation == null && _row?['state'] != 'running';
    final tool = officeProviderLabel(work['provider']);
    final type = context.textTheme;
    final ink = context.tokenColors;
    return Padding(
      key: ValueKey('lead.delivery.$id'),
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          PartnerActionRow(
            icon: AppIcons.layers,
            title: work['title'] as String? ?? '这次交办',
            subtitle: [
              if (tool != null) '$tool 主控',
              _workStatus(work),
            ].join(' · '),
            trailing: AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              label: '查看主控工作',
              onPressed: _busy ? null : () => _openWork(work),
            ),
          ),
          if (reviewing)
            Text(
              work['reviewState'] == 'reviewing' ? '负责人正在验收' : '交付后由负责人验收',
              style: type.bodySmall,
            ),
          if (work['reviewNote'] case final String note?)
            Text(note, style: type.bodySmall),
          if (canReview)
            Wrap(
              spacing: AppSpacing.sm,
              children: [
                AppButton(
                  label: _reporting ? '验收并汇报' : '确认验收',
                  size: AppButtonSize.small,
                  onPressed: enabled ? () => _decide('accept', work) : null,
                ),
                AppButton(
                  label: '交回修改',
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.neutralText,
                  onPressed: enabled ? () => _decide('rework', work) : null,
                ),
              ],
            ),
          if (accepted && work['reportState'] == 'disabled')
            const Text('已验收 · 汇报已关闭'),
          if (accepted &&
              recipient != null &&
              work['reportState'] != 'disabled')
            Container(
              margin: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              padding: const EdgeInsets.only(
                left: AppSpacing.md,
                top: AppSpacing.sm,
                bottom: AppSpacing.sm,
              ),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    width: PartnerTheme.borderWidthThick,
                    color: ink.textSecondary,
                  ),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.md,
                    children: [
                      Text('@$recipient', style: type.titleSmall),
                      Text(
                        '${widget.lead!.name} 汇报 · ${work['reportState'] == 'delivered' ? '已送达' : '待送达'}',
                        style: type.bodySmall?.copyWith(
                          color: ink.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  if (work['reportText'] case final String summary?)
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpacing.xs),
                      child: Text(summary, style: type.bodyMedium),
                    ),
                  if (work['reportState'] == 'delivered')
                    AppButton(
                      label: '看伙伴怎么说',
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.neutralText,
                      onPressed: () => _viewReport(work),
                    )
                  else
                    AppButton(
                      label: '补发汇报',
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.neutralText,
                      onPressed: enabled ? () => _decide('report', work) : null,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _LeadWorkForm extends StatefulWidget {
  const _LeadWorkForm({
    required this.intent,
    required this.request,
    required this.root,
    required this.name,
    required this.initial,
    required this.work,
    required this.persona,
    required this.profile,
  });
  final OfficeRequest request;
  final OfficeData root;
  final OfficeData? work;
  final String name, initial, intent;
  final CompanionProfile persona;
  final OfficeData? profile;
  @override
  State<_LeadWorkForm> createState() => _LeadWorkFormState();
}

class _LeadWorkFormState extends State<_LeadWorkForm> {
  final input = TextEditingController();
  OfficeToolCatalog? catalog;
  String? choice, error;
  bool loading = false, write = false, autoAccept = true;
  bool get delegate => widget.intent == 'delegate';
  bool get reporting => widget.profile?['reportEnabled'] != false;
  bool get retry => widget.intent == 'report';
  bool get revise => widget.intent == 'rework';
  String get title => switch (widget.intent) {
    'delegate' => '交办一件事',
    'rework' => '交回原主控修改',
    'report' => '补发汇报',
    _ => reporting ? '验收并汇报' : '确认验收',
  };
  String get recipient => retry
      ? activeCompanionNotifier.value
            .profileFor(widget.work!['personaId'] as String)
            .displayName
      : widget.persona.displayName;

  @override
  void initState() {
    super.initState();
    input.text = widget.initial;
    if (delegate) unawaited(_refresh());
  }

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (loading) return;
    final previous = catalog?.find(choice);
    setState(() {
      loading = true;
      error = null;
      write = false;
    });
    try {
      final next = await OfficeToolCatalog.load(
        widget.request,
        root: widget.root['rootId'] as String,
      );
      if (!mounted) return;
      catalog = next;
      final preferred = widget.profile?['defaultEngine'] as String?;
      final current = next.find(choice);
      if (previous != null) {
        if (current?.retainsSelection(previous) != true) {
          choice = null;
          error = '工具或授权已变化，请重新选择主控。';
        }
      } else if (preferred != null && preferred.isNotEmpty) {
        choice = next.find(preferred)?.selectable == true ? preferred : null;
        if (choice == null) error = '负责人的常用工具不可用，请明确选择本次主控。';
      } else {
        choice = next.initial;
      }
    } catch (_) {
      catalog = null;
      choice = null;
      error = '暂时无法核对主控工具，请检查电脑连接。';
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  void _submit() {
    final tool = catalog?.find(choice);
    if (delegate && tool?.canStart(write) != true) {
      return;
    }
    final text = input.text.trim();
    if (text.isEmpty && !retry) return;
    Navigator.pop(context, <String, Object?>{
      'text': retry ? '补发已验收的汇报给$recipient' : text,
      'request': jsonEncode({
        'intent': widget.intent,
        'personaId': widget.persona.personaKey,
        if (delegate) 'autoAccept': autoAccept,
        if (!delegate) ...{
          'workId': widget.work!['id'],
          'workRevision': widget.work!['revision'],
        },
      }),
      if (delegate) ...{'provider': choice, 'option': ?tool?.data['option']},
      'writable': delegate
          ? tool?.localDsh == true || write
          : revise && widget.work!['writable'] == true,
    });
  }

  @override
  Widget build(BuildContext context) {
    final tool = catalog?.find(choice);
    final valid =
        !loading &&
        (retry || input.text.trim().isNotEmpty) &&
        (!delegate || tool?.canStart(write) == true);
    return AppCenterDialog(
      formWidth: true,
      title: title,
      subtitle: delegate
          ? '由${widget.name}负责交付。主控可以自行安排助手。'
          : widget.work!['title'] as String?,
      actions: AppButton(
        label: delegate ? '交给${widget.name}' : title,
        onPressed: valid ? _submit : null,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!retry)
            AppInput(
              controller: input,
              label: delegate
                  ? '目标与验收要求'
                  : revise
                  ? '需要修改的地方'
                  : '验收意见',
              minLines: 2,
              maxLines: 5,
              maxLength: 8000,
              onChanged: (_) => setState(() {}),
            ),
          if (delegate) ...[
            const SizedBox(height: AppSpacing.md),
            if (loading) const LinearProgressIndicator(),
            if (catalog?.options.isNotEmpty == true)
              AppChoiceField<String>(
                label: '执行主控',
                value: choice,
                options: catalog!.options,
                onChanged: (id) => setState(() {
                  choice = id;
                  error = null;
                  write = false;
                }),
              )
            else if (!loading)
              Text(error ?? '这个工作区没有可用的主控工具。'),
            if (error != null && catalog?.options.isNotEmpty == true)
              Text(error!),
            if (tool != null && tool.usesLocal)
              OfficeLocalDshStatus(
                tool: tool,
                refresh: _refresh,
                request: widget.request,
              )
            else if (tool != null)
              PartnerActionRow(
                title: switch (choice) {
                  'dsh' => '允许在 DSH 工作区执行',
                  'agy' => '使用电脑上的账号权限',
                  _ => '允许修改工作区文件',
                },
                subtitle: switch (choice) {
                  'dsh' => '${tool.target} · 由 DSH 审批',
                  'agy' => '权限可能超出所选文件夹，请核对账号。',
                  _ => write ? '仅限本工作区' : '本次只读',
                },
                trailing: Switch.adaptive(
                  value: write,
                  onChanged:
                      tool.data['writable'] == false ||
                          choice == 'codex' && widget.root['writable'] == false
                      ? null
                      : (v) => setState(() => write = v),
                ),
              ),
            PartnerActionRow(
              title: '由负责人验收',
              subtitle: !autoAccept
                  ? '主控交付后由你验收。'
                  : reporting
                  ? '通过后汇报给 @${widget.persona.displayName}。证据不足时请你决定。'
                  : '通过后仅更新原对话。汇报已关闭。',
              trailing: Switch.adaptive(
                value: autoAccept,
                onChanged: (v) => setState(() => autoAccept = v),
              ),
            ),
            AppButton(
              label: '管理工具',
              variant: AppButtonVariant.neutralText,
              onPressed: loading
                  ? null
                  : () async {
                      await showOfficeToolManager(
                        context,
                        request: widget.request,
                        root: widget.root['rootId'] as String,
                      );
                      if (mounted) await _refresh();
                    },
            ),
          ] else ...[
            const SizedBox(height: AppSpacing.md),
            Text(
              revise
                  ? '沿用原主控和原会话，${widget.work!['writable'] == true ? '保留原写入授权' : '仍然只读'}。'
                  : retry
                  ? '只补发给 @$recipient，不重新执行工作。'
                  : reporting
                  ? '确认后，${widget.name}会把交付结论和验收意见汇报给 @$recipient。'
                  : '汇报已关闭。验收意见仅保留在负责人对话中。',
            ),
          ],
        ],
      ),
    );
  }
}
