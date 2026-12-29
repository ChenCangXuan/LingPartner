part of 'desktop_window.dart';

extension _DesktopWindowNotes on _PartnerWindowState {
  Future<void> _chooseNoteCover() async {
    if (_busy || _pending != null || _id == null || _version == 0) {
      return;
    }
    final String id = _id!;
    final String title = _title.text.trim();
    final NoteCoverDecision? decision = await showNoteCoverPicker(
      context,
      title: title.isEmpty ? '未命名笔记' : title,
      kindLabel: notesKindLabel(_kind),
      date: _noteDate ?? DateTime.now(),
      current: _cover,
    );
    if (!mounted || decision == null) return;
    await _perform(() async {
      final RpcValues response = await _window!.request('note.cover.write', {
        'noteId': id,
        'art': decision.art?.wire,
      });
      if (!mounted) return;
      final Object? wire = response['cover'];
      final NoteCoverArt? saved = wire is String
          ? NoteCoverArt.fromWire(wire)
          : null;
      final bool validWire = wire == null || saved != null;
      if (response['noteId'] != id ||
          !response.containsKey('cover') ||
          !validWire ||
          saved != decision.art) {
        _error = '题画封面没有保存，请稍后再试。';
        return;
      }
      _update(() => _cover = saved);
    });
  }

  Future<void> _save() => _perform(() async {
    if (!_dirty || _id == null) return;
    if (_title.text.trim().isEmpty) {
      _error = '请填写笔记标题。';
      return;
    }
    final picked = DesktopPickedNoteFile.referenced(_body.text, _draftFiles);
    final params = _pending ??= {
      'operationId': _PartnerWindowState._uuid.v4(),
      'noteId': _id,
      'expectedVersion': _version,
      'title': _title.text.trim(),
      'text': _body.text,
      if (picked.isNotEmpty)
        'assets': [for (final item in picked) item.file.wire],
    };
    final connection = _window!;
    for (final item in picked) {
      await item.stage(
        connection.request,
        params['noteId'] as String,
        params['operationId'] as String,
      );
      if (!mounted || !identical(connection, _window)) return;
    }
    final saved = await connection.request('note.save', params);
    if (!mounted) return;
    final DateTime date = _version == 0
        ? DateTime.now()
        : (_noteDate ?? DateTime.now());
    _edit(
      _id,
      params['title'] as String,
      params['text'] as String,
      saved['version'] as int,
      cover: _cover,
      kind: _kind,
      date: date,
      hasAttachments: _hasNoteAttachments || picked.isNotEmpty,
    );
    try {
      await _list();
    } on Object {
      _error = '笔记已保存，列表未能更新，请刷新。';
    }
  });

  Future<bool> _addToLibrary(
    BuildContext page,
    DesktopNotesConnection connection,
  ) async {
    bool current() =>
        mounted && page.mounted && identical(_window, connection) && _library;
    if (!current()) return false;
    final paths = await DesktopFileBrowser.choose(page, DesktopPickMode.file);
    if (paths.isEmpty || !current()) return false;
    final picked = await DesktopPickedNoteFile.pick(paths.single);
    if (!current() || !page.mounted) return false;
    final confirmed = await AppConfirmDialog.show(
      page,
      title: '添加到资料库？',
      content: '将「${picked.file.name}」的副本保存在这台电脑的资料库。原文件保持不变。',
      confirmLabel: '添加资料',
    );
    if (confirmed != true || !current()) return false;
    await addDesktopLibraryFile(connection.request, picked, current: current);
    return current();
  }

  Future<void> _openChangedFiles(DesktopNotesConnection connection) async {
    if (ModalRoute.isCurrentOf(context) != true) return;
    final reference = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        builder: (page) => Material(
          child: DesktopWorkspaceChanges(
            connection: connection,
            topBarBuilder: (backLabel, onBack) => DesktopWindowTopBar(
              showWorkspaces: true,
              showLeads: false,
              showLeadsEntry: false,
              connected: false,
              busy: _busy,
              backLabel: backLabel,
              onBack: onBack,
              onOpenLeads: () => _showLeads(null),
              onStop: _stop,
            ),
            onWorkspaces: () => Navigator.of(page).pop(),
            onAsk: (name) => Navigator.of(page).pop(name),
          ),
        ),
      ),
    );
    if (reference != null && mounted && identical(_window, connection)) {
      _askAbout(reference);
    }
  }

  DateTime? _noteDateFrom(RpcValues note, String id) {
    for (final String key in const <String>['occurredAt', 'updatedAt']) {
      final Object? value = note[key];
      if (value is int && value >= 0) {
        return DateTime.fromMillisecondsSinceEpoch(value);
      }
    }
    for (final RpcValues item in _items) {
      if (item['noteId'] == id && item['updatedAt'] is int) {
        return DateTime.fromMillisecondsSinceEpoch(item['updatedAt'] as int);
      }
    }
    return null;
  }

  Widget _reader() => DesktopNoteReader(
    title: _title.text,
    body: _body.text,
    kind: _kind,
    date: _noteDate ?? DateTime.now(),
    cover: _cover,
    dirty: _dirty,
    busy: _busy,
    onBack: _leaveReading,
    fromEditor: !_directReader,
    onChooseCover: _chooseNoteCover,
    saved: _version > 0,
    onExport: _version > 0 ? _exportNote : null,
    attachmentBody:
        _hasNoteAttachments ||
            _draftFiles.isNotEmpty ||
            _body.text.contains('attachment://')
        ? DesktopNoteFileView(
            key: ValueKey((_window, _id, _version)),
            note: _portableNote,
            body: _body.text,
            draft: DesktopPickedNoteFile.referenced(_body.text, _draftFiles),
          )
        : null,
  );

  DesktopNotePortable get _portableNote =>
      DesktopNotePortable(_window!.request, _id!, _version);

  Future<void> _exportNote() => _perform(() async {
    if (_pending != null || _id == null || _version == 0) return;
    await exportDesktopNote(context, _portableNote, dirty: _dirty);
  });

  Future<void> _insertNoteFiles() => _perform(() async {
    if (_pending != null || _id == null) return;
    final id = _id;
    final selection = _body.selection;
    final paths = await DesktopFileBrowser.choose(
      context,
      DesktopPickMode.attachments,
    );
    if (!mounted || paths.isEmpty || id != _id) return;
    final saved = _hasNoteAttachments
        ? await _portableNote.list()
        : const <DesktopNoteFile>[];
    final active = DesktopPickedNoteFile.referenced(_body.text, _draftFiles);
    if (active.length + saved.length + paths.length >
        DesktopNoteFile.maxCount) {
      _error = '一篇笔记最多可附 32 份原件。';
      return;
    }
    int remaining =
        DesktopNoteFile.maxBytes -
        active.fold<int>(0, (total, item) => total + item.file.size);
    final added = <DesktopPickedNoteFile>[];
    try {
      for (final path in paths) {
        final item = await DesktopPickedNoteFile.pick(
          path,
          remaining: remaining,
        );
        if (!mounted || id != _id) return;
        added.add(item);
        remaining -= item.file.size;
      }
    } on LocalRpcError catch (error) {
      _error = error == LocalRpcError.tooLarge
          ? '请选择有内容的文件，一次保存新增的附件合计最多 32 MB。'
          : '文件名不可用，请换一个名称再插入。';
      return;
    } on Object {
      _error = '无法读取所选原件，请重新选择。';
      return;
    }
    final result = insertDesktopNoteFiles(
      _body.text,
      selection.start,
      selection.end,
      [for (final item in added) item.file],
      existing: [...saved, for (final item in active) item.file],
    );
    if (result.text.characters.length > 8000) {
      _error = '加入附件后正文会超过 8000 字，请缩短后再插入。';
      return;
    }
    final contents = [...active, ...added];
    final included = DesktopPickedNoteFile.referenced(result.text, contents);
    if (!added.every(included.contains)) {
      _error = '这个位置不能显示附件，请移到正文段落中再插入。';
      return;
    }
    _draftFiles
      ..clear()
      ..addAll(contents);
    _body.value = TextEditingValue(
      text: result.text,
      selection: TextSelection.collapsed(offset: result.caret),
    );
    _dirty = true;
  });
}
