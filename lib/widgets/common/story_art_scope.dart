import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/partner/companion_profile.dart';
import '../../core/providers/repository_providers.dart';
import '../../data/db/databases.dart';
import 'story_art.dart';

/// 仅认本次显式写入的两条样例。真实用户数据、附件和文字都不参与选图。
/// 伙伴、数据层或样例版本变化后，旧编号不能重新取得插图。
final class StoryArtScope extends ChangeNotifier {
  StoryArtScope._();

  static final shared = StoryArtScope._();
  static const taskMotif = StoryMotif.riverBridge;

  Object? _request;
  String? _persona;
  TaskDatabase? _tasks;
  RecordsDatabase? _records;
  TaskRow? _task;
  RecordV2Row? _note;
  bool _enabled = false;
  StreamSubscription<BackupRestoredEvent>? _restoreWatch;
  StreamSubscription<TaskRow?>? _taskWatch;
  StreamSubscription<RecordV2Row?>? _noteWatch;

  Object beginSample() {
    clear();
    _persona = CompanionProfileStore.activePersonaKey;
    activeCompanionNotifier.addListener(_onPersona);
    final request = Object();
    _request = request;
    _restoreWatch = PartnerDomainEventBus.shared
        .on<BackupRestoredEvent>()
        .listen((_) {
          if (isCurrent(request)) clear();
        });
    return request;
  }

  void _onPersona() {
    if (_persona != CompanionProfileStore.activePersonaKey) clear();
  }

  bool isCurrent(Object request) => identical(request, _request);

  void clear() {
    if (_request == null) return;
    activeCompanionNotifier.removeListener(_onPersona);
    _request = null;
    _persona = null;
    _tasks = null;
    _records = null;
    _task = null;
    _note = null;
    unawaited(_restoreWatch?.cancel());
    _restoreWatch = null;
    _enabled = false;
    unawaited(_taskWatch?.cancel());
    unawaited(_noteWatch?.cancel());
    _taskWatch = null;
    _noteWatch = null;
    notifyListeners();
  }

  Future<bool> bindSample({
    required Object request,
    required TaskDatabase tasks,
    required RecordsDatabase records,
    required int taskId,
    required String noteId,
    required bool enabled,
  }) async {
    if (!isCurrent(request) || _tasks != null) return false;
    final taskQuery = tasks.select(tasks.tasks)
      ..where((t) => t.id.equals(taskId));
    final noteQuery = records.select(records.recordsV2)
      ..where((r) => r.id.equals(noteId));
    final task = await taskQuery.getSingleOrNull();
    final note = await noteQuery.getSingleOrNull();
    if (!isCurrent(request) ||
        _tasks != null ||
        task == null ||
        note == null ||
        task.source != 'seed' ||
        task.deletedAt != null ||
        task.plannedStart == null ||
        task.status != 'pending' ||
        note.source != 'seed' ||
        note.typeKey != 'note' ||
        note.deletedAt != null) {
      return false;
    }
    _tasks = tasks;
    _records = records;
    _task = task;
    _note = note;
    _enabled = enabled;
    void invalidateTask() {
      if (!isCurrent(request) || _task == null) return;
      _task = null;
      unawaited(_taskWatch?.cancel());
      _taskWatch = null;
      notifyListeners();
    }

    void invalidateNote() {
      if (!isCurrent(request) || _note == null) return;
      _note = null;
      unawaited(_noteWatch?.cancel());
      _noteWatch = null;
      notifyListeners();
    }

    _taskWatch = taskQuery.watchSingleOrNull().listen(
      (row) {
        if (row != task) invalidateTask();
      },
      onDone: invalidateTask,
      onError: (Object _) => invalidateTask(),
    );
    _noteWatch = noteQuery.watchSingleOrNull().listen(
      (row) {
        if (row != note) invalidateNote();
      },
      onDone: invalidateNote,
      onError: (Object _) => invalidateNote(),
    );
    notifyListeners();
    return true;
  }

  /// 修改或删除过样例后，切图也不能再次造数。
  bool hasSampleIn(TaskDatabase tasks, RecordsDatabase records) =>
      identical(_tasks, tasks) && identical(_records, records);

  bool setSampleArt(TaskDatabase tasks, RecordsDatabase records, bool enabled) {
    if (!hasSampleIn(tasks, records)) return false;
    final intact = _task != null && _note != null;
    _enabled = enabled && intact;
    notifyListeners();
    return intact;
  }

  StoryMotif? noteArt(RecordsDatabase db, RecordV2Row note) =>
      _enabled && identical(db, _records) && _note == note
      ? StoryMotif.ginkgo
      : null;

  /// 对话历史的编号可能来自另一个库；页面缺少当前库时沿用纯文字。
  TaskRow? taskFor(BuildContext context, String id) {
    final task = _task;
    if (task == null || task.id.toString() != id) return null;
    try {
      final db = ProviderScope.containerOf(context).read(taskDatabaseProvider);
      return identical(db, _tasks) ? task : null;
    } on Object {
      return null;
    }
  }

  StoryMotif? weekArt(BuildContext context, TaskRow task) =>
      _enabled && taskFor(context, task.id.toString()) == task
      ? taskMotif
      : null;

  static bool fits(
    BuildContext context,
    String title,
    TextStyle style,
    double width,
  ) {
    if (width <= 0 || title.trim().isEmpty || title.contains('\n')) {
      return false;
    }
    final painter = TextPainter(
      text: TextSpan(text: title, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout(maxWidth: width);
    final fits = !painter.didExceedMaxLines && painter.width <= width;
    painter.dispose();
    return fits;
  }
}
