/// 把任务平移到目标日，保留原本的钟表时刻与日历跨日跨度。
({DateTime start, DateTime? end}) shiftTaskSchedule(
  DateTime targetDay,
  DateTime? oldStart,
  DateTime? oldEnd,
) {
  final origin = oldStart ?? oldEnd;
  DateTime dateOnly(DateTime value) =>
      DateTime.utc(value.year, value.month, value.day);
  DateTime at(DateTime? clock, int offset) => DateTime(
    targetDay.year,
    targetDay.month,
    targetDay.day + offset,
    clock?.hour ?? 0,
    clock?.minute ?? 0,
    clock?.second ?? 0,
    clock?.millisecond ?? 0,
    clock?.microsecond ?? 0,
  );

  return (
    start: at(oldStart, 0),
    end: oldEnd == null || origin == null
        ? null
        : at(oldEnd, dateOnly(oldEnd).difference(dateOnly(origin)).inDays),
  );
}
