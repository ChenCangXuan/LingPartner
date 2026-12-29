import 'package:flutter/material.dart';

import '../../../../../widgets/common/app_button.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/providers/module_filter_result_provider.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../data/database/task_database.dart';
import '../../../domain/task_filter.dart';
import '../../../../../core/time/calendar_task_order.dart';
import '../providers/calendar_providers.dart';
import '../utils/calendar_utils.dart';

/// 显示范围以自然日（含首尾）为单位。周、月、年与日程共用同一份清单和筛选。
class CalendarPeriod extends ConsumerWidget {
  const CalendarPeriod({
    super.key,
    required this.start,
    required this.end,
    required this.builder,
    this.keepGrid = false,
  });

  final bool keepGrid;
  final DateTime start;
  final DateTime end;
  final Widget Function(List<Task> tasks) builder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = tasksByDateRangeProvider((start: start, end: end));
    final result = ref.watch(provider);
    final filter = ref.watch(moduleFilterResultProvider('task'));
    if (result.hasError) {
      return Center(
        child: AppButton(
          variant: AppButtonVariant.text,
          size: AppButtonSize.small,
          onPressed: () => ref.invalidate(provider),
          label: '任务加载失败，点此重试',
        ),
      );
    }
    final loading = result.isLoading && !result.hasValue;
    if (keepGrid) {
      // 周跨月查询切换时保留格子与周指示器本身，不能在中间塞一个全屏转圈。
      return Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            ignoring: loading,
            child: builder(
              TaskFilter.apply(result.value ?? const <Task>[], filter),
            ),
          ),
          if (loading)
            const Align(
              alignment: Alignment.topCenter,
              child: LinearProgressIndicator(minHeight: 2),
            ),
        ],
      );
    }
    if (loading) {
      return const Center(child: CircularProgressIndicator.adaptive());
    }
    return builder(TaskFilter.apply(result.value ?? const <Task>[], filter));
  }
}

Map<DateTime, List<Task>> calendarDays(Iterable<Task> tasks) {
  final days = <DateTime, List<Task>>{};
  for (final task in tasks) {
    final date = DateUtils.dateOnly(taskDisplayDate(task).toLocal());
    (days[date] ??= []).add(task);
  }
  for (final list in days.values) {
    list.sort((a, b) {
      final time = compareCalendarSlots(
        taskDisplayDate(a).toLocal(),
        a.plannedEnd,
        taskDisplayDate(b).toLocal(),
        b.plannedEnd,
      );
      if (time != 0) return time;
      final order = (a.status == 'completed' ? 1 : 0).compareTo(
        b.status == 'completed' ? 1 : 0,
      );
      return order == 0 ? a.id.compareTo(b.id) : order;
    });
  }
  return days;
}

/// 日历内容是一张连续的纸面；只在接受拖放时临时出现墨色浅底。
class CalendarDropHighlight extends StatelessWidget {
  const CalendarDropHighlight({
    super.key,
    required this.child,
    required this.active,
  });
  final Widget child;
  final bool active;

  @override
  Widget build(BuildContext context) {
    if (!active) return child;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: context.tokenColors.primaryTint1,
        shape: context.shape.smoothShape(context.shape.radiusLg),
      ),
      child: child,
    );
  }
}
