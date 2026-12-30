part of 'desktop_dsh_host.dart';

const _signIn = '请在「执行来源 → 管理工具 → 远程主机与工作区」登录与目标 DSH 相同的服务和账号。';
const _startDsh = '请在目标电脑上打开 DSH，进入插件的「远程连接管理」，使用同一服务和账号登录。';
const _identityChanged = '电脑身份与已确认的指纹不符，已阻止连接。请在目标电脑上核对设备指纹。';

String _guidance(Object error) {
  return switch (_errorKind(error)) {
    HostLinkErrorKind.authRequired => _signIn,
    HostLinkErrorKind.hostOffline => '电脑已离线。$_startDsh',
    HostLinkErrorKind.identityMismatch => _identityChanged,
    HostLinkErrorKind.incompatible => '版本不兼容，请更新目标电脑上的 DSH 和灵伙伴插件。',
    HostLinkErrorKind.notConfigured => '账号或电脑已变化，请重新选择。',
    HostLinkErrorKind.unreachable => '暂时无法连接，请检查网络和电脑上的 DSH 后重试。',
    HostLinkErrorKind.other => '连接未完成，请检查目标电脑上的远程连接授权后重试。',
    null => '无法读取登录信息或电脑列表，请检查本机登录状态后重试。',
  };
}

String _name(RemoteHost host) {
  final text = host.name
      .replaceAll(
        RegExp(
          r'[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069]',
        ),
        ' ',
      )
      .trim();
  return text.isEmpty ? 'DSH 电脑' : String.fromCharCodes(text.runes.take(64));
}

class _HostMenu extends StatefulWidget {
  const _HostMenu(this.request);
  final _HostRequest request;

  @override
  State<_HostMenu> createState() => _HostMenuState();
}

class _HostMenuState extends State<_HostMenu> {
  List<RemoteHost> _hosts = const [];
  RemoteHost? _confirm;
  String? _message;
  String? _busy;

  // 列表或连接可能在关闭弹窗后完成，清理时不能再访问 widget。
  late final _HostRequest request = widget.request;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  @override
  void dispose() {
    if (identical(_opening, request)) {
      _opening = null;
      unawaited(request.discard());
    }
    super.dispose();
  }

  bool get _visible => mounted && ModalRoute.isCurrentOf(context) == true;

  Future<void> _run({RemoteHost? chosen, bool retry = false}) async {
    if (_busy != null) return;
    setState(() {
      _busy = chosen == null ? '正在查找 DSH 电脑…' : '正在连接电脑…';
      _confirm = null;
      _message = null;
      _hosts = const [];
    });
    try {
      var target = chosen;
      if (target == null) {
        final hosts = await request.load(retry: retry);
        if (!_visible) return;
        final only = hosts.length == 1 ? hosts.single : null;
        if (only != null &&
            only.online &&
            only.trust == RemoteHostTrust.pinned &&
            _trustedDescriptor(only) &&
            (request.openingHost == null || request.openingHost == only.id) &&
            (!request.switching || request.connected == only.id)) {
          target = only;
          setState(() => _busy = '正在连接电脑…');
        } else {
          setState(() {
            _hosts = hosts;
            _busy = null;
            if (hosts.isEmpty) {
              _message = '当前账号还没有可连接的电脑。$_startDsh';
            } else if (hosts.every((host) => !host.online)) {
              _message = '电脑都已离线。$_startDsh';
            }
          });
          return;
        }
      }
      await request.connect(target);
      if (mounted && _visible) Navigator.pop(context, true);
    } on Object catch (error) {
      await request.failed(error);
      if (!_visible) return;
      setState(() {
        _busy = null;
        _message = _guidance(error);
      });
    }
  }

  Widget _row(RemoteHost host) {
    final here = request.connected == host.id;
    final blocked = switch (host.trust) {
      RemoteHostTrust.keyChanged => _identityChanged,
      _ when !_trustedDescriptor(host) => '无法核实电脑身份，请检查远程连接设置。',
      _ when !host.online => '离线，请先启动 DSH。',
      _ => null,
    };
    final status = here
        ? '当前连接'
        : host.trust == RemoteHostTrust.pinned
        ? '在线'
        : '首次连接';
    return PartnerActionRow(
      icon: AppIcons.monitor,
      title: _name(host),
      subtitle: blocked ?? '$status · 指纹 ${host.fingerprint}',
      selected: here,
      onTap: blocked != null
          ? null
          : () {
              if (_busy != null || !_visible) return;
              if (host.trust == RemoteHostTrust.unpinned ||
                  (request.switching && !here)) {
                setState(() => _confirm = host);
              } else {
                unawaited(_run(chosen: host));
              }
            },
    );
  }

  @override
  Widget build(BuildContext context) {
    final pending = _confirm;
    if (pending != null) {
      final first = pending.trust == RemoteHostTrust.unpinned;
      return AppCenterDialog(
        title: first ? '核对电脑指纹' : '切换电脑',
        subtitle: _name(pending),
        actions: AppDialogActions(
          confirmLabel: first ? '一致，连接' : '切换并连接',
          onConfirm: () => _run(chosen: pending),
          onCancel: () => setState(() => _confirm = null),
          cancelLabel: '返回列表',
        ),
        child: Text(
          [
            if (first) '请核对目标电脑「远程连接管理」里的设备指纹，一致后再连接。',
            '指纹 ${pending.fingerprint}',
            if (request.switching) '切换会断开当前电脑的连接，已启动的工作可能仍在运行。',
          ].join('\n\n'),
        ),
      );
    }
    final busy = _busy;
    return AppCenterDialog(
      title: '选择 DSH 电脑',
      actions: busy == null
          ? AppDialogActions(
              confirmLabel: _message == null ? '刷新列表' : '重试',
              onConfirm: () => _run(retry: true),
              onCancel: () => Navigator.pop(context),
            )
          : null,
      child: busy != null
          ? AppLoadingState(message: busy)
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_message case final message?) Text(message),
                for (final host in _hosts) _row(host),
              ],
            ),
    );
  }
}
