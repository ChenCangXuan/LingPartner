import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../widgets/common/calendar_year_overview.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart';
import '../providers/calendar_providers.dart';
import '../providers/calendar_settings_provider.dart';
import '../utils/calendar_utils.dart';
import '../widgets/calendar_period.dart';
import '../widgets/calendar_pager.dart';

/// 展示任务总量，不把已完成和未排期的完成记录误标为待办。
class YearView extends ConsumerWidget {
  const YearView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return CalendarPager(
      view: CalendarViewType.year,
      builder: (date) => Consumer(
        builder: (context, ref, _) => _year(context, ref, date.year),
      ),
    );
  }

  Widget _year(BuildContext context, WidgetRef ref, int year) {
    final today = ref.watch(logicalTodayProvider);
    final first = ref.watch(calendarSettingsProvider).firstDayOfWeek;
    final controller = ref.read(calendarFocusDateProvider.notifier);
    void open(DateTime date) {
      controller.jumpTo(date);
      ref
          .read(calendarViewTypeProvider.notifier)
          .switchView(CalendarViewType.month);
    }

    return CalendarPeriod(
      keepGrid: true,
      start: DateTime(year),
      end: DateTime(year, 12, 31),
      builder: (tasks) {
        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
            vertical: AppSpacing.xs,
          ),
          child: CalendarYearOverview(
            year: year,
            today: today,
            firstDayOfWeek: first,
            daily: buildTaskDateCounts(tasks),
            open: open,
          ),
        );
      },
    );
  }
}
