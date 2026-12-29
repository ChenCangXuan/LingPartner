part of 'partner_desktop_source.dart';

/// 编辑只能替换当前消息的待办草稿。原卡、配对、伙伴或对话变化后立即失效。
extension DesktopTodoEditing on DesktopConversation {
  PartnerTodoEdit? editFor(PartnerMessage message) {
    if (!personal ||
        !_canEditTodo ||
        !_current() ||
        !writable ||
        message is! _DesktopMessage ||
        _items.lastOrNull != message) {
      return null;
    }
    final draft = message.draft;
    if (draft == null || draft.batch == null || draft.status != 'pending') {
      return null;
    }
    final version = _version;
    final key = (message.id, draft.planId, draft.previewId, version);
    bool current() =>
        _poll &&
        _canEditTodo &&
        _version == version &&
        !_pending &&
        _items.lastOrNull?.id == message.id &&
        _items.last.draft?.planId == draft.planId &&
        _items.last.draft?.previewId == draft.previewId &&
        _items.last.draft?.status == 'pending';
    if (_editingTodo != key && (!current() || !canSend)) return null;
    if (_disconnected) return null;
    return PartnerTodoEdit(
      revision: key,
      onEditingChanged: (editing) {
        if (editing) {
          if (current()) _editingTodo = key;
        } else if (_editingTodo == key) {
          _editingTodo = null;
          if (_current()) unawaited(refresh());
        }
      },
      onPause: () async {
        if (!current() || _editingTodo != key) return false;
        final preview = previewFor(message);
        if (preview != null) preview._paused = true;
        try {
          final remote = await _resolveTodo();
          if (!current() || _editingTodo != key) return false;
          final state = await remote.pause(
            persona,
            messageId: message.id,
            draft: draft,
            chatVersion: version,
          );
          if (!current() || _editingTodo != key || state.status != 'pending') {
            return false;
          }
          _draft.todoPaused = draft.planId;
          preview?._cancel();
          if (preview != null) preview.remainingSeconds = null;
          return true;
        } on Object catch (error) {
          if (_current() && _revoked(error)) {
            _authorized(null);
            _changed();
          }
          return false;
        }
      },
      onRepreview: (batch) async {
        if (!current() ||
            _editingTodo != key ||
            !canSend ||
            _draft.todoPaused != draft.planId) {
          return false;
        }
        // 同一次修改的重试沿用操作号。修改内容变化必须换号。
        final operation = sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  _pair,
                  persona,
                  message.id,
                  draft.planId,
                  draft.previewId,
                  batch.items,
                ]),
              ),
            )
            .toString();
        try {
          final remote = await _resolveTodo();
          if (!current() || _editingTodo != key) return false;
          final next = await remote.revise(
            persona,
            messageId: message.id,
            draft: draft,
            chatVersion: version,
            batch: batch,
            operationId: operation,
          );
          if (!current() || _editingTodo != key || next == draft.planId) {
            return false;
          }
          // 新版有独立的预告和确认，只把电脑回读的明细展示给用户。
          await refresh();
          return _current() &&
              _items.lastOrNull?.id == message.id &&
              _items.last.draft?.planId == next;
        } on Object catch (error) {
          if (_current() && _revoked(error)) {
            _authorized(null);
            _changed();
          } else if (_current()) {
            unawaited(refresh());
          }
          return false;
        }
      },
    );
  }
}
