part of 'partner_desktop_source.dart';

/// 只显示电脑签发的截止时间。手机不在本地到点时发确认，也不补发预告。
final class DesktopTodoPreviewState {
  DesktopTodoPreviewState._(this._message, this._version, this.seconds);

  final _DesktopMessage _message;
  final int _version;
  final int seconds;
  PartnerDesktopDraft get draft => _message.draft!;
  int? remainingSeconds;
  bool busy = false;
  String? warning;
  bool _announcing = false;
  bool _attempted = false;
  bool _paused = false;
  Timer? _tick;

  bool _matches(_DesktopMessage message, int version) =>
      _version == version &&
      _message.id == message.id &&
      draft.planId == message.draft?.planId &&
      draft.previewId == message.draft?.previewId;

  void _cancel() {
    _tick?.cancel();
    _tick = null;
  }
}

extension _DesktopUndoWindows on DesktopConversation {
  void _offerUndo(String message, PartnerDesktopDraft draft) {
    _draft.offerUndo(message, draft.planId, draft);
  }

  void _revokeUndo(String message, String plan) {
    _draft.revokeUndo(message, plan);
  }

  void _reconcileUndo() {
    for (final key in _draft.undoWindows.keys.toList()) {
      final message = _items.where((m) => m.id == key.$1).firstOrNull;
      if (message == null) continue;
      final draft = message.draft;
      if (draft == null ||
          draft.planId != key.$2 ||
          draft.status != 'committed' ||
          draft.undoRemainingMs == 0) {
        _draft.revokeUndo(key.$1, key.$2);
      }
    }
  }
}

extension DesktopTodoPreviewActions on DesktopConversation {
  DesktopTodoPreviewState? previewFor(PartnerMessage message) {
    final card = _preview;
    if (card == null ||
        message is! _DesktopMessage ||
        message.draft?.status != 'pending' ||
        !card._matches(message, _version)) {
      return null;
    }
    return card;
  }

  void _forgetPreview() {
    _preview?._cancel();
    _preview = null;
  }

  bool _live(DesktopTodoPreviewState card) =>
      _current() &&
      !_denied &&
      card == _preview &&
      _items.isNotEmpty &&
      card._matches(_items.last, _version) &&
      _items.last.draft?.status == 'pending';

  void expandPreview() {
    if (quick && _current()) _draft.todoQuick = false;
  }

  Future<String> Function()? undoFor(PartnerMessage message) {
    final target = message is _DesktopMessage
        ? message
        : _resolveDeliveryPart(message, (part) => part.draft?.batch != null);
    if (target == null) return null;
    final draft = target.draft;
    if (draft == null || draft.batch == null) return null;
    if (draft.status == 'undone') {
      _revokeUndo(target.id, draft.planId);
      return null;
    }
    if (draft.status != 'committed' ||
        !_draft.observeUndo(target.id, draft.planId, draft)) {
      return null;
    }
    return () => _undoBatch(target.id, draft);
  }

  bool _origin(_DesktopMessage last) =>
      _draft.todoQuick == quick &&
      _items.any(
        (item) => !item.fromPartner && item.id == _draft.acceptedTodo,
      ) &&
      last.fromPartner &&
      _draft.acceptedTodo != null;

  Future<PartnerTodoSettings> _resolveTodo() async {
    final live = await resolveDesktopChat();
    if (!_current() ||
        _denied ||
        live == null ||
        !live.canSend ||
        !_matches(live) ||
        live.todoSettings == null) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请重新核对配对');
    }
    return live.todoSettings!;
  }

  void _showRemaining(DesktopTodoPreviewState card, Duration duration) {
    card._cancel();
    final elapsed = Stopwatch()..start();
    void update() {
      if (!_live(card) || !_poll) {
        card._cancel();
        return;
      }
      final ms = duration.inMilliseconds - elapsed.elapsedMilliseconds;
      final left = ms > 0 ? (ms + 999) ~/ 1000 : 0;
      if (card.remainingSeconds != left) {
        card.remainingSeconds = left;
        _changed();
      }
      if (left == 0) {
        card._cancel();
        _schedule();
        return;
      }
      card._tick = Timer(
        Duration(milliseconds: ms - (left - 1) * 1000),
        update,
      );
    }

    update();
  }

  Future<void> _syncPreview() async {
    if (_editingTodo != null || (fresh && messages.isEmpty)) return;
    if (!_poll || !personal || !_writable || _deciding || _sending) return;
    final last = _items.lastOrNull;
    if (last != null &&
        (last.deliveryFirst != null || last.deliveryCount != null)) {
      _forgetPreview();
      return;
    }
    final draft = last?.draft;
    final prior = _preview;
    if (last != null &&
        draft != null &&
        draft.batch != null &&
        draft.status == 'committed' &&
        prior != null &&
        prior.draft.planId == draft.planId &&
        prior._message.id == last.id &&
        prior.remainingSeconds != null &&
        _origin(last)) {
      _offerUndo(last.id, draft);
      _draft.acceptedTodo = null;
    }
    if (last == null ||
        draft == null ||
        draft.batch == null ||
        draft.status != 'pending' ||
        _pending ||
        _error != null) {
      _forgetPreview();
      return;
    }
    final before = _preview;
    if (before != null) {
      if (!before._matches(last, _version)) {
        _forgetPreview();
      } else if (before.busy || before._announcing) {
        return;
      }
    }
    final version = _version;
    final revision = _draft.revision;
    bool valid() =>
        _poll &&
        !_deciding &&
        !_sending &&
        _editingTodo == null &&
        version == _version &&
        _items.lastOrNull == last &&
        revision == _draft.revision &&
        _preview?.busy != true &&
        _preview?._announcing != true;
    try {
      final remote = await _resolveTodo();
      if (!valid()) return;
      final state = await remote.status(
        persona,
        messageId: last.id,
        draft: draft,
        chatVersion: version,
      );
      if (!valid()) return;
      final seconds = state.seconds;
      if (seconds == null ||
          state.status != 'pending' ||
          (state.remaining == null &&
              (!_origin(last) ||
                  _draft.outgoing.isNotEmpty ||
                  _draft.todoPaused == draft.planId))) {
        if (_preview != null) {
          _forgetPreview();
          _changed();
        }
        return;
      }
      final card = _preview ??= DesktopTodoPreviewState._(
        last,
        version,
        seconds,
      );
      if (state.remaining case final remaining?) {
        _showRemaining(card, remaining);
      }
      if (_preview != before) _changed();
    } on Object {
      // 旧配对、掉线或没有偏好授权时，原来手动确认的卡仍然可用。
      if (valid() && before != null && before.remainingSeconds != null) {
        before.warning = '暂时无法核对，等电脑确认结果';
        _changed();
      }
    }
  }

  /// 完整可见、本次设备刚发的请求、未编辑草稿，三者缺一均不能启动。
  Future<void> acknowledgePreview(DesktopTodoPreviewState card) async {
    if (!_live(card) ||
        !_poll ||
        card.busy ||
        card._attempted ||
        card._paused ||
        card.remainingSeconds != null ||
        !_origin(_items.last)) {
      return;
    }
    card._attempted = true;
    card._announcing = true;
    final revision = _draft.revision;
    bool valid() =>
        _live(card) &&
        _poll &&
        !card._paused &&
        _draft.todoPaused != card.draft.planId &&
        _origin(_items.last) &&
        _draft.outgoing.isEmpty &&
        revision == _draft.revision;
    try {
      final spoken = await PartnerReadAloudAuto.announceTodo(
        card.draft.body,
        quick: quick,
        source: card._message.id,
        seconds: card.seconds,
      );
      if (!valid()) return;
      if (!spoken) {
        _draft.todoPaused = card.draft.planId;
        _forgetPreview();
        _changed();
        return;
      }
      final remote = await _resolveTodo();
      if (!valid()) return;
      final state = await remote.previewed(
        persona,
        utteranceId: _draft.acceptedTodo!,
        messageId: card._message.id,
        draft: card.draft,
        chatVersion: card._version,
      );
      if (!valid()) return;
      final wait = state.remaining;
      if (wait == null) {
        _forgetPreview();
        _changed();
        return;
      }
      _showRemaining(card, wait);
    } on Object {
      if (_live(card)) {
        card.warning = '未收到计时回执，请先核对电脑';
        _changed();
      }
    } finally {
      card._announcing = false;
    }
  }

  void _onPreviewEdit() {
    final current = _preview;
    if (current != null && !current._paused && _draft.field.text.isNotEmpty) {
      unawaited(pausePreview(current));
    }
  }

  Future<void> pausePreview(DesktopTodoPreviewState card) async {
    if (!_live(card) || card.busy) return;
    card._paused = true;
    _draft.todoPaused = card.draft.planId;
    card.busy = true;
    _changed();
    try {
      final remote = await _resolveTodo();
      if (!_live(card)) return;
      final state = await remote.pause(
        persona,
        messageId: card._message.id,
        draft: card.draft,
        chatVersion: card._version,
      );
      if (!_live(card)) return;
      if (state.status == 'pending') {
        _forgetPreview();
      } else {
        card.remainingSeconds = 0;
        card._cancel();
      }
      unawaited(refresh());
    } on Object {
      if (_live(card)) {
        card.warning = '暂停未送达，可能仍会记下。请重试或核对电脑。';
      }
    } finally {
      card.busy = false;
      if (_current()) _changed();
    }
  }
}
