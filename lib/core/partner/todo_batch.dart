import 'dart:convert';

/// A personal inbox draft has no targets, operation names, assignees, or
/// defaults supplied by an assistant. Display and execution share this order.
final class TodoBatch {
  TodoBatch._(this.items);

  static const limit = 20;
  final List<Map<String, Object?>> items;
  String get title => '${items.length} 项待办';

  String get body => [
    for (final (index, item) in items.indexed)
      [
        '${index + 1}. ${item['start'] ?? '未排期'}  ${item['title']}',
        if (item['body'] != item['title'])
          '    ${(item['body'] as String).replaceAll('\n', '\n    ')}',
      ].join('\n'),
  ].join('\n');

  static final _unsafe = RegExp(
    r'[\x00-\x08\x0b-\x1f\x7f\u2028\u2029\u202a-\u202e\u2066-\u2069]',
  );

  factory TodoBatch.parse(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > limit) {
      throw const FormatException();
    }
    final items = <Map<String, Object?>>[];
    final seen = <String>{};
    for (final value in raw) {
      if (value is! Map<String, Object?> ||
          !const {'title', 'body', 'start'}.containsAll(value.keys)) {
        throw const FormatException();
      }
      final title = value['title'];
      final body = value['body'];
      final start = value['start'];
      if (title is! String ||
          title.trim().isEmpty ||
          title.length > 256 ||
          title.contains('\n') ||
          _unsafe.hasMatch(title) ||
          body is! String ||
          body.trim().isEmpty ||
          body.length > 32768 ||
          _unsafe.hasMatch(body) ||
          (value.containsKey('start') &&
              (start is! String ||
                  !validTodoStart(start) ||
                  DateTime.parse(start).microsecondsSinceEpoch
                          .remainder(Duration.microsecondsPerSecond) !=
                      0))) {
        throw const FormatException();
      }
      final item = <String, Object?>{
        'title': title.trim(),
        'body': body,
        'start': ?start,
      };
      if (!seen.add(jsonEncode(item))) throw const FormatException();
      items.add(Map.unmodifiable(item));
    }
    final batch = TodoBatch._(List.unmodifiable(items));
    // The local 64 KiB pipe must fit both the complete preview and all
    // structured fields, plus receipts and envelope. Never truncate a draft.
    final bytes = utf8.encode(jsonEncode([items, batch.body])).length;
    if (bytes > 48 * 1024 || batch.body.length > 32768) {
      throw const FormatException();
    }
    return batch;
  }
}

// DateTime.parse normalizes impossible dates such as February 30. Validate
// the calendar components before applying any zone offset.
final _iso = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})'
  r'(?:T(?:[01]\d|2[0-3]):[0-5]\d(?::[0-5]\d(?:[.,]\d+)?)?'
  r'(?:Z|[+-](?:[01]\d|2[0-3]):?[0-5]\d)?)?$',
);

bool validTodoStart(String value) {
  if (value.length > 48) return false;
  final match = _iso.firstMatch(value);
  if (match == null || DateTime.tryParse(value) == null) return false;
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  final date = DateTime.utc(year, month, day);
  return date.year == year && date.month == month && date.day == day;
}
