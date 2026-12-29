part of 'partner_desktop_tasks_page.dart';

class _TaskEditor extends StatefulWidget {
  const _TaskEditor({
    required this.store,
    required this.active,
    required this.editable,
    required this.task,
    required this.snapshot,
    required this.initialDay,
    required this.onRefresh,
  });
  final DesktopPersonalStore store;
  final bool Function() active;
  final bool editable;
  final TaskRow? task;
  final PersonalSnapshot snapshot;
  final DateTime? initialDay;
  final ValueChanged<PersonalSnapshot> onRefresh;

  @override
  State<_TaskEditor> createState() => _TaskEditorState();
}

TaskRow _newTask(DateTime? day) {
  final now = TestableClock.now();
  return TaskRow(
    id: 0,
    title: '',
    content: '',
    plannedStart: day == null
        ? null
        : DateTime(day.year, day.month, day.day, 9),
    createdAt: now,
    updatedAt: now,
    source: 'user',
    version: 0,
    status: 'pending',
    priority: 'medium',
    sortOrder: 0,
    siblingOrder: 0,
    focusSeconds: 0,
    focusSessions: 0,
  );
}

class _TaskEditorState extends State<_TaskEditor> {
  late PersonalSnapshot _view = widget.snapshot;
  late TaskRow _base = widget.task ?? _newTask(widget.initialDay);
  late final _title = TextEditingController(text: _base.title);
  late final _notes = TextEditingController(text: _base.content);
  late DateTime? _start = _base.plannedStart;
  late DateTime? _end = _base.plannedEnd;
  final _scroll = ScrollController();

  bool _saving = false, _refreshing = false, _confirming = false;
  bool _needsRefresh = false;
  String? _notice;
  TaskRow? _changed;
  bool get _busy => _saving || _refreshing || _confirming;
  bool get _active => mounted && widget.active();
  bool get _writable => _active && widget.editable && !_busy;
  bool get _datesChanged =>
      _start != _base.plannedStart || _end != _base.plannedEnd;
  bool get _dirty =>
      _title.text != _base.title ||
      _notes.text != _base.content ||
      _datesChanged;
  bool get _canSave =>
      _writable &&
      !_needsRefresh &&
      _changed == null &&
      _dirty &&
      _title.text.trim().isNotEmpty;

  @override
  void dispose() {
    _scroll.dispose();
    _title.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _back() async {
    if (!_active || _busy) return;
    if (_dirty && widget.editable) {
      setState(() => _confirming = true);
      final discard = await AppCenterDialog.showBuilder<bool>(
        context,
        builder: (dialog) => AppConfirmDialog(
          title: '放弃这次修改？',
          content: '返回后会清除手机上的这份草稿。',
          confirmLabel: '放弃草稿',
          cancelLabel: '继续编辑',
          destructive: true,
          onConfirm: () => Navigator.of(dialog).pop(true),
        ),
      );
      if (!_active) return;
      setState(() => _confirming = false);
      if (discard != true) return;
    }
    if (_active && mounted) {
      Navigator.of(context)
          .pop(_needsRefresh ? _SaveOutcome.unconfirmed : null);
    }
  }

  void _showNotice(String text) {
    setState(() => _notice = text);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _save() async {
    if (!_canSave) return;
    final start = _start;
    final end = _end;
    if (_datesChanged &&
        end != null &&
        (start == null || !end.isAfter(start))) {
      FocusScope.of(context).unfocus();
      _showNotice('结束时间要晚于开始时间');
      return;
    }
    FocusScope.of(context).unfocus();
    final draft = _base.copyWith(
      title: _title.text == _base.title ? _base.title : _title.text.trim(),
      content: _notes.text,
      plannedStart: Value(_start),
      plannedEnd: Value(_end),
    );
    setState(() {
      _saving = true;
      _notice = null;
    });
    try {
      await widget.store.save(draft);
    } catch (_) {
      if (!_active) return;
      _saving = false;
      _needsRefresh = true;
      _showNotice('还不能确认电脑是否收到。草稿已保留，请刷新后核对。');
      return;
    }
    if (_active && mounted) Navigator.of(context).pop(_SaveOutcome.saved);
  }

  Future<void> _refresh() async {
    if (!_writable || !_needsRefresh) return;
    setState(() => _refreshing = true);
    final PersonalSnapshot latest;
    try {
      latest = await widget.store.load();
    } catch (_) {
      if (!_active) return;
      _refreshing = false;
      _showNotice('暂时读不到电脑上的安排。草稿已保留，请检查连接和权限。');
      return;
    }
    if (!_active) return;
    widget.onRefresh(latest);
    _view = latest;
    _refreshing = false;
    if (_base.id == 0) {
      // 新建未收到回执时不能自动重发，先检查刷新后出现的同名待办。
      final matches = latest.tasks.values.where(
        (item) =>
            !widget.snapshot.tasks.containsKey(item.id) &&
            item.title.trim() == _title.text.trim(),
      );
      if (matches.isNotEmpty) {
        _showNotice('电脑上已出现同名待办。请返回列表核对，或修改标题后刷新。');
        return;
      }
    } else {
      final current = latest.tasks[_base.id];
      if (current == null) {
        _showNotice('电脑上已找不到这条待办。草稿还在，暂时无法保存。');
        return;
      }
      if (current.version != _base.version) _changed = current;
    }
    _needsRefresh = false;
    _showNotice(
      _changed == null ? '已刷新，草稿还在。请核对后再保存。' : '电脑上也有修改，请先核对下面的电脑内容。',
    );
  }

  void _resolve(TaskRow current, {required bool keepDraft}) {
    if (!_writable || current != _changed) return;
    setState(() {
      // 只把用户确实编辑过的部分带到最新版本，保留电脑改过的其它字段。
      if (!keepDraft || _title.text == _base.title) _title.text = current.title;
      if (!keepDraft || _notes.text == _base.content) {
        _notes.text = current.content;
      }
      if (!keepDraft || !_datesChanged) {
        _start = current.plannedStart;
        _end = current.plannedEnd;
      }
      _base = current;
      _changed = null;
      _notice = keepDraft && _dirty ? '已保留你的修改，请核对后再保存。' : '已与电脑一致';
    });
  }

  void _setDate(bool ending, DateTime? value) {
    if (!_writable) return;
    setState(() {
      if (ending) {
        _end = value;
      } else {
        final previous = _start;
        final end = _end;
        _start = value;
        if (value == null) {
          _end = null;
        } else if (previous != null && end != null) {
          _end = value.add(end.difference(previous));
        }
      }
    });
  }

  Future<void> _chooseDate(bool ending) async {
    if (!_writable) return;
    FocusScope.of(context).unfocus();
    final old = (ending ? _end : _start)?.toLocal();
    final day = await _pickDay(context, old ?? widget.initialDay ?? _today);
    if (!_writable || day == null) return;
    _setDate(
      ending,
      DateTime(day.year, day.month, day.day, old?.hour ?? 0, old?.minute ?? 0),
    );
  }

  Future<void> _chooseTime(bool ending) async {
    if (!_writable) return;
    FocusScope.of(context).unfocus();
    final old = (ending ? _end : _start)!.toLocal();
    final time = await AppTimePicker.show(
      context,
      initialTime: _midnight(old)
          ? const TimeOfDay(hour: 9, minute: 0)
          : TimeOfDay.fromDateTime(old),
      title: ending ? '结束时间' : '开始时间',
    );
    if (!_writable || time == null) return;
    _setDate(
      ending,
      DateTime(old.year, old.month, old.day, time.hour, time.minute),
    );
  }

  Widget _timeRow(DateTime value, {bool ending = false}) {
    final local = value.toLocal();
    return Row(
      children: [
        Text(ending ? '结束' : '开始', style: context.textTheme.bodyMedium),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: InkWell(
            key: ValueKey(ending ? 'agenda.endDate' : 'agenda.startDate'),
            onTap: _writable ? () => _chooseDate(ending) : null,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: Align(
                alignment: Alignment.center,
                child: Text(
                  _dateText(local),
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: context.tokenColors.primaryText,
                  ),
                ),
              ),
            ),
          ),
        ),
        AppButton(
          key: ValueKey(ending ? 'agenda.endTime' : 'agenda.startTime'),
          label: !ending && _midnight(local) ? '全天' : _clock(local),
          size: AppButtonSize.small,
          variant: AppButtonVariant.text,
          onPressed: _writable ? () => _chooseTime(ending) : null,
        ),
        AppButton.iconButton(
          iconData: AppIcons.close,
          semanticLabel: ending ? '清除结束时间' : '清除日程时间',
          onPressed: _writable ? () => _setDate(ending, null) : null,
        ),
      ],
    );
  }

  Widget _timing() {
    final start = _start?.toLocal();
    final end = _end;
    if (start == null) {
      return Align(
        alignment: Alignment.centerLeft,
        child: AppButton(
          icon: AppIcons.calendar,
          variant: AppButtonVariant.text,
          label: '设置日期',
          onPressed: _writable ? () => _chooseDate(false) : null,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _timeRow(start),
        if (end != null)
          _timeRow(end, ending: true)
        else
          AppButton(
            label: '添加结束时间',
            size: AppButtonSize.small,
            variant: AppButtonVariant.text,
            onPressed: !_writable
                ? null
                : () => _setDate(
                    true,
                    _midnight(start)
                        ? _shift(start, 1)
                        : start.add(const Duration(hours: 1)),
                  ),
          ),
      ],
    );
  }

  Widget _reading(TaskRow task) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(_titleOf(task), style: context.textTheme.titleLarge),
        const SizedBox(height: AppSpacing.sm),
        Text(
          [
            task.status == 'completed' ? '已完成' : '待办',
            _schedule(task, includeDate: true),
            _location(_view, task),
          ].join(' · '),
          style: context.textTheme.bodyMedium?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
        if (task.content.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.lg),
          Text(task.content, style: context.textTheme.bodyLarge),
        ],
      ],
    );
  }

  Widget _form() {
    final current = _changed;
    final notice = _notice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_base.id != 0 && widget.initialDay != null)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              key: const ValueKey('agenda.completeFromDetails'),
              icon: _base.status == 'completed'
                  ? AppIcons.checkSquare
                  : AppIcons.uncheckedSquare,
              label: _base.status == 'completed' ? '恢复为待办' : '标记完成',
              onPressed:
                  _writable && !_dirty && !_needsRefresh && _changed == null
                  ? () =>
                        Navigator.of(context).pop(_SaveOutcome.toggleCompletion)
                  : null,
            ),
          ),
        if (notice != null) ...[
          Semantics(
            liveRegion: true,
            child: Text(
              notice,
              style: context.textTheme.bodyMedium?.copyWith(
                color: _needsRefresh || current != null
                    ? context.colorScheme.error
                    : context.tokenColors.textSecondary,
              ),
            ),
          ),
          if (_needsRefresh)
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                label: '刷新电脑内容',
                variant: AppButtonVariant.text,
                loading: _refreshing,
                loadingLabel: '正在刷新',
                onPressed: _refresh,
              ),
            ),
          const SizedBox(height: AppSpacing.md),
        ],
        if (current != null) ...[
          _reading(current),
          const SizedBox(height: AppSpacing.md),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              AppButton(
                label: '保留我的修改',
                size: AppButtonSize.small,
                variant: AppButtonVariant.secondary,
                onPressed: () => _resolve(current, keepDraft: true),
              ),
              AppButton(
                label: '使用电脑内容',
                size: AppButtonSize.small,
                variant: AppButtonVariant.neutralText,
                onPressed: () => _resolve(current, keepDraft: false),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
        ],
        Text(
          _location(_view, _base),
          style: context.textTheme.bodySmall?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          key: const ValueKey('agenda.title'),
          label: '标题',
          hint: '要做什么？',
          textStyle: context.textTheme.titleMedium,
          controller: _title,
          maxLines: null,
          enabled: _writable,
          textInputAction: TextInputAction.next,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: AppSpacing.lg),
        _timing(),
        const SizedBox(height: AppSpacing.lg),
        AppInput(
          key: const ValueKey('agenda.notes'),
          label: '备注',
          hint: '补充说明',
          controller: _notes,
          minLines: 3,
          maxLines: null,
          enabled: _writable,
          onChanged: (_) => setState(() {}),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<_SaveOutcome>(
    canPop: !_busy && !_dirty && !_needsRefresh,
    onPopInvokedWithResult: (popped, _) {
      if (!popped) _back();
    },
    child: PrimaryPageScaffold(
      title: !widget.editable
          ? '电脑待办 · 只读'
          : _base.id == 0
          ? '新建电脑待办'
          : '编辑电脑待办',
      showBack: true,
      onBack: _back,
      contentPadding: PageInset.pageMargin,
      body: Column(
        children: [
          Expanded(
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
              child: widget.editable ? _form() : _reading(_base),
            ),
          ),
          if (widget.editable)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child: AppButton(
                key: const ValueKey('agenda.save'),
                label: '保存到电脑',
                width: AppButtonWidth.fill,
                loading: _saving,
                loadingLabel: '正在保存到电脑',
                onPressed: _canSave ? _save : null,
              ),
            ),
        ],
      ),
    ),
  );
}
