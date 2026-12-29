import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/accessibility/motion_helper.dart';
import '../../../../../core/theme/palette/palette_slots.dart';
import '../providers/calendar_providers.dart';
import '../providers/calendar_settings_provider.dart';
import '../utils/calendar_utils.dart';

/// 保留相邻的两张实页。手指只改变位移，日期在松手确认后更新一次。
/// 格内纵滚、日期点击和任务长按由各自的识别器处理。
class CalendarPager extends ConsumerWidget {
  const CalendarPager({super.key, required this.view, required this.builder});
  final CalendarViewType view;
  final Widget Function(DateTime) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final first = ref.watch(
      calendarSettingsProvider.select((s) => s.firstDayOfWeek),
    );
    final focus = ref.watch(calendarFocusDateProvider);
    return _Pages(
      key: ValueKey((first, view)),
      fixedGrid: view == CalendarViewType.weekGrid,
      focus: focus,
      start: (date) => switch (view) {
        CalendarViewType.weekGrid => weekStartDate(date, firstDayOfWeek: first),
        CalendarViewType.month => DateTime(date.year, date.month),
        CalendarViewType.year => DateTime(date.year),
        _ => date,
      },
      neighbor: (direction) => stepCalendarDate(focus, view, direction),
      select: ref.read(calendarFocusDateProvider.notifier).jumpTo,
      builder: builder,
    );
  }
}

class _Pages extends StatefulWidget {
  const _Pages({
    super.key,
    required this.focus,
    required this.fixedGrid,
    required this.start,
    required this.neighbor,
    required this.select,
    required this.builder,
  });
  final DateTime focus;
  final bool fixedGrid;
  final DateTime Function(DateTime) start;
  final DateTime Function(int) neighbor;
  final ValueChanged<DateTime> select;
  final Widget Function(DateTime) builder;

  @override
  State<_Pages> createState() => _PagesState();
}

class _PagesState extends State<_Pages> with SingleTickerProviderStateMixin {
  late final _progress = AnimationController(vsync: this);
  late DateTime _base = widget.focus;
  DateTime? _other;
  double _distance = 0;
  int _side = 1;
  bool _cancelled = false;
  int get _reading => Directionality.of(context) == TextDirection.ltr ? 1 : -1;

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_Pages oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focus == widget.focus) return;
    final from = widget.start(oldWidget.focus);
    final to = widget.start(widget.focus);
    if (from == to) {
      _reset();
      return;
    }
    if (_other != widget.focus) {
      _reset();
      _base = oldWidget.focus;
      _other = widget.focus;
      _side = to.isAfter(from) ? 1 : -1;
    }
    _settle(true);
  }

  void _reset() {
    _progress.stop();
    _base = widget.focus;
    _other = null;
    _progress.value = 0;
    _distance = 0;
  }

  void _settle(bool changed) {
    final duration = MotionHelper.effectiveDuration(
      context,
      PaletteShape.of(context).pageTransition,
    );
    if (duration == Duration.zero || _progress.value == (changed ? 1 : 0)) {
      setState(_reset);
      return;
    }
    final fraction = changed ? 1 - _progress.value : _progress.value;
    _progress
        .animateTo(
          changed ? 1 : 0,
          duration: duration * fraction.clamp(.35, 1.0),
          curve: Curves.easeOutCubic,
        )
        .then((_) {
          if (mounted) setState(_reset);
        });
  }

  void _drag(DragUpdateDetails details) {
    final width = context.size?.width ?? 0;
    if (width <= 0) return;
    _distance -= details.delta.dx * _reading;
    final side = _distance < 0 ? -1 : 1;
    if (_other == null || side != _side) {
      setState(() {
        _side = side;
        _other = widget.neighbor(side);
      });
    }
    _progress.value = (_distance.abs() / width).clamp(0, 1);
  }

  void _end(DragEndDetails details) {
    final velocity = -(details.primaryVelocity ?? 0) * _reading;
    final strong = velocity.abs() >= 370;
    if (_cancelled ||
        _other == null ||
        (!strong && _distance.abs() < 32) ||
        (strong && velocity.sign != _side)) {
      _settle(false);
      return;
    }
    widget.select(_other!);
  }

  Widget _sheet(DateTime date, bool incoming) {
    final direction = _side * _reading;
    return AnimatedBuilder(
      key: ValueKey(widget.start(date)),
      animation: _progress,
      child: CalendarPageMotion(
        start: _base,
        end: _other ?? _base,
        progress: _progress,
        child: widget.builder(date),
      ),
      builder: (_, child) => FractionalTranslation(
        translation: Offset(
          ((incoming ? 1.0 : 0.0) - _progress.value) * direction,
          0,
        ),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: (_) => _cancelled = false,
    onPointerCancel: (_) => _cancelled = true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) => setState(_reset),
      onHorizontalDragUpdate: _drag,
      onHorizontalDragEnd: _end,
      onHorizontalDragCancel: () => _settle(false),
      child: widget.fixedGrid
          ? CalendarPageMotion(
              start: widget.start(_base),
              end: widget.start(_other ?? _base),
              progress: _progress,
              direction: _side * _reading,
              child: widget.builder(widget.focus),
            )
          : ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _sheet(_base, false),
                  if (_other case final date?) _sheet(date, true),
                ],
              ),
            ),
    ),
  );
}

/// 两页使用同一条插值曲线，横移过程中月历和日程的分界保持连续。
class CalendarPageMotion extends InheritedWidget {
  const CalendarPageMotion({
    super.key,
    required this.start,
    required this.end,
    required this.progress,
    this.direction = 1,
    required super.child,
  });
  final DateTime start;
  final DateTime end;
  final Animation<double> progress;
  final int direction;

  /// 周视图的左上月历和分格线不动。七格共享进度，各自裁切移动中的日期和任务。
  Widget weekCell(Widget Function(DateTime) build) {
    Widget pane(DateTime week, double origin) => AnimatedBuilder(
      key: ValueKey(week),
      animation: progress,
      child: build(week),
      builder: (_, child) => FractionalTranslation(
        translation: Offset((origin - progress.value) * direction, 0),
        child: child,
      ),
    );
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [pane(start, 0), if (start != end) pane(end, 1)],
      ),
    );
  }

  static CalendarPageMotion? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CalendarPageMotion>();
  @override
  bool updateShouldNotify(CalendarPageMotion oldWidget) =>
      start != oldWidget.start ||
      end != oldWidget.end ||
      direction != oldWidget.direction ||
      progress != oldWidget.progress;
}
