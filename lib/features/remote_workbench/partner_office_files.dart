part of 'partner_office.dart';

class PartnerOfficeFolderPicker extends StatefulWidget {
  const PartnerOfficeFolderPicker({
    super.key,
    required this.request,
    this.root,
    this.preview,
    this.workspaceLeadPage,
  });
  final PartnerWorkPreview? preview;
  final OfficeRequest request;
  final OfficeData? root;
  final Widget Function(String rootId)? workspaceLeadPage;
  @override
  State<PartnerOfficeFolderPicker> createState() => _FoldersState();
}

class _FoldersState extends State<PartnerOfficeFolderPicker> {
  final _items = <OfficeData>[];
  String _operation = const Uuid().v4();
  final _parents = <String?>[];
  String? _path;
  OfficeData? _chosen;
  int _generation = 0;
  bool _creating = false;

  void _visit(String? path) {
    _generation++;
    _path = path;
    _folder = null;
    _items.clear();
    _next = null;
    _truncated = false;
    _busy = false;
    _operation = const Uuid().v4();
    _load();
  }

  void _back() {
    if (_creating) return;
    if (_parents.isEmpty) {
      Navigator.of(context).pop();
    } else {
      _visit(_parents.removeLast());
    }
  }

  OfficeData? _folder;
  int? _next;
  String? _error;
  bool _busy = false;
  bool _truncated = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_busy) {
      return;
    }
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final root = widget.root;
      final page = await _call(
        widget.request,
        root == null
            ? {'action': 'browse', 'path': ?_path, 'cursor': ?_next}
            : {
                'action': 'files',
                'root': root['rootId'],
                'identity': root['identityDigest'],
                'cursor': ?_next,
              },
      );
      if (!mounted || generation != _generation) {
        return;
      }
      if (_next == null) {
        _items.clear();
      }
      _items.addAll((page['items'] as List).cast<OfficeData>());
      _next = page['nextCursor'] as int?;
      _truncated = page['truncated'] == true;
    } catch (e) {
      if (generation == _generation) _error = _notice(e);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  bool _assign = false;
  Future<void> _use({bool assign = false}) async {
    if (_busy) return;
    setState(() {
      _error = null;
      _creating = _busy = true;
    });
    try {
      if (_path != null && _folder == null) {
        _folder = await _call(widget.request, {
          'action': 'inspect',
          'path': _path,
        });
        if (!mounted) {
          return;
        }
      }
      final workspace =
          widget.root ??
          await _call(widget.request, {
            'action': 'create',
            'operation': _operation,
            'path': _path,
            'identity': _folder!['identityDigest'],
          });
      if (!mounted) {
        return;
      }
      if (assign &&
          (workspace['rootId'] is! String ||
              (workspace['rootId'] as String).isEmpty)) {
        throw const OfficeProblem('没有收到工作区标识，请返回目录刷新确认。');
      }
      _assign = assign;
      _chosen = workspace;
    } on TimeoutException {
      _error = _folder == null
          ? '电脑还没确认这个目录，请检查连接后重试。'
          : '暂时没收到创建结果，请返回工作区刷新确认。';
    } catch (e) {
      _error = _notice(e);
    } finally {
      if (mounted) {
        setState(() => _creating = _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Selection completes this route. Back from the new conversation goes
    // straight to its caller, even after browsing deep folder trees.
    final chosen = _chosen;
    if (chosen != null) {
      if (_assign) {
        return widget.workspaceLeadPage?.call(chosen['rootId'] as String) ??
            _OfficeLeadSetup(
              request: widget.request,
              root: chosen,
              preview: widget.preview,
            );
      }
      return _OfficeThread(
        request: widget.request,
        root: chosen,
        preview: widget.preview,
      );
    }
    final path = _path ?? widget.root?['path'] as String?;
    return PopScope<void>(
      canPop: !_creating && _parents.isEmpty,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !_creating && _parents.isNotEmpty) _back();
      },
      child: PrimaryPageScaffold(
        onBack: _back,
        title: widget.root == null ? '选择电脑文件夹' : '工作区文件',
        showBack: true,
        contentPadding: PageInset.pageMargin,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (path != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(
                  path,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            if (_folder?['writeReason'] case final String reason) Text(reason),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              PartnerActionRow(
                title: _error!,
                icon: AppIcons.refresh,
                onTap: _load,
              ),
            Expanded(
              child: ListView(
                key: PageStorageKey(_path ?? ''),
                children: [
                  if (!_busy && _error == null && _items.isEmpty)
                    Text(widget.root == null ? '这里没有子文件夹。' : '这个工作区还没有文件。'),
                  for (final item in _items)
                    PartnerActionRow(
                      title: item['name'] as String,
                      subtitle: item['link'] == true ? '链接位置不可选' : null,
                      icon: item['folder'] == true
                          ? AppIcons.folder
                          : AppIcons.noteDoc,
                      onTap: _busy || item['link'] == true
                          ? null
                          : item['folder'] == true
                          ? () {
                              _parents.add(_path);
                              _visit(item['path'] as String);
                            }
                          : widget.root == null
                          ? null
                          : () => _preview(
                              context,
                              widget.request,
                              widget.root!,
                              item['name'] as String,
                            ),
                    ),
                  if (_next != null)
                    AppButton(
                      variant: AppButtonVariant.text,
                      label: '加载更多',
                      onPressed: _busy ? null : _load,
                    ),
                  if (_truncated) const Text('项目较多，未能全部列出。'),
                ],
              ),
            ),
            if (path != null)
              AppButton(
                label: widget.root == null ? '选定并指定负责人' : '指定负责人',
                variant: AppButtonVariant.text,
                onPressed: _busy ? null : () => _use(assign: true),
              ),
            if (path != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: AppButton(
                  label: widget.root == null ? '选定并新建会话' : '新建会话',
                  onPressed: _busy ? null : _use,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Future<void> _preview(
  BuildContext context,
  OfficeRequest request,
  OfficeData root,
  String name, {
  String? digest,
  String? id,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) {
      final load = _call(request, {
        'action': 'preview',
        'id': ?id,
        'root': root['rootId'],
        'identity': root['identityDigest'],
        'name': name,
        'digest': ?digest,
      });
      return PrimaryPageScaffold(
        title: name,
        showBack: true,
        contentPadding: PageInset.pageMargin,
        body: FutureBuilder<OfficeData>(
          future: load,
          builder: (context, snap) {
            if (snap.hasError) {
              return Text(_notice(snap.error!));
            }
            if (!snap.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            try {
              final bytes = base64Decode(snap.data!['data'] as String);
              if (sha256.convert(bytes).toString() != snap.data!['digest']) {
                throw const FormatException();
              }
              if (RegExp(
                r'\.(png|webp|jpg|jpeg)$',
                caseSensitive: false,
              ).hasMatch(name)) {
                return InteractiveViewer(
                  child: Image.memory(
                    bytes,
                    errorBuilder: (_, _, _) => const Text('无法显示这份图片。'),
                  ),
                );
              }
              return SingleChildScrollView(
                child: SelectableText(utf8.decode(bytes)),
              );
            } catch (_) {
              return const Text('文件内容未通过校验，请重新打开。');
            }
          },
        ),
      );
    },
  ),
);
