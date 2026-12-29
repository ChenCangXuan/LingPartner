/// 12 格式应用内文件直览分类器、标准 MIME 映射与 YAML Front Matter 解析。
library;

import 'package:yaml/yaml.dart';

/// 支持的全场景文件直览格式分类。
enum PreviewFormat {
  html,
  svg,
  mermaid,
  zip,
  pdf,
  office,
  spreadsheet,
  csv,
  markdown,
  code,
  image,
  audio,
  video,
  unsupported,
}

const Set<String> _kHtmlExts = <String>{'html', 'htm', 'xhtml'};
const Set<String> _kZipExts = <String>{'zip', 'jar', 'apk', 'epub', 'cbz'};
const Set<String> _kOfficeExts = <String>{
  'doc',
  'docx',
  'ppt',
  'pptx',
  'xls',
  'odt',
  'odp',
  'ods',
  'rtf',
};
const Set<String> _kCsvExts = <String>{'csv', 'tsv'};
const Set<String> _kMarkdownExts = <String>{'md', 'markdown', 'mdx'};
const Set<String> _kImageExts = <String>{
  'png',
  'jpg',
  'jpeg',
  'webp',
  'gif',
  'bmp',
  'ico',
  'heic',
  'avif',
};
const Set<String> _kAudioExts = <String>{
  'mp3',
  'wav',
  'ogg',
  'm4a',
  'aac',
  'flac',
  'opus',
  'weba',
};
const Set<String> _kVideoExts = <String>{
  'mp4',
  'webm',
  'mov',
  'm4v',
  'mkv',
  'avi',
  '3gp',
};
const Set<String> _kCodeTextExts = <String>{
  'txt',
  'log',
  'dart',
  'js',
  'mjs',
  'cjs',
  'ts',
  'tsx',
  'jsx',
  'py',
  'kt',
  'kts',
  'java',
  'go',
  'rs',
  'c',
  'h',
  'cc',
  'cpp',
  'hpp',
  'cs',
  'swift',
  'rb',
  'php',
  'sh',
  'bash',
  'zsh',
  'ps1',
  'bat',
  'cmd',
  'json',
  'jsonl',
  'yaml',
  'yml',
  'toml',
  'ini',
  'cfg',
  'conf',
  'env',
  'properties',
  'xml',
  'plist',
  'gradle',
  'css',
  'scss',
  'less',
  'sql',
  'graphql',
  'gql',
  'proto',
  'dockerfile',
  'makefile',
  'gitignore',
  'diff',
  'patch',
};

const Map<String, String> _kMimeByExt = <String, String>{
  'html': 'text/html; charset=utf-8',
  'htm': 'text/html; charset=utf-8',
  'xhtml': 'application/xhtml+xml; charset=utf-8',
  'js': 'text/javascript; charset=utf-8',
  'mjs': 'text/javascript; charset=utf-8',
  'cjs': 'text/javascript; charset=utf-8',
  'css': 'text/css; charset=utf-8',
  'json': 'application/json; charset=utf-8',
  'map': 'application/json; charset=utf-8',
  'txt': 'text/plain; charset=utf-8',
  'log': 'text/plain; charset=utf-8',
  'md': 'text/markdown; charset=utf-8',
  'markdown': 'text/markdown; charset=utf-8',
  'csv': 'text/csv; charset=utf-8',
  'tsv': 'text/tab-separated-values; charset=utf-8',
  'xml': 'application/xml; charset=utf-8',
  'yaml': 'text/yaml; charset=utf-8',
  'yml': 'text/yaml; charset=utf-8',
  'svg': 'image/svg+xml',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'bmp': 'image/bmp',
  'ico': 'image/x-icon',
  'avif': 'image/avif',
  'pdf': 'application/pdf', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'zip': 'application/zip', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'doc': 'application/msword', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'ppt': 'application/vnd.ms-powerpoint',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'xls': 'application/vnd.ms-excel',
  'mp3': 'audio/mpeg', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'wav': 'audio/wav', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'ogg': 'audio/ogg', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'm4a': 'audio/mp4', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'aac': 'audio/aac', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'flac': 'audio/flac', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'opus': 'audio/opus', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'mp4': 'video/mp4', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'webm': 'video/webm', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'mov': 'video/quicktime', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'm4v': 'video/mp4', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'mkv': 'video/x-matroska', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'wasm': 'application/wasm', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'woff': 'font/woff', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'woff2': 'font/woff2', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'ttf': 'font/ttf', // endpoint-exempt: 标准 MIME 类型，非远控端点
  'otf': 'font/otf', // endpoint-exempt: 标准 MIME 类型，非远控端点
};

/// 提取路径末尾文件名（兼容正反斜杠）。
String previewBaseName(String path) {
  final String normalized = path.replaceAll('\\', '/');
  final String trimmed = normalized.endsWith('/')
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
  final int slash = trimmed.lastIndexOf('/');
  return slash < 0 ? trimmed : trimmed.substring(slash + 1);
}

/// 提取路径所在父目录（统一正斜杠）。
String previewParentDir(String path) {
  final String normalized = path.replaceAll('\\', '/');
  final int slash = normalized.lastIndexOf('/');
  if (slash <= 0) return slash == 0 ? '/' : '';
  return normalized.substring(0, slash);
}

/// 提取小写扩展名（不含点）。
String previewExtensionOf(String path) {
  final String name = previewBaseName(path).toLowerCase();
  final int dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) {
    if (name == 'dockerfile' || name == 'makefile') return name;
    return '';
  }
  return name.substring(dot + 1);
}

/// 返回标准 MIME 类型。
String previewMimeTypeOf(String path) {
  final String ext = previewExtensionOf(path);
  return _kMimeByExt[ext] ??
      'application/octet-stream'; // endpoint-exempt: 标准 MIME 类型，非远控端点
}

/// 判定文件应走哪种应用内直览引擎。
PreviewFormat classifyPreviewFormat(
  String path, {
  String? mimeType,
  String? mermaidSource,
}) {
  if (mermaidSource != null && mermaidSource.trim().isNotEmpty) {
    return PreviewFormat.mermaid;
  }
  final String ext = previewExtensionOf(path);
  if (ext == 'mmd' || ext == 'mermaid') return PreviewFormat.mermaid;
  if (_kHtmlExts.contains(ext)) return PreviewFormat.html;
  if (ext == 'svg') return PreviewFormat.svg;
  if (_kZipExts.contains(ext)) return PreviewFormat.zip;
  if (ext == 'pdf') return PreviewFormat.pdf;
  if (ext == 'xlsx') return PreviewFormat.spreadsheet;
  if (_kOfficeExts.contains(ext)) return PreviewFormat.office;
  if (_kCsvExts.contains(ext)) return PreviewFormat.csv;
  if (_kMarkdownExts.contains(ext)) return PreviewFormat.markdown;
  if (_kImageExts.contains(ext)) return PreviewFormat.image;
  if (_kAudioExts.contains(ext)) return PreviewFormat.audio;
  if (_kVideoExts.contains(ext)) return PreviewFormat.video;
  if (_kCodeTextExts.contains(ext)) return PreviewFormat.code;

  final String lowerMime = (mimeType ?? '').toLowerCase();
  if (lowerMime.startsWith('image/svg')) return PreviewFormat.svg;
  if (lowerMime.startsWith('image/')) return PreviewFormat.image;
  if (lowerMime.startsWith('audio/')) return PreviewFormat.audio;
  if (lowerMime.startsWith('video/')) return PreviewFormat.video;
  if (lowerMime.contains('html')) return PreviewFormat.html;
  if (lowerMime.contains('pdf')) return PreviewFormat.pdf;
  if (lowerMime.contains('zip')) return PreviewFormat.zip;
  if (lowerMime.contains('spreadsheetml')) return PreviewFormat.spreadsheet;
  if (lowerMime.startsWith('text/markdown')) { // endpoint-exempt: 标准 MIME 类型，非远控端点
    return PreviewFormat.markdown;
  }
  if (lowerMime.startsWith('text/csv') || // endpoint-exempt: 标准 MIME 类型，非远控端点
      lowerMime.startsWith('text/tab-separated')) { // endpoint-exempt: 标准 MIME 类型，非远控端点
    return PreviewFormat.csv;
  }
  if (lowerMime.startsWith('text/') || lowerMime.contains('json')) {
    return PreviewFormat.code;
  }
  return PreviewFormat.unsupported;
}

/// 剥离 Markdown 顶部 YAML Front Matter，返回键值对信息与正文。
({Map<String, String> metadata, String body}) stripYamlFrontMatter(
  String markdown,
) {
  final String normalized = markdown.replaceAll('\r\n', '\n');
  if (!normalized.startsWith('---\n')) {
    return (metadata: const <String, String>{}, body: markdown);
  }
  final int closeIdx = normalized.indexOf('\n---\n', 4);
  final int altCloseIdx = closeIdx >= 0
      ? closeIdx
      : (normalized.endsWith('\n---') ? normalized.length - 4 : -1);
  if (altCloseIdx < 0) {
    return (metadata: const <String, String>{}, body: markdown);
  }
  final String yamlBlock = normalized.substring(4, altCloseIdx);
  final String rest = closeIdx >= 0
      ? normalized.substring(closeIdx + 5).trimLeft()
      : '';
  try {
    final Object? parsed = loadYaml(yamlBlock);
    if (parsed is! YamlMap) {
      return (metadata: const <String, String>{}, body: markdown);
    }
    final Map<String, String> entries = <String, String>{};
    for (final MapEntry<Object?, Object?> item in parsed.entries) {
      final String k = item.key?.toString().trim() ?? '';
      if (k.isEmpty) continue;
      final Object? v = item.value;
      if (v == null) continue;
      final String formatted = v is YamlList
          ? v.map((Object? item) => '$item').join('、')
          : '$v'.trim();
      if (formatted.isNotEmpty) entries[k] = formatted;
    }
    return (metadata: entries, body: rest);
  } on Object {
    return (metadata: const <String, String>{}, body: markdown);
  }
}

/// 从 Markdown 中提取所有 ```mermaid 代码块源码。
List<String> extractMermaidBlocks(String markdown) {
  final RegExp blockRe = RegExp(
    r'```[ \t]*mermaid[ \t]*\r?\n([\s\S]*?)```',
    caseSensitive: false,
  );
  return <String>[
    for (final RegExpMatch m in blockRe.allMatches(markdown))
      if ((m.group(1) ?? '').trim().isNotEmpty) m.group(1)!.trim(),
  ];
}

/// 格式化人类可读文件体积（纯中文/常规单位）。
String formatPreviewFileSize(int? bytes) {
  if (bytes == null || bytes < 0) return '';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(bytes < 10 * 1024 ? 1 : 0)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
