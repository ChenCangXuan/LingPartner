/// 手机与电脑日历按自然日对齐，周起始日使用 DateTime 的周一至周日编号。
class CalendarMonthLayout {
  CalendarMonthLayout(DateTime date, int firstWeekday)
      : offset = (DateTime(date.year, date.month).weekday - firstWeekday) % 7,
        length = DateTime(date.year, date.month + 1, 0).day;

  final int offset;
  final int length;
  int get rows => (offset + length + 6) ~/ 7;
  int rowOf(int day) => (offset + day - 1) ~/ 7;
}
