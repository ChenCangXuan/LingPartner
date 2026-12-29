import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../data/db/databases.dart' show TaskRow;
import '../local_rpc_types.dart';
import 'personal_store.dart';
import 'task_rpc_codec.dart';

/// Window-side adapter. A failed read never becomes an empty or temporary list.
final class RemotePersonalStore implements DesktopPersonalStore {
  const RemotePersonalStore.byRequest(this._request);
  final Future<RpcValues> Function(String, RpcValues) _request;

  @override
  bool get temporary => false;

  @override
  Future<PersonalSnapshot> load() async {
    final lists = <int, String>{};
    final groups = <int, ({int list, String name})>{};
    final tasks = <int, TaskRow>{};
    final chunks = StringBuffer();
    const limit = 100;
    var cursor = 0;
    while (true) {
      final page = await _request('checklist.read', {
        'limit': limit,
        if (cursor != 0) 'cursor': cursor,
      });
      final items = page['items'];
      if (items is! List ||
          items.length > limit ||
          page.keys.any((k) => k != 'items' && k != 'cursor')) {
        throw LocalRpcError.invalidResult;
      }
      for (final Object? wire in items) {
        if (wire is! RpcValues) throw LocalRpcError.invalidResult;
        final item = _assemble(wire, chunks);
        if (item == null) continue;
        switch (item) {
          case {'kind': 'list', 'id': int id, 'name': String name}
              when id > 0 && !lists.containsKey(id):
            lists[id] = name;
          case {
                'kind': 'group',
                'id': int id,
                'list': int list,
                'name': String name,
              }
              when id > 0 && lists.containsKey(list) && !groups.containsKey(id):
            groups[id] = (list: list, name: name);
          case {'kind': 'task', 'row': RpcValues data}:
            final row = _task(data);
            if (tasks.containsKey(row.id)) throw LocalRpcError.invalidResult;
            tasks[row.id] = row;
          default:
            throw LocalRpcError.invalidResult;
        }
      }
      if (!page.containsKey('cursor')) break;
      final next = page['cursor'];
      if (items.isEmpty || next is! int || next <= cursor) {
        throw LocalRpcError.invalidResult;
      }
      cursor = next;
    }
    if (chunks.isNotEmpty) throw LocalRpcError.invalidResult;
    return PersonalSnapshot(tasks: tasks.values, lists: lists, groups: groups);
  }

  RpcValues? _assemble(RpcValues wire, StringBuffer chunks) {
    if (wire['kind'] != 'chunk') {
      if (chunks.isNotEmpty) throw LocalRpcError.invalidResult;
      return wire;
    }
    final data = wire['data'];
    final last = wire['last'];
    if (wire['offset'] != chunks.length ||
        data is! String ||
        data.isEmpty ||
        last is! bool) {
      throw LocalRpcError.invalidResult;
    }
    chunks.write(data);
    if (!last) return null;
    try {
      final item = jsonDecode(utf8.decode(base64Decode(chunks.toString())));
      chunks.clear();
      if (item is RpcValues) return item;
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
    throw LocalRpcError.invalidResult;
  }

  TaskRow _task(RpcValues data) {
    try {
      final row = TaskRow.fromJson(data);
      if (row.id > 0 &&
          row.version > 0 &&
          row.deletedAt == null &&
          row.siblingOrder.isFinite &&
          (row.status == 'pending' || row.status == 'completed')) {
        return row;
      }
    } on Object {
      throw LocalRpcError.invalidResult;
    }
    throw LocalRpcError.invalidResult;
  }

  Future<int> _change(
    String action, {
    required int? list,
    TaskRow? current,
    RpcValues? body,
  }) async {
    final text = body == null ? null : jsonEncode(body);
    if (text != null && text.length > 32768) throw LocalRpcError.tooLarge;
    final op = const Uuid().v4();
    final result = await _request('checklist.change', {
      'operationId': op,
      'expectedVersion': current?.version ?? 0,
      'action': action,
      'listId': taskListKey(list),
      if (current != null) 'itemId': current.id.toString(),
      'text': ?text,
    });
    final version = result['version'];
    final item = result['itemId'];
    final id = item is String ? int.tryParse(item) : null;
    if (result['operationId'] != op ||
        result['receiptId'] != op ||
        version is! int ||
        version <= 0 ||
        id == null ||
        id <= 0 ||
        item != id.toString() ||
        (current != null && (id != current.id || version < current.version))) {
      throw LocalRpcError.invalidResult;
    }
    return id;
  }

  @override
  Future<int> save(TaskRow task) => _change(
    task.id == 0 ? 'create' : 'update',
    list: task.listId,
    current: task.id == 0 ? null : task,
    body: taskDraft(task),
  );

  @override
  Future<int> createFolder(String name, {int? list}) =>
      _change('folder', list: list, body: {'name': name});

  @override
  Future<void> complete(TaskRow task, bool done) async {
    await _change(done ? 'check' : 'uncheck', list: task.listId, current: task);
  }

  @override
  Future<void> move(
    PersonalSnapshot snapshot,
    TaskRow task,
    PersonalLocation target,
  ) async {
    await _change(
      'move',
      list: task.listId,
      current: task,
      body: {
        'list': target.list,
        'group': target.group,
        'parent': target.parent,
        'revision': taskSelectionDigest(snapshot, [
          task.id,
        ], destinationParent: target.parent),
      },
    );
  }

  @override
  Future<void> remove(PersonalSnapshot snapshot, Set<int> ids) async {
    if (ids.isEmpty) throw LocalRpcError.invalidParams;
    final selected = ids.toList()..sort();
    final first =
        snapshot.tasks[selected.first] ?? (throw LocalRpcError.conflict);
    await _change(
      'delete',
      list: first.listId,
      current: first,
      body: {
        'ids': selected,
        'revision': taskSelectionDigest(snapshot, selected),
      },
    );
  }
}
