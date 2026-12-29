part of 'desktop_personal_page.dart';

enum _Scale {
  day('日'),
  three('三日'),
  week('周'),
  month('月'),
  year('年');

  const _Scale(this.label);
  final String label;
}

extension _Calendar on _PersonalState {
  void _chooseDay(DateTime day, {_Scale? scale}) => _update(() {
    _weekDirection = day.isBefore(_focus) ? -1 : 1;
    _focus = _date(day);
    _scale = scale ?? _scale;
    _detail = null;
  });

  void _step(int by) {
    final d = _focus;
    if (_scale == _Scale.month || _scale == _Scale.year) {
      final month = d.month + by * (_scale == _Scale.month ? 1 : 12);
      final last = DateTime(d.year, month + 1, 0);
      _chooseDay(DateTime(last.year, last.month, math.min(last.day, d.day)));
      return;
    }
    _chooseDay(
      _add(
        d,
        by *
            switch (_scale) {
              _Scale.day => 1,
              _Scale.three => 3,
              _ => 7,
            },
      ),
    );
  }

  List<TaskRow> _on(DateTime date) {
    final tomorrow = _add(date, 1);
    return _data.tasks.values.where((t) {
      final start = t.plannedStart;
      return start != null &&
          start.isBefore(tomorrow) &&
          !(t.plannedEnd ?? start).isBefore(date);
    }).toList()..sort((a, b) {
      final byStart = compareCalendarSlots(
        a.plannedStart!,
        a.plannedEnd,
        b.plannedStart!,
        b.plannedEnd,
      );
      return byStart == 0 ? a.id.compareTo(b.id) : byStart;
    });
  }

  Widget _calendarDirectory({VoidCallback? close}) => PartnerDirectory(
    title: '日历',
    onClose: close,
    items: [
      DirectoryAction('添加提醒', AppIcons.calendarPlus, () => _edit()),
      DirectoryAction('回到今天', AppIcons.calendarCheck, () => _chooseDay(_today)),
      DirectoryAction('定位日期', AppIcons.calendarRange, () async {
        final result = await _pick(_focus);
        if (mounted && result != null) _chooseDay(result);
      }),
      for (final scale in _Scale.values)
        DirectoryAction(
          scale.label,
          AppIcons.calendar,
          () => _chooseDay(_focus, scale: scale),
          group: '日历视图',
          selected: _scale == scale,
        ),
    ],
  );

  Widget _calendar({required bool hasDirectory}) => LayoutBuilder(
    builder: (_, box) {
      final compact = box.maxWidth < 690;
      final side = box.maxWidth >= 900 && _scale != _Scale.week;
      final d = _focus;
      final monthButton = AppButton(
        variant: AppButtonVariant.neutralText,
        size: compact ? AppButtonSize.medium : AppButtonSize.large,
        label: _scale == _Scale.year ? '${d.year}年' : '${d.year}年${d.month}月',
        onPressed: () async {
          final next = await _pick(d);
          if (next != null && mounted) _chooseDay(next);
        },
      );
      final picker = AppSegmentedControl.singleValue<_Scale>(
        segments: [
          for (final value in _Scale.values)
            SegmentItem(value: value, label: value.label),
        ],
        selectedValue: _scale,
        onValueChanged: (v) => _update(() => _scale = v),
        placement: SegmentedPlacement.calendarScale,
      );
      final board = switch (_scale) {
        _Scale.year => _year(),
        _Scale.month => _month(),
        _Scale.week => _week(),
        _ => _timeline(),
      };
      return Padding(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? AppSpacing.s2_5 : AppSpacing.xl,
        ),
        child: Column(
          children: [
            const SizedBox(height: AppSpacing.s1_5),
            Row(
              children: [
                _icon('上一段', AppIcons.chevronLeft, () => _step(-1)),
                if (compact) Flexible(child: monthButton) else monthButton,
                _icon('下一段', AppIcons.chevronRight, () => _step(1)),
                if (hasDirectory) ...[
                  const Spacer(),
                  Text(
                    '${_scale.label}视图',
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: context.tokenColors.textSecondary),
                  ),
                ] else ...[
                  AppButton(
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    label: '今天',
                    onPressed: () => _chooseDay(_today),
                  ),
                  if (compact)
                    _icon('新建待办', AppIcons.add, () => _edit())
                  else ...[
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: _Scale.values.length * AppSpacing.space16,
                          ),
                          child: picker,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.buttonGap),
                    AppButton(label: '新建待办', onPressed: () => _edit()),
                  ],
                ],
              ],
            ),
            if (compact && !hasDirectory) picker,
            const SizedBox(height: AppSpacing.sm),
            Expanded(
              child: _scale == _Scale.year && box.maxWidth < 1140
                  ? _yearWithFocus(board)
                  : side
                  ? Row(
                      children: [
                        Expanded(
                          flex: _scale == _Scale.year ? 3 : 2,
                          child: board,
                        ),
                        const SizedBox(width: AppSpacing.lg),
                        _line(),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(left: AppSpacing.lg),
                            child: _dayList(),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      children: [
                        Expanded(
                          flex: _scale == _Scale.week ? 5 : 6,
                          child: board,
                        ),
                        Divider(height: AppSpacing.md, color: _rule),
                        Expanded(flex: 4, child: _dayList()),
                      ],
                    ),
            ),
          ],
        ),
      );
    },
  );

  Widget _dayList() {
    final tasks = _on(_focus);
    return Column(
      children: [
        Row(
          children: [
            Text(
              '${_monthDay(_focus)}  ${_weekday(_focus)}',
              style: Theme.of(context).textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(width: AppSpacing.s2_5),
            Text('${tasks.length} 项', style: _small),
            const Spacer(),
            _icon('添加当天安排', AppIcons.calendarPlus, () => _edit()),
          ],
        ),
        Expanded(
          child: tasks.isEmpty
              ? _empty(calendar: true)
              : ListView.separated(
                  primary: false,
                  key: ValueKey(_focus),
                  itemCount: tasks.length,
                  itemBuilder: (_, i) => _calendarAgendaEntry(tasks[i]),
                  separatorBuilder: (_, i) => Divider(
                    indent:
                        DesktopPersonalMetrics.dateLane +
                        DesktopPersonalMetrics.titleGap,
                    height: AppSpacing.hairline,
                    color: _rule,
                  ),
                ),
        ),
      ],
    );
  }

  Widget _cell(
    DateTime day, {
    bool week = false,
    bool dense = false,
    double? inset,
  }) {
    final today = day == _today;
    final radius = week
        ? BorderRadius.zero
        : BorderRadius.circular(context.shape.selectionRadius);
    final selected = day == _focus;
    final items = _on(day);
    final stamp = '${day.year}-${day.month}-${day.day}';
    final color = !week && day.month != _focus.month
        ? CalendarTokens.of(context).cellNonMonthTextColor
        : today
        ? context.tokenColors.statusInfo
        : _colors.onSurface;
    return Material(
      key: ValueKey('calendar-cell-$stamp'),
      color: selected ? context.tokenColors.primaryTint2 : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        onTap: () => _chooseDay(day),
        borderRadius: radius,
        child: Padding(
          padding: EdgeInsets.all(
            inset ?? (dense ? AppSpacing.half : AppSpacing.sm),
          ),
          child: Column(
            crossAxisAlignment: dense
                ? CrossAxisAlignment.center
                : CrossAxisAlignment.start,
            children: [
              if (week) Text(_weekday(day), style: _small),
              Row(
                mainAxisAlignment: week
                    ? MainAxisAlignment.start
                    : MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Stack(
                      alignment: Alignment.bottomCenter,
                      children: [
                        Text(
                          '${day.day}',
                          style: _number(
                            week
                                ? PartnerTypography.h1
                                : dense
                                ? PartnerTypography.titleMedium
                                : PartnerTypography.h3,
                            color,
                          ),
                        ),
                        if (today)
                          Positioned(
                            bottom: 0,
                            child: Container(
                              key: const ValueKey('calendar-today-underline'),
                              width: AppSpacing.md,
                              height: AppSpacing.half,
                              decoration: BoxDecoration(
                                color: context.tokenColors.statusInfo,
                                borderRadius: BorderRadius.circular(
                                  AppSpacing.half,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (dense && items.isNotEmpty)
                SizedBox.square(
                  dimension: CalendarTokens.of(context).taskDotSize,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _colors.primary,
                    ),
                  ),
                ),
              if (!dense) Expanded(child: _cellSchedule(day, items)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _cellSchedule(DateTime day, List<TaskRow> items) {
    if (items.isEmpty) return const SizedBox.shrink();
    final scaler = MediaQuery.textScalerOf(context);
    final defaults = DefaultTextStyle.of(context);
    final eventStyle = defaults.style.merge(
      _small.copyWith(fontSize: PartnerTypography.bodySmall),
    );
    final moreLineHeight =
        scaler.scale(PartnerTypography.caption) * (_small.height ?? 1.0);
    return LayoutBuilder(
      builder: (_, box) {
        final height = box.maxHeight;
        final width = box.maxWidth;
        if (!height.isFinite || height <= 0 || !width.isFinite || width <= 0) {
          return const SizedBox.shrink();
        }
        // Only measure the visible prefix; a busy day can contain hundreds
        // of tasks. Reserve the disclosure only when the last item won't fit.
        final heights = <double>[];
        var used = 0.0;
        for (final task in items) {
          final row = _cellEventHeight(
            task,
            width,
            eventStyle,
            scaler,
            defaults,
          );
          if (used + row > height) break;
          heights.add(row);
          used += row;
        }
        final more = heights.length < items.length;
        final footerHeight = math.min(moreLineHeight, height);
        if (more) {
          while (heights.isNotEmpty && used + footerHeight > height) {
            used -= heights.removeLast();
          }
        }
        final visible = heights.length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < visible; i++)
              SizedBox(height: heights[i], child: _event(items[i], day)),
            if (more)
              SizedBox(
                height: footerHeight,
                child: _more(day, items.length - visible),
              ),
          ],
        );
      },
    );
  }

  double _cellEventHeight(
    TaskRow task,
    double width,
    TextStyle style,
    TextScaler scaler,
    DefaultTextStyle defaults,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: task.title, style: style),
      maxLines: 2,
      textDirection: Directionality.of(context),
      textScaler: scaler,
      locale: Localizations.maybeLocaleOf(context),
      textWidthBasis: defaults.textWidthBasis,
      textHeightBehavior:
          defaults.textHeightBehavior ??
          DefaultTextHeightBehavior.maybeOf(context),
    )..layout(maxWidth: math.max(1.0, width - _timeWidth(width)));
    final height = painter.height + AppSpacing.xs * 2;
    painter.dispose();
    return height;
  }

  Widget _more(DateTime day, int remaining) {
    final stamp = '${day.year}-${day.month}-${day.day}';
    return InkWell(
      key: ValueKey('calendar-more-$stamp'),
      onTap: () => _chooseDay(day),
      borderRadius: BorderRadius.circular(context.shape.radiusXs),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          '还有 $remaining 项',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: _small.copyWith(
            color: _colors.primary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  double _timeWidth(double available) =>
      math.min(AppSpacing.space12, available * .40);

  Widget _event(TaskRow task, DateTime day) => InkWell(
    onTap: () {
      _chooseDay(day);
      _open(task);
    },
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: LayoutBuilder(
        builder: (_, box) {
          final label = task.plannedStart == null
              ? '未排期'
              : _time(task) == '全天'
              ? '全天'
              : _clock(task.plannedStart!);
          final style = _small.copyWith(
            fontSize: PartnerTypography.bodySmall,
            color: _done(task) ? _muted : _colors.onSurface,
          );
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: _timeWidth(box.maxWidth),
                child: Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.xs),
                  child: Align(
                    alignment: Alignment.topLeft,
                    heightFactor: 1,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        style: style.copyWith(
                          color: _muted,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Text(
                  task.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: style.copyWith(
                    decoration: _done(task) ? TextDecoration.lineThrough : null,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    ),
  );

  Widget _week() => LayoutBuilder(
    builder: (_, box) {
      final monday = LogicalDay.weekStartOf(_focus);
      final month = _add(monday, 3);
      final columns = box.maxWidth >= 624 ? 4 : 2;
      final rows = 8 ~/ columns;
      final dates = {for (final task in _data.tasks.values) ?_day(task)};
      final ink = context.tokenColors;
      final rowHeight = math.max(
        146.0,
        (box.maxHeight - AppSpacing.dividerWidth * (rows - 1)) / rows,
      );
      final inset = math
          .min(rowHeight * .08, box.maxWidth / columns * .06)
          .clamp(AppSpacing.md, AppSpacing.xl);
      Widget tile(Widget child) =>
          ColoredBox(color: ink.surfaceBase, child: child);
      return ColoredBox(
        key: const ValueKey('desktop.week.seams'),
        color: ink.dividerLine,
        child: GridView.count(
          padding: EdgeInsets.zero,
          primary: false,
          crossAxisCount: columns,
          crossAxisSpacing: AppSpacing.dividerWidth,
          mainAxisSpacing: AppSpacing.dividerWidth,
          mainAxisExtent: rowHeight,
          children: [
            tile(
              Padding(
                key: const ValueKey('desktop.week.indicator'),
                padding: EdgeInsets.all(inset),
                child: Column(
                  children: [
                    Text(
                      '${month.year}年${month.month}月',
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(color: ink.textPrimary),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Expanded(
                      child: MiniMonthCalendar(
                        month: month,
                        start: monday,
                        today: _today,
                        firstDayOfWeek: DateTime.monday,
                        onDateTap: _chooseDay,
                        taskDates: dates,
                        dateSize: rowHeight > 210
                            ? PartnerTypography.bodyMedium
                            : PartnerTypography.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            for (var index = 0; index < 7; index++)
              tile(
                ClipRect(
                  child: AnimatedSwitcher(
                    duration: MotionHelper.effectiveDuration(
                      context,
                      context.shape.pageTransition,
                    ),
                    layoutBuilder: (current, previous) => Stack(
                      fit: StackFit.expand,
                      children: [...previous, ?current],
                    ),
                    transitionBuilder: (child, animation) {
                      final key = child.key;
                      final past =
                          key is ValueKey<DateTime> &&
                          key.value.isBefore(monday);
                      final next =
                          key is ValueKey<DateTime> &&
                          key.value.isAfter(monday);
                      final sign = past
                          ? -1.0
                          : next
                          ? 1.0
                          : _weekDirection;
                      return SlideTransition(
                        position: Tween<Offset>(
                          begin: Offset(sign, 0),
                          end: Offset.zero,
                        ).animate(animation),
                        child: child,
                      );
                    },
                    child: KeyedSubtree(
                      key: ValueKey(monday),
                      child: _cell(
                        _add(monday, index),
                        week: true,
                        inset: inset,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    },
  );

  Widget _month() {
    final first = LogicalDay.weekStartOf(DateTime(_focus.year, _focus.month));
    final rows = CalendarMonthLayout(_focus, DateTime.monday).rows;
    return Column(
      children: [
        Row(
          key: const ValueKey('calendar.month.weekdays'),
          children: [
            for (var i = 0; i < 7; i++)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: Text(
                    _weekday(_add(first, i)),
                    style: _small,
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
          ],
        ),
        Divider(height: AppSpacing.hairline, color: _rule),
        Expanded(
          child: LayoutBuilder(
            builder: (_, box) {
              final dense = box.maxWidth < 500 || box.maxHeight < 400;
              return GridView.count(
                primary: false,
                crossAxisCount: 7,
                mainAxisSpacing: AppSpacing.half,
                crossAxisSpacing: AppSpacing.half,
                mainAxisExtent: math.max(
                  dense ? 38.0 : 60.0,
                  (box.maxHeight - (rows - 1) * AppSpacing.half) / rows,
                ),
                children: [
                  for (var i = 0; i < rows * 7; i++)
                    _cell(_add(first, i), dense: dense),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _yearWithFocus(Widget board) {
    final tasks = _on(_focus);
    if (tasks.isEmpty) return board;
    return Column(
      children: [
        Expanded(child: board),
        Divider(height: AppSpacing.sm, color: _rule),
        InkWell(
          onTap: () => _chooseDay(_focus, scale: _Scale.month),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Row(
              children: [
                Text(_monthDay(_focus), style: _small),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Text(
                    tasks.first.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text('${tasks.length} 项', style: _small),
                const SizedBox(width: AppSpacing.xs),
                const Icon(AppIcons.chevronRight, size: AppIconSize.sm),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _year() {
    final daily = <DateTime, int>{};
    for (final task in _data.tasks.values) {
      final date = _day(task);
      if (date != null && date.year == _focus.year) {
        daily.update(date, (value) => value + 1, ifAbsent: () => 1);
      }
    }
    return CalendarYearOverview(
      desktop: true,
      year: _focus.year,
      today: _today,
      firstDayOfWeek: DateTime.monday,
      daily: daily,
      open: (date) => _chooseDay(date, scale: _Scale.month),
    );
  }
}
