part of 'desktop_personal_page.dart';

extension _Agenda on _PersonalState {
  String get _range => _data.lists[_list] ?? _scope.label;

  bool _inside(TaskRow t, _Scope scope, int? list) {
    final day = _day(t);
    return switch (scope) {
      _Scope.near =>
        day != null &&
            !day.isAfter(_add(_today, 2)) &&
            !(_done(t) && day.isBefore(_today)),
      _Scope.today => day == _today,
      _Scope.all => true,
      _Scope.done => _done(t),
      _Scope.inbox => t.listId == null,
      _Scope.list => t.listId == list,
    };
  }

  Widget _directory({BuildContext? popupContext}) {
    final radius = BorderRadius.circular(context.shape.listItemRadius);
    Widget item(_Scope scope, [int? id]) {
      final active = scope == _scope && id == _list;
      final count = _data.tasks.values
          .where(
            (t) => (scope == _Scope.done || !_done(t)) && _inside(t, scope, id),
          )
          .length;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
        child: Material(
          borderRadius: radius,
          color: active
              ? _colors.primary.withValues(alpha: .105)
              : Colors.transparent,
          child: InkWell(
            borderRadius: radius,
            onTap: () {
              if (popupContext != null) Navigator.pop(popupContext);
              _choose(scope, id);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.s2_5,
              ),
              child: Row(
                children: [
                  if (scope == _Scope.done)
                    Icon(
                      scope.icon,
                      size: AppIconSize.md,
                      color: active ? _colors.primary : _muted,
                    )
                  else
                    TaskDirectoryIcon(
                      switch (scope) {
                        _Scope.near => TaskDirectoryMark.three,
                        _Scope.today => TaskDirectoryMark.today,
                        _Scope.all => TaskDirectoryMark.all,
                        _Scope.inbox => TaskDirectoryMark.inbox,
                        _ => TaskDirectoryMark.folder,
                      },
                      size: AppIconSize.md,
                      color: active ? _colors.primary : _muted,
                    ),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Text(
                      _data.lists[id] ?? scope.label,
                      overflow: TextOverflow.ellipsis,
                      style: active
                          ? PartnerTypography.tabLabelSelected
                          : PartnerTypography.tabLabelUnselected,
                    ),
                  ),
                  if (count > 0) Text('$count', style: _small),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final items = <Widget>[
      if (popupContext == null)
        Padding(
          padding: const EdgeInsets.only(
            left: AppSpacing.md,
            top: AppSpacing.s0_75,
            bottom: AppSpacing.sm,
          ),
          child: Text('查看范围', style: _small),
        ),
      for (final s in _Scope.values.take(4)) item(s),
      const SizedBox(height: AppSpacing.lg),
      Row(
        children: [
          const SizedBox(width: AppSpacing.md),
          Expanded(child: Text('我的清单', style: _small)),
          _icon('新建清单', AppIcons.folderPlus, () {
            if (popupContext != null) Navigator.pop(popupContext);
            _folder();
          }),
        ],
      ),
      item(_Scope.inbox),
      for (final id in _data.lists.keys) item(_Scope.list, id),
    ];
    // 窄窗由中央弹窗负责滚动，常驻的侧栏独立滚动。
    if (popupContext != null) {
      return Column(mainAxisSize: MainAxisSize.min, children: items);
    }
    return ListView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.md,
        AppSpacing.space5,
      ),
      children: items,
    );
  }

  void _directoryButton(bool visible) {
    if (visible || !_sidebar) {
      _update(() => _sidebar = !visible);
      if (visible) return;
      final width = context.size?.width ?? 0;
      if (DesktopPersonalMetrics.fitsDirectory(
        width,
        withDetail: _detail != null,
      )) {
        return;
      }
    }
    AppCenterDialog.showBuilder<void>(
      context,
      builder: (dialogContext) => AppCenterDialog(
        title: '查看范围',
        formWidth: true,
        child: _directory(popupContext: dialogContext),
      ),
    );
  }

  String _section(TaskRow t) {
    if (_list != null) {
      return _data.groups[_data.rootOf(t).listGroupId]?.name ?? '未分组';
    }
    if (_scope == _Scope.done) return '已完成';
    final day = _day(t);
    if (day == null) return '未定日期';
    if (isTaskDateOverdue(t.plannedStart, status: t.status)) return '逾期';
    if (day == _today) return '今天';
    if (day == _add(_today, 1)) return '明天';
    if (day == _add(_today, 2)) return '后天';
    return '${day.year == _today.year ? "" : "${day.year}年"}${_monthDay(day)}  ${_weekday(day)}';
  }

  List<TaskRow> _roots() {
    final needle = _query.trim().toLowerCase();
    final matches = <int, TaskRow>{
      for (final t in _data.tasks.values)
        if (_inside(t, _scope, _list) &&
            (!_hideDone || _scope == _Scope.done || !_done(t)) &&
            (_group == null || _data.rootOf(t).listGroupId == _group) &&
            (needle.isEmpty ||
                '${t.title}\n${t.content}\n${_data.path(t)}'
                    .toLowerCase()
                    .contains(needle)))
          t.id: t,
    };
    bool hasAncestor(TaskRow t) {
      final seen = <int>{};
      while (t.parentTaskId != null && seen.add(t.id)) {
        if (matches.containsKey(t.parentTaskId)) return true;
        final p = _data.tasks[t.parentTaskId];
        if (p == null) break;
        t = p;
      }
      return false;
    }

    return matches.values.where((t) => !hasAncestor(t)).toList()..sort((a, b) {
      final at = a.plannedStart, bt = b.plannedStart;
      if (at == null && bt != null) return 1;
      if (at != null && bt == null) return -1;
      final diff = at?.compareTo(bt!) ?? 0;
      if (diff != 0) return diff;
      return a.id.compareTo(b.id);
    });
  }

  Future<void> _filterView() async {
    final pick = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '筛选与显示',
      formWidth: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_scope != _Scope.done)
            PartnerActionRow(
              title: _hideDone ? '显示已完成' : '隐藏已完成',
              icon: _hideDone ? AppIcons.observation : AppIcons.eyeOff,
              onTap: () => Navigator.of(context).pop('hide'),
            ),
          PartnerActionRow(
            title: '全部折叠',
            icon: AppIcons.chevronRight,
            onTap: () => Navigator.of(context).pop('fold'),
          ),
          PartnerActionRow(
            title: '全部展开',
            icon: AppIcons.chevronDown,
            onTap: () => Navigator.of(context).pop('expand'),
          ),
          PartnerActionRow(
            title: '刷新',
            icon: AppIcons.refresh,
            onTap: () => Navigator.of(context).pop('reload'),
          ),
        ],
      ),
    );
    if (pick == null || !mounted) return;
    if (pick == 'reload') {
      await _load();
      return;
    }
    _update(() {
      if (pick == 'hide') {
        _hideDone = !_hideDone;
        return;
      }
      _overview = false;
      _folded.clear();
      if (pick == 'fold') _folded.addAll(_data.children.keys.whereType<int>());
    });
  }

  Widget _agenda(bool side) {
    final roots = _roots();
    final sections = <String, List<TaskRow>>{};
    for (final t in roots) {
      (sections[_section(t)] ??= []).add(t);
    }
    final entries = <Widget>[];
    final visible = <int>{};
    final branches = <int, List<TaskRow>>{};
    List<TaskRow> children(TaskRow task) => branches.putIfAbsent(
      task.id,
      () => [
        for (final child in _data.children[task.id] ?? const <TaskRow>[])
          if (_scope == _Scope.done
              ? _done(child)
              : !_hideDone || !_done(child))
            child,
      ],
    );
    bool expanded(TaskRow task) =>
        _query.trim().isNotEmpty || (!_overview && !_folded.contains(task.id));
    int lastInBranch(TaskRow task) {
      final seen = <int>{};
      while (expanded(task) && seen.add(task.id) && children(task).isNotEmpty) {
        task = children(task).last;
      }
      return task.id;
    }

    void append(
      TaskRow t, {
      int depth = 0,
      TaskRow? parent,
      bool sibling = false,
      List<ChecklistAncestorStem> ancestors = const [],
    }) {
      if (!visible.add(t.id)) return;
      final direct = children(t);
      final opens = direct.isNotEmpty && expanded(t);
      final selected = _selected.contains(t.id);
      final scope = parent != null
          ? null
          : _list == null
          ? (_data.lists[t.listId])
          : _group == null
          ? (_data.groups[_data.rootOf(t).listGroupId]?.name)
          : null;
      void select() => _update(() {
        if (!_multi) {
          _multi = true;
          _detail = null;
        }
        if (!_selected.add(t.id)) _selected.remove(t.id);
      });
      entries.add(
        ChecklistTreeRow(
          key: ValueKey('personal-task-${t.id}'),
          task: t,
          today: _today,
          depth: depth,
          trueDepth: depth,
          parent: parent,
          hasVisibleParent: parent != null,
          active: _multi,
          selected: selected,
          highlighted: !_multi && _detail == t.id,
          completionTooltip: _multi
              ? (selected ? '取消选择' : '选择待办')
              : _done(t)
              ? '取消完成'
              : '完成待办',
          isOverdue: isTaskDateOverdue(t.plannedStart, status: t.status),
          rootGroup: scope,
          continuesStem: sibling || opens,
          opensBranch: opens,
          ancestorStems: ancestors,
          expanded: opens,
          open: () => _open(t),
          choose: select,
          toggle: () {
            if (_multi) {
              select();
            } else {
              _change((s) => s.complete(t, !_done(t)));
            }
          },
          expand: direct.isEmpty
              ? null
              : () => _update(() {
                  _overview = false;
                  if (opens) {
                    _folded.add(t.id);
                  } else {
                    _folded.remove(t.id);
                  }
                }),
        ),
      );
      if (!opens) return;
      final childStems = <ChecklistAncestorStem>[
        ...ancestors,
        if (parent != null)
          (depth: depth, endAt: sibling ? null : lastInBranch(t)),
      ];
      for (final child in direct) {
        append(
          child,
          depth: depth + 1,
          parent: t,
          sibling: child.id != direct.last.id,
          ancestors: childStems,
        );
      }
    }

    for (final section in sections.entries) {
      final danger = section.key == '逾期';
      entries.add(
        Padding(
          padding: const EdgeInsets.only(
            top: AppSpacing.xl,
            bottom: AppSpacing.s1_5,
            left: ChecklistMetrics.inset,
          ),
          child: Row(
            children: [
              Flexible(
                child: Text(
                  section.key,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.sectionTitle.copyWith(
                    color: danger ? _colors.error : _colors.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Text('${section.value.length}', style: _small),
            ],
          ),
        ),
      );
      for (final t in section.value) {
        if (t != section.value.first) {
          entries.add(
            Divider(
              indent: ChecklistMetrics.inset + ChecklistMetrics.dateLane,
              height: AppSpacing.hairline,
              color: _rule,
            ),
          );
        }
        append(t);
      }
    }
    return LayoutBuilder(
      builder: (_, box) {
        final tight = box.maxWidth < DesktopPersonalMetrics.compactToolbarWidth;
        return SizedBox(
          key: const ValueKey('personal.readable'),
          width: double.infinity,
          child: Column(
            children: [
              const SizedBox(height: AppSpacing.sm),
              if (_multi)
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '已选 ${_selected.length} 项',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    AppButton(
                      label: '全选',
                      variant: AppButtonVariant.text,
                      size: AppButtonSize.small,
                      onPressed: () => _update(() {
                        _selected
                          ..clear()
                          ..addAll(visible);
                      }),
                    ),
                    AppButton(
                      label: '取消',
                      variant: AppButtonVariant.neutralText,
                      size: AppButtonSize.small,
                      onPressed: () => _update(_resetSelection),
                    ),
                  ],
                )
              else
                Row(
                  children: [
                    if (!widget.windowControlsDirectory)
                      _icon(
                        side ? '收起目录' : '打开目录',
                        AppIcons.panelLeft,
                        () => _directoryButton(side),
                      ),
                    if (_searching) ...[
                      Expanded(
                        child: AppInput(
                          controller: _find,
                          focusNode: _searchFocus,
                          onChanged: (v) => _update(() => _query = v),
                          hint: '在$_range中搜索',
                          isDense: true,
                        ),
                      ),
                      _icon(
                        '关闭搜索',
                        AppIcons.close,
                        () => _update(_clearSearch),
                      ),
                    ] else ...[
                      Expanded(
                        child: Text(
                          _range,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      _icon('搜索待办', AppIcons.search, _search),
                      _icon(
                        '多选',
                        AppIcons.listChecks,
                        () => _update(() {
                          _detail = null;
                          _multi = true;
                        }),
                      ),
                      _icon('筛选与显示', AppIcons.filter, _filterView),
                      if (tight)
                        _icon('新建待办', AppIcons.add, () => _edit())
                      else
                        AppButton(onPressed: () => _edit(), label: '新建待办'),
                    ],
                  ],
                ),
              if (_list != null && !_multi)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final id in <int?>[
                        null,
                        ..._data.groups.keys.where(
                          (id) => _data.groups[id]?.list == _list,
                        ),
                      ])
                        Semantics(
                          selected: _group == id,
                          child: AppButton(
                            label: _data.groups[id]?.name ?? '全部分组',
                            size: AppButtonSize.small,
                            variant: _group == id
                                ? AppButtonVariant.text
                                : AppButtonVariant.neutralText,
                            onPressed: () => _update(() => _group = id),
                          ),
                        ),
                      _icon('新建分组', AppIcons.add, () => _folder(list: _list)),
                      AppButton(
                        variant: AppButtonVariant.text,
                        size: AppButtonSize.small,
                        onPressed: () => _update(() => _overview = !_overview),
                        label: _overview ? '查看步骤' : '主事项一览',
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: entries.isEmpty
                    ? _empty()
                    : ListView.builder(
                        primary: false,
                        key: PageStorageKey((
                          'personal',
                          _scope,
                          _list,
                          _group,
                        )),
                        padding: const EdgeInsets.only(bottom: AppSpacing.xxl),
                        itemCount: entries.length,
                        itemBuilder: (_, i) => entries[i],
                      ),
              ),
              if (_multi) _batch(),
            ],
          ),
        );
      },
    );
  }

  Widget _empty({bool calendar = false}) => Center(
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            !calendar && _query.isNotEmpty
                ? '没有匹配的待办'
                : calendar
                ? '这一天还没有安排'
                : _scope == _Scope.done
                ? '还没有已完成的待办'
                : '这里还没有待办',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: AppSpacing.s1_5),
          if (!calendar && _query.isNotEmpty)
            AppButton(
              variant: AppButtonVariant.neutralText,
              onPressed: () => _update(_clearSearch),
              label: '清除搜索',
            )
          else if (calendar || _scope != _Scope.done)
            AppButton(
              variant: AppButtonVariant.text,
              onPressed: () => _edit(),
              label: calendar ? '添加当天安排' : '写一件要做的事',
            ),
        ],
      ),
    ),
  );

  Widget _calendarAgendaEntry(TaskRow task) {
    final selected = _detail == task.id;
    final done = _done(task);
    final start = task.plannedStart;
    final end = task.plannedEnd;
    final danger = isTaskDateOverdue(start, status: task.status);
    final spanning = start != null && end != null && _date(start) != _date(end);
    final location = _data.lists[task.listId];
    final parent = _data.tasks[task.parentTaskId];
    final high = task.priority == 'high';
    final label = [
      if (spanning) _time(task),
      if (!Recurrence.isNone(task.recurrence)) '重复',
      ?location,
      if (parent != null) parent.title,
    ].join('  ·  ');
    final radius = BorderRadius.circular(context.shape.selectionRadius);
    return Material(
      key: ValueKey('personal-task-${task.id}'),
      color: selected ? context.tokenColors.primaryTint2 : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        borderRadius: radius,
        onTap: () => _open(task),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            vertical: ChecklistMetrics.outerPad,
          ),
          child: TaskLineLayout(
            leading: SizedBox(
              width:
                  DesktopPersonalMetrics.dateLane +
                  DesktopPersonalMetrics.titleGap,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    start == null
                        ? '未排期'
                        : _time(task) == '全天'
                        ? '全天'
                        : _clock(start),
                    style: context.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w500,
                      color: danger
                          ? _colors.error
                          : done
                          ? _muted
                          : _colors.onSurface,
                    ),
                  ),
                  if (end != null && !spanning)
                    Text(_clock(end), style: _small),
                ],
              ),
            ),
            title: Text(
              task.title,
              style: TextStyle(
                fontSize: PartnerTypography.bodyLarge,
                fontWeight: FontWeight.w500,
                height: AppSpacing.textLineHeightCompact,
                color: done ? _muted : _colors.onSurface,
                decoration: done ? TextDecoration.lineThrough : null,
              ),
            ),
            details: !high && label.isEmpty
                ? null
                : Text.rich(
                    TextSpan(
                      children: [
                        if (high)
                          TextSpan(
                            text: '高',
                            style: _small.copyWith(
                              color: _colors.error,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        if (high && label.isNotEmpty)
                          const TextSpan(text: '  ·  '),
                        TextSpan(text: label),
                      ],
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: _small,
                  ),
          ),
        ),
      ),
    );
  }

  Widget _batch() {
    final tasks = [for (final id in _selected) _data.tasks[id]!];
    Widget action(String text, VoidCallback run, {bool destructive = false}) =>
        AppButton(
          label: text,
          size: AppButtonSize.small,
          variant: destructive
              ? AppButtonVariant.neutralText
              : AppButtonVariant.text,
          onPressed: tasks.isEmpty ? null : run,
        );
    return Wrap(
      alignment: WrapAlignment.center,
      children: [
        action(
          '完成',
          () => _change((s) async {
            for (final t in tasks) {
              if (!_done(t)) await s.complete(t, true);
            }
          }),
        ),
        action('改期', () => _reschedule(tasks)),
        action('移动', () => _move(tasks)),
        action('交给伙伴', () => _share(tasks, true)),
        action('删除', () => _delete(tasks), destructive: true),
      ],
    );
  }
}
