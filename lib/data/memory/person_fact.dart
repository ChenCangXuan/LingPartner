part of 'person_table.dart';

/// 一条事实。`kind` 闭集 `pet/place/contact/plain`（§4.6.1）。
///
/// 宠物与地点**不是独立行**，是挂在人身上的事实条目；工具面把它们投影成
/// `pets` / `places` 两个数组。
class PersonFact {
  const PersonFact({
    required this.kind,
    required this.value,
    required this.source,
  });

  final String kind;
  final String value;

  /// 来源（episode ID 或 `session:<id>` 之类的指针）。必填：§4.6.1 要求
  /// 每条事实「≤120 字符且必须带 source」，否则事实无法回溯（I3）。
  final String source;

  static const List<String> kinds = <String>['pet', 'place', 'contact', 'plain'];

  /// §4.6.1「每条 ≤120 字符」。
  static const int maxValueLength = 120;

  bool get isValid =>
      kinds.contains(kind) &&
      value.trim().isNotEmpty &&
      value.length <= maxValueLength &&
      source.trim().isNotEmpty;

  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind,
        'value': value,
        'source': source,
      };

  static PersonFact? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Object? kind = raw['kind'];
    final Object? value = raw['value'];
    final Object? source = raw['source'];
    if (kind is! String || value is! String || source is! String) return null;
    final PersonFact fact = PersonFact(kind: kind, value: value, source: source);
    return fact.isValid ? fact : null;
  }

  @override
  bool operator ==(Object other) =>
      other is PersonFact &&
      other.kind == kind &&
      other.value == value &&
      other.source == source;

  @override
  int get hashCode => Object.hash(kind, value, source);
}
