part of 'desktop_personal_page.dart';

extension _Timeline on _PersonalState {
  Widget _timelineDate(DateTime day) {
    final selected = day == _focus;
    final color = selected || day == _today
        ? context.tokenColors.primaryText
        : _muted;
    // 日期颜色表达今天和焦点日，只在当前列标题内覆盖文字按钮的前景色。
    final theme = Theme.of(context);
    return Semantics(
      selected: selected,
      child: Theme(
        data: theme.copyWith(
          extensions: [
            ...theme.extensions.values,
            context.tokenColors.copyWith(primaryText: color),
          ],
        ),
        child: AppButton(
          variant: AppButtonVariant.text,
          size: AppButtonSize.small,
          label: '${day.day}  ${_weekday(day)}${day == _today ? " · 今天" : ""}',
          onPressed: () => _chooseDay(day),
        ),
      ),
    );
  }

  Widget _timeline() {
    final tokens = CalendarTokens.of(context);
    final axisWidth = tokens.timeAxisWidth + tokens.timeAxisGap;
    final days = [
      for (var i = 0; i < (_scale == _Scale.day ? 1 : 3); i++) _add(_focus, i),
    ];
    final slots = <({DateTime day, int hour}), List<TaskRow>>{};
    for (final day in days) {
      for (final t in _on(day)) {
        final start = t.plannedStart!;
        final hour = start == day || start.isBefore(day) ? -1 : start.hour;
        (slots[(day: day, hour: hour)] ??= []).add(t);
      }
    }
    final firstHour = slots.keys.map((s) => s.hour).fold(8, math.min);
    return Column(
      children: [
        Row(
          children: [
            SizedBox(width: axisWidth),
            for (final day in days) Expanded(child: _timelineDate(day)),
          ],
        ),
        Expanded(
          child: _CalendarHours(
            key: ValueKey((_scale, _focus)),
            firstHour: firstHour,
            builder: (_, i) {
              final hour = i - 1;
              return Container(
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: _rule)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: axisWidth,
                      child: Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.s1_5),
                        child: Text(
                          hour < 0 ? '全天' : '${_two(hour)}:00',
                          style: _small,
                        ),
                      ),
                    ),
                    for (final day in days)
                      Expanded(
                        child: InkWell(
                          onTap: () => _edit(
                            at: DateTime(
                              day.year,
                              day.month,
                              day.day,
                              math.max(0, hour),
                            ),
                          ),
                          child: Container(
                            constraints: const BoxConstraints(
                              minHeight: AppSpacing.dateFieldRowHeight,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.xs,
                            ),
                            decoration: BoxDecoration(
                              border: Border(left: BorderSide(color: _rule)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final task
                                    in slots[(day: day, hour: hour)] ??
                                        const <TaskRow>[])
                                  _timelineEvent(task, day),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _timelineEvent(TaskRow task, DateTime date) {
    final ink = context.tokenColors;
    final done = _done(task);
    final radius = BorderRadius.circular(context.shape.radiusXs);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
      child: Material(
        color: done ? ink.surfaceSunken : ink.primaryTint1,
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          onTap: () {
            _chooseDay(date);
            _open(task);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.s1_5,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _time(task),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _small,
                ),
                Text(
                  task.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: done ? _muted : ink.textPrimary,
                    decoration: done ? TextDecoration.lineThrough : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 留一行上下文，清晨或全天有安排时从该条开始；换日期时才重新定位。
class _CalendarHours extends StatefulWidget {
  const _CalendarHours({
    super.key,
    required this.firstHour,
    required this.builder,
  });
  final int firstHour;
  final IndexedWidgetBuilder builder;
  @override
  State<_CalendarHours> createState() => _CalendarHoursState();
}

class _CalendarHoursState extends State<_CalendarHours> {
  late final scroll = ScrollController(
    keepScrollOffset: false,
    initialScrollOffset:
        math.max(0, widget.firstHour) * AppSpacing.dateFieldRowHeight,
  );
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView.builder(
    controller: scroll,
    primary: false,
    itemCount: 25,
    itemBuilder: widget.builder,
  );
}
