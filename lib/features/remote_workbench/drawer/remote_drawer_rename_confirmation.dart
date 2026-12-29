part of 'remote_drawer_row_actions.dart';

/// 只保护本抽屉已经由原电脑读回的标题；不修改远程目录或全局缓存。
class RemoteDrawerRenameTitles {
  RemoteDrawerRenameTitles(this.onChanged);

  final VoidCallback onChanged;
  int epoch = 0;
  final _confirmed = <String, (String, _DrawerRenameSource)>{};
  final _checking = <String>{};
  final _saving = <String>{};

  void _confirm(String sid, String title, _DrawerRenameSource source) {
    epoch++;
    _confirmed[sid] = (title, source);
    onChanged();
  }

  Future<void> _recheck(String sid, bool Function() isOpen) async {
    final entry = _confirmed[sid];
    if (entry == null ||
        !isOpen() ||
        _saving.contains(sid) ||
        !_checking.add(sid)) {
      return;
    }
    final (known, source) = entry;
    final started = epoch;
    try {
      final title = await source.readTitle(sid);
      if (started != epoch ||
          _confirmed[sid] != entry ||
          !isOpen() ||
          _saving.contains(sid) ||
          !source.isCurrent) {
        return;
      }
      if (title != null && title.isNotEmpty && title != known) {
        _confirm(sid, title, source);
      }
    } finally {
      _checking.remove(sid);
    }
  }

  RemoteDrawerSnapshot reconcile(
    RemoteDrawerSnapshot snapshot, {
    bool Function()? pollWhileOpen,
  }) {
    _confirmed.removeWhere((_, entry) => !entry.$2.isCurrent);
    if (_confirmed.isEmpty) return snapshot;
    final sessions = snapshot.sessions.map((row) {
      final entry = _confirmed[row.sessionId];
      if (entry == null) return row;
      final cached = row.title?.trim() ?? '';
      if (cached == entry.$1) return row;
      // 目录可能来自暖缓存或本机镜像；只用同源直读采纳不同标题。
      if (pollWhileOpen != null && !snapshot.readOnly) {
        unawaited(_recheck(row.sessionId, pollWhileOpen));
      }
      final values = {...row.projections.values, 'title': entry.$1};
      final projections = SessionProjections(row.projections.asOfSeq, values);
      return row.copyWith(projections: projections);
    }).toList();
    return snapshot.copyWith(sessions: sessions);
  }
}

extension _DrawerRenameTitleRead on _DrawerRenameSource {
  Future<String?> readTitle(String sid) async {
    if (!isCurrent || link.client is! DshClient) return null;
    try {
      return (await (link.client as DshClient).projections(sid))?.title?.trim();
    } on Object {
      return null;
    }
  }
}

const _renameSourceChanged = '电脑连接已变化，请关闭后重新打开重命名。';

/// 菜单打开时冻结原电脑与载体；不能用列表标题或前台会话代替原 SID。
class _DrawerRenameSource {
  _DrawerRenameSource(this.owner, this.gateway, this.ownsSource)
    : link = RemoteNetworkDetailsLink.fromPort(gateway.port),
      runtimeOwned = identical(
        AppRuntimeContainer.instance.remoteSessionPort,
        gateway.port,
      );

  final BuildContext owner;
  final bool Function() ownsSource;
  final DshRemoteWorkbenchGateway gateway;
  final RemoteNetworkDetailsLink link;
  final bool runtimeOwned;

  bool get isCurrent {
    if (!owner.mounted ||
        !ownsSource() ||
        (runtimeOwned &&
            !identical(
              AppRuntimeContainer.instance.remoteSessionPort,
              gateway.port,
            ))) {
      return false;
    }
    final widget = owner.widget;
    if (widget is! RemoteSessionsDrawer ||
        !identical(widget.gateway, gateway)) {
      return false;
    }
    final current = RemoteNetworkDetailsLink.fromPort(gateway.port);
    final session = current.session;
    return link.live &&
        current.live &&
        link.sameTransport(current) &&
        (gateway.port.client?.remoteCarrier == null ||
            (session is RemoteHostSession && !session.isClosed));
  }
}

bool _renameRouteIsCurrent(BuildContext context) {
  if (!context.mounted) return false;
  final seen = <ModalRoute<dynamic>>{};
  BuildContext? node = context;
  while (node != null) {
    final route = ModalRoute.of(node);
    if (route == null || !seen.add(route)) break;
    if (!route.isCurrent) return false;
    node = route.navigator?.context;
  }
  return true;
}

Future<void> _openRename(
  BuildContext context,
  _DrawerRenameSource? source,
  RemoteSessionSummary session,
  RemoteDrawerRenameTitles titles,
) async {
  if (!_renameRouteIsCurrent(context)) return;
  if (source == null || !source.isCurrent || session.sessionId.isEmpty) {
    AppToast.show(context, message: _renameSourceChanged, type: ToastType.warning);
    return;
  }
  final saved = await AppCenterDialog.showBuilder<bool>(
    context,
    builder: (_) => _DrawerRenameDialog(
      source: source,
      session: session,
      titles: titles,
    ),
  );
  if (saved == true && context.mounted && source.isCurrent && _renameRouteIsCurrent(context)) {
    AppToast.show(context, message: '已重命名');
  }
}

class _DrawerRenameDialog extends StatefulWidget {
  const _DrawerRenameDialog({
    required this.source,
    required this.session,
    required this.titles,
  });

  final _DrawerRenameSource source;
  final RemoteSessionSummary session;
  final RemoteDrawerRenameTitles titles;

  @override
  State<_DrawerRenameDialog> createState() => _DrawerRenameDialogState();
}

class _DrawerRenameDialogState extends State<_DrawerRenameDialog> {
  late final _input = TextEditingController(text: widget.session.title);
  bool _saving = false;
  bool _stale = false;
  String? _requestedName;
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _requestedName ?? _input.text.trim();
    if (_saving || _stale || name.isEmpty || name == widget.session.title.trim()) return;
    if (!_renameRouteIsCurrent(context)) return;
    final source = widget.source;
    if (!source.isCurrent || source.link.client is! DshClient) {
      _settle();
      return;
    }
    final sid = widget.session.sessionId;
    final titles = widget.titles;
    if (!titles._saving.add(sid)) return;
    try {
      await _saveName(name, sid, source);
    } finally {
      titles._saving.remove(sid);
    }
  }

  Future<void> _saveName(
    String name,
    String sid,
    _DrawerRenameSource source,
  ) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    if (_requestedName == null) {
      _requestedName = name;
      widget.titles.epoch++;
      try {
        await source.gateway.renameSession(sid, name);
      } on Object catch (error) {
        if (remoteDrawerAuthorizationLost(error) ||
            error is DshRemoteException &&
                const {'INVALID_ARGUMENT', 'SESSION_NOT_FOUND', 'READ_ONLY'}.contains(error.code)) {
          if (!mounted) return;
          setState(() {
            _saving = false;
            _stale = true;
            _error = source.isCurrent ? '电脑拒绝了改名，请检查权限或名称。' : _renameSourceChanged;
          });
          return;
        }
        // 无回执时只重读原会话，不重复发送改名。
      }
    }

    if (!mounted) return;
    if (!source.isCurrent || !_renameRouteIsCurrent(context)) {
      _settle();
      return;
    }
    final title = await source.readTitle(sid);
    if (!mounted) return;
    if (title == name && source.isCurrent && _renameRouteIsCurrent(context)) {
      widget.titles._confirm(sid, name, source);
      if (mounted && _renameRouteIsCurrent(context)) {
        Navigator.of(context).pop(true);
        return;
      }
    }
    _settle();
  }

  void _settle() => setState(() {
    _saving = false;
    _stale = !widget.source.isCurrent;
    _error = _stale ? _renameSourceChanged : '电脑上的名称尚未确认，可重新读取。';
  });

  @override
  Widget build(BuildContext context) {
    final empty = _input.text.trim().isEmpty;
    final unchanged = _input.text.trim() == widget.session.title.trim();
    return PopScope(
      canPop: !_saving,
      child: AppCenterDialog(
        title: '重命名会话',
        showClose: !_saving,
        actions: AppDialogActions(
          confirmLabel: _requestedName == null ? '保存' : '重查名称',
          confirmLoading: _saving,
          cancelEnabled: !_saving,
          onConfirm: empty || unchanged || _saving || _stale
              ? null
              : () => unawaited(_save()),
          onCancel: () => Navigator.of(context).pop(),
        ),
        child: AppInput(
          controller: _input,
          hint: '新名称',
          autofocus: true,
          enabled: !_saving && !_stale && _requestedName == null,
          errorText: _error ?? (empty ? '名称不能为空' : null),
          onChanged: (_) => setState(() => _error = null),
        ),
      ),
    );
  }
}
