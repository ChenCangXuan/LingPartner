part of 'partner_desktop_tasks_page.dart';

String _titleOf(TaskRow task) =>
    task.title.trim().isEmpty ? '未命名待办' : task.title;

String _shortDate(DateTime day) =>
    '${day.year == _today.year ? '' : '${day.year}年'}${day.month}月${day.day}日';

String _schedule(TaskRow task, {bool includeDate = false, DateTime? day}) {
  final start = task.plannedStart?.toLocal();
  if (start == null) return '未定时间';
  final end = task.plannedEnd?.toLocal();
  final date = includeDate || day != null && !DateUtils.isSameDay(start, day)
      ? '${_shortDate(start)} '
      : '';
  final from = _midnight(start) ? '全天' : _clock(start);
  if (end == null || !end.isAfter(start)) return '$date$from';
  final sameDay = DateUtils.isSameDay(start, end);
  final to = sameDay ? '' : _shortDate(end);
  if (_midnight(start) && _midnight(end)) {
    return '$date$from 至 $to';
  }
  return '$date$from–$to${sameDay ? '' : ' '}${_clock(end)}';
}

String _location(PersonalSnapshot view, TaskRow task) {
  final parent = view.tasks[task.parentTaskId];
  if (parent != null) return '上级 · ${_titleOf(parent)}';
  if (task.parentTaskId != null) return '上级待办未显示';
  return view.path(task);
}

typedef _Line = ({TaskRow task, int depth, int root});

/// 沿电脑提供的同级顺序展开，计数始终基于完整快照。
List<_Line> _outline(PersonalSnapshot view, Set<int> folded) {
  final result = <_Line>[];
  final seen = <int>{};
  void visit(TaskRow root) {
    final pending = [(task: root, depth: 0)];
    while (pending.isNotEmpty) {
      final line = pending.removeLast();
      if (!seen.add(line.task.id)) continue;
      if (line.depth >= 0) {
        result.add((task: line.task, depth: line.depth, root: root.id));
      }
      final children = view.children[line.task.id];
      if (children == null) continue;
      final depth = line.depth < 0 || folded.contains(line.task.id)
          ? -1
          : line.depth + 1;
      for (final child in children.reversed) {
        pending.add((task: child, depth: depth));
      }
    }
  }

  for (final root in view.children[null] ?? const <TaskRow>[]) {
    visit(root);
  }
  // 缺少上级或数据成环时仍可看到这些待办，不重复展开已折叠的分支。
  for (final task in view.tasks.values) {
    if (task.parentTaskId != null &&
        !view.tasks.containsKey(task.parentTaskId)) {
      visit(task);
    }
  }
  for (final task in view.tasks.values) {
    if (!seen.contains(task.id)) visit(task);
  }
  return result;
}

List<TaskRow> _scheduled(PersonalSnapshot view, DateTime day) {
  final tomorrow = _shift(day, 1);
  final tasks = view.tasks.values.where((task) {
    final start = task.plannedStart?.toLocal();
    if (start == null || !start.isBefore(tomorrow)) return false;
    if (!start.isBefore(day)) return true;
    final end = task.plannedEnd?.toLocal();
    if (end == null) return false;
    // 全天跨日区间包含结束日期，时段恰在次日零点结束则不占次日。
    return end.isAfter(day) || _midnight(start) && end == day;
  }).toList();
  tasks.sort((a, b) {
    final order = a.plannedStart!.compareTo(b.plannedStart!);
    if (order != 0) return order;
    final sibling = a.siblingOrder.compareTo(b.siblingOrder);
    return sibling != 0 ? sibling : a.id.compareTo(b.id);
  });
  return tasks;
}

class _TaskList extends StatelessWidget {
  const _TaskList({
    required this.snapshot,
    required this.day,
    required this.threeDays,
    required this.folded,
    required this.onFold,
    required this.onOpen,
    required this.onComplete,
  });

  final PersonalSnapshot snapshot;
  final DateTime? day;
  final bool threeDays;
  final Set<int> folded;
  final ValueChanged<int> onFold;
  final ValueChanged<TaskRow>? onOpen, onComplete;

  @override
  Widget build(BuildContext context) {
    final first = day;
    if (first == null && snapshot.tasks.isEmpty) {
      return const AppEmptyState(
        icon: AppIcons.navChecklist,
        title: '电脑上还没有待办',
      );
    }
    if (first == null) {
      final outline = _outline(snapshot, folded);
      final withDates = {
        for (final line in outline)
          if (line.task.plannedStart != null) line.root,
      };
      return ListView.builder(
        key: const ValueKey('agenda.outline'),
        padding: const EdgeInsets.only(bottom: AppSpacing.section),
        itemCount: outline.length,
        itemBuilder: (context, index) {
          final line = outline[index];
          return _row(
            context,
            line.task,
            depth: line.depth,
            reserveDate: withDates.contains(line.root),
            divider: index > 0 && line.depth == 0,
          );
        },
      );
    }
    final lines = <WidgetBuilder>[];
    for (var d = 0; d < (threeDays ? 3 : 1); d++) {
      final date = _shift(first, d);
      final tasks = _scheduled(snapshot, date);
      lines.add((context) => _dayHeading(context, date));
      if (tasks.isEmpty) {
        lines.add(
          (_) => const Padding(
            padding: EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
              vertical: AppSpacing.sm,
            ),
            child: AppEmptyState(title: '这天没有安排', size: EmptyStateSize.inline),
          ),
        );
      }
      for (final (index, task) in tasks.indexed) {
        lines.add(
          (context) => _row(context, task, date: date, divider: index > 0),
        );
      }
    }
    return ListView.builder(
      key: ValueKey((day, threeDays)),
      padding: const EdgeInsets.only(bottom: AppSpacing.section),
      itemCount: lines.length,
      itemBuilder: (context, index) => lines[index](context),
    );
  }

  Widget _dayHeading(BuildContext context, DateTime date) {
    final ink = context.tokenColors;
    final today = DateUtils.isSameDay(date, _today);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.lg,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Semantics(
        header: true,
        child: DayIndex(
          date: date,
          layout: DayIndexLayout.week,
          foreground: today ? ink.primaryText : ink.textPrimary,
          caption:
              '${date.month}月 · ${DayIndex.weekday(date)}${today ? ' · 今天' : ''}',
          captionStyle: TextStyle(
            color: today ? ink.primaryText : ink.textSecondary,
            fontSize: PartnerTypography.bodyMedium,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    TaskRow task, {
    int depth = 0,
    bool reserveDate = false,
    DateTime? date,
    required bool divider,
  }) {
    final ink = context.tokenColors;
    final done = task.status == 'completed';
    final start = task.plannedStart?.toLocal();
    final children = snapshot.children[task.id] ?? const <TaskRow>[];
    final today = start != null && DateUtils.isSameDay(start, _today);
    final now = TestableClock.now();
    final overdue =
        !done &&
        (task.plannedEnd?.isBefore(now) ??
            isTaskDateOverdue(start, status: task.status, now: now));
    final title = _titleOf(task);
    final detail = [
      if (overdue) '逾期',
      if (date == null && start != null && start.year != _today.year)
        '${start.year}年',
      if (start != null || !reserveDate && depth > 0)
        _schedule(task, day: date),
      if (task.recurrence?.isNotEmpty == true) '重复',
      if (depth == 0) _location(snapshot, task),
    ].join(' · ');
    final helper = TextStyle(
      fontSize: PartnerTypography.bodySmall,
      color: overdue ? ink.statusError : ink.textSecondary,
      height: context.textTheme.bodySmall?.height,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    final body = TaskLineLayout(
      leading: !reserveDate
          ? null
          : start == null
          ? const SizedBox(
              width: ChecklistMetrics.dateLane + AppSpacing.sm,
              child: UnscheduledDateMark(),
            )
          : Padding(
              padding: const EdgeInsets.only(
                top: AppSpacing.half,
                right: AppSpacing.sm,
              ),
              child: SizedBox(
                width: ChecklistMetrics.dateLane,
                child: DayIndex(
                  date: start,
                  layout: DayIndexLayout.checklist,
                  foreground: today && !done
                      ? ink.primaryText
                      : ink.textSecondary,
                  isToday: today,
                  caption: '${start.month}月',
                  captionStyle: helper,
                ),
              ),
            ),
      title: Text(
        title,
        style: TextStyle(
          color: done ? ink.textSecondary : ink.textPrimary,
          fontSize: depth == 0
              ? PartnerTypography.bodyLarge
              : ChecklistMetrics.childTitle,
          fontWeight: depth == 0 && !done ? FontWeight.w600 : FontWeight.w500,
          height: context.textTheme.titleMedium?.height,
          decoration: done ? TextDecoration.lineThrough : null,
        ),
      ),
      details: detail.isEmpty
          ? null
          : Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                detail,
                maxLines: date != null && task.parentTaskId != null ? 1 : 2,
                overflow: TextOverflow.ellipsis,
                style: helper,
              ),
            ),
      disclosure: children.isEmpty || date != null
          ? null
          : TaskDisclosure(
              key: ValueKey('agenda.progress.${task.id}'),
              title: title,
              expanded: !folded.contains(task.id),
              onTap: () => onFold(task.id),
            ),
      trailing: date != null
          ? null
          : onComplete == null
          ? SizedBox.square(
              dimension: PartnerTheme.sizeTouchTarget,
              child: Icon(
                done ? AppIcons.checkCircle : AppIcons.chevronRight,
                size: AppIconSize.lg,
                color: ink.textSecondary,
                semanticLabel: done ? '已完成' : null,
              ),
            )
          : Semantics(
              checked: done,
              button: true,
              label: '${done ? '取消完成' : '完成'} $title',
              child: InkWell(
                key: ValueKey('agenda.tick.${task.id}'),
                customBorder: const CircleBorder(),
                onTap: () => onComplete!(task),
                child: SizedBox.square(
                  dimension: PartnerTheme.sizeTouchTarget,
                  child: Center(child: TaskCompletionMark(checked: done)),
                ),
              ),
            ),
    );
    final inset = AppSpacing.pageMargin + AppSpacing.lg * depth.clamp(0, 3);
    return Column(
      children: [
        if (divider)
          Divider(
            indent: AppSpacing.pageMargin,
            endIndent: AppSpacing.pageMargin,
            color: ink.dividerSubtle,
            height: AppSpacing.hairline,
            thickness: AppSpacing.dividerWidth,
          ),
        InkWell(
          onTap: onOpen == null ? null : () => onOpen!(task),
          child: Padding(
            padding: EdgeInsets.only(left: inset, right: AppSpacing.sm),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: depth == 0
                    ? null
                    : Border(
                        left: BorderSide(
                          color: ink.dividerLine,
                          width: AppSpacing.hairline,
                        ),
                      ),
              ),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  depth == 0 ? AppSpacing.none : AppSpacing.md,
                  depth == 0
                      ? ChecklistMetrics.outerPad
                      : ChecklistMetrics.childPad,
                  AppSpacing.none,
                  depth == 0
                      ? ChecklistMetrics.outerPad
                      : ChecklistMetrics.childPad,
                ),
                child: body,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
