part of 'desktop_live_session.dart';

extension DesktopTodoEditing on DesktopLiveSession {
  bool get hasPendingTodoPreview => _revisedPlan != null;

  Future<void> showPendingTodoPreview(
    BuildContext context,
    bool Function() active,
    Future<void> Function(String, bool, String?) decide,
  ) async {
    if (_showingTodo || !hasPendingTodoPreview) return;
    final id = _revisedPlan;
    _revisedPlan = null;
    if (!active() ||
        !context.mounted ||
        ModalRoute.of(context)?.isCurrent != true ||
        _items.lastOrNull?['planId'] != id) {
      return;
    }
    _todoReplyVersion = _version;
    await showTodoPreview(context, active, decide);
  }

  PartnerTodoEdit? todoEditFor(PartnerMessage message) {
    final cards = message.effectiveCards;
    if (cards.length != 1 || cards.single.phase != ConfirmCardPhase.pending) {
      return null;
    }
    final batch = cards.single.todoBatch;
    return batch == null ? null : _editBatch(cards.single.planId, batch);
  }

  PartnerTodoEdit? _editBatch(String id, TodoBatch original) {
    final source = _connection;
    final target = persona;
    final version = _version;
    final epoch = _epoch;
    bool current() =>
        epoch == _epoch &&
        source == _connection &&
        ready &&
        persona == target &&
        !_pending &&
        !_sending &&
        !_loading &&
        !_deciding.contains(id) &&
        _version == version &&
        _items.lastOrNull?['planId'] == id &&
        _plans[id]?['status'] == 'pending';
    if (source == null || !current()) return null;
    final fields = {'personaId': target, 'planId': id};
    bool matches(RpcValues view, String plan, TodoBatch batch) {
      final shown = _matchingTodoBatch(view);
      return view['planId'] == plan &&
          view['status'] == 'pending' &&
          view['version'] == 1 &&
          shown != null &&
          jsonEncode(shown.items) == jsonEncode(batch.items);
    }

    return PartnerTodoEdit(
      revision: (target, epoch, id, version),
      errorMessage: () => _editWarning,
      onPause: () async {
        if (!current()) return false;
        _editWarning = null;
        final view = await source.request('companion.todoStatus', fields);
        if (!current() || !matches(view, id, original)) {
          if (epoch == _epoch) unawaited(refresh());
          return false;
        }
        final timer = view['timer'];
        if (timer == null) return true;
        if (timer is! RpcValues || timer['payloadHash'] is! String) {
          return false;
        }
        final pauseId = const Uuid().v4();
        final receipt = await source.request('companion.todoTimer', {
          ...fields,
          'operationId': pauseId,
          'expectedVersion': 1,
          'action': 'pause',
          'payloadHash': timer['payloadHash'],
        });
        final paused =
            current() &&
            receipt['operationId'] == pauseId &&
            receipt['receiptId'] == pauseId &&
            matches(receipt, id, original) &&
            receipt['timer'] == null;
        if (!paused && epoch == _epoch) unawaited(refresh());
        return paused;
      },
      onRepreview: (batch) async {
        if (!current()) return false;
        final op = sha256
            .convert(
              utf8.encode(jsonEncode([target, id, version, batch.items])),
            )
            .toString();
        try {
          final receipt = await source.request('companion.reviseTodo', {
            ...fields,
            'operationId': op,
            'expectedVersion': 1,
            'items': batch.items,
          });
          if (epoch != _epoch || target != persona) return false;
          final next = receipt['planId'];
          if (next is! String ||
              next == id ||
              receipt['previousPlanId'] != id ||
              receipt['operationId'] != op ||
              receipt['receiptId'] != op ||
              receipt['version'] != 1 ||
              receipt['status'] != 'pending') {
            throw LocalRpcError.invalidResult;
          }
          await refresh();
          // 轮询可能先回来。只接受原消息回读的新清单，不能据修改回执声称已建。
          final plan = _plans[next];
          if (epoch != _epoch ||
              persona != target ||
              _version != version ||
              _items.lastOrNull?['planId'] != next ||
              plan == null ||
              !matches(plan, next, batch)) {
            return false;
          }
          final preview = await source.request('companion.todoStatus', {
            'personaId': target,
            'planId': next,
          });
          if (epoch == _epoch &&
              persona == target &&
              _version == version &&
              _items.lastOrNull?['planId'] == next &&
              matches(preview, next, batch) &&
              preview['timer'] is RpcValues &&
              (preview['timer'] as RpcValues)['deadline'] == null) {
            _revisedPlan = next;
            _noticeTodoRevision();
          }
          return true;
        } catch (_) {
          if (epoch == _epoch && persona == target) {
            _editWarning = '没有收到修改回执，请先核对原消息，不要重复提交。';
            await refresh();
          }
          return false;
        }
      },
    );
  }
}
