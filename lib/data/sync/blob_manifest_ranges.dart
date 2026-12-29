part of 'blob_manifest.dart';

/// 一段已收到的字节区间，左闭右开。
final class BlobRange {
  const BlobRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end > start ? end - start : 0;

  bool get isEmpty => end <= start;

  bool contains(int offset) => offset >= start && offset < end;

  bool covers(int from, int to) => from >= start && to <= end;

  bool overlapsOrTouches(BlobRange other) =>
      start <= other.end && other.start <= end;

  Map<String, Object?> toJson() => <String, Object?>{
    'start': start,
    'end': end,
  };

  static BlobRange? tryParse(Object? raw) {
    if (raw is Map) {
      final Object? start = raw['start'];
      final Object? end = raw['end'];
      if (start is int && end is int && start >= 0 && end >= start) {
        return BlobRange(start, end);
      }
      return null;
    }
    if (raw is List && raw.length == 2) {
      final Object? start = raw[0];
      final Object? end = raw[1];
      if (start is int && end is int && start >= 0 && end >= start) {
        return BlobRange(start, end);
      }
    }
    return null;
  }

  @override
  String toString() => '[$start,$end)';

  @override
  bool operator ==(Object other) =>
      other is BlobRange && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);
}

/// 合并重叠与相邻区间，并限制在 `[0, maxLength]` 内。
List<BlobRange> normalizeBlobRanges(
  Iterable<BlobRange> ranges, {
  int? maxLength,
}) {
  final List<BlobRange> sorted = <BlobRange>[];
  for (final BlobRange range in ranges) {
    int start = range.start;
    int end = range.end;
    if (start < 0) start = 0;
    if (maxLength != null) {
      if (start > maxLength) start = maxLength;
      if (end > maxLength) end = maxLength;
    }
    if (end <= start) continue;
    sorted.add(BlobRange(start, end));
  }
  sorted.sort((BlobRange a, BlobRange b) {
    final int byStart = a.start.compareTo(b.start);
    return byStart != 0 ? byStart : a.end.compareTo(b.end);
  });
  final List<BlobRange> merged = <BlobRange>[];
  for (final BlobRange range in sorted) {
    if (merged.isEmpty) {
      merged.add(range);
      continue;
    }
    final BlobRange last = merged.last;
    if (range.start <= last.end) {
      final int end = range.end > last.end ? range.end : last.end;
      merged[merged.length - 1] = BlobRange(last.start, end);
    } else {
      merged.add(range);
    }
  }
  return List<BlobRange>.unmodifiable(merged);
}

int blobRangesCoveredBytes(Iterable<BlobRange> ranges) {
  int total = 0;
  for (final BlobRange range in normalizeBlobRanges(ranges)) {
    total += range.length;
  }
  return total;
}

List<BlobRange> blobMissingRanges(int length, Iterable<BlobRange> received) {
  if (length <= 0) return const <BlobRange>[];
  final List<BlobRange> covered = normalizeBlobRanges(
    received,
    maxLength: length,
  );
  final List<BlobRange> missing = <BlobRange>[];
  int cursor = 0;
  for (final BlobRange range in covered) {
    if (range.start > cursor) missing.add(BlobRange(cursor, range.start));
    if (range.end > cursor) cursor = range.end;
  }
  if (cursor < length) missing.add(BlobRange(cursor, length));
  return List<BlobRange>.unmodifiable(missing);
}
