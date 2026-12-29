part of 'checklist_tree_row.dart';

class _ChecklistReadMetadata {
  const _ChecklistReadMetadata({
    required this.leadingStatus,
    required this.schedule,
    required this.emphasisStart,
    required this.overdue,
    required this.priority,
    required this.recurrence,
  });

  final String? leadingStatus;
  final String schedule, priority;
  final bool overdue;
  final int emphasisStart;
  final String? recurrence;

  String get label => [
    ?leadingStatus,
    schedule,
    if (priority.isNotEmpty) priority,
    ?recurrence,
  ].where((item) => item.isNotEmpty).join(' · ');
}

/// One line of natural language instead of a tray of status pills.
/// Never inherit the parent's date, priority, group label or completion.
_ChecklistReadMetadata _checklistMetadata(
  Task task,
  DateTime today,
  DateTime now, {
  bool? isOverdue,
  bool includeDate = true,
  bool showUnscheduled = true,
}) {
  final start = task.dueDate?.toLocal(), end = task.plannedEnd?.toLocal();
  final complete = task.status == 'completed';
  String date(DateTime d) => d.year == today.year
      ? '${d.month}/${d.day}'
      : '${d.year}/${d.month}/${d.day}';
  final String schedule;
  var emphasisStart = 0;
  var overdue = false;
  if (start == null) {
    schedule = showUnscheduled ? '未排期' : '';
  } else {
    final day = DateUtils.dateOnly(start);
    final marker = DateUtils.dateOnly(today);
    final past =
        isOverdue ??
        (task.startTime == null ? day.isBefore(marker) : start.isBefore(now));
    final imminent =
        !complete &&
        !past &&
        task.startTime != null &&
        start.isAfter(now) &&
        !start.isAfter(now.add(const Duration(hours: 12)));
    overdue = !complete && past;
    final prefix = imminent ? '临近 ' : '';
    final calendar = DateUtils.isSameDay(start, marker)
        ? '今天'
        : DateUtils.isSameDay(start, DateUtils.addDaysToDate(marker, 1))
        ? '明天'
        : date(start);
    var clock = task.startTime ?? '';
    if (task.startTime != null && end != null && end.isAfter(start)) {
      final suffix = DateUtils.isSameDay(end, start)
          ? ''
          : DateUtils.isSameDay(end, DateUtils.addDaysToDate(start, 1))
          ? '次日'
          : date(end);
      clock += '–$suffix${task.endTime ?? "00:00"}';
    }
    final body = [
      if (includeDate) calendar,
      if (clock.isNotEmpty) clock,
    ].join(' ');
    schedule = body.isEmpty ? '' : '$prefix$body';
    emphasisStart = overdue && includeDate ? calendar.length : prefix.length;
  }
  final priority = task.priority == 'high' ? '高' : '';
  return _ChecklistReadMetadata(
    overdue: overdue,
    leadingStatus: complete ? '已完成' : null,
    schedule: schedule,
    emphasisStart: emphasisStart,
    priority: priority,
    recurrence: Recurrence.tryParse(task.recurrence)?.frequencyLabel,
  );
}

/// Match the real Text's inherited styling when deciding which lane fits.
TextPainter _checklistReadingPainter(
  BuildContext context,
  TextSpan span,
  TextStyle style,
) {
  final defaults = DefaultTextStyle.of(context);
  var effective = defaults.style.merge(style);
  if (MediaQuery.boldTextOf(context)) {
    effective = effective.merge(const TextStyle(fontWeight: FontWeight.bold));
  }
  return TextPainter(
    text: TextSpan(style: effective, children: [span]),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.maybeLocaleOf(context),
    textWidthBasis: defaults.textWidthBasis,
  );
}

/// The dot belongs to a measured, single-line clock/priority item. Other
/// details wrap as separate items, including a real name that contains a dot.
Widget _outlineSchedule(
  _ChecklistReadMetadata metadata,
  TextStyle helper, {
  required Color danger,
  required bool datePresent,
  required String? rootGroup,
}) {
  final highStyle = helper.copyWith(color: danger, fontWeight: FontWeight.w600);
  final schedule = <InlineSpan>[
    if (metadata.emphasisStart > 0)
      TextSpan(
        text: metadata.schedule.substring(0, metadata.emphasisStart),
        style: helper.copyWith(
          fontWeight: FontWeight.w500,
          color: metadata.overdue ? danger : null,
        ),
      ),
    TextSpan(
      text: metadata.schedule.substring(metadata.emphasisStart),
      style: datePresent
          ? helper.copyWith(fontWeight: FontWeight.w500)
          : helper,
    ),
  ];
  final grouped = TextSpan(
    style: helper,
    children: [
      ...schedule,
      if (metadata.schedule.isNotEmpty) const TextSpan(text: '\u00a0·\u00a0'),
      TextSpan(text: metadata.priority, style: highStyle),
    ],
  );
  return LayoutBuilder(
    builder: (context, constraints) {
      var keepsPriority = false;
      if (metadata.priority.isNotEmpty) {
        final measure = _checklistReadingPainter(context, grouped, helper)
          ..layout();
        keepsPriority = measure.width.ceil() <= constraints.maxWidth;
        measure.dispose();
      }
      return Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.half,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (metadata.leadingStatus case final status?)
            Text(status, style: helper),
          if (keepsPriority)
            IntrinsicWidth(
              stepWidth: AppSpacing.hairline,
              child: Text.rich(grouped, style: helper, softWrap: false),
            )
          else
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.half,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (metadata.schedule.isNotEmpty)
                  Text.rich(TextSpan(children: schedule), style: helper),
                if (metadata.priority.isNotEmpty)
                  Text(metadata.priority, style: highStyle),
              ],
            ),
          if (metadata.recurrence case final rule?) Text(rule, style: helper),
          if (rootGroup != null) Text(rootGroup, style: helper),
        ],
      );
    },
  );
}

/// 读屏一次描述正文。展开和勾选各自使用独立的触摸区。
class _ChecklistReadingActions {
  const _ChecklistReadingActions({
    required this.taskId,
    required this.label,
    required this.verticalPadding,
    required this.open,
    required this.choose,
    required this.dragEligible,
  });

  final int taskId;
  final bool dragEligible;
  final VoidCallback open, choose;
  final String label;
  final double verticalPadding;
  void _longPress() {
    HapticFeedback.mediumImpact();
    if (!dragEligible) choose();
  }

  Widget wrap(Widget child) {
    final area = InkWell(
      excludeFromSemantics: true,
      key: ValueKey('checklist.open.$taskId'),
      onTap: open,
      onLongPress: _longPress,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: verticalPadding),
          child: child,
        ),
      ),
    );
    return Semantics(
      container: true,
      button: true,
      label: label,
      onTap: open,
      onLongPress: choose,
      child: area,
    );
  }
}

/// The visible date lane, kept separate from the secondary time text.
Widget _outlineDateColumn({
  required int taskId,
  required DateTime? date,
  required double dateWidth,
  required double verticalPadding,
  required TextStyle mainStyle,
  required TextStyle helper,
  required bool repeatedDate,
  required bool isToday,
  required Color foreground,
}) => ExcludeSemantics(
  child: SizedBox(
    key: ValueKey('checklist.date.$taskId'),
    width: dateWidth,
    child: Padding(
      padding: EdgeInsets.only(top: verticalPadding + AppSpacing.hairline),
      child: date == null
          ? const UnscheduledDateMark()
          : repeatedDate
          ? Text(
              '${date.day}',
              style: helper.copyWith(
                fontWeight: FontWeight.w500,
                color: foreground,
                decoration: mainStyle.decoration,
              ),
            )
          : DayIndex(
              date: date,
              layout: DayIndexLayout.checklist,
              isToday: isToday,
              foreground: foreground,
              decoration: mainStyle.decoration,
              caption: DayIndex.weekday(date),
              captionStyle: helper,
            ),
    ),
  ),
);
