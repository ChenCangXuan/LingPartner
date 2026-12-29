part of 'partner_desktop_source.dart';

/// 电脑对话里的确认、核验和整批撤销。只接受当前页面仍持有的消息。
extension _DesktopActions on DesktopConversation {
  _DesktopMessage? _decisionTarget(PartnerMessage message, String planId) {
    if (message is _DesktopMessage) {
      return _items.contains(message) ? message : null;
    }
    if (message is PartnerDeliveryMessage) {
      final shown = message.forDecision(planId);
      if (shown is! _DesktopMessage || shown.draft == null) return null;
      final target = _resolveDeliveryPart(
        message,
        (part) => part.draft?.planId == planId,
      );
      if (target == null ||
          target.id != shown.id ||
          target.draft?.previewId != shown.draft?.previewId ||
          target.draft?.version != shown.draft?.version) {
        return null;
      }
      return target;
    }
    return null;
  }

  Future<void> _decide(
    PartnerMessage message,
    String planId, {
    required bool confirm,
    void Function(int, Future<String> Function())? onBatch,
  }) async {
    if (!_poll || !canSend) return;
    final target = _decisionTarget(message, planId);
    if (target == null) return;
    final draft = target.draft;
    if (draft == null || draft.planId != planId || draft.status != 'pending') {
      return;
    }
    final ticket = ++_request;
    final version = _version;
    _timer?.cancel();
    final reading = _reading;
    _reading = null;
    _deciding = true;
    _forgetPreview();
    _replace(target.project(draft.withStatus('confirming')));
    _changed();
    var submitted = false;
    try {
      if (reading != null) await reading.future;
      if (!_valid(ticket) || !_poll) return;
      final chat = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(chat) || !_poll) return;
      if (!chat!.canDecide(draft.kind)) {
        _authorized(null);
        return;
      }
      submitted = true;
      final result = await chat.decide(
        persona,
        messageId: target.id,
        draft: draft,
        chatVersion: version,
        confirm: confirm,
      );
      if (!_valid(ticket)) return;
      final live = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(live)) return;
      if (!live!.canDecide(draft.kind)) {
        _authorized(null);
        return;
      }
      if (result.planId != planId ||
          result.previewId != draft.previewId ||
          result.status == 'pending') {
        throw const FormatException();
      }
      _replace(target.project(result));
      // 确认回执仅含状态。结果按原消息回读，翻过页的旧卡也要核实。
      if (result.status == 'confirming' ||
          ((result.kind == 'task' ||
                  result.kind == 'note' ||
                  result.kind == 'collection') &&
              result.status == 'committed')) {
        _checking.add(target.id);
      }
      if (confirm && result.status == 'committed' && result.batch != null) {
        _offerUndo(target.id, result);
        onBatch?.call(
          result.batch!.items.length,
          () => _undoBatch(target.id, result),
        );
      }
    } on Object catch (error) {
      if (_valid(ticket)) {
        if (submitted) {
          _replace(target.project(draft.withStatus('unknown')));
          _checking.add(target.id);
        }
        _failed(error);
      }
    } finally {
      if (_valid(ticket)) {
        if (!submitted && !_denied) _replace(target);
        _deciding = false;
        _changed();
        if (_poll && _checking.isNotEmpty) {
          unawaited(refresh());
        } else {
          _schedule();
        }
      }
    }
  }

  Future<String> _undoBatch(String id, PartnerDesktopDraft saved) async {
    const unavailable = '撤销请求未送达，请回原对话核对。';
    if (!_poll || !canSend) return unavailable;
    final message = _items.where((m) => m.id == id).firstOrNull;
    if (message == null ||
        message.draft?.planId != saved.planId ||
        message.draft?.previewId != saved.previewId ||
        message.draft?.status != 'committed') {
      return unavailable;
    }
    final ticket = ++_request;
    final reading = _reading;
    _reading = null;
    _timer?.cancel();
    _deciding = true;
    _changed();
    try {
      if (reading != null) await reading.future;
      if (!_valid(ticket) || !_poll) return unavailable;
      final chat = await resolveDesktopChat();
      if (!_valid(ticket) ||
          !_poll ||
          !_authorized(chat) ||
          !chat!.canDecide('task')) {
        return unavailable;
      }
      final result = await chat.undoTasks(
        persona,
        messageId: id,
        draft: saved,
        chatVersion: _version,
      );
      final live = await resolveDesktopChat();
      if (!_valid(ticket) || !_authorized(live) || !live!.canDecide('task')) {
        return '请回原对话核对撤销结果。';
      }
      if (result.status != 'undone' ||
          result.previewId != saved.previewId ||
          result.planId != saved.planId) {
        throw const FormatException();
      }
      _revokeUndo(id, result.planId);
      _replace(message.project(result));
      final removed = result.removed!;
      final kept = saved.batch!.items.length - removed;
      return '已撤销 $removed 项待办。${kept == 0 ? '' : '另有 $kept 项已变动，未撤销。'}';
    } on Object catch (error) {
      if (_valid(ticket)) _failed(error);
      return '还不能确认是否撤销，请刷新对话核对结果。';
    } finally {
      if (_valid(ticket)) {
        _deciding = false;
        _checking.add(id);
        _changed();
        if (_poll) unawaited(refresh());
      }
    }
  }
}
