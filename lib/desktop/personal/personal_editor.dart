part of 'desktop_personal_page.dart';

extension _Editor on _PersonalState {
  Future<DateTime?> _pick(
    DateTime initial, {
    BuildContext? owner,
    String title = '选择日期',
  }) => AppDatePicker.show(
    owner ?? context,
    firstDate: DateTime(math.min(initial.year, 1900)),
    lastDate: DateTime(math.max(initial.year, 2200), 12, 31),
    initialDate: initial,
    today: _today,
    title: title,
  );

  Future<void> _folder({int? list}) async {
    var name = '';
    final source = _store;
    final ok = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, refresh) {
          void create() {
            if (name.isNotEmpty) Navigator.pop(ctx, true);
          }

          return AppCenterDialog(
            title: list == null ? '新建清单' : '新建分组',
            formWidth: true,
            showClose: false,
            actions: AppDialogActions(
              confirmLabel: '创建',
              onConfirm: name.isEmpty ? null : create,
              onCancel: () => Navigator.pop(ctx),
            ),
            child: DesktopDialogInput(
              autofocus: true,
              maxLength: 60,
              hint: list == null ? '清单名称' : '分组名称',
              onChanged: (v) => refresh(() => name = v.trim()),
              onSubmitted: (_) => create(),
            ),
          );
        },
      ),
    );
    if (ok != true || !mounted || source != _store) return;
    late int id;
    await _change(
      (s) async {
        id = await s.createFolder(name, list: list);
      },
      after: () {
        if (list == null) {
          _scope = _Scope.list;
          _list = id;
          _group = null;
          _resetSelection();
          _clearSearch();
        } else {
          _group = id;
        }
      },
    );
  }

  Map<PersonalLocation, String> _destinations() => {
    (list: null, group: null, parent: null): '收集箱',
    for (final e in _data.lists.entries)
      (list: e.key, group: null, parent: null): e.value,
    for (final g in _data.groups.entries)
      (list: g.value.list, group: g.key, parent: null):
          '${_data.lists[g.value.list]} / ${g.value.name}',
  };

  Future<void> _edit({TaskRow? task, TaskRow? parent, DateTime? at}) async {
    if (_draftChanged != null) return;
    final store = _store;
    final now = DateTime.now();
    final schedule =
        at ?? (widget.calendar ? _focus : parent?.plannedStart ?? _today);
    var draft =
        task ??
        TaskRow(
          id: 0,
          title: '',
          content: '',
          createdAt: now,
          updatedAt: now,
          source: 'user',
          version: 0,
          status: 'pending',
          priority: 'medium',
          sortOrder: 0,
          plannedStart: schedule,
          listId: parent != null
              ? parent.listId
              : widget.calendar
              ? null
              : _list,
          listGroupId: parent != null || widget.calendar ? null : _group,
          parentTaskId: parent?.id,
          siblingOrder: 0,
          focusSeconds: 0,
          focusSessions: 0,
        );
    final destinations = _destinations();
    var saving = false;
    String? error;
    final original = draft;
    _draftChanged = () => draft != original;
    await AppCenterDialog.showBuilder<void>(
      context,
      barrierDismissible: false,
      builder: (dialog) => StatefulBuilder(
        builder: (ctx, refresh) {
          Future<void> submit() async {
            if (saving || !mounted || _store != store) return;
            if (draft.title.trim().isEmpty) {
              refresh(() => error = '写下待办标题');
              return;
            }
            if (draft.plannedStart == null &&
                !Recurrence.isNone(draft.recurrence)) {
              refresh(() => error = '请先选择重复的起始日');
              return;
            }
            refresh(() => saving = true);
            late int id;
            final ok = await _change(
              (s) async {
                id = await s.save(draft.copyWith(title: draft.title.trim()));
              },
              after: () {
                if (widget.calendar && draft.plannedStart != null) {
                  _focus = _date(draft.plannedStart!);
                }
                if (parent != null) {
                  _folded.remove(parent.id);
                  _overview = false;
                }
                if (task == null) {
                  _clearSearch();
                  if (!widget.calendar &&
                      (!_inside(draft, _scope, _list) ||
                          (_group != null &&
                              parent == null &&
                              draft.listGroupId != _group))) {
                    _list = draft.listId;
                    _scope = _list == null ? _Scope.all : _Scope.list;
                    _group = null;
                  }
                  if (_detail != null && parent == null) _detail = id;
                }
              },
            );
            if (!ctx.mounted) return;
            if (ok) {
              Navigator.pop(ctx);
            } else {
              refresh(() {
                saving = false;
                error = '未能保存，请核对后重试';
              });
            }
          }

          final start = draft.plannedStart;
          void setDay(DateTime? value) {
            final shifted = value == null
                ? null
                : shiftTaskSchedule(value, start, draft.plannedEnd);
            refresh(
              () => draft = draft.copyWith(
                plannedStart: Value(shifted?.start),
                plannedEnd: Value(shifted?.end),
              ),
            );
          }

          final repeat = Recurrence.tryParse(draft.recurrence);
          return CallbackShortcuts(
            bindings: {
              ...DesktopKeyScope.bindings(context, {
                DesktopAction.submit: submit,
              }),
            },
            child: AppCenterDialog(
              formWidth: true,
              showClose: false,
              maxHeightFraction: AppCenterDialog.heightTall,
              title: task != null
                  ? '编辑待办'
                  : parent == null
                  ? '新建待办'
                  : '添加子任务',
              actions: DesktopDialogFooter(
                error: error,
                actions: AppDialogActions(
                  confirmLabel: '保存',
                  confirmLoading: saving,
                  cancelEnabled: !saving,
                  onCancel: () => Navigator.pop(dialog),
                  onConfirm: saving ? null : submit,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (parent != null) ...[
                    Text(
                      parent.title,
                      style: _small,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                  ],
                  _DraftInput(
                    label: '待办标题',
                    initial: draft.title,
                    onChanged: (v) {
                      draft = draft.copyWith(title: v);
                      if (error != null) refresh(() => error = null);
                    },
                    onSubmitted: (_) => submit(),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _DraftInput(
                    label: '说明',
                    initial: draft.content,
                    multiline: true,
                    onChanged: (v) => draft = draft.copyWith(content: v),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      AppButton(
                        variant: AppButtonVariant.text,
                        size: AppButtonSize.small,
                        icon: AppIcons.calendar,
                        label: start == null
                            ? '选择日期'
                            : '${start.year}年${_monthDay(start)}',
                        onPressed: () async {
                          final day = await _pick(start ?? _today, owner: ctx);
                          if (day != null && ctx.mounted) setDay(day);
                        },
                      ),
                      if (start != null) ...[
                        AppButton(
                          variant: AppButtonVariant.text,
                          size: AppButtonSize.small,
                          icon: AppIcons.clock,
                          label: _time(draft),
                          onPressed: () async {
                            final end = draft.plannedEnd;
                            final from = end == null && start == _date(start)
                                ? null
                                : _clock(start);
                            final until = end == null ? null : _clock(end);
                            final times = await TaskTimeRangeDialog.show(
                              ctx,
                              start: from,
                              end: until,
                              keyboard: true,
                            );
                            if (times == null ||
                                !ctx.mounted ||
                                times == (from, until)) {
                              return;
                            }
                            DateTime at(DateTime day, String value) {
                              final parts = value.split(':');
                              return DateTime(
                                day.year,
                                day.month,
                                day.day,
                                int.parse(parts.first),
                                int.parse(parts.last),
                              );
                            }

                            final next = times.$1 == null
                                ? _date(start)
                                : times.$1 == from
                                ? start
                                : at(start, times.$1!);
                            final stop = times.$2 == null
                                ? null
                                : times.$2 == until
                                ? end
                                : at(end ?? start, times.$2!);
                            refresh(
                              () => draft = draft.copyWith(
                                plannedStart: Value(next),
                                plannedEnd: Value(
                                  stop != null && !stop.isAfter(next)
                                      ? next.add(const Duration(hours: 1))
                                      : stop,
                                ),
                              ),
                            );
                          },
                        ),
                        if (!widget.calendar)
                          _icon(
                            '移除日期',
                            AppIcons.calendarOff,
                            () => setDay(null),
                          ),
                      ],
                    ],
                  ),
                  LayoutBuilder(
                    builder: (_, box) {
                      final priority = DesktopDialogChoice<String>(
                        label: '优先级',
                        value: draft.priority == 'high' ? 'high' : 'medium',
                        options: const {'medium': '常规', 'high': '高'},
                        onChanged: saving
                            ? null
                            : (v) => refresh(() {
                                draft = draft.copyWith(priority: v);
                              }),
                      );
                      final frequency = DesktopDialogChoice<String>(
                        label: '重复',
                        value: repeat?.frequency.wire ?? kRecurrenceNone,
                        options: const {
                          kRecurrenceNone: '不重复',
                          'daily': '每天',
                          'weekly': '每周',
                          'monthly': '每月',
                          'yearly': '每年',
                        },
                        onChanged: saving
                            ? null
                            : (v) {
                                final next = RecurrenceFrequency.tryParse(v);
                                if (next == repeat?.frequency) return;
                                refresh(() {
                                  draft = draft.copyWith(
                                    recurrence: Value(
                                      next == null
                                          ? null
                                          : Recurrence(frequency: next)
                                                .encode(),
                                    ),
                                  );
                                });
                              },
                      );
                      if (box.maxWidth <
                          PartnerTheme.dialogMinWidth + AppSpacing.space16) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [priority, frequency],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: priority),
                          const SizedBox(width: AppSpacing.md),
                          Expanded(child: frequency),
                        ],
                      );
                    },
                  ),
                  if (parent == null && task == null)
                    DesktopDialogChoice<PersonalLocation>(
                      label: '清单与分组',
                      value: (
                        list: draft.listId,
                        group: draft.listGroupId,
                        parent: null,
                      ),
                      options: destinations,
                      onChanged: saving
                          ? null
                          : (v) => refresh(() {
                              draft = draft.copyWith(
                                listId: Value(v.list),
                                listGroupId: Value(v.group),
                              );
                            }),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(() {
      _draftChanged = null;
    });
  }

  Future<void> _reschedule(List<TaskRow> tasks) async {
    final source = _store;
    final date = await _pick(tasks.first.plannedStart ?? _today, title: '改期');
    if (date == null || !mounted || source != _store) return;
    await _change(
      (s) async {
        for (final t in tasks) {
          final schedule = shiftTaskSchedule(
            date,
            t.plannedStart,
            t.plannedEnd,
          );
          await s.save(
            t.copyWith(
              plannedStart: Value(schedule.start),
              plannedEnd: Value(schedule.end),
            ),
          );
        }
      },
      after: () {
        if (widget.calendar) _focus = date;
      },
    );
  }

  Future<void> _move(List<TaskRow> tasks) async {
    final source = _store;
    final data = _data;
    final ids = data.branch(tasks.map((t) => t.id));
    final roots = tasks.where((t) => !ids.contains(t.parentTaskId));
    final targets = _destinations();
    for (final row in data.tasks.values) {
      if (!ids.contains(row.id) && !_done(row)) {
        targets[(list: row.listId, group: null, parent: row.id)] =
            '${data.path(row)} / ${row.title}';
      }
    }
    final target = await AppCenterDialog.showBuilder<PersonalLocation>(
      context,
      builder: (ctx) => AppCenterDialog(
        title: '移动 ${ids.length} 项（含子任务）',
        formWidth: true,
        maxHeightFraction: AppCenterDialog.heightTall,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final e in targets.entries)
              PartnerActionRow(
                icon: e.key.parent == null
                    ? AppIcons.folder
                    : AppIcons.listTree,
                title: e.value,
                subtitle: e.key.parent == null ? null : '作为子任务',
                onTap: () => Navigator.pop(ctx, e.key),
              ),
          ],
        ),
      ),
    );
    if (target == null || !mounted || source != _store) return;
    await _change(
      (s) async {
        for (final t in roots) {
          await s.move(data, t, target);
        }
      },
      after: () {
        _folded.remove(target.parent);
        if (!widget.calendar && _list != null) {
          _list = target.list;
          _scope = _list == null ? _Scope.inbox : _Scope.list;
          _group = null;
        }
      },
    );
  }

  Future<void> _delete(List<TaskRow> tasks) async {
    final source = _store;
    final data = _data;
    final ids = data.branch(tasks.map((t) => t.id));
    final yes = await AppConfirmDialog.show(
      context,
      title: '删除 ${ids.length} 项待办？',
      content: ids.map((id) => data.tasks[id]!.title).join('\n'),
      confirmLabel: '确认删除',
      destructive: true,
      irreversible: true,
    );
    if (yes == true && mounted && source == _store) {
      await _change((s) => s.remove(data, ids));
    }
  }

  void _share(List<TaskRow> tasks, bool delegate) {
    final ids = delegate
        ? _data.branch(tasks.map((t) => t.id))
        : tasks.map((t) => t.id).toSet();
    final text = [for (final id in ids) _reference(_data.tasks[id]!, ids)]
        .join('\n');
    if (delegate) {
      widget.onDelegate(text);
    } else {
      widget.onAsk(text);
    }
  }

  String _reference(TaskRow t, Set<int> ids) {
    final parent = ids.contains(t.parentTaskId)
        ? _data.tasks[t.parentTaskId]
        : null;
    return [
      if (parent != null) '${parent.title} / ',
      t.title,
      if (t.plannedStart case final d?)
        '（${d.year}年${_monthDay(d)} ${_time(t)}）',
      if (_done(t)) ' · 已完成',
      if (t.content.isNotEmpty) '\n${t.content}',
    ].join();
  }
}

/// 控制器跟随弹窗子树，切换日期、重复或清单时保留选区与草稿。
class _DraftInput extends StatefulWidget {
  const _DraftInput({
    required this.label,
    required this.initial,
    required this.onChanged,
    this.onSubmitted,
    this.multiline = false,
  });

  final String label, initial;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;
  final bool multiline;

  @override
  State<_DraftInput> createState() => _DraftInputState();
}

class _DraftInputState extends State<_DraftInput> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => DesktopDialogInput(
    controller: _controller,
    label: widget.label,
    autofocus: !widget.multiline,
    minLines: widget.multiline ? 2 : null,
    maxLines: widget.multiline ? 5 : 1,
    onChanged: widget.onChanged,
    onSubmitted: widget.onSubmitted,
  );
}
