part of 'desktop_plans.dart';

bool _isBatch(FrozenStep step) =>
    step.module == 'task' && step.operation == 'createBatch';

String _dueOperation(String id, String hash) =>
    'todo_due_${sha256.convert(utf8.encode(jsonEncode([id, hash])))}';

extension _TaskPlans on DesktopPlans {
  DesktopTaskBatch _batch(String id, FrozenStep step) {
    if (!_isBatch(step)) throw LocalRpcError.denied;
    return DesktopTaskBatch(
      _tasks,
      _operationId(id, step),
      TodoBatch.parse(step.payload['items']),
    );
  }

  Future<DesktopBatchReceipt> _verifiedBatch(String id, FrozenStep step) async {
    final saved = await _batch(id, step).read();
    final receipt = await _receipt(step.operationId(id));
    if (saved == null ||
        receipt == null ||
        receipt.status != 'committed' ||
        receipt.recordIdsJson != CanonicalJson.encode(saved.ids)) {
      throw LocalRpcError.failed;
    }
    return saved;
  }

  Future<RpcValues> _batchView(
    String id,
    FrozenStep step,
    String status,
    int version,
  ) async {
    final batch = TodoBatch.parse(step.payload['items']);
    final saved = status == 'committed' ? await _verifiedBatch(id, step) : null;
    final removed = saved?.removed;
    return {
      'planId': id,
      ...step.payload,
      'title': batch.title,
      'body': batch.body,
      'status': removed == null ? status : 'undone',
      'version': removed == null ? version : 4,
      if (saved != null) ...{
        'recordIds': saved.ids,
        if (removed == null)
          'undoUntil': saved.undoUntil.millisecondsSinceEpoch
        else
          'removedIds': [
            for (final item in saved.ids)
              if (removed.contains(int.parse(item))) item,
          ],
      },
    };
  }

  // Undo belongs to an explicit user gesture. The caller supplies no task ids.
  // The durable task receipt wins if we crash between the two database commits.
  Future<void> _undoBatch(
    LocalRpcIdentity caller,
    String id,
    String operation,
    int expected,
  ) => _db.transaction(() async {
    if (expected != 3) throw LocalRpcError.conflict;
    final (:plan, :step, row: _) = await _load(id);
    if (!_isBatch(step) || plan.status != 'completed') {
      throw LocalRpcError.denied;
    }
    final key = 'plan:desktop-decision-$operation:0';
    final target = jsonEncode([id, 'undo']);
    final old = await _receipt(key);
    final saved = await _verifiedBatch(id, step);
    if (old != null) {
      if (old.status != 'committed' ||
          old.recordIdsJson != target ||
          saved.removed == null) {
        throw LocalRpcError.conflict;
      }
      return;
    }
    if (saved.removed == null) {
      await _batch(id, step).undo(caller, _clock, saved.ids);
    }
    await _db
        .into(_db.writeLedgerPartner)
        .insert(
          WriteLedgerPartnerCompanion.insert(
            operationId: key,
            status: 'committed',
            recordIdsJson: target,
            at: _clock().toUtc().toIso8601String(),
          ),
        );
  });

  Future<void> _settleTodoDue(
    LocalRpcIdentity caller,
    String id,
    String hash,
  ) async {
    final timer = countdown;
    if (timer == null) return;
    try {
      final (:plan, :step, row: _) = await _load(id);
      if (!_isBatch(step) || plan.payloadHash != hash) {
        timer.pause(id);
        return;
      }
      final batch = TodoBatch.parse(step.payload['items']);
      final claim = await _begin(
        id,
        'confirm',
        _dueOperation(id, hash),
        1,
        authorize: (fresh, step) async {
          if (!_isBatch(step) || fresh.payloadHash != hash) {
            throw LocalRpcError.denied;
          }
          await timer.requireDue(caller, id, batch);
        },
      );
      if (claim != null) await _execute(caller, id, claim);
    } on LocalRpcError {
      timer.pause(id);
    } catch (_) {
      timer.pause(id);
    }
  }

  /// 电脑窗口和原配对手机都经过同一份来源核对。手机只能读取、暂停
  /// 或请求开始预告，确认和到期领取仍由电脑的唯一事务决定。
  Future<RpcValues> _todoCommand(
    LocalRpcIdentity caller,
    String method,
    RpcValues params, {
    DesktopTodoAccess? todoAccess,
  }) async {
    final timer = countdown;
    if (timer == null) throw LocalRpcError.unavailable;
    if (method == 'companion.todoSettings') {
      if (params.isNotEmpty) throw LocalRpcError.invalidParams;
      return (await timer.preferences.read()).view;
    }
    if (method == 'companion.setTodoSettings') {
      final saved = await timer.preferences.change(params);
      timer.stop();
      return saved;
    }
    final id = params['planId'];
    if (id is! String || !_identifier.hasMatch(id)) {
      throw LocalRpcError.invalidParams;
    }
    if (method == 'companion.reviseTodo') {
      final op = params['operationId'];
      if (params.length != 4 ||
          op is! String ||
          !_identifier.hasMatch(op) ||
          params['expectedVersion'] is! int ||
          params['expectedVersion'] != 1) {
        throw LocalRpcError.invalidParams;
      }
      final TodoBatch batch;
      try {
        batch = TodoBatch.parse(params['items']);
      } on FormatException {
        throw LocalRpcError.invalidParams;
      }
      return timer.preferences.serial(
        () => _reviseTodo(
          caller,
          id,
          op,
          batch,
          todoAccess: todoAccess,
        ),
      );
    }
    final read = method == 'companion.todoStatus';
    final op = params['operationId'];
    final action = params['action'];
    final hash = params['payloadHash'];
    if (read
        ? params.length != 1
        : (params.length != 5 ||
              op is! String ||
              !_identifier.hasMatch(op) ||
              !const {'previewed', 'elapsed', 'pause'}.contains(action) ||
              hash is! String ||
              params['expectedVersion'] is! int ||
              params['expectedVersion'] != 1)) {
      throw LocalRpcError.invalidParams;
    }
    return timer.preferences.serial(() async {
      final (:plan, :step, row: _) = await _db.transaction(() => _load(id));
      if (!_isBatch(step) || !read && hash != plan.payloadHash) {
        throw LocalRpcError.denied;
      }
      final batch = TodoBatch.parse(step.payload['items']);
      RpcValues reply(RpcValues values) => {
        if (!read) ...{'operationId': op, 'receiptId': op},
        ...values,
      };
      if (plan.status != 'proposed') {
        timer.pause(id);
        return reply(await _view(id));
      }
      switch (action) {
        case 'pause':
          timer.pauseForEdit(caller, id, batch, access: todoAccess);
          return reply(await _view(id));
        case 'elapsed':
          final claim = await _begin(
            id,
            'confirm',
            op as String,
            1,
            authorize: (fresh, step) async {
              if (!_isBatch(step) || fresh.payloadHash != hash) {
                throw LocalRpcError.denied;
              }
              await timer.requireDue(caller, id, batch);
            },
          );
          if (claim != null) await _execute(caller, id, claim);
          return reply(await _view(id));
        default:
          final state = await timer.inspect(
            caller,
            id,
            batch,
            previewed: action == 'previewed',
            access: todoAccess,
          );
          final view = await _view(id);
          if (state == null || view['status'] != 'pending') return reply(view);
          final deadline = state['deadline'];
          if (action == 'previewed' && todoAccess != null && deadline is int) {
            timer.scheduleDue(
              DateTime.fromMillisecondsSinceEpoch(deadline, isUtc: true),
              () => _settleTodoDue(caller, id, hash as String),
            );
          }
          return reply({
            ...view,
            'timer': {...state, 'payloadHash': plan.payloadHash},
          });
      }
    });
  }
}
