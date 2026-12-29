/// 同一天的日程先排全天，再按界面展示的开始时刻排，跨日任务不越过全天区。
int compareCalendarSlots(
  DateTime left,
  DateTime? leftEnd,
  DateTime right,
  DateTime? rightEnd,
) {
  int minutes(DateTime start, DateTime? end) {
    final time = start.hour * 60 + start.minute;
    return end == null && time == 0 ? -1 : time;
  }

  final order = minutes(left, leftEnd).compareTo(minutes(right, rightEnd));
  return order != 0 ? order : left.compareTo(right);
}
