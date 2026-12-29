import 'package:drift/drift.dart' show Value;

import '../../business/recurrence_succession.dart';
import '../../business/task_repository.dart';
import '../../data/db/databases.dart';

typedef PersonalLocation = ({int? list, int? group, int? parent});

/// The window never discovers a path or opens a database. An authenticated
/// host may implement this interface over its own transport.
abstract interface class DesktopPersonalStore {
  bool get temporary;
  Future<PersonalSnapshot> load();
  Future<int> save(TaskRow task);
  Future<void> complete(TaskRow task, bool done);
  Future<int> createFolder(String name, {int? list});
  Future<void> remove(PersonalSnapshot snapshot, Set<int> ids);
  Future<void> move(
    PersonalSnapshot snapshot,
    TaskRow task,
    PersonalLocation target,
  );
}

class PersonalSnapshot {
  PersonalSnapshot({
    Iterable<TaskRow> tasks = const [],
    Map<int, String> lists = const {},
    Map<int, ({int list, String name})> groups = const {},
  }) : tasks = {
         for (final t in tasks)
           if (t.deletedAt == null) t.id: t,
       },
       lists = Map.unmodifiable(lists),
       groups = Map.unmodifiable(groups) {
    for (final t in this.tasks.values) {
      (children[t.parentTaskId] ??= []).add(t);
    }
    for (final branch in children.values) {
      branch.sort((a, b) {
        final c = a.siblingOrder.compareTo(b.siblingOrder);
        return c == 0 ? a.id.compareTo(b.id) : c;
      });
    }
  }
  final Map<int, TaskRow> tasks;
  final Map<int, String> lists;
  final Map<int, ({int list, String name})> groups;
  final children = <int?, List<TaskRow>>{};

  Set<int> branch(Iterable<int> roots) {
    final pending = roots.toList();
    final found = <int>{};
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (found.add(id)) {
        pending.addAll((children[id] ?? const <TaskRow>[]).map((t) => t.id));
      }
    }
    return found;
  }

  TaskRow rootOf(TaskRow t) {
    final seen = <int>{};
    while (t.parentTaskId != null && seen.add(t.id)) {
      final parent = tasks[t.parentTaskId];
      if (parent == null) break;
      t = parent;
    }
    return t;
  }

  String path(TaskRow t) {
    final group = groups[rootOf(t).listGroupId];
    return [
      lists[t.listId] ?? '收集箱',
      if (group != null) group.name,
    ].join(' / ');
  }
}

/// Persistent adapter for the host's already scoped task repository.
class DesktopTaskStore implements DesktopPersonalStore {
  DesktopTaskStore(this.repository);
  final TaskRepository repository;
  @override
  bool get temporary => false;

  @override
  Future<PersonalSnapshot> load() async {
    final view = await repository.loadView();
    final groups = <int, ({int list, String name})>{};
    for (final list in view.lists) {
      for (final g in await repository.queryGroups(list.id)) {
        groups[g.id] = (list: list.id, name: g.name);
      }
    }
    return PersonalSnapshot(
      tasks: view.tasks,
      lists: {for (final l in view.lists) l.id: l.name},
      groups: groups,
    );
  }

  void _check(bool ok) {
    if (!ok) throw StateError('task-change-rejected');
  }

  Future<void> _read(TaskRow t) async {
    final row = await repository.readTask(t.id);
    _check(row != null && row.deletedAt == null && row.version == t.version);
  }

  @override
  Future<int> save(TaskRow task) async {
    final fresh = task.id == 0;
    if (!fresh) await _read(task);
    final patch = TasksCompanion(
      title: Value(task.title),
      content: Value(task.content),
      priority: Value(task.priority),
      plannedStart: Value(task.plannedStart),
      plannedEnd: Value(task.plannedEnd),
      recurrence: Value(task.recurrence),
      parentTaskId: fresh ? Value(task.parentTaskId) : const Value.absent(),
      listId: fresh ? Value(task.listId) : const Value.absent(),
      listGroupId: fresh ? Value(task.listGroupId) : const Value.absent(),
    );
    final result = fresh
        ? await repository.createTask(patch)
        : await repository.patchTask(
            task.id,
            patch,
            expectedVersion: task.version,
          );
    _check(result.ok);
    return fresh ? result.taskId! : task.id;
  }

  @override
  Future<void> complete(TaskRow task, bool done) async {
    await _read(task);
    if (done) {
      _check(
        (await repository.completeTaskWithSuccession(
          task.id,
          expectedVersion: task.version,
        )).ok,
      );
    } else {
      _check(
        (await repository.patchTask(
          task.id,
          const TasksCompanion(
            status: Value('pending'),
            completedAt: Value(null),
          ),
          expectedVersion: task.version,
        )).ok,
      );
    }
  }

  @override
  Future<int> createFolder(String name, {int? list}) async {
    final id = list == null
        ? (await repository.createList(name))?.id
        : (await repository.createGroup(listId: list, name: name))?.id;
    _check(id != null);
    return id!;
  }

  @override
  Future<void> remove(PersonalSnapshot snapshot, Set<int> ids) async {
    _check(
      await repository.removeChecklistTasks(
            confirmed: snapshot.tasks,
            ids: ids,
            promote: false,
            active: () => true,
          ) !=
          null,
    );
  }

  @override
  Future<void> move(
    PersonalSnapshot snapshot,
    TaskRow task,
    PersonalLocation target,
  ) async {
    final preview = await repository.previewChecklistTransfer(
      taskId: task.id,
      version: task.version,
      list: target.list,
      group: target.group,
      parent: target.parent,
    );
    _check(
      preview != null &&
          preview.descendantCount == snapshot.branch([task.id]).length - 1,
    );
    final result = await repository.confirmChecklistTransfer(preview!);
    _check(result.moved > 0 || result.code == 'unchanged');
  }
}

/// Session-only drafts. Never acts as a fallback after a host read failure.
class PersonalSessionStore implements DesktopPersonalStore {
  final _tasks = <int, TaskRow>{};
  bool get hasChanges =>
      _tasks.isNotEmpty || _lists.isNotEmpty || _groups.isNotEmpty;
  final _lists = <int, String>{};
  final _groups = <int, ({int list, String name})>{};
  int _next = 1;
  @override
  bool get temporary => true;
  @override
  Future<PersonalSnapshot> load() async =>
      PersonalSnapshot(tasks: _tasks.values, lists: _lists, groups: _groups);

  @override
  Future<int> createFolder(String name, {int? list}) async {
    final id = _next++;
    if (list == null) {
      _lists[id] = name;
    } else {
      _groups[id] = (list: list, name: name);
    }
    return id;
  }

  @override
  Future<int> save(TaskRow task) async {
    final id = task.id == 0 ? _next++ : task.id;
    if (task.id != 0 && _tasks[id]?.version != task.version) {
      throw StateError('changed');
    }
    _tasks[id] = task.copyWith(
      id: id,
      version: task.version + 1,
      updatedAt: DateTime.now(),
    );
    return id;
  }

  @override
  Future<void> complete(TaskRow task, bool done) async {
    final now = DateTime.now();
    await save(
      task.copyWith(
        status: done ? 'completed' : 'pending',
        completedAt: Value(done ? now : null),
      ),
    );
    if (!done) return;
    final next = RecurrenceSuccessionPlanner.plan(
      recurrenceRaw: task.recurrence,
      completedPlannedStart: task.plannedStart,
      completedPlannedEnd: task.plannedEnd,
      completedAt: now,
    );
    if (next.shouldCreate &&
        !_tasks.values.any(
          (t) =>
              t.title == task.title &&
              t.plannedStart == next.anchor &&
              t.parentTaskId == task.parentTaskId &&
              t.listId == task.listId &&
              t.recurrence == task.recurrence,
        )) {
      await save(
        task.copyWith(
          id: 0,
          version: 0,
          createdAt: now,
          plannedStart: Value(next.anchor),
          plannedEnd: Value(next.plannedEnd),
        ),
      );
    }
  }

  @override
  Future<void> remove(PersonalSnapshot snapshot, Set<int> ids) async {
    _tasks.removeWhere((id, t) => ids.contains(id));
  }

  @override
  Future<void> move(
    PersonalSnapshot snapshot,
    TaskRow task,
    PersonalLocation target,
  ) async {
    final ids = snapshot.branch([task.id]);
    if (ids.contains(target.parent)) throw StateError('cycle');
    for (final id in ids) {
      final row = snapshot.tasks[id]!;
      await save(
        row.copyWith(
          listId: Value(target.list),
          parentTaskId: Value(id == task.id ? target.parent : row.parentTaskId),
          listGroupId: Value(
            id == task.id && target.parent == null ? target.group : null,
          ),
        ),
      );
    }
  }
}
