part of 'partner_office.dart';

class _OfficeThread extends StatefulWidget {
  const _OfficeThread({
    required this.request,
    required this.root,
    this.id,
    this.lead,
    this.onProfile,
    this.preview,
  });
  final PartnerWorkPreview? preview;
  final PersonalWorkspaceLead? lead;
  final ValueChanged<String>? onProfile;
  final OfficeRequest request;
  final OfficeData root;
  final String? id;
  @override
  State<_OfficeThread> createState() => _ThreadState();
}

class _ThreadState extends State<_OfficeThread> {
  late String? _id = widget.id;
  OfficeData _command(OfficeData params) {
    final lead = widget.lead;
    if (lead == null) return params;
    return {
      ...params,
      'action': switch (params['action']) {
        'read' => 'leadRead',
        'send' => 'leadSend',
        'stop' => 'leadStop',
        'receipt' => 'leadReceipt',
        'preview' => 'leadFile',
        _ => throw const OfficeProblem('当前对话不支持此操作。'),
      },
      'id': lead.id,
      'root': widget.root['rootId'],
      'identity': widget.root['identityDigest'],
      if (params['action'] == 'send') 'writable': _write,
    }..remove('external');
  }

  final _input = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  OfficeData? _row;
  String? _operation, _error;
  bool _reading = false, _busy = false, _write = false;
  bool _cached = false;
  Future<void> _restore(PartnerWorkPreview preview, String id) async {
    try {
      final root = widget.root['rootId'] as String;
      final library = await PartnerLinkRuntime.libraryFor(preview);
      final saved = await library?.read(root, id, lead: widget.lead != null);
      final cache = saved == null && widget.lead == null
          ? await PartnerWorkCache.instance.readSession(
              preview,
              id,
              rootId: root,
            )
          : null;
      final data = saved ?? cache?.value;
      if (!mounted || _id != id || _row != null || data == null) return;
      setState(() {
        _cached = true;
        _before = saved?['before'] as int? ?? 0;
        _row = {
          ...data,
          'live': false,
          'canStop': false,
          'external': null,
          'questions': const [],
          'before': _before,
        };
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _cached && _scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    } on Object {
      // 首次实时读取独立进行。
    }
  }

  Timer? _timer;
  String? _model, _effort;
  String _provider = 'codex';
  List<OfficeData> _earlier = [];
  int? _before;

  @override
  void initState() {
    super.initState();
    if (_id != null) {
      if (widget.preview case final preview?) {
        unawaited(_restore(preview, _id!));
      }
      unawaited(_read());
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _focus.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _read({bool history = false}) async {
    if (_reading || _id == null) {
      return;
    }
    _reading = true;
    final stamp = DateTime.now().microsecondsSinceEpoch;
    _timer?.cancel();
    try {
      OfficeData? local;
      if (history && widget.preview != null) {
        final archive = await PartnerLinkRuntime.libraryFor(widget.preview!);
        local = await archive?.read(
          widget.root['rootId'] as String,
          _id!,
          lead: widget.lead != null,
          cursor: _before!,
          revision: _row?['revision'] as int?,
        );
      }
      final next =
          local ??
          await _call(
            widget.request,
            _command({
              'action': 'read',
              'id': _id,
              if (history) 'cursor': _before,
            }),
          );
      if (!mounted) {
        return;
      }
      if (next['id'] != _id || next['root'] != widget.root['rootId']) {
        throw const OfficeProblem('会话归属已变化，请重新选择。');
      }
      final follow =
          !history &&
          (!_scroll.hasClients || _scroll.position.extentAfter < 72);
      setState(() {
        if (history) {
          _earlier = [
            ...(next['lines'] as List).cast<OfficeData>(),
            ..._earlier,
          ];
          _before = next['before'] as int;
        } else {
          if (_row?['before'] != next['before']) {
            _earlier = [];
          }
          _row = next;
          _cached = false;
          if (widget.preview case final preview? when widget.lead == null) {
            unawaited(
              PartnerWorkCache.instance
                  .writeSession(preview, next, order: stamp)
                  .catchError((Object _) {}),
            );
          }
          if (_earlier.isEmpty) {
            _before = next['before'] as int;
          }
        }
        if (!history || !_cached) _error = null;
      });
      if (follow) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
      if (next['live'] == true &&
          const {
            'starting',
            'running',
            'sending',
            'waiting',
          }.contains(next['state'])) {
        _timer = Timer(const Duration(seconds: 2), () {
          if (mounted && !_busy) {
            unawaited(_read());
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = _notice(e));
      }
    } finally {
      _reading = false;
    }
  }

  Future<void> _act(String action, {OfficeData? answer}) async {
    if (_busy || _cached) {
      return;
    }
    final operation = _operation ?? const Uuid().v4();
    final command = _operation == null
        ? {
            'action': action,
            'operation': operation,
            if (_id == null) ...{
              'root': widget.root['rootId'],
              'identity': widget.root['identityDigest'],
              'writable': _write,
              'provider': _provider,
              if (_provider == 'agy') 'option': widget.root['agy'],
              'model': ?_model,
              'effort': ?_effort,
            } else ...{
              'id': _id,
              'revision': _row?['revision'],
              'external': _row?['external'],
            },
            if (action == 'send' || action == 'start') 'text': _input.text,
            ...?answer,
          }
        : {'action': 'receipt', 'operation': operation};
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await _call(widget.request, _command(command));
      if (!mounted) {
        return;
      }
      if (result['state'] == 'absent') {
        _error = '电脑还没有这笔记录。请稍后再次核实。';
        return;
      }
      if (result['state'] == 'rejected') {
        _operation = null;
        _error = result['notice'] as String?;
        return;
      }
      if (result['id'] is! String || result['operation'] != operation) {
        throw const OfficeProblem('未取得本次操作的回执。');
      }
      _id = result['id'] as String;
      if (result['state'] == 'accepted' &&
          (action == 'send' || action == 'start')) {
        _input.clear();
        if (widget.lead != null) _write = false;
      }
      _operation = result['state'] == 'accepted' ? null : operation;
      await _read();
      if (_operation != null) {
        _error = result['notice'] as String? ?? '原工具结果待核实，请勿重复发送。';
      }
    } on OfficeProblem catch (e) {
      _error = e.message;
    } catch (_) {
      _operation = operation;
      _error = '还没收到电脑的确认，请先查原请求。';
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _choose() async {
    if (_busy) {
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _call(widget.request, {
        'action': 'models',
        'root': widget.root['rootId'],
      });
      final models = (result['models'] as List).cast<OfficeData>();
      if (!mounted) {
        return;
      }
      final choice = await showModalBottomSheet<(String, String)>(
        context: context,
        builder: (context) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(AppSpacing.lg),
            children: [
              if (models.isEmpty) const Text('工具尚未提供可选模型。'),
              for (final m in models)
                for (final effort in (m['efforts'] as List).cast<String>())
                  PartnerActionRow(
                    title: m['model'] as String,
                    subtitle: effort,
                    selected: _model == m['model'] && _effort == effort,
                    onTap: () =>
                        Navigator.pop(context, (m['model'] as String, effort)),
                  ),
            ],
          ),
        ),
      );
      if (choice != null) {
        _model = choice.$1;
        _effort = choice.$2;
        _error = null;
      }
    } catch (e) {
      _error = _notice(e);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final row = _row;
    final newThread = _id == null;
    final lead = widget.lead;
    final status = _cached
        ? (_error == null ? '上次内容 · 正在更新' : '上次内容 · 只读')
        : switch (row?['state']) {
            'starting' || 'sending' => '正在提交',
            'running' => '正在执行',
            'waiting' => '等你决定',
            'answered' => lead == null ? '工具已回复' : '可以继续对话',
            'stopped' => '已停止',
            'failed' => '执行失败',
            _ => '结果待核实',
          };
    final canSend =
        !_busy &&
        _operation == null &&
        (newThread && (_provider != 'agy' || _write) ||
            row?['live'] == true &&
                (const {'answered', 'failed'}.contains(row?['state']) ||
                    (lead != null &&
                        const {'stopped', 'unknown'}.contains(row?['state']))));
    final running =
        !_cached && row?['state'] == 'running' && _operation == null;
    void showFiles() => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PartnerOfficeFolderPicker(
          request: widget.request,
          root: widget.root,
        ),
      ),
    );
    final color = context.tokenColors;
    final type = Theme.of(context).textTheme;
    return PrimaryPageScaffold(
      title: lead == null
          ? (newThread ? '新建会话' : row?['title'] as String? ?? '工作会话')
          : null,
      titleWidget: lead == null
          ? null
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                LeadAvatar(
                  paletteKey: lead.paletteKey,
                  size: LeadAvatar.listSize,
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        lead.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: type.titleMedium,
                      ),
                      Text(
                        '${widget.root['name']}${row == null || row['state'] == 'answered' ? '' : ' · $status'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: type.bodySmall?.copyWith(
                          color: color.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
      showBack: true,
      contentPadding: PageInset.pageMargin,
      menuItems: [
        if (lead != null && widget.onProfile != null)
          AppOverflowMenuItem(
            icon: AppIcons.users,
            label: '负责人资料',
            onTap: () => widget.onProfile!(lead.id),
          ),
        if (!newThread)
          AppOverflowMenuItem(
            icon: AppIcons.refresh,
            label: '刷新会话',
            onTap: _read,
          ),
        AppOverflowMenuItem(
          icon: AppIcons.folder,
          label: '工作区文件',
          onTap: showFiles,
        ),
      ],
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.preview case final work?)
            ConnectedComputerLine(preview: work),
          if (_busy || _reading && row == null) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              controller: _scroll,
              children: [
                if (newThread) ...[
                  const SizedBox(height: AppSpacing.lg),
                  PartnerSection(
                    title: '工作区',
                    child: PartnerActionRow(
                      title: widget.root['name'] as String,
                      icon: AppIcons.folder,
                      subtitle: widget.root['path'] as String?,
                    ),
                  ),
                  PartnerSection(
                    title: '执行工具',
                    child: Column(
                      children: [
                        if (widget.root['agy'] != null)
                          AppChoiceField<String>(
                            label: '电脑上的工具',
                            value: _provider,
                            options: const {
                              'codex': 'Codex',
                              'agy': 'Antigravity',
                            },
                            onChanged: _busy
                                ? null
                                : (tool) => setState(() {
                                    _provider = tool;
                                    _model = null;
                                    _effort = null;
                                    _write = false;
                                  }),
                          ),
                        if (_provider == 'agy')
                          PartnerActionRow(
                            title: '使用电脑上的账号权限',
                            subtitle: '使用 Antigravity 当前模型，权限范围可能超出本文件夹。需要批准的操作会在对话里询问。',
                            trailing: Switch.adaptive(
                              value: _write,
                              onChanged: _busy
                                  ? null
                                  : (v) => setState(() => _write = v),
                            ),
                          )
                        else ...[
                          PartnerActionRow(
                            title: widget.root['agy'] != null
                                ? '模型与思考强度'
                                : 'Codex',
                            icon: AppIcons.terminal,
                            subtitle: _model == null
                                ? '使用工具当前配置'
                                : '$_model · $_effort',
                            onTap: _busy || _write ? null : _choose,
                          ),
                          PartnerActionRow(
                            title: '允许修改工作区文件',
                            subtitle:
                                widget.root['writeReason'] as String? ??
                                (_model != null
                                    ? '所选模型仅支持独立只读检查'
                                    : _write
                                    ? '仅限所选文件夹'
                                    : '本次只读'),
                            trailing: Switch.adaptive(
                              value: _write,
                              onChanged:
                                  _model != null ||
                                      widget.root['writable'] == false ||
                                      _busy
                                  ? null
                                  : (v) => setState(() => _write = v),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ] else if (row != null) ...[
                  if (lead == null)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.md,
                      ),
                      child: Text(
                        '${widget.root['name']}  ·  ${_toolLabel(row['provider']) ?? '工具待确认'}  ·  $status',
                        style: type.bodySmall?.copyWith(
                          color: color.textSecondary,
                        ),
                      ),
                    ),
                  if (row['notice'] case final String note) Text(note),
                  if (row['live'] != true && row['external'] != null)
                    PartnerActionRow(
                      title: row['model'] == null ? '重新连接原会话' : '请在原工具中继续',
                      icon: AppIcons.refresh,
                      subtitle: row['model'] == null
                          ? '先核对历史消息。不会重新发送上次的内容。'
                          : '指定的模型和思考强度暂时无法在这里恢复。',
                      onTap: _busy || _operation != null || row['model'] != null
                          ? null
                          : () => _act('resume'),
                    ),
                  if ((_before ?? 0) > 0)
                    AppButton(
                      label: '查看早先消息',
                      variant: AppButtonVariant.text,
                      onPressed: () => _read(history: true),
                    ),
                  for (final line in [
                    ..._earlier,
                    ...(row['lines'] as List).cast<OfficeData>(),
                  ]) ...[
                    _OfficeLine(line),
                    if (line['attachments'] case final List files)
                      PartnerFileCards(
                        files: [
                          for (final file in files.cast<OfficeData>())
                            PartnerFileRevision(
                              name: file['name'] as String,
                              digest: file['digest'] as String,
                              size: file['size'] as int?,
                              load: () async {
                                final data = await _call(
                                  widget.request,
                                  _command({
                                    'action': 'preview',
                                    'id': _id,
                                    'root': widget.root['rootId'],
                                    'identity': widget.root['identityDigest'],
                                    'name': file['name'],
                                    'digest': file['digest'],
                                  }),
                                );
                                if (data['digest'] != file['digest']) {
                                  throw const FormatException();
                                }
                                return base64Decode(data['data'] as String);
                              },
                            ),
                        ],
                      ),
                  ],
                  for (final q
                      in (row['questions'] as List? ?? const [])
                          .whereType<OfficeData>())
                    PartnerSection(
                      title: q['kind'] == 'permission' ? '执行审批' : '需要补充',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(q['title'] as String, style: type.titleMedium),
                          Text(q['description'] as String),
                          for (final o
                              in (q['options'] as List).cast<OfficeData>())
                            PartnerActionRow(
                              title: o['label'] as String,
                              onTap: _busy
                                  ? null
                                  : () => _act(
                                      'answer',
                                      answer: {
                                        'request': q['id'],
                                        'kind': q['kind'],
                                        'option': o['id'],
                                      },
                                    ),
                            ),
                          if (q['acceptsText'] == true)
                            AppInput(
                              hint: '回复这条问题',
                              onSubmitted: (value) => _act(
                                'answer',
                                answer: {
                                  'request': q['id'],
                                  'kind': q['kind'],
                                  'text': value,
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.sm),
              child: Text(
                _error!,
                style: type.bodyMedium?.copyWith(
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          if (_operation != null)
            AppButton(
              label: '查结果',
              onPressed: _busy ? null : () => _act('receipt'),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
            child: ValueListenableBuilder<TextEditingValue>(
              valueListenable: _input,
              builder: (_, value, _) {
                final ready = canSend && value.text.trim().isNotEmpty;
                return AppChatComposerField(
                  controller: _input,
                  actionRowContent: lead == null
                      ? null
                      : Align(
                          alignment: Alignment.centerLeft,
                          child: AppButton(
                            label: _write ? '这次可改写工作区文件' : '这次仅查看文件',
                            icon: _write ? AppIcons.editSquare : AppIcons.lock,
                            variant: AppButtonVariant.neutralText,
                            size: AppButtonSize.small,
                            onPressed: _busy || _operation != null || running
                                ? null
                                : () => setState(() => _write = !_write),
                          ),
                        ),
                  focusNode: _focus,
                  hintText: newThread ? '说明这次要做的事' : '说点什么',
                  hasInput: ready,
                  multiline: value.text.contains('\n'),
                  isProcessing: running || _busy,
                  enabled: !_busy && _operation == null,
                  onSend: () {
                    if (ready) {
                      unawaited(_act(newThread ? 'start' : 'send'));
                    }
                  },
                  onStop: !_busy && running && row?['canStop'] == true
                      ? () => _act('stop')
                      : null,
                  tooltipAttach: '工作区文件',
                  attachIcon: AppIcons.folder,
                  onAttach: showFiles,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _OfficeLine extends StatelessWidget {
  const _OfficeLine(this.data);
  final OfficeData data;
  @override
  Widget build(BuildContext context) {
    final mine = data['role'] == 'user';
    final tool = data['role'] == 'tool' || data['role'] == 'notice';
    if (tool) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: SelectableText(
          data['text'] as String,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: LayoutBuilder(
        builder: (context, size) => PartnerMessageBubble(
          message: PartnerMessage(
            text: data['text'] as String,
            fromPartner: !mine,
          ),
          screenWidth: size.maxWidth,
          loadedPack: null,
          labels: null,
          onConfirmCard: (_) {},
          onCancelCard: (_) {},
        ),
      ),
    );
  }
}
