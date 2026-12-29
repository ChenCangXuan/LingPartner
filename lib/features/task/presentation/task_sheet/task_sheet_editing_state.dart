part of 'task_sheet.dart';

abstract class _TaskSheetEditingState extends ConsumerState<_TaskSheet> {
  late final TaskSheetDraftController _draft;
  late final TaskSheetExpandController _expand;
  bool _saving = false;
  bool _askingAboutDraft = false;
  bool _leaving = false;

  Task? _confirmedTextWrite;
  bool get _live =>
      widget.unavailable == null &&
      CompanionProfileStore.activePersonaKey == widget.scope.owner &&
      identical(ref.read(tasksRepositoryProvider), widget.scope.repo);
  Task get t {
    final visible = widget.task!;
    final confirmed = _confirmedTextWrite;
    return confirmed != null && confirmed.version > visible.version
        ? confirmed
        : visible;
  }

  Task? get _currentTask => isNew ? null : t;
  bool get isNew => widget.newMode;

  @override
  void initState() {
    super.initState();
    _expand = TaskSheetExpandController(initialFull: widget.newMode);
    _draft = TaskSheetDraftController(
      isNew: widget.newMode,
      initialTask: widget.task,
      initialDate: widget.initialDate,
      initialTime: widget.initialTime,
      initialListId: widget.initialListId,
      initialGroupId: widget.initialGroupId,
    );
    _expand.addListener(_onControllerChanged);
    _draft.addListener(_onControllerChanged);
    if (!isNew) {
      unawaited(_draft.loadReminderOverride(ref, t.id));
    }
    if (!isNew && widget.focusPanel == 'schedule') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openDate();
      });
    }
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _TaskSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!isNew && _live && !identical(oldWidget.task, widget.task)) {
      _draft.synchronizeText(t);
    }
  }

  @override
  void dispose() {
    _expand.removeListener(_onControllerChanged);
    _draft.removeListener(_onControllerChanged);
    _expand.dispose();
    _draft.dispose();
    super.dispose();
  }

  List<Task> _activeTasks() =>
      ref.watch(activeTaskListProvider).value ?? const <Task>[];

  String? _endDayLabel(Task? task) {
    final start = task?.plannedStart;
    final end = task?.plannedEnd;
    if (start == null || end == null) return null;
    final from = DateTime.utc(start.year, start.month, start.day);
    final to = DateTime.utc(end.year, end.month, end.day);
    final days = to.difference(from).inDays;
    if (days == 1) return '次日 ';
    if (days > 1) return '${end.month}/${end.day} ';
    return null;
  }

  bool get _isOverdue {
    if (isNew) return false;
    final d = _draft.dateOf(_currentTask);
    final logical = (d != null && t.effectiveTimeMode == 'allday')
        ? ref.watch(logicalTodayProvider)
        : null;
    return isTaskDateOverdue(t, now: logical);
  }

  Future<void> _patch(TasksCompanion patch, {String label = '修改'}) async {
    if (!_live) {
      _toast('任务不可写', type: ToastType.warning);
      return;
    }
    final ok = await _draft.patch(
      ref,
      _currentTask,
      patch,
      label: label,
      onNotificationSyncFailed: () {
        if (mounted) _toast('任务已保存，提醒暂未更新', type: ToastType.warning);
      },
    );
    if (mounted && !ok) _toast('保存冲突，请重试', type: ToastType.warning);
  }

  Future<bool> _saveText() async {
    if (isNew || !_live || _saving) return false;
    if (!_draft.dirty) return true;
    setState(() => _saving = true);
    try {
      final id = t.id;
      final repository = ref.read(tasksRepositoryProvider);
      final result = await _draft.saveText(ref, id);
      if (!mounted) return false;
      if (result == TaskTextSave.saved) {
        // The watch stream can publish a frame after the save Future. Give a
        // pending date/priority action a new committed version immediately.
        final confirmed = await repository.getById(id);
        if (!mounted) return false;
        if (_live && confirmed != null && confirmed.deletedAt == null) {
          _confirmedTextWrite = confirmed;
        }
      }
      switch (result) {
        case TaskTextSave.unchanged:
        case TaskTextSave.saved:
          if (!_draft.dirty) _draft.setEditingBody(false);
          return true;
        case TaskTextSave.invalidTitle:
          _toast('标题不能为空，修改还在', type: ToastType.warning);
          _draft.titleFocus.requestFocus();
          return false;
        case TaskTextSave.unavailable:
          _toast('任务不可写，草稿还在', type: ToastType.warning);
          return false;
        case TaskTextSave.conflict:
          _toast('任务已变更，草稿还在。请确认后再保存', type: ToastType.warning);
          return false;
      }
    } on Object catch (error) {
      if (mounted) _toast('没能保存，草稿还在', type: ToastType.warning);
      AppLogger.instance.w(
        'task text save failed: ${error.runtimeType}',
        tag: LogTag.ui,
      );
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveTitle() async {
    if (!isNew) await _saveText();
  }

  void _finishBodyEdit() {
    // Blur without moving other actions out from under the pointer.
    if (_draft.editingBody) _draft.bodyFocus.unfocus();
  }

  Future<_DraftDecision?> _draftDecision({required bool leaving}) async {
    if (_askingAboutDraft || _saving) return null;
    setState(() => _askingAboutDraft = true);
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      return await AppCenterDialog.showWithTitle<_DraftDecision>(
        context,
        title: '草稿还没有保存',
        subtitle: !_live ? '任务不可写。可以复制草稿，原任务不会被重新创建。' : null,
        maxHeightFraction: AppCenterDialog.heightTall,
        child: Builder(
          builder: (dialog) {
            void choose(_DraftDecision decision) =>
                Navigator.pop(dialog, decision);
            const keep = ValueKey('task_sheet_draft_keep');
            const discard = ValueKey('task_sheet_draft_discard');
            if (_live && isNew) {
              return AppDialogActions(
                cancelKey: keep,
                cancelLabel: '继续编辑',
                onCancel: () => choose(_DraftDecision.keep),
                confirmKey: discard,
                confirmLabel: '放弃修改',
                destructive: true,
                onConfirm: () => choose(_DraftDecision.discard),
              );
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppButton(
                  key: discard,
                  label: '放弃修改',
                  variant: AppButtonVariant.neutralText,
                  width: AppButtonWidth.fill,
                  corner: AppButtonCorner.dialog,
                  onPressed: () => choose(_DraftDecision.discard),
                ),
                const SizedBox(height: AppSpacing.sm),
                AppDialogActions(
                  cancelKey: keep,
                  cancelLabel: _live ? '继续编辑' : '继续查看草稿',
                  onCancel: () => choose(_DraftDecision.keep),
                  confirmKey: _live
                      ? const ValueKey('task_sheet_draft_save')
                      : null,
                  confirmLabel: !_live
                      ? '复制草稿并关闭'
                      : leaving
                      ? '保存并关闭'
                      : '保存修改',
                  onConfirm: () =>
                      choose(_live ? _DraftDecision.save : _DraftDecision.copy),
                ),
              ],
            );
          },
        ),
      );
    } finally {
      if (mounted) setState(() => _askingAboutDraft = false);
    }
  }

  Future<void> _copyDraft() => Clipboard.setData(
    ClipboardData(
      text: [
        _draft.titleController.text,
        _draft.bodyController.text,
      ].where((part) => part.isNotEmpty).join('\n\n'),
    ),
  );

  Future<bool> _readyForAction() async {
    if (_saving || _askingAboutDraft || _leaving) return false;
    if (!_live) {
      _toast('这项任务不可写，草稿没有丢失', type: ToastType.warning);
      return false;
    }
    if (isNew || !_draft.dirty) return true;
    final choice = await _draftDecision(leaving: false);
    if (!mounted || !_live) return false;
    switch (choice) {
      case _DraftDecision.save:
        return await _saveText() && mounted && _live && !_draft.dirty;
      case _DraftDecision.discard:
        _draft.discardText(t);
        return true;
      default:
        return false;
    }
  }

  Future<void> _historyAction({required bool reverse}) async {
    if (!await _readyForAction() || !mounted || !_live) return;
    final history = ref.read(taskUndoProvider.notifier);
    final ok = await (reverse ? history.undo() : history.redo());
    if (!ok && mounted) _toast('该项记录已变化，没有覆盖现有任务', type: ToastType.warning);
  }

  Future<void> _requestClose() async {
    if (_leaving || _saving || _askingAboutDraft) return;
    if (_draft.dirty) {
      final choice = await _draftDecision(leaving: true);
      if (!mounted) return;
      switch (choice) {
        case _DraftDecision.save:
          if (!await _saveText() || !mounted || _draft.dirty) return;
        case _DraftDecision.copy:
          try {
            await _copyDraft();
          } on Object {
            if (mounted) _toast('没能复制，草稿还在', type: ToastType.warning);
            return;
          }
          if (!mounted) return;
        case _DraftDecision.discard:
          break;
        default:
          return;
      }
    }
    _popSheet();
  }

  void _popSheet() {
    if (!mounted || _leaving) return;
    _leaving = true;
    Navigator.of(context).pop();
  }

  Future<void> _openDate();
  void _toast(String msg, {ToastType type = ToastType.success});
}
