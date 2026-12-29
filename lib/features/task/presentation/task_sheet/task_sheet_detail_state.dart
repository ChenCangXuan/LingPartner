part of 'task_sheet.dart';

class _TaskSheetState extends _TaskSheetEditingState {
  bool _datePanelOpen = false;
  Future<void> _createDraft() async {
    if (!_live || _saving || _askingAboutDraft || _leaving) return;
    setState(() => _saving = true);
    try {
      final outcome = await _draft.createDraft(
        ref,
        canWrite: () => mounted && _live,
      );
      if (!mounted) return;
      if (!outcome.created) {
        _toast(
          _draft.titleController.text.trim().isEmpty ? '先填写标题再保存' : '没能创建，草稿还在',
          type: ToastType.warning,
        );
        return;
      }
      if (outcome.failedAttachments > 0 || outcome.followUpPending) {
        final details = [
          if (outcome.failedAttachments > 0)
            '${outcome.failedAttachments} 个附件没连上',
          if (outcome.followUpPending) '部分后续设置待确认',
        ];
        _toast('任务已创建。${details.join('，')}');
      }
      _popSheet();
    } on Object catch (error) {
      if (mounted) _toast('没能完成，草稿还在', type: ToastType.warning);
      AppLogger.instance.w(
        'task draft create did not finish: ${error.runtimeType}',
        tag: LogTag.ui,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggleDone() async {
    if (isNew || !await _readyForAction() || !mounted || !_live) return;
    await TaskSheetActions.toggleDone(
      context: context,
      ref: ref,
      task: t,
      onPatch: _patch,
    );
  }

  Future<void> _togglePriority() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    final ok = await _draft.togglePriority(ref, _currentTask);
    if (mounted && !ok) _toast('保存冲突，请重试');
  }

  Future<void> _askPartner() async {
    if (isNew || !await _readyForAction() || !mounted || !_live) return;
    final anchor = TaskSheetActions.buildPartnerAnchor(
      t,
      editedTitle: _draft.titleController.text,
      editedBody: _draft.bodyController.text,
    );
    _popSheet();
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _handoffTask() async {
    if (isNew ||
        !await _readyForAction() ||
        !mounted ||
        !_live ||
        _leaving ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final source = t;
    if (source.status != 'pending') return;
    final tasks = ref.read(activeTaskListProvider);
    if (tasks.hasError || tasks.value == null) {
      _toast('还没读到任务步骤，请稍后重试', type: ToastType.warning);
      return;
    }
    final active = tasks.value!;
    final ids = TaskOrganization.descendantIds(active, source.id);
    final steps = {
      for (final row in active)
        if (ids.contains(row.id)) row.id: row.version,
    };
    bool isCurrent() {
      if (!mounted ||
          !_live ||
          _leaving ||
          !widget.scopeIsCurrent() ||
          _draft.dirty ||
          t.version != source.version ||
          t.status != 'pending') {
        return false;
      }
      final latest = ref.read(activeTaskListProvider);
      if (latest.hasError || latest.value == null) return false;
      final rows = latest.value!;
      final currentIds = TaskOrganization.descendantIds(rows, source.id);
      return currentIds.length == steps.length &&
          rows
              .where((row) => currentIds.contains(row.id))
              .every((row) => steps[row.id] == row.version);
    }

    FocusManager.instance.primaryFocus?.unfocus();
    final handoff = await showTaskHandoffDialog(
      context,
      task: source,
      activeTasks: active,
      isCurrent: isCurrent,
    );
    if (handoff == null ||
        !mounted ||
        !isCurrent() ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    // 从子任务进入时，只收起连续的任务详情，保留来源清单和阅读位置。
    _leaving = true;
    Navigator.of(context)
        .popUntil((route) => route.settings.name != _taskDetailRoute);
    openFullConversationWithHandoff(handoff);
  }

  // ---------- 二级面板调度 ----------

  @override
  Future<void> _openDate() async {
    if (!await _readyForAction() ||
        !mounted ||
        !_live ||
        _datePanelOpen ||
        !widget.scopeIsCurrent()) {
      return;
    }
    _datePanelOpen = true;
    try {
      await openTaskDatePanelFlow(
        context: context,
        ref: ref,
        draft: _draft,
        task: _currentTask,
        canWrite: () => mounted && _live && widget.scopeIsCurrent(),
        onOpenRepeat: () => isNew ? _openDraftRecurrence() : _openRecurrence(),
        onPatch: _patch,
        onToast: _toast,
        onWarning: (message) => _toast(message, type: ToastType.warning),
      );
    } finally {
      _datePanelOpen = false;
    }
  }

  void _openDraftRecurrence() {
    if (!_live) return;
    RecurrenceEditor.show(
      context,
      value: Recurrence.tryParse(_draft.draftRecurrence),
      onChanged: (v) => _draft.setDraftRecurrence(v?.toJsonString()),
    );
  }

  Future<void> _openRecurrence() async {
    if (!_live) return;
    if (isNew) {
      _toast('保存后设置');
      return;
    }
    RecurrenceEditor.show(
      context,
      value: Recurrence.tryParse(t.recurrence),
      onChanged: (v) =>
          _patch(TasksCompanion(recurrence: drift.Value(v?.toJsonString()))),
    );
  }

  Future<void> _openMoveTarget() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    final updated = await runTaskMoveTargetFlow(
      context: context,
      ref: ref,
      draft: _draft,
      task: _currentTask,
    );
    if (updated && mounted) setState(() {});
  }

  Future<void> _openGroupPicker() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    await runTaskGroupPickerFlow(
      context: context,
      ref: ref,
      draft: _draft,
      task: _currentTask,
      onToast: (message) => _toast(message, type: ToastType.warning),
    );
  }

  Future<void> _openParentPicker() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    final updated = await runTaskParentPickerFlow(
      context: context,
      ref: ref,
      draft: _draft,
      task: _currentTask,
      activeTasks: _activeTasks(),
      onToast: (message) => _toast(message, type: ToastType.warning),
    );
    if (updated && mounted) setState(() {});
  }

  Future<void> _createChildTask() async {
    if (isNew) {
      _toast('保存后设置');
      return;
    }
    if (!await _readyForAction() || !mounted || !_live) return;
    final id = await TaskSheetActions.createChildTask(ref, t);
    if (!mounted || id <= 0) return;
    setState(() {});
    await showTaskSheet(context, null, id);
  }

  Future<void> _openAttachments() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    if (isNew) {
      await showTaskDraftAttachmentsSheet(
        context,
        fileIds: _draft.draftAttachmentFileIds,
        readRecordsDb: () => ref.read(recordsDatabaseProvider),
        onAddFileId: _draft.addDraftAttachment,
        onRemoveAt: _draft.removeDraftAttachmentAt,
      );
      return;
    }
    await showTaskAttachmentsSheet(context, taskId: t.id);
  }

  Future<void> _openFocusReview() => AppBottomSheet.show<void>(
    context,
    title: '专注复盘',
    subtitle: t.title.isEmpty ? '未命名任务' : t.title,
    child: FocusReviewSheet(task: t),
  );

  void _openPriority() {
    showTaskPriorityPanel(
      context,
      currentPriority: _draft.priorityOf(_currentTask),
      onSelected: (v) {
        if (isNew) {
          _draft.setDraftPriority(v);
        } else {
          _patch(TasksCompanion(priority: drift.Value(v)));
        }
      },
    );
  }

  Future<void> _openMore() async {
    if (!await _readyForAction() || !mounted || !_live) return;
    final ScheduleArtSession artSession =
        widget.scheduleArtSession ?? ScheduleArtSession.shared;
    bool canChooseArt = !isNew && ScheduleArtPreferences.isEligibleTask(t);
    ScheduleArt? currentArt;
    if (canChooseArt) {
      final TaskDatabase database = ref.read(taskDatabaseProvider);
      final ScheduleArtWriteTicket? ticket = await artSession.prepareWrite(
        database,
        t,
        null,
      );
      if (!mounted || !_live) return;
      if (ticket == null) {
        canChooseArt = false;
      } else {
        currentArt = await artSession.read(database, t);
        if (!mounted || !_live) return;
      }
    }
    final undoState = ref.read(taskUndoProvider);
    showTaskMorePanel(
      context,
      isNew: isNew,
      currentPriority: _draft.priorityOf(_currentTask),
      draftRecurrence: _draft.draftRecurrence,
      canUndo: undoState.canUndo,
      canRedo: undoState.canRedo,
      onCreateChild: _createChildTask,
      onOpenParentPicker: _openParentPicker,
      onCopyTask: () async {
        if (!mounted || !_live) return;
        await TaskSheetActions.copyTask(ref, t);
        _toast('已复制为新任务');
      },
      onToToday: () async {
        if (!mounted || !_live) return;
        final ok = await _draft.toToday(ref, t);
        if (mounted) _toast(ok ? '已加入今日' : '保存冲突，请重试');
      },
      onUndo: () => _historyAction(reverse: true),
      onRedo: () => _historyAction(reverse: false),
      onOpenPriority: _openPriority,
      onSetQuickPriority: (v) =>
          _patch(TasksCompanion(priority: drift.Value(v))),
      onOpenMessages: () => ToastInboxDrawer.open(context),
      onAskPartner: _askPartner,
      onShareTask: () async {
        try {
          await TaskSheetActions.shareTask(t);
        } catch (e) {
          if (mounted) _toast(SymnexErrorReporter.toUserMessage(e).description);
        }
      },
      onDropTask: () => _deleteTask(abandon: true),
      onDeleteTask: _deleteTask,
      onOpenDraftRecurrence: _openDraftRecurrence,
      currentArt: currentArt,
      onOpenScheduleArt: canChooseArt
          ? () => unawaited(_openScheduleArt(artSession))
          : null,
    );
  }

  Future<void> _openScheduleArt(ScheduleArtSession artSession) async {
    if (isNew ||
        !await _readyForAction() ||
        !mounted ||
        !_live ||
        !ScheduleArtPreferences.isEligibleTask(t)) {
      return;
    }
    final TaskDatabase database = ref.read(taskDatabaseProvider);
    final TaskRow task = t;
    final ScheduleArt? current = await artSession.read(database, task);
    if (!mounted || !_live) return;
    final ScheduleArtWriteTicket? ticket = await artSession.prepareWrite(
      database,
      task,
      null,
    );
    if (!mounted || !_live) return;
    if (ticket == null) {
      _toast('这项日程现在不能改题画', type: ToastType.warning);
      return;
    }
    final ScheduleArtDecision? decision = await showTaskScheduleArtPicker(
      context,
      current: current,
    );
    if (!mounted || decision == null) return;
    if (decision.art == current) return;
    final ScheduleArtWriteResult result = await artSession.commitWrite(
      database,
      ticket.withArt(decision.art),
    );
    if (!mounted || !_live) return;
    if (!result.ok) {
      if (result == ScheduleArtWriteResult.unavailable ||
          result == ScheduleArtWriteResult.denied) {
        _toast('这项日程现在不能改题画', type: ToastType.warning);
      } else {
        _toast('题画没有保存，请稍后再试', type: ToastType.warning);
      }
      return;
    }
    final ScheduleArt? selected = decision.art;
    _toast(selected == null ? '已移除日程题画' : '已设为${scheduleArtLabel(selected)}');
  }

  Future<void> _deleteTask({bool abandon = false}) async {
    if (!mounted || !_live || _saving || _leaving || isNew) return;
    final ok = await ChecklistRemove.confirm(
      context,
      ref,
      t,
      abandon: abandon,
      mayWrite: () => mounted && _live && !_saving && !_draft.dirty,
    );
    if (ok && mounted && ModalRoute.of(context)?.isCurrent == true) _popSheet();
  }

  @override
  void _toast(String msg, {ToastType type = ToastType.success}) {
    if (!mounted) return;
    AppToast.show(context, message: msg, type: type);
  }

  // ---------- 视图组装 ----------

  String _parentLabel(AsyncValue<Task?> parent) {
    if (parent.hasError) return '暂时无法读取上级任务';
    final row = parent.value;
    if (row == null && parent.isLoading) return '正在读取上级任务';
    if (row == null || row.deletedAt != null) return '上级任务已删除';
    return row.title.trim().isEmpty ? '未命名任务' : row.title;
  }

  List<Widget> _buildBodyChildren() {
    final childRows = isNew
        ? null
        : ref.watch(_taskSheetChildren((widget.scope.repo, t.id)));
    final children = <Task>[...?childRows?.value]
      ..sort(TaskOrganization.compareSiblings);
    final subs = buildTaskSheetSubTaskWidgets(
      context: context,
      children: children,
      onAddChild: _createChildTask,
      onOpenChild: (child) async {
        if (!await _readyForAction() || !mounted || !_live) return;
        await showTaskSheet(context, null, child.id);
      },
    );
    return [
      TaskSheetDescSection(
        text: _draft.bodyController.text,
        editing: _draft.editingBody,
        controller: _draft.bodyController,
        focusNode: _draft.bodyFocus,
        onStartEdit: () {
          _expand.expandForEdit();
          _draft.setEditingBody(true);
          _draft.bodyFocus.requestFocus();
        },
        onChanged: _draft.markDirty,
        onFinishEdit: _finishBodyEdit,
      ),
      if (!isNew && _draft.dirty) ...[
        const SizedBox(height: AppSpacing.sm),
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: AppButton(
            key: const ValueKey('task_sheet_text_save'),
            label: _saving ? '正在保存' : '保存修改',
            variant: AppButtonVariant.primary,
            onPressed: _saving ? null : _saveText,
          ),
        ),
      ],
      if (subs.isNotEmpty) ...[const SizedBox(height: AppSpacing.sm), ...subs],
      if (childRows?.hasError == true) const Text('暂时无法读取子任务'),
      if (!isNew) ...buildTaskSheetChecklistWidgets(context, t.checklist),
      if (!isNew && _expand.isFull) ...[
        const SizedBox(height: AppSpacing.lg),
        _buildFocusSection(),
      ],
    ];
  }

  Widget _buildFocusSection() {
    final session = ref.watch(focusSessionForTaskProvider(t.id));
    final otherActive = ref.watch(focusControllerProvider) != null;
    final isFinished = t.status == 'completed' || t.status == 'dropped';
    final FocusController controller = ref.read(
      focusControllerProvider.notifier,
    );
    return TaskSheetFocusSection(
      session: session,
      otherActive: otherActive,
      isFinished: isFinished,
      focusSeconds: t.focusSeconds,
      focusSessions: t.focusSessions,
      onPause: () => controller.pause(),
      onResume: controller.resume,
      onFinishEarly: () async {
        final ok = await controller.finishEarly();
        if (!mounted) return;
        _toast(ok ? '已记录本次专注' : '不足 1 秒，未记录');
      },
      onCancel: () {
        controller.cancel();
        if (mounted) _toast('已取消，不记录');
      },
      onStartMinutes: (minutes) {
        final started = controller.start(t.id, minutes: minutes);
        if (!started) {
          _toast('已有进行中的专注');
          return;
        }
        setState(() {});
      },
      onOpenReview: _openFocusReview,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_live) {
      return TaskSheetScaffold(
        expandController: _expand,
        topInset: widget.topInset,
        canPop: !_draft.dirty && !_saving && !_askingAboutDraft,
        onRequestClose: _requestClose,
        isNew: isNew,
        header: Text(
          widget.unavailable ?? _scopeLostLabel,
          style: Theme.of(context).textTheme.titleLarge,
        ),
        bodyChildren: [
          if (_draft.dirty) ...[
            const Text('你的草稿还在。可以复制，不会重建原任务。'),
            const SizedBox(height: AppSpacing.md),
            SelectableText(_draft.titleController.text),
            SelectableText(_draft.bodyController.text),
          ],
        ],
        footer: _draft.dirty
            ? Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: AppButton(
                  key: const ValueKey('task_sheet_deleted_copy'),
                  label: '复制草稿',
                  variant: AppButtonVariant.primary,
                  onPressed: () async {
                    try {
                      await _copyDraft();
                      if (mounted) _toast('已复制草稿');
                    } on Object {
                      if (mounted) _toast('没能复制，草稿还在', type: ToastType.warning);
                    }
                  },
                ),
              )
            : const SizedBox.shrink(),
      );
    }
    final lists =
        ref.watch(taskListNamesProvider).value ?? const <int, String>{};
    final groups =
        ref.watch(taskGroupNamesProvider).value ?? const <int, String>{};
    final undoState = ref.watch(taskUndoProvider);
    final parentId = _draft.parentTaskIdOf(_currentTask);
    final parent = isNew || parentId == null
        ? null
        : ref.watch(_taskSheetRow((widget.scope.repo, parentId)));
    // 保持订阅，交办预览与确认都从同一份未完成任务中读取整支步骤。
    if (!isNew && t.status == 'pending') ref.watch(activeTaskListProvider);
    final listName = TaskSheetActions.listNameOf(
      _draft.listIdOf(_currentTask),
      lists,
    );
    final groupName = TaskSheetActions.groupNameOf(
      _draft.listGroupIdOf(_currentTask),
      groups,
    );

    return TaskSheetScaffold(
      expandController: _expand,
      topInset: widget.topInset,
      canPop: !_draft.dirty && !_saving && !_askingAboutDraft,
      onRequestClose: _requestClose,
      isNew: isNew,
      leading: TaskSheetStatus(
        status: isNew ? null : t.status,
        onTap: _toggleDone,
      ),
      header: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (parent != null)
            TaskSheetParentFooter(
              label: _parentLabel(parent),
              onTap: _openParentPicker,
            ),
          TaskSheetHeaderRow(
            controller: _draft.titleController,
            focusNode: _draft.titleFocus,
            onTapTitle: () {
              _expand.expandForEdit();
              _draft.titleFocus.requestFocus();
            },
            onSubmitted: _saveTitle,
            onChanged: _draft.markDirty,
          ),
          TaskSheetActionBarRow(
            priority: _draft.priorityOf(_currentTask),
            date: _draft.dateOf(_currentTask),
            startTime: _draft.timeOf(_currentTask),
            endTime: isNew
                ? _draft.draftEndLabel
                : _draft.endTimeOf(_currentTask),
            endDayLabel: _endDayLabel(_currentTask),
            duration: _draft.durationLabel(_currentTask),
            repeat: _draft.repeatOf(_currentTask),
            isOverdue: _isOverdue,
            timeBlockText: _draft.timeBlockText(_currentTask),
            onOpenDate: _openDate,
            onTogglePriority: _togglePriority,
          ),
        ],
      ),
      bodyChildren: _buildBodyChildren(),
      footer: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TaskSheetOrgRow(
            listName: listName,
            groupName: groupName,
            isChild: _draft.parentTaskIdOf(_currentTask) != null,
            onTapList: _openMoveTarget,
            onTapChildGroup: () => _toast('分组跟随主任务，先改主任务'),
            onTapGroup: _openGroupPicker,
          ),
          TaskSheetFooterBar(
            isNew: isNew,
            isFull: _expand.isFull,
            canUndo: undoState.canUndo,
            canRedo: undoState.canRedo,
            onOpenAttachments: _openAttachments,
            onUndo: () => _historyAction(reverse: true),
            onRedo: () => _historyAction(reverse: false),
            onCreateDraft: _createDraft,
            onAskPartner: _askPartner,
            onHandoff: !isNew && t.status == 'pending' ? _handoffTask : null,
            onOpenMore: _openMore,
          ),
        ],
      ),
    );
  }
}
