part of 'bundle_importer.dart';

/// `文件/index.yaml` 里的一条（只保留导入需要的字段）。
class _FileIndexEntry {
  const _FileIndexEntry({
    required this.section,
    required this.id,
    required this.title,
    required this.fileType,
    required this.originalFileName,
    required this.sha256,
    required this.present,
    required this.path,
    required this.source,
  });

  final String section;
  final String id;
  final String title;
  final String fileType;
  final String originalFileName;
  final String sha256;
  final bool present;
  final String? path;
  final String source;
}

/// 解析导出器写出的 `文件/index.yaml`。
///
/// **为什么手写而不是引 YAML 包**：`pubspec.yaml` 没有 yaml 依赖，
/// 而本段结构由导出器固定生成（`files:` / `attachments:` 两段，
/// 每段若干 `- id:` 块，块内固定几个键）。手写解析在这里比引依赖更可控，
/// 且能对「结构不符」给出稳定原因码而不是抛异常。
List<_FileIndexEntry> _parseFileIndex(String text) {
  final List<_FileIndexEntry> out = <_FileIndexEntry>[];
  String section = '';
  String? id;
  String title = '';
  String fileType = '';
  String originalFileName = '';
  String sha256 = '';
  bool present = false;
  String? path;
  String source = '';

  void flush() {
    if (id == null || section.isEmpty) return;
    // 原业务附件即便附带 user 标签，也不等于用户曾主动收藏。
    final String normalizedSource = section == 'attachments'
        ? FileLibrarySource.bundleAttachment
        : source.trim();
    out.add(
      _FileIndexEntry(
        section: section,
        id: id!,
        title: title,
        fileType: fileType,
        originalFileName: originalFileName,
        sha256: sha256,
        present: present,
        path: path,
        source: normalizedSource.isEmpty
            ? FileLibrarySource.imported
            : normalizedSource,
      ),
    );
    id = null;
    title = '';
    fileType = '';
    originalFileName = '';
    sha256 = '';
    present = false;
    path = null;
    source = '';
  }

  for (final String raw in const LineSplitter().convert(text)) {
    final String line = raw.trimRight();
    if (line.trim().isEmpty || line.trimLeft().startsWith('#')) continue;
    final String t = line.trim();
    if (t == 'files:' || t == 'attachments:') {
      flush();
      section = t.substring(0, t.length - 1);
      continue;
    }
    if (t.startsWith('- id:')) {
      flush();
      id = _yamlScalar(t.substring(5));
      continue;
    }
    final int colon = t.indexOf(':');
    if (colon <= 0) continue;
    final String key = t.substring(0, colon).trim();
    final String value = t.substring(colon + 1).trim();
    switch (key) {
      case 'title':
        title = _yamlScalar(value);
      case 'fileType':
        fileType = _yamlScalar(value);
      case 'originalFileName':
        originalFileName = _yamlScalar(value);
      case 'sha256':
        sha256 = _yamlScalar(value);
      case 'present':
        present = value == 'true';
      case 'path':
        final String v = _yamlScalar(value);
        path = (v.isEmpty || v == 'null') ? null : v;
      case 'source':
        source = _yamlScalar(value);
    }
  }
  flush();
  return out;
}

/// 去掉 YAML 标量的引号（导出器用 `jsonEncode` 写字符串）。
String _yamlScalar(String raw) {
  final String v = raw.trim();
  if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
    try {
      final Object? decoded = jsonDecode(v);
      if (decoded is String) return decoded;
    } catch (_) {
      // 不是合法 JSON 字符串 → 去掉首尾引号当裸值用。
      return v.substring(1, v.length - 1);
    }
  }
  return v;
}
