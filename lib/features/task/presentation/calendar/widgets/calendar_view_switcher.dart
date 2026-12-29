import 'package:flutter/material.dart';

import '../../../../../widgets/common/app_top_bar.dart';
import '../../../../../widgets/common/app_overflow_menu.dart';

import '../../../../../widgets/common/app_segmented_control.dart';
import '../providers/calendar_providers.dart';

/// 每个时间尺度只有一种表现；旧入口在偏好/深链解析时归并。
class CalendarViewSwitcher extends AppTopBarViewSelector {
  CalendarViewSwitcher({
    required CalendarViewType current,
    required ValueChanged<CalendarViewType> select,
  }) : super(
         key: const ValueKey('calendarViewSwitcher'),
         label:
             '${segments.singleWhere((item) => item.value == current).label}视图',
         items: [
           for (final item in segments)
             AppOverflowMenuItem(
               label: item.label,
               selected: item.value == current,
               onTap: () => select(item.value),
             ),
         ],
       );

  static const List<SegmentItem<CalendarViewType>> segments = [
    SegmentItem(value: CalendarViewType.day, label: '日'),
    SegmentItem(value: CalendarViewType.threeDay, label: '三日'),
    SegmentItem(value: CalendarViewType.weekGrid, label: '周'),
    SegmentItem(value: CalendarViewType.month, label: '月'),
    SegmentItem(value: CalendarViewType.year, label: '年'),
  ];
}
