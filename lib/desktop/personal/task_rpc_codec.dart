import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../core/domain/task/recurrence.dart';
import '../../data/db/databases.dart' show TaskRow;
import '../local_rpc_types.dart';
import 'personal_store.dart';

String taskListKey(int? list) => list?.toString() ?? 'inbox';

int? taskListId(Object? key) {
  if (key == 'inbox') return null;
  final id = key is String ? int.tryParse(key) : null;
  if (id == null || id <= 0 || key != id.toString()) {
    throw LocalRpcError.invalidParams;
  }
  return id;
}

int? taskReference(Object? value) => switch (value) {
  null => null,
  int id when id > 0 => id,
  _ => throw LocalRpcError.invalidParams,
};

String taskDigest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// Bind only the affected subtrees and parent paths. Unrelated edits (including
/// the previous move in a multi-selection) must not invalidate this command.
String taskSelectionDigest(
  PersonalSnapshot snapshot,
  Iterable<int> roots, {
  int? destinationParent,
}) {
  final branch = snapshot.branch(roots);
  final all = <int>{};
  for (final id in [...branch, ?destinationParent]) {
    int? cursor = id;
    while (cursor != null && all.add(cursor)) {
      final row = snapshot.tasks[cursor] ?? (throw LocalRpcError.conflict);
      cursor = row.parentTaskId;
    }
  }
  final ids = all.toList()..sort();
  return taskDigest([
    for (final id in ids)
      [
        id,
        branch.contains(id),
        snapshot.tasks[id]!.version,
        snapshot.tasks[id]!.listId,
        snapshot.tasks[id]!.listGroupId,
        snapshot.tasks[id]!.parentTaskId,
        snapshot.tasks[id]!.siblingOrder,
      ],
  ]);
}

/// Only user-editable fields cross back on save. Status, timestamps, focus
/// history and ordering belong to their respective repository operations.
RpcValues taskDraft(TaskRow row) => {
  'title': row.title,
  'content': row.content,
  'priority': row.priority,
  'start': row.plannedStart?.millisecondsSinceEpoch,
  'end': row.plannedEnd?.millisecondsSinceEpoch,
  'recurrence': row.recurrence,
  if (row.id == 0) ...{'group': row.listGroupId, 'parent': row.parentTaskId},
};

DateTime? _time(Object? value) => switch (value) {
  null => null,
  int ms when ms >= -8640000000000000 && ms <= 8640000000000000 =>
    DateTime.fromMillisecondsSinceEpoch(ms),
  _ => throw LocalRpcError.invalidParams,
};

TaskRow decodeTaskDraft(RpcValues data, int? list, TaskRow? old) {
  const fields = {'title', 'content', 'priority', 'start', 'end', 'recurrence'};
  final keys = old == null ? {...fields, 'group', 'parent'} : fields;
  if (data.length != keys.length || !keys.containsAll(data.keys)) {
    throw LocalRpcError.invalidParams;
  }
  final title = data['title'];
  final content = data['content'];
  final priority = data['priority'];
  final repeat = data['recurrence'];
  final start = _time(data['start']);
  final end = _time(data['end']);
  if (title is! String ||
      title.trim().isEmpty ||
      content is! String ||
      priority is! String ||
      !const {'high', 'medium', 'low'}.contains(priority) ||
      (end != null && (start == null || end.isBefore(start))) ||
      repeat is! String? ||
      (start == null && !Recurrence.isNone(repeat))) {
    throw LocalRpcError.invalidParams;
  }
  final now = DateTime.now();
  return TaskRow(
    id: old?.id ?? 0,
    title: title,
    content: content,
    priority: priority,
    plannedStart: start,
    plannedEnd: end,
    recurrence: repeat,
    listId: list,
    listGroupId: old?.listGroupId ?? taskReference(data['group']),
    parentTaskId: old?.parentTaskId ?? taskReference(data['parent']),
    version: old?.version ?? 0,
    createdAt: old?.createdAt ?? now,
    updatedAt: now,
    source: 'user',
    status: 'pending',
    sortOrder: 0,
    siblingOrder: 0,
    focusSeconds: 0,
    focusSessions: 0,
  );
}
