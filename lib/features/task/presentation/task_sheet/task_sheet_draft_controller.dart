import 'dart:async';

import 'package:drift/drift.dart' as drift;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/logging/app_logger.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/db/databases.dart' show TaskReminderOverridesCompanion;
import '../../../../data/repositories/attachment_refs_repository.dart';
import '../../../../services/notification/reminder_scheduler.dart';
import '../../domain/task_time_compat.dart';
import '../../task_undo_provider.dart';
import './task_field_saver.dart';
import './task_sheet_actions.dart';

/// 全库活跃任务（父级选择器 / 祖先链判定 / 清单与分组候选）。
final activeTaskListProvider = StreamProvider.autoDispose<List<Task>>(
  (ref) => ref.watch(tasksRepositoryProvider).watchActiveTasks(),
);

/// 清单 id → 名字映射（清单选择器与展示名来源）。
final taskListNamesProvider = StreamProvider.autoDispose<Map<int, String>>((
  ref,
) {
  return ref
      .watch(taskListsRepositoryProvider)
      .watchLists()
      .map((lists) => {for (final l in lists) l.id: l.name});
});

/// 分组 id → 名字映射（根分组展示名来源）。
final taskGroupNamesProvider = StreamProvider.autoDispose<Map<int, String>>((
  ref,
) {
  return ref
      .watch(taskListsRepositoryProvider)
      .watchAllGroups()
      .map((groups) => {for (final g in groups) g.id: g.name});
});

/// 新建草稿落库结果：是否已插入以及未绑定成功的附件条数。
class DraftCreateOutcome {
  const DraftCreateOutcome({
    required this.created,
    this.failedAttachments = 0,
    this.followUpPending = false,
  });

  final bool created;
  final int failedAttachments;
  final bool followUpPending;
}

/// 任务表单草稿与字段读写控制器。
enum TaskTextSave { unchanged, saved, invalidTitle, conflict, unavailable }

class TaskSheetDraftController extends ChangeNotifier {
  TaskSheetDraftController({
    required this.isNew,
    Task? initialTask,
    DateTime? initialDate,
    String? initialTime,
    int? initialListId,
    int? initialGroupId,
  }) : titleController = TextEditingController(
         text: isNew ? '' : initialTask!.title,
       ),
       bodyController = TextEditingController(
         text: isNew ? '' : initialTask!.content,
       ),
       draftDate = isNew ? (initialDate ?? DateTime.now()) : null,
       draftTime = isNew ? initialTime : null,
       draftListId = isNew ? initialListId : null,
       draftListGroupId = isNew && initialListId != null
           ? initialGroupId
           : null,
       _savedTitle = isNew ? '' : initialTask!.title,
       _savedBody = isNew ? '' : initialTask!.content {
    titleController.addListener(markDirty);
    bodyController.addListener(markDirty);
  }

  final bool isNew;
  final TextEditingController titleController;
  final TextEditingController bodyController;
  final FocusNode titleFocus = FocusNode();
  final FocusNode bodyFocus = FocusNode();

  bool editingBody = false;

  DateTime? draftDate;
  String? draftTime;
  String? draftEndTime;
  String draftPriority = 'medium';
  String? draftRecurrence;

  String reminderMode = 'default';
  int? reminderLeadMinutes;
  String? reminderFixedTime;

  int? draftListId;
  int? draftListGroupId;
  int? draftParentTaskId;
  String? draftChecklist;

  final List<String> draftAttachmentFileIds = <String>[];

  String _savedTitle;
  String _savedBody;
  bool _changedNewOptions = false;
  bool _systemEdit = false;
  bool _disposed = false;
  bool _lastDirty = false;

  bool get titleChanged => titleController.text.trim() != _savedTitle.trim();
  bool get bodyChanged => bodyController.text != _savedBody;
  bool get dirty =>
      titleChanged || bodyChanged || (isNew && _changedNewOptions);

  void markDirty() {
    if (_disposed || _systemEdit) return;
    if (_lastDirty == dirty) return; // Selection/focus is not a write.
    _lastDirty = dirty;
    notifyListeners();
  }

  void _markNewOptions() {
    if (isNew) _changedNewOptions = true;
  }

  // Never replace a locally modified field when the live row streams back.
  // Only clean inputs track unrelated live changes.
  void synchronizeText(Task live) {
    final bool followTitle = !titleChanged;
    final bool followBody = !bodyChanged;
    _systemEdit = true;
    try {
      if (followTitle) {
        _savedTitle = live.title;
        if (titleController.text != live.title) {
          titleController.text = live.title;
        }
      }
      if (followBody) {
        _savedBody = live.content;
        if (bodyController.text != live.content) {
          bodyController.text = live.content;
        }
      }
      _lastDirty = dirty;
    } finally {
      _systemEdit = false;
    }
  }

  void discardText(Task live) {
    _systemEdit = true;
    try {
      _savedTitle = live.title;
      _savedBody = live.content;
      titleController.text = live.title;
      bodyController.text = live.content;
      _lastDirty = dirty;
      editingBody = false;
    } finally {
      _systemEdit = false;
    }
    notifyListeners();
  }

  void setEditingBody(bool editing) {
    if (editingBody == editing) return;
    editingBody = editing;
    notifyListeners();
  }

  void setDraftRecurrence(String? recurrence) {
    _markNewOptions();
    draftRecurrence = recurrence;
    notifyListeners();
  }

  void setDraftMoveTarget(int? listId, int? groupId) {
    _markNewOptions();
    draftListId = listId;
    draftListGroupId = groupId;
    notifyListeners();
  }

  void setDraftGroup(int? groupId) {
    _markNewOptions();
    draftListGroupId = groupId;
    notifyListeners();
  }

  void setDraftParent(int? parentId) {
    _markNewOptions();
    draftParentTaskId = parentId;
    notifyListeners();
  }

  void setDraftPriority(String priority) {
    _markNewOptions();
    draftPriority = priority;
    notifyListeners();
  }

  void setReminderOverrideState({
    required String mode,
    required int? leadMinutes,
    required String? fixedTime,
  }) {
    _markNewOptions();
    reminderMode = mode;
    reminderLeadMinutes = leadMinutes;
    reminderFixedTime = fixedTime;
    notifyListeners();
  }

  void addDraftAttachment(String fileId) {
    _markNewOptions();
    if (!draftAttachmentFileIds.contains(fileId)) {
      draftAttachmentFileIds.add(fileId);
      notifyListeners();
    }
  }

  void removeDraftAttachmentAt(int index) {
    _markNewOptions();
    draftAttachmentFileIds.removeAt(index);
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    titleController.dispose();
    bodyController.dispose();
    titleFocus.dispose();
    bodyFocus.dispose();
    super.dispose();
  }

  // ---------- 字段只读视图 ----------

  DateTime? dateOf(Task? task) => isNew ? draftDate : task!.plannedStart;
  String? timeOf(Task? task) => isNew ? draftTime : task!.startTime;
  DateTime? get _draftStart =>
      TaskSheetActions.combineDraft(draftDate, draftTime);

  DateTime? _endOf(Task? task) => isNew
      ? TaskSheetActions.editedEnd(
          _draftStart,
          TaskSheetActions.combineDraftEnd(draftDate, draftEndTime),
        )
      : task!.plannedEnd;

  String? endTimeOf(Task? task) {
    final end = _endOf(task)?.toLocal();
    return end == null ? null : TaskSheetActions.endClock(end);
  }

  String? get draftEndLabel => draftDate == null
      ? null
      : TaskSheetActions.endLabel(draftDate!, _endOf(null));

  String? repeatOf(Task? task) => isNew ? draftRecurrence : task!.recurrence;
  int? listIdOf(Task? task) => isNew ? draftListId : task!.listId;
  int? listGroupIdOf(Task? task) =>
      isNew ? draftListGroupId : task!.listGroupId;
  int? parentTaskIdOf(Task? task) =>
      isNew ? draftParentTaskId : task!.parentTaskId;
  String priorityOf(Task? task) => isNew ? draftPriority : task!.priority;
  int? parentTaskIdForChildren(Task? task) => isNew ? null : task!.id;

  /// 时间块正文：日期 + 可选起止时刻。跨日区间显示两个日期。
  String timeBlockText(Task? task) => TaskSheetActions.scheduleLabel(
    dateOf(task)?.toLocal(), timeOf(task), _endOf(task)?.toLocal(),
  );

  /// 时间块右端：持续时间（由计划开始→计划结束推导；无结束则留白）。
  String durationLabel(Task? task) {
    final start = isNew ? _draftStart : task!.plannedStart;
    final end = _endOf(task);
    if (start == null || end == null || !end.isAfter(start)) return '';
    final minutes = end.difference(start).inMinutes;
    if (minutes < 60) return '$minutes 分钟';
    final hours = minutes ~/ 60;
    final rest = minutes % 60;
    return rest == 0 ? '$hours 小时' : '$hours 小时 $rest 分';
  }

  String get reminderSummary {
    switch (reminderMode) {
      case 'off':
        return '不提醒';
      case 'lead':
        final int mins = reminderLeadMinutes ?? 0;
        if (mins == 0) return '准点提醒';
        if (mins == 60) return '提前 1 小时';
        return '提前 $mins 分钟';
      case 'fixed':
        return reminderFixedTime == null || reminderFixedTime!.isEmpty
            ? '指定时刻'
            : '每天 $reminderFixedTime';
      default:
        return '跟随默认';
    }
  }

  // ---------- 持久化与读写 ----------

  Future<bool> patch(
    WidgetRef ref,
    Task? task,
    TasksCompanion patch, {
    void Function()? onNotificationSyncFailed,
    String label = '修改',
  }) async {
    if (isNew) {
      _markNewOptions();
      if (patch.plannedStart.present) draftDate = patch.plannedStart.value;
      if (patch.priority.present) draftPriority = patch.priority.value;
      if (patch.listId.present) draftListId = patch.listId.value;
      if (patch.listGroupId.present) draftListGroupId = patch.listGroupId.value;
      if (patch.parentTaskId.present) {
        draftParentTaskId = patch.parentTaskId.value;
      }
      if (patch.checklist.present) draftChecklist = patch.checklist.value;
      if (patch.recurrence.present) draftRecurrence = patch.recurrence.value;
      notifyListeners();
      return true;
    }
    return _recordedWrite(ref, task, label, null, (task) {
      return saveTaskFields(
        ref,
        task,
        patch,
        onNotificationSyncFailed: onNotificationSyncFailed,
      );
    });
  }

  Future<bool> _recordedWrite(
    WidgetRef ref,
    Task? task,
    String label,
    bool Function()? canWrite,
    Future<bool> Function(Task) write, {
    VoidCallback? onPrepareFailed,
  }) async {
    final history = ref.read(taskUndoProvider.notifier);
    final TaskUndoSnapshot previous;
    try {
      previous = await history.prepare(label);
    } on Object catch (error) {
      if (canWrite == null) rethrow;
      AppLogger.instance.w(
        'task schedule snapshot unavailable: ${error.runtimeType}',
        tag: LogTag.ui,
      );
      if (canWrite()) onPrepareFailed?.call();
      return false;
    }
    if (_disposed || !ref.context.mounted || task == null) return false;
    // Snapshot preparation awaits SQLite; the original scope must still own it.
    if (canWrite?.call() == false) return false;
    final ok = await write(task);
    if (ok && !_disposed && ref.context.mounted) history.record(previous);
    if (!_disposed) notifyListeners();
    return ok;
  }

  Future<TaskTextSave> saveText(WidgetRef ref, int taskId) async {
    final String title = titleController.text.trim();
    final String body = bodyController.text;
    final bool writeTitle = titleChanged;
    final bool writeBody = bodyChanged;
    final String baseTitle = _savedTitle;
    final String baseBody = _savedBody;
    if (!writeTitle && !writeBody) return TaskTextSave.unchanged;
    if (title.isEmpty) return TaskTextSave.invalidTitle;
    final repository = ref.read(tasksRepositoryProvider);
    final owner = CompanionProfileStore.activePersonaKey;
    final latest = await repository.getById(taskId);
    if (_disposed ||
        !ref.context.mounted ||
        latest == null ||
        latest.deletedAt != null ||
        CompanionProfileStore.activePersonaKey != owner ||
        !identical(repository, ref.read(tasksRepositoryProvider))) {
      return TaskTextSave.unavailable;
    }
    if ((writeTitle && latest.title != baseTitle && latest.title != title) ||
        (writeBody && latest.content != baseBody && latest.content != body)) {
      return TaskTextSave.conflict;
    }
    final effectiveTitle = writeTitle && latest.title != title;
    final effectiveBody = writeBody && latest.content != body;
    if (effectiveTitle || effectiveBody) {
      final history = ref.read(taskUndoProvider.notifier);
      final ok = await saveTaskFields(
        ref,
        latest,
        TasksCompanion(
          title: effectiveTitle
              ? drift.Value(title)
              : const drift.Value.absent(),
          content: effectiveBody
              ? drift.Value(body)
              : const drift.Value.absent(),
        ),
      );
      if (!ok) return TaskTextSave.conflict;
      history.record(
        TaskTextUndo(
          taskId: taskId,
          repository: repository,
          owner: owner,
          title: effectiveTitle ? (before: latest.title, after: title) : null,
          content: effectiveBody ? (before: latest.content, after: body) : null,
        ),
      );
    }
    if (_disposed) return TaskTextSave.saved;
    if (writeTitle) _savedTitle = title;
    if (writeBody) _savedBody = body;
    _lastDirty = dirty;
    notifyListeners();
    return TaskTextSave.saved;
  }

  Future<DraftCreateOutcome> createDraft(
    WidgetRef ref, {
    bool Function()? canWrite,
  }) async {
    if (canWrite?.call() == false) {
      return const DraftCreateOutcome(created: false);
    }
    final title = titleController.text.trim();
    if (title.isEmpty) {
      titleFocus.requestFocus();
      return const DraftCreateOutcome(created: false);
    }
    final repo = ref.read(tasksRepositoryProvider);
    final id = await repo.insert(
      TasksCompanion.insert(
        title: title,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        content: drift.Value(bodyController.text.trim()),
        status: const drift.Value('pending'),
        priority: drift.Value(draftPriority),
        plannedStart: drift.Value(_draftStart),
        plannedEnd: drift.Value(_endOf(null)),
        recurrence: drift.Value(draftRecurrence),
        listId: drift.Value(draftListId),
        listGroupId: drift.Value(draftListGroupId),
        parentTaskId: drift.Value(draftParentTaskId),
        checklist: drift.Value(draftChecklist),
      ),
    );
    if (id <= 0) return const DraftCreateOutcome(created: false);
    var followUpPending = false;
    var failedAttachments = draftAttachmentFileIds.length;
    // Once the task exists, auxiliary I/O cannot put creation back into
    // "not saved" and invite inserting a second copy.
    try {
      if (draftParentTaskId != null) {
        await repo.setParentTask(id, draftParentTaskId);
      }
      if (canWrite?.call() == false) {
        return DraftCreateOutcome(
          created: true,
          failedAttachments: failedAttachments,
          followUpPending: true,
        );
      }
      failedAttachments = await _bindDraftAttachments(ref, id);
    } on Object catch (error) {
      followUpPending = true;
      AppLogger.instance.w(
        'task created; follow-up pending: ${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
    try {
      if (canWrite?.call() == false) {
        return DraftCreateOutcome(
          created: true,
          failedAttachments: failedAttachments,
          followUpPending: true,
        );
      }
      if (reminderMode != 'default') {
        await saveReminderOverride(
          ref,
          id,
          reminderMode,
          reminderLeadMinutes,
          reminderFixedTime,
        );
      }
      final task = await repo.getById(id);
      if (canWrite?.call() != false &&
          task != null &&
          task.status != 'completed' &&
          task.plannedStart != null) {
        await ref
            .read(reminderSchedulerProvider)
            .scheduleSingleTaskReminder(task);
      }
    } on Object catch (error) {
      followUpPending = true;
      AppLogger.instance.w(
        'task created; reminders pending: ${error.runtimeType}',
        tag: LogTag.ui,
      );
    }
    return DraftCreateOutcome(
      created: true,
      failedAttachments: failedAttachments,
      followUpPending: followUpPending,
    );
  }

  Future<int> _bindDraftAttachments(WidgetRef ref, int taskId) async {
    if (draftAttachmentFileIds.isEmpty) return 0;
    final List<String> fileIds = List<String>.of(draftAttachmentFileIds);
    draftAttachmentFileIds.clear();
    final AttachmentRefsRepository refs = AttachmentRefsRepository(
      ref.read(recordsDatabaseProvider),
    );
    final String recordId = 'task:$taskId';
    int linked = 0;
    for (final String fileId in fileIds) {
      try {
        final bool ok = await refs.attach(
          recordId: recordId,
          attachmentId: fileId,
        );
        if (ok) linked++;
      } on Object catch (error) {
        AppLogger.instance.w(
          'draft attachment not linked: ${error.runtimeType}',
          tag: LogTag.ui,
        );
      }
    }
    AppLogger.instance.i(
      '[TaskSheet] stage=bind_draft_attachments linked=$linked task=$taskId',
      tag: LogTag.ui,
    );
    return fileIds.length - linked;
  }

  Future<void> loadReminderOverride(WidgetRef ref, int taskId) async {
    try {
      final db = ref.read(taskDatabaseProvider);
      final row = await (db.select(
        db.taskReminderOverrides,
      )..where((tbl) => tbl.taskId.equals(taskId))).getSingleOrNull();
      if (row == null) return;
      reminderMode = row.mode;
      reminderLeadMinutes = row.leadMinutes;
      reminderFixedTime = row.fixedTime;
      notifyListeners();
    } catch (_) {
      // 未配置或测试桩不含覆盖表时保持跟随默认。
    }
  }

  Future<void> saveReminderOverride(
    WidgetRef ref,
    int taskId,
    String mode,
    int? leadMinutes,
    String? fixedTime,
  ) async {
    try {
      final db = ref.read(taskDatabaseProvider);
      if (mode == 'default') {
        await (db.delete(
          db.taskReminderOverrides,
        )..where((tbl) => tbl.taskId.equals(taskId))).go();
      } else {
        await db
            .into(db.taskReminderOverrides)
            .insertOnConflictUpdate(
              TaskReminderOverridesCompanion(
                taskId: drift.Value(taskId),
                mode: drift.Value(mode),
                leadMinutes: drift.Value(
                  mode == 'lead' ? (leadMinutes ?? 0) : null,
                ),
                fixedTime: drift.Value(mode == 'fixed' ? fixedTime : null),
                updatedAt: drift.Value(DateTime.now()),
              ),
            );
      }
      await ref.read(reminderSchedulerProvider).scheduleAllPendingReminders();
    } catch (e) {
      AppLogger.instance.w('保存任务提醒覆盖失败: $e', tag: LogTag.db);
    }
  }

  Future<bool> applyDate(
    WidgetRef ref,
    Task? task,
    DateTime? date,
    String? start,
    String? end, {
    required bool startEdited,
    required bool endEdited,
    required bool Function() canWrite,
    VoidCallback? onPrepareFailed,
    VoidCallback? onNotificationSyncFailed,
  }) async {
    if (!canWrite()) return false;
    if (isNew) {
      _markNewOptions();
      draftDate = date;
      draftTime = start;
      draftEndTime = end;
      notifyListeners();
      return true;
    }
    if (task == null) return false;
    final schedule = TaskSheetActions.manualSchedule(
      task, date, start, end, startEdited: startEdited, endEdited: endEdited,
    );
    if (schedule == null) return false;
    if (schedule.start == task.plannedStart && schedule.end == task.plannedEnd) {
      return true;
    }
    return _recordedWrite(
      ref, task, '修改', canWrite,
      (task) => saveTaskSchedule(
        ref, task, schedule.start, schedule.end, canWrite,
        onNotificationSyncFailed: onNotificationSyncFailed,
      ),
      onPrepareFailed: onPrepareFailed,
    );
  }

  Future<bool> togglePriority(WidgetRef ref, Task? task) async {
    final next = priorityOf(task) == 'high' ? 'medium' : 'high';
    if (isNew) {
      _markNewOptions();
      draftPriority = next;
      notifyListeners();
      return true;
    }
    return patch(
      ref,
      task,
      TasksCompanion(priority: drift.Value(next)),
      label: '改优先级',
    );
  }

  Future<bool> toToday(WidgetRef ref, Task task) {
    final now = DateTime.now();
    final current = task.plannedStart;
    return patch(
      ref,
      task,
      TasksCompanion(
        plannedStart: drift.Value(
          current == null
              ? DateTime(now.year, now.month, now.day)
              : DateTime(
                  now.year,
                  now.month,
                  now.day,
                  current.hour,
                  current.minute,
                ),
        ),
      ),
    );
  }
}
