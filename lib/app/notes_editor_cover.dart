part of 'notes_editor_page.dart';

extension _NoteCoverEditing on _NotesEditorPageState {
  NoteCoverSession get _coverSession =>
      widget.noteCoverSession ?? NoteCoverSession.shared;

  void _bindNoteCoverIdentity() {
    _coverIdentityWatch = NoteCoverIdentityWatch(
      onChanged: _handleNoteCoverIdentityChanged,
    )..start();
  }

  void _startNoteCover(RecordV2Row row) {
    final int request = ++_coverRequest;
    unawaited(_refreshNoteCover(row, request));
  }

  void _watchNoteCover(RecordV2Row row) {
    final DateTime created = row.createdAt.toUtc();
    if (_coverWatch != null &&
        _coverWatchNoteId == row.id &&
        _coverWatchCreatedAt == created) {
      return;
    }
    _stopNoteCoverWatch();
    final RecordsDatabase database = widget.repository.database;
    final query = database.select(database.recordsV2)
      ..where((entry) => entry.id.equals(row.id));
    _coverWatchNoteId = row.id;
    _coverWatchCreatedAt = created;
    _coverWatch = query.watchSingleOrNull().listen(
      (RecordV2Row? live) {
        if (!mounted || _loaded == null) return;
        if (live == null ||
            live.deletedAt != null ||
            live.typeKey != row.typeKey ||
            live.createdAt.toUtc() != row.createdAt.toUtc()) {
          _stopNoteCoverWatch();
          _hideNoteCover();
        }
      },
      onError: (Object _) {
        _stopNoteCoverWatch();
        _hideNoteCover();
      },
      onDone: () {
        _stopNoteCoverWatch();
        _hideNoteCover();
      },
    );
  }

  void _stopNoteCoverWatch() {
    final StreamSubscription<RecordV2Row?>? watch = _coverWatch;
    _coverWatch = null;
    _coverWatchNoteId = null;
    _coverWatchCreatedAt = null;
    if (watch != null) unawaited(watch.cancel());
  }

  void _hideNoteCover() {
    if (!mounted) return;
    _coverRequest++;
    _showNoteCover(null);
  }

  void _handleNoteCoverIdentityChanged() {
    if (!mounted || _loaded == null) return;
    _hideNoteCover();
    final int request = ++_coverRequest;
    unawaited(_refreshNoteCover(_loaded!, request));
  }

  Future<void> _refreshNoteCover(RecordV2Row row, int request) async {
    final NoteCoverArt? art = await _coverSession.read(
      widget.repository.database,
      row,
    );
    if (!mounted || request != _coverRequest || _loaded == null) return;
    _showNoteCover(art);
  }

  Future<void> _chooseNoteCover() async {
    final RecordV2Row? row = _loaded;
    if (row == null || !_hasKind || _isNew) return;
    final NoteCoverWriteTicket? ticket = await _coverSession.prepareWrite(
      widget.repository.database,
      row,
      null,
    );
    if (!mounted) return;
    if (ticket == null) {
      _toast('这篇笔记现在不能改题画封面', isError: true);
      return;
    }
    final String title = _titleController.text.trim();
    final NoteCoverDecision? decision = await showNoteCoverPicker(
      context,
      title: title.isEmpty ? '未命名笔记' : title,
      kindLabel: notesKindLabel(_kind),
      date: row.occurredAt ?? row.updatedAt,
      current: _coverArt,
    );
    if (!mounted || decision == null) return;
    final NoteCoverWriteResult result = await _coverSession.commitWrite(
      widget.repository.database,
      ticket.withArt(decision.art),
    );
    if (!mounted) return;
    if (result == NoteCoverWriteResult.unavailable ||
        result == NoteCoverWriteResult.denied) {
      _toast('这篇笔记现在不能改题画封面', isError: true);
      return;
    }
    if (!result.ok) {
      _toast('题画封面没有保存，请稍后再试', isError: true);
      return;
    }
    _coverRequest++;
    _showNoteCover(decision.art);
    _toast(decision.art == null ? '已移除题画封面' : '已设为题画封面');
  }

  void _disposeNoteCover() {
    _coverRequest++;
    _coverIdentityWatch?.dispose();
    _coverIdentityWatch = null;
    _stopNoteCoverWatch();
  }
}
