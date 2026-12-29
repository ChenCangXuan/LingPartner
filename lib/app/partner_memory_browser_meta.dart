part of 'partner_memory_browser.dart';

/// 一条记忆的元信息（尚未解析正文）。
class _MemoryMeta {
  const _MemoryMeta({
    required this.area,
    required this.relativePath,
    required this.mtimeMs,
  });

  final MemoryArea area;
  final String relativePath;
  final int mtimeMs;
}

/// 一条已解析的记忆。
class _MemoryEntry {
  const _MemoryEntry({required this.meta, required this.document});

  final _MemoryMeta meta;
  final MemoryDocument document;

  MemoryArea get area => meta.area;

  int get mtimeMs => meta.mtimeMs;

  String get relPath => meta.relativePath;

  /// 写回记忆库时的对象 id；缺 front-matter id 时回落到相对路径。
  String get objectId => document.id ?? meta.relativePath;

  /// 行内预览：摘要 → 正文首行 → 占位。
  String get preview {
    final String summary = (document.summary ?? '').trim();
    if (summary.isNotEmpty) return summary;
    for (final String line in document.body.split('\n')) {
      final String trimmed = line.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return '（没有摘要）';
  }

  /// 关键字是否命中（摘要与正文，小写包含）。
  bool matches(String lowercaseQuery) {
    if (lowercaseQuery.isEmpty) return true;
    final String summary = (document.summary ?? '').toLowerCase();
    if (summary.contains(lowercaseQuery)) return true;
    return document.body.toLowerCase().contains(lowercaseQuery);
  }
}
