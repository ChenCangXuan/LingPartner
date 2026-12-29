import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../core/time/testable_clock.dart';
import '../../../../core/accessibility/motion_helper.dart';
import '../../../../core/theme/palette/palette_slots.dart';
import './providers/calendar_providers.dart';
import './views/year_view.dart';
import './views/month_view.dart';
import './views/grid_week_view.dart';
import './views/three_day_view.dart';
import './views/day_view.dart';

class CalendarMultiView extends ConsumerStatefulWidget {
  const CalendarMultiView({super.key});

  @override
  ConsumerState<CalendarMultiView> createState() => _CalendarMultiViewState();
}

class _CalendarMultiViewState extends ConsumerState<CalendarMultiView>
    with WidgetsBindingObserver {
  Timer? _boundary;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshToday());
  }

  /// 只安排下一次生活日切换，离开前台就取消；恢复时补算，绝不定时轮询。
  void _refreshToday() {
    if (!mounted) return;
    _boundary?.cancel();
    final now = TestableClock.now();
    final settings = ref.read(logicalDaySettingsProvider);
    if (ref.read(logicalTodayProvider) !=
        LogicalDay.logicalTodayAt(now, settings)) {
      ref.invalidate(logicalTodayProvider);
    }
    final next = LogicalDay.nextBoundaryAt(
      now,
      dayStartHour: settings.effectiveStartHour,
    );
    _boundary = Timer(next.difference(now), _refreshToday);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshToday();
    } else {
      _boundary?.cancel();
    }
  }

  @override
  void dispose() {
    _boundary?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(logicalDaySettingsProvider, (_, _) => _refreshToday());
    final viewType = ref.watch(calendarViewTypeProvider);
    return Column(
      children: [
        Expanded(
          child: AnimatedSwitcher(
            duration: MotionHelper.effectiveDuration(
              context,
              PaletteShape.of(context).pageTransition,
            ),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeOutCubic,
            child: _buildView(viewType),
          ),
        ),
      ],
    );
  }

  Widget _buildView(CalendarViewType type) {
    switch (type) {
      case CalendarViewType.day:
        return const DayView(key: ValueKey('day'));
      case CalendarViewType.threeDay:
        return const ThreeDayView(key: ValueKey('threeDay'));
      case CalendarViewType.weekGrid:
        return const GridWeekView(key: ValueKey('weekGrid'));
      case CalendarViewType.month:
        return const MonthView(key: ValueKey('month'));
      case CalendarViewType.year:
        return const YearView(key: ValueKey('year'));
    }
  }
}
