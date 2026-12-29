part of 'desktop_plans.dart';

extension _PlanDetails on DesktopPlans {
  /// Resolve only a committed plan of this persona and conversation. No ID,
  /// cover, path, credential, or file capability crosses into the detail.
  Future<RpcValues> _readResult(String id, int? itemIndex) async {
    final view = await _view(id);
    Object? record = view['recordId'];
    if (itemIndex != null) {
      final ids = view['recordIds'];
      if (view['kind'] != 'task' ||
          ids is! List ||
          itemIndex < 0 ||
          itemIndex >= ids.length) {
        throw LocalRpcError.denied;
      }
      record = ids[itemIndex];
    }
    final removed = view['removedIds'];
    final kept =
        itemIndex != null &&
        view['status'] == 'undone' &&
        removed is List &&
        !removed.contains(record);
    if ((view['status'] != 'committed' && !kept) || record is! String) {
      throw LocalRpcError.denied;
    }
    final link = {
      'planId': id,
      'kind': view['kind'],
      'recordId': record,
      'itemIndex': ?itemIndex,
    };
    switch (view['kind']) {
      case 'note':
        final notes = RecordRepository(database: _notes.database);
        final note = await notes.readRecord(record);
        if (note == null || note.typeKey != 'note' || note.source == 'seed') {
          return {...link, 'found': false};
        }
        return {
          ...link,
          'found': true,
          'title': note.title,
          'body': note.content,
          'version': note.version,
        };
      case 'task':
        final store = _tasks.personal;
        final key = int.tryParse(record);
        if (store is! DesktopTaskStore ||
            key == null ||
            key <= 0 ||
            key.toString() != record) {
          throw LocalRpcError.denied;
        }
        final task = await store.repository.readTask(key);
        if (task == null || task.deletedAt != null) {
          return {...link, 'found': false};
        }
        final parentId = task.parentTaskId;
        final parent = parentId == null
            ? null
            : await store.repository.readTask(parentId);
        return {
          ...link,
          'found': true,
          'title': task.title,
          'body': task.content,
          'done': task.status == 'completed',
          'start': ?task.plannedStart?.toUtc().toIso8601String(),
          if (parent != null && parent.deletedAt == null)
            'parent': parent.title,
        };
      default:
        throw LocalRpcError.denied;
    }
  }
}
