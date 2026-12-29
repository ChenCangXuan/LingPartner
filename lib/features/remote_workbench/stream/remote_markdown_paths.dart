/// 入口 #4/#5：助手 Markdown 路径直览（含 Windows 反斜杠保护）与用户气泡 `@file` 胶囊解析。
///
/// 覆盖五类路径形态：
/// 1. Windows 盘符路径（`D:\...` / `C:/...`）与反斜杠防转义保护；
/// 2. `file:///` 本地文件 URI；
/// 3. 绝对路径（`/workspace/...`）；
/// 4. 相对路径（`docs/plan.md`、`./out/chart.png`、`../README.md`）；
/// 5. 裸文件名 `name.ext`（白名单常见文件后缀，排除域名与版本号，支持 `stat` 校验）。
library;

import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart' show InlinePattern;

import '../../../core/theme/partner_token_colors.dart';
import '../models/remote_turn_artifacts.dart';

/// 按会话隔离的附件存放目录名（与电脑端 `.dsh-uploads` 对齐）。
const String kScopedUploadsDirName = '.dsh-uploads';

/// 判断路径是否指向按会话隔离存放的上传附件（`.dsh-uploads/<bucket>/<filename>`）。
bool isScopedUploadPath(String rawPath) =>
    scopedUploadDisplayName(rawPath) != null;

/// 从 `.dsh-uploads/<bucket>/<filename>` 中提取简洁展示名 `<filename>`；
/// 非按会话上传路径返回 null。
String? scopedUploadDisplayName(String rawPath) {
  final String normalized = rawPath.trim().replaceAll('\\', '/');
  if (normalized.isEmpty) return null;
  final List<String> segments = <String>[
    for (final String seg in normalized.split('/'))
      if (seg.isNotEmpty && seg != '.') seg,
  ];
  final int marker = segments.indexOf(kScopedUploadsDirName);
  if (marker < 0 || marker + 2 >= segments.length) return null;
  final String bucket = segments[marker + 1].trim();
  final String filename = segments.last.trim();
  if (bucket.isEmpty || filename.isEmpty) return null;
  return filename;
}

/// 格式化聊天气泡中的文件胶囊文案：`.dsh-uploads/<bucket>/<filename>` 折叠前缀仅展示 `<filename>`。
String formatRemoteCapsuleLabel(String rawPath, {bool prefixAt = true}) {
  final String? scopedName = scopedUploadDisplayName(rawPath);
  if (scopedName != null) return scopedName;
  return prefixAt ? '@$rawPath' : rawPath;
}

/// 常见可预览/可定位文件扩展名集合（用于区分裸 `name.ext` 与普通英文缩写/域名）。
const Set<String> kRemotePreviewableExtensions = <String>{
  // 文档与标记
  'md', 'markdown', 'txt', 'log', 'pdf', 'doc', 'docx', 'rtf', 'odt', 'epub',
  // 表格与演示
  'xls', 'xlsx', 'csv', 'tsv', 'ppt', 'pptx', 'odp', 'ods',
  // 网页与图谱
  'html', 'htm', 'mhtml', 'svg', 'xml', 'json', 'yaml', 'yml', 'toml', 'ini',
  // 图片与音视频
  'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'heic', 'heif', 'ico',
  'mp3', 'wav', 'm4a', 'aac', 'flac', 'ogg', 'mp4', 'mov', 'webm', 'mkv',
  // 压缩包与安装包
  'zip', 'tar', 'gz', 'tgz', '7z', 'rar', 'apk',
  // 常见代码与脚本
  'dart', 'kt', 'kts', 'java', 'py', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx',
  'go', 'rs', 'c', 'h', 'cpp', 'hpp', 'cs', 'swift', 'rb', 'php', 'sh', 'ps1',
  'sql', 'css', 'scss', 'less', 'vue', 'svelte', 'gradle', 'cmake', 'proto',
  'ics', 'vcf',
};

final RegExp _kWinDriveRe = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _kWinMarkdownDestRe = RegExp(
  r'(\]\(\s*(?:<)?|\[(?:[^\[\]\r\n]{1,200})\]:[ \t]*(?:<)?)([A-Za-z]:\\[^\r\n)>]*)',
);
final RegExp _kCodeBlockSplitRe = RegExp(
  r'(^ {0,3}(?:`{3,}|~{3,})[\s\S]*?(?:^ {0,3}(?:`{3,}|~{3,})\s*$|\Z)|`[^`\n]*`)',
  multiLine: true,
);

bool _isAsciiPunctuation(int codeUnit) {
  return (codeUnit >= 0x21 && codeUnit <= 0x2F) ||
      (codeUnit >= 0x3A && codeUnit <= 0x40) ||
      (codeUnit >= 0x5B && codeUnit <= 0x60) ||
      (codeUnit >= 0x7B && codeUnit <= 0x7E);
}

/// 保护 Markdown 链接目标里的 Windows 盘符反斜杠（如 `C:\Projects\_out\a.md`），
/// 把紧跟 ASCII 标点前的 `\` 转成 `&#92;` 防止 Markdown 解析器把 `\_` / `\-` 当转义符吞掉；
/// 代码围栏与行内代码原样保留。
String normalizeRemoteWindowsMarkdownPaths(String text) {
  if (!text.contains(r':\')) return text;
  final StringBuffer out = StringBuffer();
  int cursor = 0;
  for (final RegExpMatch codeMatch in _kCodeBlockSplitRe.allMatches(text)) {
    if (codeMatch.start > cursor) {
      out.write(_shieldWindowsTargets(text.substring(cursor, codeMatch.start)));
    }
    out.write(codeMatch.group(0)!);
    cursor = codeMatch.end;
  }
  if (cursor < text.length) {
    out.write(_shieldWindowsTargets(text.substring(cursor)));
  }
  return out.toString();
}

String _shieldWindowsTargets(String segment) {
  if (!segment.contains(r':\')) return segment;
  return segment.replaceAllMapped(_kWinMarkdownDestRe, (Match m) {
    final String prefix = m.group(1)!;
    final String rawPath = m.group(2)!;
    final StringBuffer shielded = StringBuffer();
    for (int i = 0; i < rawPath.length; i += 1) {
      final int cu = rawPath.codeUnitAt(i);
      if (cu == 0x5C &&
          i + 1 < rawPath.length &&
          _isAsciiPunctuation(rawPath.codeUnitAt(i + 1))) {
        shielded.write('&#92;');
      } else {
        shielded.writeCharCode(cu);
      }
    }
    return '$prefix$shielded';
  });
}

/// 判断裸字符串是否像有效的文件名 `name.ext`（排除网址域名与纯数字版本号）。
bool isRemoteBareFilename(String candidate) {
  final String trimmed = candidate.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('/') ||
      trimmed.contains('\\') ||
      trimmed.contains('://') ||
      trimmed.contains('@') ||
      trimmed.startsWith('.')) {
    return false;
  }
  final int dot = trimmed.lastIndexOf('.');
  if (dot <= 0 || dot + 1 >= trimmed.length) return false;
  final String stem = trimmed.substring(0, dot);
  final String ext = trimmed.substring(dot + 1).toLowerCase();
  if (!kRemotePreviewableExtensions.contains(ext)) return false;
  // 排除纯数字前缀（如 1.2.md 仍允许，但全数字且极短无意义的排除）。
  if (RegExp(r'^\d+$').hasMatch(stem) && ext.length <= 2) return false;
  return true;
}

/// 将任意候选路径（相对路径、绝对路径、`file:///`、Windows 盘符或裸 `name.ext`）
/// 规范解析为目标路径；外链（`http`/`https`/`mailto`）或非法片段返回 null。
String? resolveRemoteMarkdownFilePath(
  String rawTarget, {
  String? cwd,
  bool allowBareFilename = true,
}) {
  String target = rawTarget.trim().replaceAll('&#92;', r'\');
  if (target.startsWith('<') && target.endsWith('>')) {
    target = target.substring(1, target.length - 1).trim();
  }
  if (target.isEmpty ||
      target.startsWith('#') ||
      target.startsWith('?') ||
      target.startsWith('//')) {
    return null;
  }
  final String lower = target.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('mailto:') ||
      lower.startsWith('tel:')) {
    return null;
  }
  if (_kWinDriveRe.hasMatch(target) || lower.startsWith('file://')) {
    return resolveRemoteLocalLink(target, cwd: cwd);
  }
  if (target.contains('/') || target.contains('\\')) {
    return resolveRemoteLocalLink(target, cwd: cwd);
  }
  if (allowBareFilename && isRemoteBareFilename(target)) {
    return resolveRemoteLocalLink(target, cwd: cwd);
  }
  return null;
}

/// 助手正文 Markdown 内本地文件路径匹配模式：
/// - Markdown 链接 `[label](localPath)`；
/// - `file:///...` URI；
/// - Windows 盘符路径 `D:\...`；
/// - 含斜杠的相对/绝对文件路径；
/// - 裸文件名 `name.ext`（回调携带 `isBare: true`，供上层按需 `stat` 校验后打开预览）。
List<InlinePattern> buildRemoteMarkdownPathPatterns({
  required PartnerTokenColors tokens,
  required void Function(String resolvedPath, String label, {required bool isBare})
  onTapPath,
  String? cwd,
}) {
  // 1. Markdown 本地链接 `[label](target)`（兼容 Windows 反斜杠与 `<>` 包裹空格路径）。
  final RegExp mdLinkRe = RegExp(
    r'(?<!!)\[([^\[\]\n]+)\]\(\s*(?:<([^>\n]+)>|([^)\s]+))\s*\)',
  );
  // 2. 裸露 `file:///` URI 或 Windows 盘符路径。
  final RegExp explicitLocalRe = RegExp(
    r'(?:file:///[^\s)\]>]+|[A-Za-z]:\\(?:[^\s\\/:*?"<>|)\]]+\\)*[^\s\\/:*?"<>|)\]]+\.[A-Za-z0-9]{1,8})',
  );
  // 3. 含斜杠的相对或绝对路径（带文件扩展名，避开 http:// 协议头）。
  final RegExp slashPathRe = RegExp(
    r'(?<![A-Za-z0-9_:@/\\])(?:\.\.?/|/|[A-Za-z0-9_\u4e00-\u9fa5.-]+/)(?:[A-Za-z0-9_\u4e00-\u9fa5.-]+/)*[A-Za-z0-9_\u4e00-\u9fa5.-]+\.[A-Za-z0-9]{1,8}(?![A-Za-z0-9_/@])',
  );
  // 4. 裸文件名 `name.ext`。
  final RegExp bareFileRe = RegExp(
    r'(?<![A-Za-z0-9_@./\\:-])([A-Za-z0-9_\u4e00-\u9fa5-]+\.[A-Za-z0-9]{1,8})(?![A-Za-z0-9_./\\:-])',
  );

  InlineSpan buildLinkSpan(
    String display,
    String resolvedPath,
    TextStyle style, {
    required bool isBare,
  }) {
    final TextStyle linkStyle = style.copyWith(
      color: tokens.primaryText,
      decoration: TextDecoration.underline,
      decorationColor: tokens.primaryText.withValues(alpha: 0.65),
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onTapPath(resolvedPath, display, isBare: isBare),
        child: Text(display, style: linkStyle),
      ),
    );
  }

  return <InlinePattern>[
    InlinePattern(
      pattern: mdLinkRe,
      builder: (BuildContext context, RegExpMatch match, TextStyle style) {
        final String label = match.group(1) ?? '';
        final String rawTarget = match.group(2) ?? match.group(3) ?? '';
        final String? resolved = resolveRemoteMarkdownFilePath(
          rawTarget,
          cwd: cwd,
        );
        if (resolved == null) {
          return TextSpan(text: match.group(0), style: style);
        }
        final String displayLabel = scopedUploadDisplayName(label) ?? label;
        return buildLinkSpan(displayLabel, resolved, style, isBare: false);
      },
    ),
    InlinePattern(
      pattern: explicitLocalRe,
      builder: (BuildContext context, RegExpMatch match, TextStyle style) {
        final String raw = match.group(0) ?? '';
        final String? resolved = resolveRemoteMarkdownFilePath(raw, cwd: cwd);
        if (resolved == null) return TextSpan(text: raw, style: style);
        final String unescaped = raw.replaceAll('&#92;', r'\');
        final String display = scopedUploadDisplayName(unescaped) ?? unescaped;
        return buildLinkSpan(display, resolved, style, isBare: false);
      },
    ),
    InlinePattern(
      pattern: slashPathRe,
      builder: (BuildContext context, RegExpMatch match, TextStyle style) {
        final String raw = match.group(0) ?? '';
        final String? resolved = resolveRemoteMarkdownFilePath(raw, cwd: cwd);
        if (resolved == null) return TextSpan(text: raw, style: style);
        final String ext = raw.substring(raw.lastIndexOf('.') + 1).toLowerCase();
        if (!kRemotePreviewableExtensions.contains(ext)) {
          return TextSpan(text: raw, style: style);
        }
        final String display = scopedUploadDisplayName(raw) ?? raw;
        return buildLinkSpan(display, resolved, style, isBare: false);
      },
    ),
    InlinePattern(
      pattern: bareFileRe,
      builder: (BuildContext context, RegExpMatch match, TextStyle style) {
        final String raw = match.group(1) ?? '';
        if (!isRemoteBareFilename(raw)) {
          return TextSpan(text: match.group(0), style: style);
        }
        final String? resolved = resolveRemoteMarkdownFilePath(
          raw,
          cwd: cwd,
          allowBareFilename: true,
        );
        if (resolved == null) {
          return TextSpan(text: match.group(0), style: style);
        }
        return buildLinkSpan(raw, resolved, style, isBare: true);
      },
    ),
  ];
}

final RegExp _kAtFileRefRe = RegExp(
  r'(?:^|[\s(\[（【])@(?:"([^"\n]+)"|([A-Za-z0-9_\u4e00-\u9fa5./\\:-]+\.[A-Za-z0-9]{1,8}|[A-Za-z0-9_\u4e00-\u9fa5.-]+/[A-Za-z0-9_\u4e00-\u9fa5./-]+))',
);

/// 提取用户气泡正文里的 `@file` 引用路径列表（排除邮箱地址，保序去重）。
List<String> extractRemoteAtFileReferences(String text) {
  if (!text.contains('@')) return const <String>[];
  final Set<String> out = <String>{};
  for (final RegExpMatch m in _kAtFileRefRe.allMatches(text)) {
    final String raw = (m.group(1) ?? m.group(2) ?? '').trim();
    if (raw.isEmpty) continue;
    if (raw.contains('/') || raw.contains('\\') || isRemoteBareFilename(raw)) {
      out.add(raw);
    }
  }
  return out.toList(growable: false);
}
