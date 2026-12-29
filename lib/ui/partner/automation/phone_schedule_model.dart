/// 手机固定安排的纯数据契约。界面只读取和提交这里给出的真实值。
final class PhoneSchedule {
  PhoneSchedule({
    required this.id,
    required this.title,
    required this.message,
    required this.minuteOfDay,
    required List<int> weekdays,
    required this.enabled,
    required this.revision,
    this.next,
    this.lastOutcome,
    this.blockedBy,
  }) : weekdays = List<int>.unmodifiable(weekdays);

  static const Object _keep = Object();

  /// 新建时为空串，由保存端分配稳定标识。
  final String id;
  final String title;
  final String message;

  /// 本机当天第几分钟，范围 0 到 1439。
  final int minuteOfDay;

  /// 周一为 1，周日为 7。
  final List<int> weekdays;
  final bool enabled;
  final int revision;

  /// 保存端根据真实定时与本机时钟计算。界面不自行推算或补造。
  final DateTime? next;

  /// 保存端返回的上一次结果，例如已显示通知、已错过或未确认。
  final String? lastOutcome;

  /// Derived from device permissions when listing. Never stored in a draft.
  final String? blockedBy;

  PhoneSchedule copyWith({
    String? id,
    String? title,
    String? message,
    int? minuteOfDay,
    List<int>? weekdays,
    bool? enabled,
    int? revision,
    Object? next = _keep,
    Object? lastOutcome = _keep,
  }) => PhoneSchedule(
    id: id ?? this.id,
    title: title ?? this.title,
    message: message ?? this.message,
    minuteOfDay: minuteOfDay ?? this.minuteOfDay,
    weekdays: weekdays ?? this.weekdays,
    enabled: enabled ?? this.enabled,
    revision: revision ?? this.revision,
    next: identical(next, _keep) ? this.next : next as DateTime?,
    lastOutcome: identical(lastOutcome, _keep)
        ? this.lastOutcome
        : lastOutcome as String?,
  );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PhoneSchedule &&
        other.id == id &&
        other.title == title &&
        other.message == message &&
        other.minuteOfDay == minuteOfDay &&
        _sameWeekdays(other.weekdays, weekdays) &&
        other.enabled == enabled &&
        other.revision == revision &&
        other.next == next &&
        other.blockedBy == blockedBy &&
        other.lastOutcome == lastOutcome;
  }

  @override
  int get hashCode => Object.hash(
    id,
    title,
    message,
    minuteOfDay,
    Object.hashAll(weekdays),
    enabled,
    revision,
    next,
    lastOutcome,
    blockedBy,
  );
}

bool _sameWeekdays(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

final class PhoneScheduleFailure implements Exception {
  const PhoneScheduleFailure(this.message, {this.settings});
  final String message;
  final Future<bool> Function()? settings;
}

/// 本机固定安排的读写入口。暂停、恢复与编辑都通过 [save] 提交。
abstract interface class PhoneSchedulePort {
  Future<List<PhoneSchedule>> list();

  Future<void> save(PhoneSchedule value);

  Future<void> remove(PhoneSchedule value);
}
