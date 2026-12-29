import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';

import '../../business/task_repository.dart';
import '../../core/partner/todo_batch.dart';
import '../../data/db/databases.dart';
import '../../data/db/db_names.dart';
import '../local_rpc.dart';
import '../storage_root.dart';
import '../windows_named_pipe.dart' show WindowsNamedPipe;
import 'personal_store.dart';
import 'task_rpc_codec.dart';

export 'remote_personal_store.dart' show RemotePersonalStore;

part 'desktop_task_batches.dart';

typedef _Entry = ({RpcValues item, int size});

typedef _Page = ({
  LocalRpcIdentity caller,
  Object? list,
  Iterator<_Entry> rows,
});

/// One task database per active desktop vault. LocalRpcServer owns the writer
/// lease. RPC commands and their retry receipts commit in the same transaction.
final class DesktopTaskRpc {
  DesktopTaskRpc._(this._db, this._channel, this._user)
    : _store = _TaskStore(TaskRepository(database: _db));

  final TaskDatabase _db;
  final DesktopChannel _channel;
  final String _user;
  final _TaskStore _store;
  DesktopPersonalStore get personal => _store;
  TaskDatabase get replicaDatabase => _db;
  final _pages = <int, _Page>{};
  int _cursor = 0;
  int _active = 0;
  Completer<void>? _idle;
  Future<void>? _closing;

  static Future<DesktopTaskRpc> open(DesktopStorage storage) async {
    ensureSqliteLibraryBinding();
    final file = storage.prepareDatabase(PartnerDb.task);
    final db = TaskDatabase(NativeDatabase(file));
    try {
      await db.customSelect('SELECT 1 FROM tasks LIMIT 1').get();
      storage.confirmDatabase(PartnerDb.task);
      return DesktopTaskRpc._(db, storage.channel, storage.userId);
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_active != 0) await (_idle ??= Completer<void>()).future;
    _pages.clear();
    await _db.close();
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.channel != _channel || caller.user != _user) {
      throw LocalRpcError.denied;
    }
    if (_closing != null) throw LocalRpcError.unavailable;
    _active++;
    try {
      return await (switch (method) {
        'checklist.read' => _read(caller, params),
        'checklist.change' => _db.transaction(() => _change(params)),
        _ => throw LocalRpcError.forbidden,
      });
    } on LocalRpcError {
      rethrow;
    } on StateError catch (error) {
      if (error.message == 'task-change-rejected') throw LocalRpcError.conflict;
      throw LocalRpcError.failed;
    } on Object {
      throw LocalRpcError.failed;
    } finally {
      if (--_active == 0) _idle?.complete();
    }
  }

  Iterable<RpcValues> _items(PersonalSnapshot view, Object? filter) sync* {
    final list = filter == null ? null : taskListId(filter);
    for (final e in view.lists.entries) {
      if (filter == null || e.key == list) {
        yield {'kind': 'list', 'id': e.key, 'name': e.value};
      }
    }
    for (final e in view.groups.entries) {
      if (filter == null || e.value.list == list) {
        yield {
          'kind': 'group',
          'id': e.key,
          'list': e.value.list,
          'name': e.value.name,
        };
      }
    }
    for (final row in view.tasks.values) {
      if (filter == null || row.listId == list) {
        yield {'kind': 'task', 'row': row.toJson()};
      }
    }
  }

  // Reserve room for the cursor, call id and response envelope. Older or
  // locally authored rows can exceed a frame even when returned alone.
  static const _budget = WindowsNamedPipe.maxBytes - 512;

  Iterable<_Entry> _encode(Iterable<RpcValues> items) sync* {
    for (final item in items) {
      final bytes = utf8.encode(jsonEncode(item));
      if (bytes.length + 1 <= _budget) {
        yield (item: item, size: bytes.length + 1);
        continue;
      }
      final encoded = base64Encode(bytes);
      const span = 60 * 1024;
      for (var offset = 0; offset < encoded.length; offset += span) {
        final end = (offset + span).clamp(0, encoded.length);
        final part = <String, Object?>{
          'kind': 'chunk',
          'offset': offset,
          'data': encoded.substring(offset, end),
          'last': end == encoded.length,
        };
        // Only ASCII keys, digits and base64 characters occur in this frame.
        yield (item: part, size: jsonEncode(part).length + 1);
      }
    }
  }

  // A continuation retains one immutable read across short-lived connections.
  // Lists and groups share the same page budget as tasks. Only the original
  // window can advance a cursor. Retain at most four unfinished reads.
  Future<RpcValues> _read(LocalRpcIdentity caller, RpcValues params) async {
    final cursor = params['cursor'] ?? 0;
    final limit = params['limit'] ?? 100;
    final list = params['listId'];
    if (cursor is! int ||
        cursor < 0 ||
        limit is! int ||
        limit < 1 ||
        limit > 200 ||
        !const {'listId', 'cursor', 'limit'}.containsAll(params.keys)) {
      throw LocalRpcError.invalidParams;
    }
    late final Iterator<_Entry> rows;
    if (cursor == 0) {
      final view = await _db.transaction(_store.load);
      rows = _encode(_items(view, list)).iterator;
      if (!rows.moveNext()) return {'items': const []};
    } else {
      final page = _pages[cursor];
      if (page == null ||
          !identical(page.caller, caller) ||
          page.list != list) {
        throw LocalRpcError.conflict;
      }
      _pages.remove(cursor);
      rows = page.rows;
    }
    final items = <RpcValues>[];
    var remaining = _budget;
    while (items.length < limit) {
      final entry = rows.current;
      if (entry.size > remaining) break;
      remaining -= entry.size;
      items.add(entry.item);
      if (!rows.moveNext()) return {'items': items};
    }
    if (_pages.length >= 4) _pages.remove(_pages.keys.first);
    _pages[++_cursor] = (caller: caller, list: list, rows: rows);
    return {'items': items, 'cursor': _cursor};
  }

  static final _operation = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  Future<RpcValues> _change(RpcValues params) async {
    final op = params['operationId'];
    final expected = params['expectedVersion'];
    final action = params['action'];
    final list = taskListId(params['listId']);
    final text = params['text'];
    final fresh = action == 'create' || action == 'folder';
    final status = action == 'check' || action == 'uncheck';
    final fields = {
      'operationId',
      'expectedVersion',
      'action',
      'listId',
      if (!fresh) 'itemId',
      if (!status) 'text',
    };
    if (op is! String ||
        !_operation.hasMatch(op) ||
        expected is! int ||
        (fresh ? expected != 0 : expected <= 0) ||
        action is! String ||
        !const {
          'create',
          'update',
          'delete',
          'check',
          'uncheck',
          'folder',
          'move',
        }.contains(action) ||
        params.length != fields.length ||
        !fields.containsAll(params.keys) ||
        (!status && (text is! String || text.length > 32768))) {
      throw LocalRpcError.invalidParams;
    }
    final item = fresh ? null : taskListId(params['itemId']);
    if (!fresh && item == null) throw LocalRpcError.invalidParams;
    final digest = taskDigest([action, list, item, expected, text]);
    final key = 'desktop-task:$op';
    final entries = _db.idempotencyEntriesTask;
    final prior = await (_db.select(
      entries,
    )..where((r) => r.key.equals(key))).getSingleOrNull();
    RpcValues receipt(int id, int version) => {
      'operationId': op,
      'receiptId': op,
      'itemId': id.toString(),
      'version': version,
    };
    if (prior != null) {
      final parts = prior.resultId.split(':');
      if (parts.length != 3 || parts.first != digest) {
        throw LocalRpcError.conflict;
      }
      final id = int.tryParse(parts[1]);
      final version = int.tryParse(parts[2]);
      if (id == null ||
          id <= 0 ||
          version == null ||
          version <= 0 ||
          (item != null && id != item)) {
        throw LocalRpcError.failed;
      }
      return receipt(id, version);
    }

    final data = status ? const <String, Object?>{} : _decode(text as String);
    TaskRow? current;
    if (item != null) {
      current = await _store.repository.readTask(item);
      if (current == null ||
          current.deletedAt != null ||
          current.listId != list ||
          current.version != expected) {
        throw LocalRpcError.conflict;
      }
    }
    final id = await _apply(action, list, current, data);
    var version = 1;
    if (action != 'folder') {
      final saved = await _store.repository.readTask(id);
      if (saved == null ||
          saved.version <= 0 ||
          (saved.deletedAt != null) != (action == 'delete') ||
          (action == 'check' && saved.status != 'completed') ||
          (action == 'uncheck' && saved.status != 'pending')) {
        throw LocalRpcError.failed;
      }
      version = saved.version;
    }
    await _db
        .into(entries)
        .insert(
          IdempotencyEntriesTaskCompanion.insert(
            key: key,
            resultId: '$digest:$id:$version',
            at: DateTime.now().toUtc().toIso8601String(),
          ),
        );
    return receipt(id, version);
  }

  RpcValues _decode(String text) {
    try {
      final data = jsonDecode(text);
      if (data is RpcValues) return data;
    } on FormatException {
      throw LocalRpcError.invalidParams;
    }
    throw LocalRpcError.invalidParams;
  }

  Future<int> _apply(
    String action,
    int? list,
    TaskRow? current,
    RpcValues data,
  ) async {
    if (action == 'folder') {
      final name = data['name'];
      if (name is! String || name.trim().isEmpty || data.length != 1) {
        throw LocalRpcError.invalidParams;
      }
      return _store.createFolder(name, list: list);
    }
    if (action == 'create' || action == 'update') {
      return _store.save(decodeTaskDraft(data, list, current));
    }
    if (current == null) throw LocalRpcError.invalidParams;
    switch (action) {
      case 'check':
      case 'uncheck':
        await _store.complete(current, action == 'check');
      case 'move':
        if (data.length != 4 ||
            !const {
              'list',
              'group',
              'parent',
              'revision',
            }.containsAll(data.keys)) {
          throw LocalRpcError.invalidParams;
        }
        final target = (
          list: taskReference(data['list']),
          group: taskReference(data['group']),
          parent: taskReference(data['parent']),
        );
        if (target.group != null &&
            (target.list == null || target.parent != null)) {
          throw LocalRpcError.invalidParams;
        }
        final view = await _store.load();
        final revision = taskSelectionDigest(view, [
          current.id,
        ], destinationParent: target.parent);
        if (data['revision'] != revision) {
          throw LocalRpcError.conflict;
        }
        await _store.move(view, current, target);
      case 'delete':
        final selected = data['ids'];
        if (data.length != 2 ||
            selected is! List ||
            selected.isEmpty ||
            selected.first != current.id ||
            selected.any((id) => id is! int || id <= 0)) {
          throw LocalRpcError.invalidParams;
        }
        final ids = selected.cast<int>().toSet();
        if (ids.length != selected.length) throw LocalRpcError.invalidParams;
        final view = await _store.load();
        if (data['revision'] != taskSelectionDigest(view, ids)) {
          throw LocalRpcError.conflict;
        }
        await _store.remove(view, ids);
      default:
        throw LocalRpcError.invalidParams;
    }
    return current.id;
  }
}

/// Ordinary patches preserve null dates. Explicit calendar clears use the
/// repository's dedicated schedule operation in the same transaction.
final class _TaskStore extends DesktopTaskStore {
  _TaskStore(super.repository);

  @override
  Future<int> save(TaskRow task) => repository.database.transaction(() async {
    if (task.id == 0) {
      final list = task.listId;
      final group = task.listGroupId;
      final parent = task.parentTaskId;
      if (group != null && (list == null || parent != null)) {
        throw LocalRpcError.invalidParams;
      }
      if (list != null &&
          !(await repository.queryLists()).any((l) => l.id == list)) {
        throw LocalRpcError.conflict;
      }
      if (group != null &&
          !(await repository.queryGroups(list!)).any((g) => g.id == group)) {
        throw LocalRpcError.conflict;
      }
      if (parent != null) {
        final row = await repository.readTask(parent);
        if (row == null || row.deletedAt != null || row.listId != list) {
          throw LocalRpcError.conflict;
        }
      }
      return super.save(task);
    }
    final old = await repository.readTask(task.id);
    if (old == null || old.deletedAt != null || old.version != task.version) {
      throw LocalRpcError.conflict;
    }
    final clear =
        (old.plannedStart != null && task.plannedStart == null) ||
        (old.plannedEnd != null && task.plannedEnd == null);
    if (!clear) return super.save(task);
    final result = await repository.patchTaskSchedule((
      taskId: old.id,
      expectedVersion: old.version,
      plannedStart: task.plannedStart,
      plannedEnd: task.plannedEnd,
      canWrite: () => true,
    ));
    if (!result.ok) throw LocalRpcError.conflict;
    if (old.title == task.title &&
        old.content == task.content &&
        old.priority == task.priority &&
        old.recurrence == task.recurrence) {
      return old.id;
    }
    return super.save(task.copyWith(version: old.version + 1));
  });
}
