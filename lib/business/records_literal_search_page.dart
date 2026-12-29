/// One result page and the next unexamined slot in the ordered source.
typedef LiteralSearchPage<T> = ({List<T> rows, int nextOffset, bool hasMore});

/// Walk an already scoped, ordered local source without caching unreturned
/// rows. Null slots represent unreadable rows and still advance the cursor.
Future<LiteralSearchPage<T>?> readLiteralSearchPage<T extends Object>({
  required int offset,
  required int pageSize,
  required Future<List<T?>> Function(int offset, int limit) read,
  required bool Function(T) matches,
  required String Function(T) keyOf,
  required bool Function() isCurrent,
  Iterable<String> previousKeys = const [],
}) async {
  final seen = previousKeys.toSet();
  final rows = <T>[];
  var next = offset;
  while (isCurrent()) {
    final batch = await read(next, pageSize);
    if (!isCurrent()) return null;
    for (var i = 0; i < batch.length; i++) {
      next++;
      final row = batch[i];
      if (row == null || !matches(row) || !seen.add(keyOf(row))) continue;
      rows.add(row);
      if (rows.length == pageSize) {
        return (
          rows: rows,
          nextOffset: next,
          hasMore: i + 1 < batch.length || batch.length == pageSize,
        );
      }
    }
    if (batch.length < pageSize) {
      return (rows: rows, nextOffset: next, hasMore: false);
    }
    // Let pending input/filter changes retire this read before the next batch.
    await Future<void>.delayed(Duration.zero);
  }
  return null;
}
