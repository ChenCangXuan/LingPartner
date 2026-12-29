part of 'partner_desktop_check.dart';

class _NewCheck extends StatefulWidget {
  const _NewCheck(this.chat, this.data);
  final DesktopConversation chat;
  final _Data data;
  @override
  State<_NewCheck> createState() => _NewCheckState();
}

class _NewCheckState extends State<_NewCheck> {
  final _project = TextEditingController();
  final _name = TextEditingController();
  late final _text = TextEditingController(
    text: widget.chat.field.serializeForSend(),
  );
  late final _roots = _rows(widget.data, 'roots');
  late final _leads = _rows(widget.data, 'leads');
  late _Data _root;
  String? _leadId;
  List<_Data> _models = const [];
  String? _model, _effort, _error;
  bool _loading = false, _reviewing = false;
  int _generation = 0;

  List<String> _efforts(_Data model) =>
      (model['efforts'] as List).cast<String>();
  _Data? get _selection =>
      _models.where((m) => m['model'] == _model).firstOrNull;
  _Data? get _lead => _leads.where((e) => e['id'] == _leadId).firstOrNull;
  String get _workspace => _project.text.trim();
  String get _leadName =>
      _leadId == '' ? _name.text.trim() : _lead?['name'] as String? ?? '';
  bool _owns(_Data lead) => (lead['workspaces'] as List).contains(_workspace);

  @override
  void initState() {
    super.initState();
    _selectRoot(_roots.first);
  }

  @override
  void dispose() {
    _project.dispose();
    _name.dispose();
    _text.dispose();
    super.dispose();
  }

  void _preferOwner() {
    final owners = _leads.where(_owns);
    _leadId = owners.length == 1
        ? owners.first['id'] as String
        : _leads.isEmpty
        ? ''
        : null;
  }

  void _selectRoot(_Data root) {
    _root = root;
    _project.text = root['name'] as String;
    _preferOwner();
    _loadModels();
  }

  void _selectModel(_Data model) {
    _model = model['model'] as String;
    _effort = _efforts(model).first;
  }

  Future<void> _loadModels() async {
    final ticket = ++_generation;
    setState(() {
      _models = const [];
      _model = null;
      _effort = null;
      _loading = true;
      _error = null;
    });
    final data = await _request(widget.chat, {
      'action': 'models',
      'rootId': _root['id'],
    }, active: () => mounted && ticket == _generation);
    if (!mounted || ticket != _generation) return;
    setState(() {
      _loading = false;
      _error = data['error'] as String?;
      if (_error != null) return;
      _models = _rows(
        data,
        'models',
      ).where((m) => _efforts(m).isNotEmpty).toList();
      if (_models.isEmpty) {
        _error = '这个目录暂时没有可选的 Codex 模型和推理强度。';
      } else {
        _selectModel(_models.first);
      }
    });
  }

  String? get _problem {
    if (_workspace.isEmpty) return '请填写项目名';
    if (_workspace.length > 240 ||
        RegExp(r'[/\\:，,\x00-\x1f\x7f]|^w_[a-f0-9]{24}$')
            .hasMatch(_workspace)) {
      return '请填写 240 字以内的项目名，不能含路径、冒号或逗号';
    }
    if (_leadName.isEmpty) return '请选择负责人或填写新姓名';
    if (_leadId == '' && _leadName.length > 40) return '姓名请控制在 40 字以内';
    if (_text.text.trim().isEmpty) return '请写下要检查的内容';
    if (_text.text.trim().length > 2000) return '检查内容请控制在 2000 字以内';
    return null;
  }

  Future<void> _review() async {
    if (_reviewing || _selection == null || _problem != null) return;
    _reviewing = true;
    FocusScope.of(context).unfocus();
    final lead = _lead;
    final request = <String, Object?>{
      'action': 'start',
      'rootId': _root['id'],
      'workspace': _workspace,
      'model': _model,
      'effort': _effort,
      'text': _text.text.trim(),
      if (lead == null)
        'newLead': _leadName
      else ...{
        'leadId': _leadId,
        'leadVersion': lead['version'],
      },
    };
    final review = _Review(
      widget.chat,
      request,
      _leadName,
      _root['path'] as String,
      lead != null && _owns(lead),
    );
    final created = await Navigator.of(context)
        .push<_Data>(MaterialPageRoute(builder: (_) => review));
    _reviewing = false;
    if (mounted &&
        created != null &&
        ModalRoute.of(context)?.isCurrent == true) {
      Navigator.pop(context, created);
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = _selection;
    final problem = _problem;
    return PrimaryPageScaffold(
      title: '新建检查',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: SingleChildScrollView(
        padding: _padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppInput(
              key: const ValueKey('check.text'),
              label: '要检查什么',
              hint: '例如，看看清单页有没有漏掉的操作',
              minLines: 3,
              maxLines: 6,
              controller: _text,
              onChanged: (_) => setState(() {}),
            ),
            _gap,
            AppChoiceField<String>(
              label: '电脑允许只读检查的目录',
              value: _root['id'] as String,
              helper: _root['path'] as String,
              options: {
                for (final r in _roots) r['id'] as String: r['name'] as String,
              },
              onChanged: (id) {
                if (id != _root['id']) {
                  _selectRoot(_roots.firstWhere((r) => r['id'] == id));
                }
              },
            ),
            _gap,
            AppInput(
              key: const ValueKey('check.project'),
              label: '项目名',
              controller: _project,
              onChanged: (_) => setState(_preferOwner),
            ),
            _gap,
            AppChoiceField<String>(
              label: '长期负责人',
              value: _leadId,
              options: {
                for (final lead in _leads)
                  lead['id'] as String: _owns(lead)
                      ? '${lead['name']} · 已负责此项目'
                      : lead['name'] as String,
                '': '新建负责人',
              },
              onChanged: (id) => setState(() => _leadId = id),
            ),
            if (_leadId == '') ...[
              _gap,
              AppInput(
                key: const ValueKey('check.name'),
                label: '新负责人姓名',
                controller: _name,
                onChanged: (_) => setState(() {}),
              ),
            ],
            _gap,
            if (_loading)
              _note(context, '正在向电脑查询 Codex 模型和推理强度…')
            else if (_error != null) ...[
              _note(context, _error!, warning: true),
              AppButton(
                label: '重新读取模型',
                variant: AppButtonVariant.text,
                onPressed: _loadModels,
              ),
            ] else if (model != null)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 3,
                    child: AppChoiceField<String>(
                      label: 'Codex 模型',
                      value: _model,
                      options: {
                        for (final m in _models)
                          m['model'] as String: m['model'] as String,
                      },
                      onChanged: (id) => setState(
                        () => _selectModel(
                          _models.firstWhere((m) => m['model'] == id),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    flex: 2,
                    child: AppChoiceField<String>(
                      label: '推理强度',
                      value: _effort,
                      options: {for (final e in _efforts(model)) e: e},
                      onChanged: (e) => setState(() => _effort = e),
                    ),
                  ),
                ],
              ),
            _gap,
            if (problem != null) ...[
              const SizedBox(height: AppSpacing.xs),
              _note(context, problem),
            ],
            _gap,
            AppButton(
              label: '核对分工和内容',
              width: AppButtonWidth.fill,
              onPressed: problem == null && model != null ? _review : null,
            ),
          ],
        ),
      ),
    );
  }
}

class _Review extends StatefulWidget {
  const _Review(this.chat, this.request, this.name, this.path, this.owns);
  final DesktopConversation chat;
  final _Data request;
  final String name, path;
  final bool owns;
  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  bool _busy = false;
  bool _shareRules = false;
  String? _error;

  Future<void> _send() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final result = await _request(
      widget.chat,
      {...widget.request, if (_shareRules) 'shareRules': true},
      lead: widget.name,
      path: widget.path,
      active: () => mounted && ModalRoute.of(context)?.isCurrent == true,
    );
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    if (result['error'] == null) {
      Navigator.pop(context, result);
    } else {
      setState(() {
        _busy = false;
        _error = result['error'] as String;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.request;
    final type = context.textTheme;
    return PrimaryPageScaffold(
      title: '确认检查',
      showBack: true,
      contentPadding: PageInset.pageMargin,
      body: SingleChildScrollView(
        padding: _padding,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${widget.name} 长期负责「${p['workspace']}」',
              style: type.titleLarge,
            ),
            _gap,
            Text(
              '${p.containsKey('newLead') ? '将新建这位负责人。' : ''}保留原有分工。由 Codex 只读检查，不改文件。',
            ),
            PartnerSection(title: '电脑目录', child: Text(widget.path)),
            PartnerSection(
              title: '执行工具、模型和推理强度',
              child: Text('Codex  ·  ${p['model']}  ·  ${p['effort']}'),
            ),
            PartnerSection(
              title: '检查原话',
              child: Text(p['text'] as String, style: type.bodyLarge),
            ),
            _gap,
            _note(
              context,
              '将向 Codex 发送检查原话、匹配的文件节选、负责人姓名和职责。不会发送其他事项的原话。会使用电脑账号额度。',
            ),
            _gap,
            AppCheckRow(
              title: const Text('让 Codex 沿用相关约定'),
              subtitle: const Text('仅限此项目、此目录内由你明确保存的约定。'),
              value: _shareRules,
              onChanged: _busy || _error != null
                  ? null
                  : (value) => setState(() => _shareRules = value),
            ),
            if (_error != null) ...[
              _note(context, _error!, warning: true),
              _gap,
            ],
            AppButton(
              label: _error != null
                  ? '用原稿重试'
                  : widget.owns
                  ? '开始只读检查'
                  : '确认任命并开始检查',
              width: AppButtonWidth.fill,
              onPressed: _send,
              loading: _busy,
              loadingLabel: '正在交给电脑',
            ),
          ],
        ),
      ),
    );
  }
}
