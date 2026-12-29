part of 'task_committer.dart';

/// Decode one payload column at a time. Missing, explicit null, and
/// a value are distinct for nullable fields such as parentTaskId.
String? _stringOf(Object? v) => v is String ? v : null;

int? _intOf(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  return null;
}

double? _doubleOf(Object? v) {
  if (v is num) return v.toDouble();
  return null;
}

DateTime? _dateOf(Object? v) {
  if (v is DateTime) return v;
  if (v is String) return DateTime.tryParse(v);
  return null;
}

/// 更新步用：**键存在才改**（不存在保持 absent，即不动这一列）。
Value<String> _optString(Object? v) =>
    v == null ? const Value.absent() : Value<String>(v.toString());

Value<DateTime?> _optDate(Object? v) =>
    v == null ? const Value.absent() : Value<DateTime?>(_dateOf(v));

// ---- 「键存在」语义的 helper（见 `_updateStep` 里组织位四列的说明）----
//
// 与上面的 `_opt*` 的区别：`_opt*` 把「值为 null」当成「不动」，
// 而 `_present*` 把「键存在」当成「要写」，值为 null 就写 `Value(null)`。
// 组织位（listId / listGroupId / sortOrder / siblingOrder / checklist）
// 必须用后者——「移到收集箱」与「不动」是两种不同的用户动作。

Value<int?> _presentInt(Map<String, Object?> payload, String key) =>
    payload.containsKey(key)
    ? Value<int?>(_intOf(payload[key]))
    : const Value<int?>.absent();

Value<int> _presentIntValue(Map<String, Object?> payload, String key) =>
    payload.containsKey(key)
    ? Value<int>(_intOf(payload[key]) ?? 0)
    : const Value<int>.absent();

Value<double> _presentDouble(Map<String, Object?> payload, String key) =>
    payload.containsKey(key)
    ? Value<double>(_doubleOf(payload[key]) ?? 0)
    : const Value<double>.absent();

Value<String?> _presentString(Map<String, Object?> payload, String key) =>
    payload.containsKey(key)
    ? Value<String?>(payload[key]?.toString())
    : const Value<String?>.absent();
