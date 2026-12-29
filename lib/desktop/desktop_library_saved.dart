part of 'desktop_library.dart';

String _librarySize(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

class _SavedMaterial {
  _SavedMaterial(this.file, this.updated, String reportedType)
    : type = switch (_typeOf(file.name)) {
        'other'
            when const {
              'image',
              'text',
              'html',
              'pdf',
              'audio',
              'video',
            }.contains(reportedType) =>
          reportedType,
        final type => type,
      };

  final DesktopNoteFile file;
  int ordinal = 1;
  final DateTime updated;
  final String type;
  String get extension => path.extension(file.name).toLowerCase();
  bool get workbook => extension == '.xlsx';
  bool get table => workbook || extension == '.csv' || extension == '.tsv';
  _Kind get kind => _kindOf(type);
  String get label => table ? '表格' : kind.label;
  IconData get icon => table ? AppIcons.fileSheet : fileLibraryTypeIcon(type);
  String get stamp {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${updated.year}/${two(updated.month)}/${two(updated.day)} '
        '${two(updated.hour)}:${two(updated.minute)}';
  }

  static _SavedMaterial? parse(Object? raw) {
    if (raw is! RpcValues) return null;
    final file = DesktopNoteFile.parse({
      'id': raw['attachmentId'],
      'name': raw['name'],
      'size': raw['size'],
      'sha256': raw['sha256'],
    }, missing: true);
    final at = raw['updatedAt'];
    final type = raw['fileType'];
    if (file == null ||
        at is! int ||
        type is! String ||
        at < -8640000000000000 ||
        at > 8640000000000000) {
      return null;
    }
    return _SavedMaterial(file, DateTime.fromMillisecondsSinceEpoch(at), type);
  }
}

class _SavedLibrary extends StatefulWidget {
  const _SavedLibrary({
    super.key,
    required this.connection,
    required this.onAdd,
  });

  final DesktopNotesConnection connection;
  final Future<bool> Function(BuildContext) onAdd;

  @override
  State<_SavedLibrary> createState() => _SavedLibraryState();
}

class _SavedLibraryState extends State<_SavedLibrary> {
  final _browse = _LibraryBrowse();
  final _files = <String, _SavedMaterial>{};
  final _names = <String, int>{};
  final _scrollId = Object();
  String? _selected;
  String? _error;
  bool _skipped = false;
  bool _loading = false;
  int? _more;
  bool _adding = false;
  bool _addFailed = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _browse.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    if (_adding) return;
    setState(() {
      _adding = true;
      _addFailed = false;
    });
    try {
      final added = await widget.onAdd(context);
      if (!mounted || !added) return;
      _browse.clear();
      await _load();
    } on Object {
      if (mounted) setState(() => _addFailed = true);
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  // 目录分批读取，原件只在点选后取回。分页时保留先前页面的身份和版本。
  Future<void> _load({int cursor = 0}) async {
    // 手选完成时可能仍在翻页，上一批结果不能混入新目录。
    final generation = ++_generation;
    bool current() => mounted && generation == _generation;
    setState(() {
      _loading = true;
      _error = null;
      _more = null;
      if (cursor == 0) {
        _files.clear();
        _names.clear();
        _skipped = false;
        _selected = null;
      }
    });
    const limit = 40;
    var offset = cursor;
    try {
      // 一批最多读 1000 条。超出后明确展示范围，避免无界循环。
      for (var page = 0; page < 25; page++) {
        final reply = await widget.connection.request('library.list', {
          'cursor': offset,
          'limit': limit,
        });
        if (!current()) return;
        final rows = reply['items'];
        final next = reply['cursor'];
        if (rows is! List ||
            rows.length > limit ||
            (next != null && (next is! int || next <= offset))) {
          throw LocalRpcError.invalidResult;
        }
        setState(() {
          for (final raw in rows) {
            final item = _SavedMaterial.parse(raw);
            if (item == null) {
              _skipped = true;
              continue;
            }
            if (_files.containsKey(item.file.id)) continue;
            final key = item.file.name.toLowerCase();
            item.ordinal = _names.update(key, (n) => n + 1, ifAbsent: () => 1);
            _files[item.file.id] = item;
          }
        });
        if (next == null) return;
        offset = next as int;
      }
      _more = offset;
    } on Object {
      if (!current()) return;
      _error = '暂时无法读取收藏，请重试';
      _more = offset;
    } finally {
      if (current()) setState(() => _loading = false);
    }
  }

  bool _matches(_SavedMaterial item, String query) =>
      _browse.matches(item.kind) &&
      item.file.name.toLowerCase().contains(query);

  void _filterChanged() {
    _browse.rewind();
    final current = _files[_selected];
    setState(() {
      // 筛掉当前项即关闭预览，清除筛选不能自动重读原件。
      if (current != null && !_matches(current, _browse.query)) {
        _selected = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final query = _browse.query;
    final visible = _files.values
        .where((item) => _matches(item, query))
        .toList(growable: false);
    final current = _files[_selected];
    return LayoutBuilder(
      builder: (context, box) {
        const kind = DesktopPaneKind.files;
        final split = kind.fits(context, box.maxWidth);
        final sidebar = _directory(visible, current, split: split);
        return DesktopPanes(
          kind: kind,
          directory: split ? sidebar : null,
          child: current != null
              ? _SavedPreview(
                  key: ObjectKey(current),
                  connection: widget.connection,
                  item: current,
                  onBack: split ? null : () => setState(() => _selected = null),
                )
              : !split
              ? PartnerReadingPane(child: sidebar)
              : _overview(visible.length),
        );
      },
    );
  }

  bool get _empty => _files.isEmpty && !_loading && _more == null && !_skipped;

  static const _emptyHint = _LibraryHint(
    AppIcons.folderPlus,
    '还没有收藏',
    '点“添加资料”选择文件，或在对话里请伙伴“把这份文件存到资料库”。',
  );

  Widget _overview(int count) {
    if (_empty) return _emptyHint;
    if (count > 0) {
      return const _LibraryHint(AppIcons.fileDiff, '选择一份资料', '图片、表格和文字可以直接预览。');
    }
    if (_loading) return const Center(child: Text('正在读取资料…'));
    if (_files.isEmpty) {
      return const _LibraryHint(AppIcons.folderOff, '暂时无法显示资料');
    }
    return const _LibraryHint(AppIcons.search, '试试其他文件名或类型');
  }

  Widget _directory(
    List<_SavedMaterial> visible,
    _SavedMaterial? active, {
    required bool split,
  }) {
    final filtered = _browse.query.isNotEmpty || _browse.filter != _Kind.all;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopDirectoryHeading(
          title: '资料库',
          actions: [
            AppButton(
              label: '添加资料',
              size: AppButtonSize.small,
              loading: _adding,
              onPressed: _adding ? null : _add,
            ),
            IconButton(
              tooltip: '刷新收藏',
              onPressed: _loading || _adding ? null : _load,
              icon: const Icon(AppIcons.refresh),
            ),
          ],
        ),
        if (_addFailed)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
            child: Text(
              '未能添加资料，请重试',
              style: context.textTheme.bodySmall?.copyWith(
                color: context.colorScheme.error,
              ),
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_files.isNotEmpty || filtered)
          _LibraryControls(browse: _browse, onChange: _filterChanged),
        Expanded(child: _empty && !split ? _emptyHint : _list(visible, active)),
      ],
    );
  }

  Widget _list(List<_SavedMaterial> visible, _SavedMaterial? active) {
    final muted = context.textTheme.bodySmall?.copyWith(
      color: context.colorScheme.onSurfaceVariant,
    );
    final partial = _more != null || _loading || _skipped;
    final count = visible.length;
    return ListView.builder(
      key: PageStorageKey(_scrollId),
      controller: _browse.scroll,
      padding: DesktopDirectoryStyle.listPadding,
      itemCount: count + 2,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Padding(
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_files.isNotEmpty || _empty)
                  Text(
                    '${partial ? '已加载' : '共'} ${_files.length} 份'
                    '${count == _files.length ? '' : ' · 匹配 $count 份'}',
                    style: muted,
                  ),
                if (_skipped) Text('部分资料信息不完整，未能显示', style: muted),
                if (_error != null) Text(_error!, style: muted),
                if (_files.isNotEmpty && count == 0) ...[
                  const SizedBox(height: AppSpacing.md),
                  Text(partial ? '已加载的收藏中没有匹配项' : '没有匹配的文件'),
                  AppButton(
                    label: '清除筛选',
                    variant: AppButtonVariant.neutralText,
                    onPressed: () => setState(_browse.clear),
                  ),
                ],
              ],
            ),
          );
        }
        if (i > count) {
          final cursor = _more;
          if (cursor == null) return const SizedBox.shrink();
          return AppButton(
            label: _error == null ? '加载更多收藏' : '重试',
            variant: AppButtonVariant.neutralText,
            onPressed: () => _load(cursor: cursor),
          );
        }
        final item = visible[i - 1];
        final file = item.file;
        return PartnerActionRow(
          key: ValueKey('saved:${file.id}'),
          title: file.name,
          subtitle: [
            if (item.ordinal > 1) '同名第 ${item.ordinal} 份',
            file.size == 0 ? '原件缺失' : _librarySize(file.size),
            item.stamp,
          ].join(' · '),
          icon: item.icon,
          selected: item == active,
          directoryEntry: true,
          onTap: () => setState(() => _selected = file.id),
        );
      },
    );
  }
}
