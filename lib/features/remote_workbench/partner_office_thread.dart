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
      if (params['action'] == 'send') 'writable': params['writable'] ?? _write,
      if (params['action'] == 'read' &&
          !params.containsKey('cursor') &&
          !params.containsKey('request'))
        'request': jsonEncode({
          'intent': 'review',
          'personaId': activeCompanionNotifier.value.activePersonaKey,
        }),
    }..remove('external');
  }

  void _actionError(String text) => setState(() => _error = text);
  final _works = <String, OfficeData>{};
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  OfficeData? _row;
  String? _operation, _error;
  bool _reading = false, _busy = false, _write = false;
  bool _cached = false;
  bool _pendingMessage = false;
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
  String? _provider;
  OfficeToolCatalog? _catalog;
  bool _loadingTools = false;
  String? _toolNotice;
  OfficeTool? get _tool => _catalog?.find(_provider);
  bool get _readyToStart => !_loadingTools && _tool?.canStart(_write) == true;

  void _selectTool(String? id) {
    _provider = id;
    _model = null;
    _effort = null;
    _write = false;
    _toolNotice = null;
    _error = null;
  }

  Future<void> _loadTools({bool first = false}) async {
    if (_loadingTools) return;
    setState(() {
      _loadingTools = true;
      _toolNotice = null;
    });
    try {
      final catalog = await OfficeToolCatalog.load(
        widget.request,
        root: widget.root['rootId'] as String,
      );
      if (!mounted) return;
      setState(() {
        final previous = _tool;
        _catalog = catalog;
        if (first && _provider == null && _input.text.isEmpty) {
          _selectTool(catalog.initial);
        } else if (_provider != null && _tool?.selectable != true) {
          final label = officeProviderLabel(_provider);
          _selectTool(null);
          _toolNotice = '$label 当前不可用，草稿已保留。请重新选择执行工具。';
        } else if (_provider != null &&
            (previous == null ||
                !_tool!.retainsSelection(previous) ||
                _write && _tool?.data['writable'] == false)) {
          _selectTool(null);
          _toolNotice = '工具或授权已变化。请核对后再发送。';
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _catalog = null;
          _toolNotice = '没有取得执行工具列表，请核对电脑的连接和版本。';
        });
      }
    } finally {
      if (mounted) setState(() => _loadingTools = false);
    }
  }

  Future<void> _manageTools() async {
    if (_loadingTools || _busy || _operation != null) return;
    await showOfficeToolManager(
      context,
      request: widget.request,
      root: widget.root['rootId'] as String,
    );
    if (mounted) await _loadTools(first: _provider == null);
  }

  String get _scopeLabel => switch (_provider) {
    'agy' => _write ? '使用电脑账号权限' : '待确认账号权限',
    'dsh' => _tool?.localDsh == true || _write ? '由 DSH 审批' : '待确认工作区',
    _ => _write ? '可修改工作区' : '只读',
  };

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
    } else {
      unawaited(_loadTools(first: true));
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
        if (!history && next['before'] != _row?['before']) _works.clear();
        for (final work
            in (next['works'] as List? ?? const []).whereType<OfficeData>()) {
          if (work['id'] case final String id) _works[id] = work;
        }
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
      final watchWork = _works.values.any(
        (w) =>
            w['live'] == true &&
            w['accepted'] != true &&
            (const {
                  'running',
                  'starting',
                  'submitted',
                  'sending',
                  'waiting',
                }.contains(w['state']) ||
                const {'waiting', 'reviewing'}.contains(w['reviewState'])),
      );
      if (next['live'] == true &&
          (watchWork ||
              const {
                'starting',
                'submitted',
                'running',
                'sending',
                'waiting',
              }.contains(next['state']))) {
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

  Future<void> _act(
    String action, {
    OfficeData? answer,
    bool clearInput = true,
  }) async {
    if (_busy || _cached || (action == 'start' && !_readyToStart)) {
      return;
    }
    final operation = _operation ?? const Uuid().v4();
    if (_operation == null) {
      _pendingMessage = clearInput && (action == 'start' || action == 'send');
    }
    final command = _operation == null
        ? {
            'action': action,
            'operation': operation,
            if (_id == null) ...{
              'root': widget.root['rootId'],
              'identity': widget.root['identityDigest'],
              'writable': _tool?.localDsh == true || _write,
              'provider': _provider,
              'option':
                  ?(_tool?.data['option'] ??
                  (_provider == 'agy' ? widget.root['agy'] : null)),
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
        _operation = operation;
        _error = '电脑还没有这笔记录。请稍后再次核实。';
        return;
      }
      if (result['state'] == 'rejected') {
        _operation = null;
        _error = result['notice'] as String?;
        return;
      }
      if (result['id'] is! String ||
          result['operation'] != operation ||
          _id != null && _id != result['id']) {
        _operation = operation;
        throw const OfficeProblem('未取得本次操作的回执。');
      }
      _id = result['id'] as String;
      if (result['state'] == 'accepted' && _pendingMessage) {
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

  Future<void> _openExecution({String? id}) async {
    await _pushOfficePage(
      Navigator.of(context),
      _OfficeThread(
        request: widget.request,
        root: widget.root,
        id: id,
        preview: widget.preview,
      ),
    );
    if (mounted && id != null) await _read();
  }

  void _updateView(VoidCallback change) => setState(change);

  @override
  Widget build(BuildContext context) => _buildThread(context);
}
