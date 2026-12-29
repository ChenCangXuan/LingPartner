part of 'desktop_live_session.dart';

extension DesktopTodoDialogs on DesktopLiveSession {
  Future<void> editTodoSettings(BuildContext context) async {
    final source = _connection;
    final epoch = _epoch;
    final target = persona;
    if (source == null || !source.ready) return;
    try {
      final settings = await source.request('companion.todoSettings', {
        'personaId': target,
      });
      if (!context.mounted || epoch != _epoch || persona != target) return;
      final input = await TodoCreationSettings.open(
        context,
        mode: settings['mode'] as String,
        seconds: settings['seconds'] as int,
      );
      if (input == null ||
          !context.mounted ||
          epoch != _epoch ||
          persona != target) {
        return;
      }
      final saved = await source.request('companion.setTodoSettings', {
        ...input,
        'personaId': target,
        'operationId': const Uuid().v4(),
        'expectedVersion': settings['version'],
      });
      if (saved['mode'] != input['mode'] ||
          saved['seconds'] != input['seconds']) {
        throw LocalRpcError.invalidResult;
      }
      if (context.mounted && epoch == _epoch) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已更新代建待办的确认方式。')));
      }
    } catch (_) {
      if (context.mounted && epoch == _epoch) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('无法核实代建设置，请重新打开查看。')));
      }
    }
  }

  Future<void> showTodoPreview(
    BuildContext context,
    bool Function() active,
    Future<void> Function(String, bool, String?) decide,
  ) async {
    final expected = _todoReplyVersion;
    _todoReplyVersion = null;
    final source = _connection;
    if (expected == null ||
        expected != _version ||
        source == null ||
        _items.isEmpty) {
      return;
    }
    final id = _items.last['planId'];
    if (id is! String || _plans[id]?['items'] is! List) return;
    final epoch = _epoch;
    final target = persona;
    bool current() =>
        active() &&
        epoch == _epoch &&
        ready &&
        target == persona &&
        expected == _version &&
        _plans[id]?['status'] == 'pending' &&
        !_deciding.contains(id);
    if (!current()) return;
    try {
      final fields = {'personaId': target, 'planId': id};
      final view = await source.request('companion.todoStatus', fields);
      final offer = view['timer'];
      if (!context.mounted ||
          !current() ||
          ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          view['planId'] != id ||
          view['body'] != _plans[id]?['body'] ||
          offer is! RpcValues ||
          offer['deadline'] != null) {
        return;
      }
      final batch = _matchingTodoBatch(view);
      if (batch == null) return;
      final hash = offer['payloadHash'] as String;
      Future<RpcValues> signal(String action) =>
          source.request('companion.todoTimer', {
            ...fields,
            'operationId': const Uuid().v4(),
            'action': action,
            'expectedVersion': 1,
            'payloadHash': hash,
          });
      if (_showingTodo) return;
      _showingTodo = true;
      final String? action;
      try {
        action = await AppCenterDialog.showBuilder<String>(
          context,
          builder: (_) => _TodoPreview(
            batch: batch,
            edit: _editBatch(id, batch),
            active: current,
            acknowledge: () async {
              final receipt = await signal('previewed');
              final timer = receipt['timer'];
              if (receipt['planId'] != id ||
                  receipt['status'] != 'pending' ||
                  timer is! RpcValues ||
                  timer['payloadHash'] != hash ||
                  timer['seconds'] != offer['seconds']) {
                throw LocalRpcError.conflict;
              }
              return (timer['deadline'] as int) - (timer['now'] as int);
            },
          ),
        );
      } finally {
        _showingTodo = false;
      }
      if (action == 'revised') {
        if (context.mounted) {
          await showPendingTodoPreview(context, active, decide);
        }
        return;
      }
      if (action == null ||
          action == 'pause' ||
          !current() ||
          (action == 'elapsed' &&
              WidgetsBinding.instance.lifecycleState !=
                  AppLifecycleState.resumed)) {
        if (epoch == _epoch && target == persona && ready) {
          await signal('pause');
        }
        return;
      }
      if (action == 'confirm' || action == 'cancel' || action == 'elapsed') {
        await decide(id, action != 'cancel', action == 'elapsed' ? hash : null);
      }
    } catch (_) {
      // No elapsed request on a lost preview or a broken connection.
      if (epoch == _epoch && target == persona) await refresh();
    }
  }
}

class _TodoPreview extends StatefulWidget {
  const _TodoPreview({
    required this.batch,
    required this.edit,
    required this.active,
    required this.acknowledge,
  });
  final TodoBatch batch;
  final PartnerTodoEdit? edit;
  final bool Function() active;
  final Future<int> Function() acknowledge;
  @override
  State<_TodoPreview> createState() => _TodoPreviewState();
}

class _TodoPreviewState extends State<_TodoPreview> {
  final _scroll = ScrollController();
  final _elapsed = Stopwatch();
  late final AppLifecycleListener _lifecycle;
  Timer? _timer;
  int? _remaining;
  bool _closed = false;
  bool _requested = false;
  bool _interrupted = false;
  bool _editing = false;
  bool _manualAfterEdit = false;
  bool _pauseConfirmed = false;
  bool _pauseFailed = false;
  bool _revised = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onInactive: () {
        if (!_interrupted) _finish('pause');
      },
      onHide: () {
        if (!_interrupted) _finish('pause');
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  void _finish(String action) {
    if (!mounted || _closed) return;
    _closed = true;
    _timer?.cancel();
    _timer = null;
    if (ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop(action);
    }
  }

  bool get _visible =>
      mounted &&
      !_closed &&
      !_interrupted &&
      widget.active() &&
      ModalRoute.of(context)?.isCurrent == true &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      _scroll.hasClients &&
      _scroll.positions.length == 1 &&
      _scroll.position.hasContentDimensions &&
      _scroll.position.maxScrollExtent == 0;

  Future<void> _check() async {
    if (_interrupted) return;
    if (!_visible) {
      _finish('pause');
      return;
    }
    if (ModalRoute.of(context)?.animation?.status !=
        AnimationStatus.completed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
      return;
    }
    if (_requested) return;
    _requested = true;
    try {
      final ms = await widget.acknowledge();
      if (!mounted || _closed || _interrupted) return;
      if (!_visible || ms <= 0) {
        _finish('pause');
        return;
      }
      _elapsed.start();
      setState(() => _remaining = (ms / 1000).ceil());
      _timer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (_interrupted) return;
        if (!_visible) {
          _finish('pause');
          return;
        }
        final left = ms - _elapsed.elapsedMilliseconds;
        if (left <= 0) {
          _finish('elapsed');
          return;
        }
        final seconds = (left / 1000).ceil();
        if (seconds != _remaining) setState(() => _remaining = seconds);
      });
    } catch (_) {
      if (!_interrupted) _finish('pause');
    }
  }

  PartnerTodoEdit? _dialogEdit() {
    final source = widget.edit;
    if (source == null) return null;
    return PartnerTodoEdit(
      revision: source.revision,
      errorMessage: source.errorMessage,
      onEditingChanged: (editing) {
        source.onEditingChanged?.call(editing);
        if (!mounted || _closed || _revised) return;
        if (editing) {
          _timer?.cancel();
          _timer = null;
          setState(() {
            _interrupted = true;
            _editing = true;
            _manualAfterEdit = false;
            _pauseConfirmed = false;
            _pauseFailed = false;
            _remaining = null;
          });
        } else {
          setState(() {
            _editing = false;
            _manualAfterEdit = true;
            _pauseFailed = !_pauseConfirmed;
          });
        }
      },
      onPause: () async {
        final ok = await source.onPause();
        if (mounted && !_closed && _editing) {
          setState(() => _pauseConfirmed = ok);
        }
        return ok;
      },
      onRepreview: (batch) async {
        final ok = await source.onRepreview(batch);
        if (ok && mounted && !_closed) {
          _revised = true;
          _finish('revised');
        }
        return ok;
      },
    );
  }

  Widget? _actions() {
    if (_editing) return null;
    if (_manualAfterEdit) {
      return AppDialogActions(
        confirmLabel: '现在记下',
        onConfirm: () => _finish('confirm'),
        onCancel: () => _finish('cancel'),
      );
    }
    return AppDialogActions(
      clearLabel: '暂缓',
      onClear: () => _finish('pause'),
      onCancel: () => _finish('cancel'),
      confirmLabel: '现在记下',
      onConfirm: () => _finish('confirm'),
    );
  }

  String get _subtitle {
    if (_editing) {
      return _pauseConfirmed ? '原倒计时已停用，正在修改清单。' : '正在核对清单状态…';
    }
    if (_manualAfterEdit) {
      return _pauseFailed ? '尚未确认暂停，请手动核对清单。' : '原倒计时已停用，请手动核对清单。';
    }
    final remaining = _remaining;
    return remaining == null ? '正在核对清单…' : '$remaining 秒后记下整批待办，关闭窗口将暂停。';
  }

  @override
  void dispose() {
    _closed = true;
    _timer?.cancel();
    _lifecycle.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppCenterDialog(
      title: '将新增 ${widget.batch.items.length} 项',
      subtitle: _subtitle,
      showClose: !_editing,
      scrollController: _scroll,
      actions: _actions(),
      child: PartnerTodoList(batch: widget.batch, edit: _dialogEdit()),
    );
  }
}
