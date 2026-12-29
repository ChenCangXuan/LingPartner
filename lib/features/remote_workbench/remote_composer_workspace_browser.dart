part of 'remote_composer.dart';

/// 工作区目录浏览器（复用 workspaceFiles/list，逐层进入，选中文件回填 @ 引用）。
class _WorkspaceFileBrowser extends StatefulWidget {
  const _WorkspaceFileBrowser({required this.loader, required this.onPick});

  final Future<DshWorkspaceListing> Function(String path) loader;
  final ValueChanged<String> onPick;

  @override
  State<_WorkspaceFileBrowser> createState() => _WorkspaceFileBrowserState();
}

class _WorkspaceFileBrowserState extends State<_WorkspaceFileBrowser> {
  String _path = '';
  DshWorkspaceListing? _listing;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final DshWorkspaceListing listing = await widget.loader(_path);
      if (!mounted) {
        return;
      }
      setState(() {
        _listing = listing;
        _loading = false;
      });
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  void _enter(String path) {
    setState(() => _path = path);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const RemoteComposerPanelHint(text: '正在读取电脑工作区目录…');
    }
    if (_failed) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const RemoteComposerPanelHint(text: '读取电脑工作区目录失败，请确认当前连接正常'),
          Align(
            alignment: Alignment.centerRight,
            child: Tooltip(
              message: '重新读取目录',
              child: AppButton(
                label: '重试',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: () => unawaited(_load()),
              ),
            ),
          ),
        ],
      );
    }
    final List<DshWorkspaceEntry> entries =
        List<DshWorkspaceEntry>.of(
          _listing?.entries ?? const <DshWorkspaceEntry>[],
        )..sort((DshWorkspaceEntry a, DshWorkspaceEntry b) {
          if (a.isDirectory != b.isDirectory) {
            return a.isDirectory ? -1 : 1;
          }
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_path.isNotEmpty)
          RemoteComposerPanelRow(
            icon: AppIcons.arrowUpLeft,
            title: '返回上一级',
            tooltip: '返回上一级',
            onTap: () {
              final int cut = _path.lastIndexOf('/');
              _enter(cut <= 0 ? '' : _path.substring(0, cut));
            },
          ),
        if (entries.isEmpty) const RemoteComposerPanelHint(text: '这个目录里没有文件'),
        for (final DshWorkspaceEntry entry in entries)
          RemoteComposerPanelRow(
            icon: entry.isDirectory ? AppIcons.folder : AppIcons.fileText,
            title: entry.name,
            subtitle: entry.isDirectory ? '目录' : null,
            tooltip: entry.isDirectory ? '进入这个目录' : '选择这个文件',
            onTap: () {
              if (entry.isDirectory) {
                _enter(_path.isEmpty ? entry.name : '$_path/${entry.name}');
              } else {
                widget.onPick(
                  _path.isEmpty ? entry.name : '$_path/${entry.name}',
                );
              }
            },
          ),
      ],
    );
  }
}
