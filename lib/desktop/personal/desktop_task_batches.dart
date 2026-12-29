part of 'desktop_task_rpc.dart';

typedef _CreatedTask = ({int id, int version, String fingerprint});

/// The original identities never change, even if a user edits, moves or
/// removes an item. Removal is a separate one-shot user decision.
final class DesktopBatchReceipt {
  const DesktopBatchReceipt._(this._created, this.at, this.removed);
  final List<_CreatedTask> _created;
  final DateTime at;
  final Set<int>? removed;
  List<String> get ids => [for (final row in _created) row.id.toString()];
  DateTime get undoUntil => at.add(const Duration(seconds: 30));
}

/// Internal domain operation. No generic RPC exposes a batch of target ids.
/// The task commit, original row fingerprints and receipt share one transaction.
/// Partner plan recovery can only read this receipt, never repeat the write.
final class DesktopTaskBatch {
  DesktopTaskBatch(this._rpc, String operation, this._draft)
    : _key = 'desktop-todo:$operation',
      _digest = taskDigest([operation, _draft.items]);

  final DesktopTaskRpc _rpc;
  final String _key, _digest;
  final TodoBatch _draft;
  TaskDatabase get _db => _rpc._db;
  TaskRepository get _repository => _rpc._store.repository;

  Future<DesktopBatchReceipt> _write(
    LocalRpcIdentity caller,
    Future<DesktopBatchReceipt> Function() run,
  ) async {
    if (caller.user != _rpc._user || caller.channel != _rpc._channel) {
      throw LocalRpcError.denied;
    }
    if (_rpc._closing != null) throw LocalRpcError.unavailable;
    _rpc._active++;
    try {
      return await _db.transaction(run);
    } finally {
      if (--_rpc._active == 0) _rpc._idle?.complete();
    }
  }

  String _encode(DesktopBatchReceipt receipt) => jsonEncode({
    'digest': _digest,
    'rows': [
      for (final row in receipt._created)
        [row.id, row.version, row.fingerprint],
    ],
    if (receipt.removed != null) 'removed': receipt.removed!.toList(),
  });

  Future<DesktopBatchReceipt?> read() async {
    final entry = await (_db.select(
      _db.idempotencyEntriesTask,
    )..where((r) => r.key.equals(_key))).getSingleOrNull();
    if (entry == null) return null;
    final data = jsonDecode(entry.resultId);
    final at = DateTime.tryParse(entry.at);
    if (data is! RpcValues ||
        data['digest'] != _digest ||
        at == null ||
        !at.isUtc) {
      throw LocalRpcError.failed;
    }
    final rows = data['rows'];
    final removed = data['removed'];
    final ids = <int>{};
    final created = <_CreatedTask>[];
    if (rows is! List || rows.length != _draft.items.length) {
      throw LocalRpcError.failed;
    }
    for (final row in rows) {
      if (row case [int id, int version, String fingerprint]) {
        if (id > 0 &&
            ids.add(id) &&
            version > 0 &&
            RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint)) {
          created.add((id: id, version: version, fingerprint: fingerprint));
          continue;
        }
      }
      throw LocalRpcError.failed;
    }
    if (removed != null &&
        (removed is! List ||
            removed.any((id) => id is! int || !ids.contains(id)))) {
      throw LocalRpcError.failed;
    }
    final receipt = DesktopBatchReceipt._(
      created,
      at,
      (removed as List?)?.cast<int>().toSet(),
    );
    if (entry.resultId != _encode(receipt)) throw LocalRpcError.failed;
    return receipt;
  }

  Future<DesktopBatchReceipt> create(
    LocalRpcIdentity caller,
    DateTime Function() clock,
  ) => _write(caller, () async {
    final prior = await read();
    if (prior != null) return prior;
    final ids = await _repository.createTasks([
      for (final item in _draft.items)
        TasksCompanion(
          title: Value(item['title'] as String),
          content: Value(item['body'] as String),
          plannedStart: Value(
            item['start'] == null
                ? null
                : DateTime.parse(item['start'] as String).toLocal(),
          ),
        ),
    ]);
    if (ids.length != _draft.items.length || ids.toSet().length != ids.length) {
      throw LocalRpcError.failed;
    }
    final created = <_CreatedTask>[];
    for (final (index, id) in ids.indexed) {
      final row = await _repository.readTask(id);
      final item = _draft.items[index];
      if (row == null ||
          row.deletedAt != null ||
          row.version <= 0 ||
          row.title != item['title'] ||
          row.content != item['body'] ||
          row.status != 'pending' ||
          row.plannedStart?.millisecondsSinceEpoch !=
              DateTime.tryParse(item['start'] as String? ?? '')
                  ?.millisecondsSinceEpoch) {
        throw LocalRpcError.failed;
      }
      created.add((
        id: id,
        version: row.version,
        fingerprint: taskDigest(row.toJson()),
      ));
    }
    final receipt = DesktopBatchReceipt._(created, clock().toUtc(), null);
    await _db
        .into(_db.idempotencyEntriesTask)
        .insert(
          IdempotencyEntriesTaskCompanion.insert(
            key: _key,
            resultId: _encode(receipt),
            at: receipt.at.toIso8601String(),
          ),
        );
    return receipt;
  });

  Future<DesktopBatchReceipt> undo(
    LocalRpcIdentity caller,
    DateTime Function() clock,
    List<String> originalIds,
  ) => _write(caller, () async {
    final prior = await read();
    if (prior == null || jsonEncode(prior.ids) != jsonEncode(originalIds)) {
      throw LocalRpcError.failed;
    }
    if (prior.removed != null) return prior;
    final now = clock().toUtc();
    if (now.isBefore(prior.at) || !now.isBefore(prior.undoUntil)) {
      throw LocalRpcError.conflict;
    }
    final removed = <int>{};
    for (final created in prior._created) {
      final id = created.id;
      final row = await _repository.readTask(id);
      if (row == null ||
          row.deletedAt != null ||
          row.version != created.version ||
          taskDigest(row.toJson()) != created.fingerprint) {
        continue;
      }
      // Reminder overrides and children can change without bumping the
      // parent version. Never cascade into a newly attached subtree.
      final reminder = await (_db.select(
        _db.taskReminderOverrides,
      )..where((r) => r.taskId.equals(id))).getSingleOrNull();
      final child =
          await (_db.select(_db.tasks)
                ..where((r) => r.parentTaskId.equals(id))
                ..limit(1))
              .getSingleOrNull();
      if (reminder != null || child != null) continue;
      final result = await _repository.softDeleteTask(
        id,
        expectedVersion: created.version,
      );
      if (!result.ok) throw LocalRpcError.conflict;
      removed.add(id);
    }
    final receipt = DesktopBatchReceipt._(prior._created, prior.at, removed);
    final changed =
        await (_db.update(
          _db.idempotencyEntriesTask,
        )..where((r) => r.key.equals(_key))).write(
          IdempotencyEntriesTaskCompanion(resultId: Value(_encode(receipt))),
        );
    if (changed != 1) throw LocalRpcError.conflict;
    return receipt;
  });
}
