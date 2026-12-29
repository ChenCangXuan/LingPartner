part of 'month_view.dart';

String _monthWeekday(DateTime date) =>
    const ['周一', '周二', '周三', '周四', '周五', '周六', '周日'][date.weekday - 1];

bool _monthLargeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(PartnerTypography.bodySmall) >
    PartnerTypography.bodyLarge;

class _MonthFilterBand extends StatelessWidget {
  const _MonthFilterBand({
    required this.group,
    required this.highOnly,
    required this.allCount,
    required this.counts,
    required this.names,
    required this.colors,
    required this.categories,
    required this.selected,
    required this.onChanged,
  });

  final String? group;
  final bool highOnly;
  final int allCount;
  final Map<String, int> counts;
  final Map<String, String> names;
  final Map<String, Color> colors;
  final List<String> categories;
  final String? selected;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final large = _monthLargeText(context);
    final active = group != null || highOnly;
    final filterNames = [
      if (highOnly) '高优先级',
      if (group != null) names[group] ?? '其他',
    ];
    final groupIds = categories.where((id) => id.startsWith('group:'));
    AppOverflowMenuItem entry(String id) => AppOverflowMenuItem(
      label: names[id] ?? '其他',
      selected: id == group,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (colors[id] case final dot?) ...[
            _MonthGroupDot(color: dot),
            const SizedBox(width: AppSpacing.xs),
          ],
          Text('${counts[id]}', style: TextStyle(color: c.textSecondary)),
        ],
      ),
      onTap: () => onChanged(id),
    );
    final labels = {
      'all': '全部 $allCount',
      'pending': '待办 ${counts['pending']}',
      'completed': '已完成 ${counts['completed']}',
    };
    return Row(
      key: const ValueKey('month-filter-band'),
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (large)
          Expanded(
            child: Padding(
              padding: const EdgeInsetsDirectional.only(
                start: AppSpacing.pageMargin,
              ),
              child: _MonthLargeStatusMenu(
                allCount: allCount,
                pendingCount: counts['pending']!,
                completedCount: counts['completed']!,
                selected: selected,
                onChanged: onChanged,
              ),
            ),
          )
        else
          Expanded(
            child: AppSegmentedControl.single(
              key: const ValueKey('month-filter-status-scroll'),
              placement: SegmentedPlacement.sharedToolRow,
              selectedValue: selected ?? 'all',
              onValueChanged: (id) => onChanged(id == 'all' ? null : id),
              segments: [
                for (final entry in labels.entries)
                  SegmentItem<String>(
                    value: entry.key,
                    label: entry.value,
                    labelKey: ValueKey('month-filter-${entry.key}'),
                    tooltip: entry.key == 'all' && selected != null
                        ? '清除状态筛选'
                        : null,
                  ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsetsDirectional.only(end: AppSpacing.xs),
          child: AppOverflowMenu(
            key: const ValueKey('month-filter-groups'),
            tooltip: active ? '筛选，当前${filterNames.join('、')}' : '筛选',
            items: [
              AppOverflowMenuItem(
                label: '仅高优先级',
                selected: highOnly,
                onTap: () => onChanged('high'),
              ),
              if (categories.isNotEmpty) ...[
                AppOverflowMenuItem(
                  label: '全部清单',
                  dividerBefore: true,
                  selected: group == null,
                  onTap: () => onChanged('ungroup'),
                ),
                for (final id in categories)
                  if (!id.startsWith('group:')) entry(id),
                if (groupIds.isNotEmpty)
                  AppOverflowMenuItem(
                    label: '按分组',
                    children: groupIds.map(entry).toList(),
                  ),
              ],
              if (active)
                AppOverflowMenuItem(
                  label: '清除筛选',
                  dividerBefore: true,
                  onTap: () => onChanged('clearFilters'),
                ),
            ],
            child: SizedBox.square(
              dimension: PartnerTheme.sizeTouchTarget,
              child: Icon(
                AppIcons.filter,
                color: active ? c.statusInfo : c.textSecondary,
                size: AppIconSize.lg,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _MonthGroupDot extends StatelessWidget {
  const _MonthGroupDot({required this.color});
  final Color color;
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    child: const SizedBox.square(dimension: AppSpacing.s1_5),
  );
}

/// Larger text keeps complete monthly counts, rather than exposing a
/// clipped last digit at the edge of a horizontal list.
class _MonthLargeStatusMenu extends StatelessWidget {
  const _MonthLargeStatusMenu({
    required this.allCount,
    required this.pendingCount,
    required this.completedCount,
    required this.selected,
    required this.onChanged,
  });

  final int allCount;
  final int pendingCount;
  final int completedCount;
  final String? selected;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final labels = <String?, String>{
      null: '全部 $allCount',
      'pending': '待办 $pendingCount',
      'completed': '已完成 $completedCount',
    };
    final label = labels[selected] ?? '状态';
    return AppOverflowMenu(
      key: const ValueKey('month-filter-status-menu'),
      tooltip: '按状态筛选，当前 $label',
      items: [
        for (final id in labels.keys)
          AppOverflowMenuItem(
            label: labels[id]!,
            selected: id == selected,
            onTap: () => onChanged(id),
          ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  style: PartnerTypography.cardTitle(
                    c,
                    size: PartnerTypography.label,
                    weight: FontWeight.w600,
                    color: c.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Icon(
                AppIcons.chevronDown,
                size: AppIconSize.sm,
                color: c.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MonthAgendaHeading extends StatelessWidget {
  const _MonthAgendaHeading({
    required this.focus,
    required this.today,
    required this.allDates,
    required this.filterName,
    required this.group,
    required this.groupColor,
    required this.count,
    this.onChangeScope,
  });

  final DateTime focus;
  final DateTime today;
  final bool allDates;
  final String? filterName;
  final bool group;
  final Color? groupColor;
  final int count;
  final VoidCallback? onChangeScope;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final day = allDates ? '${focus.month}月议程' : '${focus.month}月${focus.day}日';
    final subtitle = [
      if (!allDates) ...[
        if (DateUtils.isSameDay(focus, today)) '今天' else _monthWeekday(focus),
        ...HolidayUtils.names(focus),
      ],
    ];
    final headerLabel = [day, ...subtitle, ?filterName, '$count 件'].join(' · ');
    final secondary = TextStyle(
      fontSize: PartnerTypography.caption,
      color: c.textSecondary,
    );
    final title = Text(
      day,
      key: const ValueKey('month-agenda-scope'),
      style: PartnerTypography.cardTitle(
        c,
        size: PartnerTypography.bodyLarge,
        weight: FontWeight.w600,
      ),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: PartnerTheme.sizeTouchTarget,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Semantics(
                  key: const ValueKey('month-agenda-heading'),
                  header: true,
                  label: headerLabel,
                  excludeSemantics: true,
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.sm,
                    children: [
                      title,
                      if (subtitle.isNotEmpty)
                        Text(subtitle.join(' · '), style: secondary),
                    ],
                  ),
                ),
                if (filterName != null)
                  ExcludeSemantics(
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.sm,
                      children: [
                        if (filterName != null)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (group && groupColor != null) ...[
                                _MonthGroupDot(color: groupColor!),
                                const SizedBox(width: AppSpacing.xs),
                              ],
                              Flexible(
                                child: Text(
                                  filterName!,
                                  key: group
                                      ? const ValueKey(
                                          'month-selected-full-group',
                                        )
                                      : null,
                                  style: secondary,
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          if (onChangeScope != null) ...[
            const SizedBox(width: AppSpacing.sm),
            AppTapTarget(
              key: const ValueKey('month-scope-toggle'),
              onTap: onChangeScope,
              child: SizedBox(
                height: PartnerTheme.sizeTouchTarget,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (allDates) ...[
                      Icon(
                        AppIcons.chevronLeft,
                        size: AppIconSize.sm,
                        color: c.primaryText,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                    ],
                    Text(
                      allDates ? '回${focus.day}日' : '看全月',
                      style: PartnerTypography.cardTitle(
                        c,
                        size: PartnerTypography.bodySmall,
                        weight: FontWeight.w600,
                        color: c.primaryText,
                      ),
                    ),
                    if (!allDates) ...[
                      const SizedBox(width: AppSpacing.xs),
                      Icon(
                        AppIcons.chevronRight,
                        size: AppIconSize.sm,
                        color: c.primaryText,
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

typedef _MonthRow = ({DateTime day, Task task});

class _MonthAgendaList extends StatelessWidget {
  const _MonthAgendaList({
    super.key,
    required this.rows,
    required this.showDates,
    required this.today,
    required this.selectDate,
  });
  final List<_MonthRow> rows;
  final bool showDates;
  final DateTime today;
  final ValueChanged<DateTime> selectDate;

  @override
  Widget build(BuildContext context) => ListView.builder(
    key: const ValueKey('month-agenda-items'),
    padding: const EdgeInsets.only(bottom: AppSpacing.sm),
    itemCount: rows.length,
    itemBuilder: (context, i) {
      final row = rows[i];
      final task = CalendarTaskChip(
        key: ValueKey('task_${row.task.id}'),
        task: row.task,
      );
      if (!showDates) return task;
      final newDay = i == 0 || row.day != rows[i - 1].day;
      final label = newDay
          ? _MonthAgendaDate(
              date: row.day,
              today: today,
              onTap: () => selectDate(row.day),
            )
          : null;
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: i != 0 && newDay
                  ? context.tokenColors.dividerSubtle
                  : Colors.transparent,
              width: AppSpacing.dividerWidth,
            ),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(width: AppSpacing.space12, child: label),
            Expanded(child: task),
          ],
        ),
      );
    },
  );
}

class _MonthAgendaDate extends StatelessWidget {
  const _MonthAgendaDate({
    required this.date,
    required this.today,
    required this.onTap,
  });
  final DateTime date;
  final DateTime today;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final isToday = DateUtils.isSameDay(date, today);
    final text = Text(
      '${date.month}/${date.day}',
      style: PartnerTypography.monoNum(
        isToday ? c.statusInfo : c.textPrimary,
        size: PartnerTypography.bodyMedium,
        weight: FontWeight.w600,
      ),
    );
    final week = Text(
      isToday ? '今天' : _monthWeekday(date),
      style: TextStyle(
        fontSize: PartnerTypography.tiny,
        color: c.textSecondary,
      ),
    );
    return Semantics(
      header: true,
      child: AppTapTarget(
        key: ValueKey(('agenda-heading', date)),
        onTap: onTap,
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [text, week],
          ),
        ),
      ),
    );
  }
}
