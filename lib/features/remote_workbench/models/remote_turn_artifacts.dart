/// 轮次级产物派生（显式 `deliverables/presented` 优先 + 未调 `present` 自动派生双保险）。
///
/// 兼容三类场景：
/// 1. 正常完结轮次；
/// 2. 提问/审批挂起等拍板的未完结轮次；
/// 3. 首屏 SQLite 缓存仅含最近 30 条事件、缺失 `turn/start` 的半截长轮。
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show immutable;

/// 产物来源类型。
enum RemoteArtifactOrigin {
  /// 显式由 `deliverables/presented` 声明。
  delivered,

  /// 本轮通过 `write` / `str_replace_editor create` / `create_file` 创建。
  written,

  /// 回复正文链接提及且经本轮工具调用或结果印证。
  linked,
}

/// 产物分类（决定图标、人话标签与 MIME 兜底）。
enum RemoteArtifactKind {
  image,
  pdf,
  document,
  spreadsheet,
  slides,
  archive,
  audio,
  video,
  web,
  markdown,
  text,
  other;

  String get label => switch (this) {
    image => '图片',
    pdf => 'PDF',
    document => '文档',
    spreadsheet => '表格',
    slides => '演示文稿',
    archive => '压缩包',
    audio => '音频',
    video => '视频',
    web => '网页',
    markdown => 'Markdown',
    text => '文本',
    other => '文件',
  };
}

const Map<String, RemoteArtifactKind> _kArtifactKinds =
    <String, RemoteArtifactKind>{
  'png': RemoteArtifactKind.image,
  'jpg': RemoteArtifactKind.image,
  'jpeg': RemoteArtifactKind.image,
  'gif': RemoteArtifactKind.image,
  'webp': RemoteArtifactKind.image,
  'bmp': RemoteArtifactKind.image,
  'heic': RemoteArtifactKind.image,
  'heif': RemoteArtifactKind.image,
  'avif': RemoteArtifactKind.image,
  'tif': RemoteArtifactKind.image,
  'tiff': RemoteArtifactKind.image,
  'ico': RemoteArtifactKind.image,
  'svg': RemoteArtifactKind.image,
  'pdf': RemoteArtifactKind.pdf,
  'doc': RemoteArtifactKind.document,
  'docx': RemoteArtifactKind.document,
  'odt': RemoteArtifactKind.document,
  'rtf': RemoteArtifactKind.document,
  'pages': RemoteArtifactKind.document,
  'wps': RemoteArtifactKind.document,
  'epub': RemoteArtifactKind.document,
  'xls': RemoteArtifactKind.spreadsheet,
  'xlsx': RemoteArtifactKind.spreadsheet,
  'ods': RemoteArtifactKind.spreadsheet,
  'csv': RemoteArtifactKind.spreadsheet,
  'tsv': RemoteArtifactKind.spreadsheet,
  'numbers': RemoteArtifactKind.spreadsheet,
  'et': RemoteArtifactKind.spreadsheet,
  'ppt': RemoteArtifactKind.slides,
  'pptx': RemoteArtifactKind.slides,
  'odp': RemoteArtifactKind.slides,
  'key': RemoteArtifactKind.slides,
  'dps': RemoteArtifactKind.slides,
  'zip': RemoteArtifactKind.archive,
  'tar': RemoteArtifactKind.archive,
  'gz': RemoteArtifactKind.archive,
  'tgz': RemoteArtifactKind.archive,
  'bz2': RemoteArtifactKind.archive,
  'xz': RemoteArtifactKind.archive,
  '7z': RemoteArtifactKind.archive,
  'rar': RemoteArtifactKind.archive,
  'zst': RemoteArtifactKind.archive,
  'apk': RemoteArtifactKind.archive,
  'mp3': RemoteArtifactKind.audio,
  'wav': RemoteArtifactKind.audio,
  'm4a': RemoteArtifactKind.audio,
  'aac': RemoteArtifactKind.audio,
  'flac': RemoteArtifactKind.audio,
  'ogg': RemoteArtifactKind.audio,
  'opus': RemoteArtifactKind.audio,
  'amr': RemoteArtifactKind.audio,
  'mp4': RemoteArtifactKind.video,
  'mov': RemoteArtifactKind.video,
  'webm': RemoteArtifactKind.video,
  'mkv': RemoteArtifactKind.video,
  'avi': RemoteArtifactKind.video,
  'm4v': RemoteArtifactKind.video,
  'html': RemoteArtifactKind.web,
  'htm': RemoteArtifactKind.web,
  'mhtml': RemoteArtifactKind.web,
  'md': RemoteArtifactKind.markdown,
  'markdown': RemoteArtifactKind.markdown,
  'txt': RemoteArtifactKind.text,
  'log': RemoteArtifactKind.text,
};

const Set<String> _kExtraDeliverableExts = <String>{'ics', 'vcf'};

const Map<String, String> _kArtifactMimes = <String, String>{
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'bmp': 'image/bmp',
  'svg': 'image/svg+xml',
  'pdf': 'application/pdf', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'doc': 'application/msword', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xls': 'application/vnd.ms-excel',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'csv': 'text/csv', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'ppt': 'application/vnd.ms-powerpoint',
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  'zip': 'application/zip', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'tar': 'application/x-tar', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'gz': 'application/gzip', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'mp3': 'audio/mpeg', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'wav': 'audio/wav', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'm4a': 'audio/mp4', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'mp4': 'video/mp4', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'mov': 'video/quicktime', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'webm': 'video/webm', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'html': 'text/html', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'htm': 'text/html', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'md': 'text/markdown', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'markdown': 'text/markdown', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'txt': 'text/plain', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'json': 'application/json', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'xml': 'text/xml', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'ics': 'text/calendar', // endpoint-exempt: 标准 MIME 类型，非远程端点
  'vcf': 'text/x-vcard', // endpoint-exempt: 标准 MIME 类型，非远程端点
};

/// 提取路径最后一段文件名（兼容 `/` 与 `\`）。
String remoteArtifactBaseName(String path) {
  final int cut = path.lastIndexOf(RegExp(r'[/\\]'));
  return cut < 0 ? path : path.substring(cut + 1);
}

String _extOf(String path) {
  final String name = remoteArtifactBaseName(path);
  final int dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot + 1).toLowerCase();
}

RemoteArtifactKind remoteArtifactKindOf(String path) =>
    _kArtifactKinds[_extOf(path)] ?? RemoteArtifactKind.other;

String remoteArtifactMimeOf(String path) =>
    _kArtifactMimes[_extOf(path)] ??
    'application/octet-stream'; // endpoint-exempt: 标准 MIME 类型，非远程端点

/// 自动派生兜底时，判断一个非 `present` 文件是否属于面向用户的交付物（排除纯代码源码）。
bool isRemoteDeliverablePath(String path) {
  final String ext = _extOf(path);
  if (_kExtraDeliverableExts.contains(ext)) return true;
  return switch (_kArtifactKinds[ext]) {
    null || RemoteArtifactKind.text || RemoteArtifactKind.other => false,
    // Markdown 文档/报告与图片/PDF/表格/演示/压缩包/音视频/网页均可作为交付物。
    _ => true,
  };
}

/// 单个轮次产物文件。
@immutable
class RemoteTurnArtifact {
  const RemoteTurnArtifact({
    required this.path,
    required this.origin,
    required this.turn,
    this.description,
    this.seq,
  });

  final String path;
  final RemoteArtifactOrigin origin;
  final int turn;
  final String? description;
  final int? seq;

  String get name => remoteArtifactBaseName(path);
  RemoteArtifactKind get kind => remoteArtifactKindOf(path);
  String get mimeType => remoteArtifactMimeOf(path);
  bool get delivered => origin == RemoteArtifactOrigin.delivered;

  String get typeLabel {
    final String ext = _extOf(path).toUpperCase();
    final String label = kind.label;
    if (ext.isEmpty) return label;
    if (label == ext || kind == RemoteArtifactKind.other) return ext;
    return '$label · $ext';
  }

  @override
  bool operator ==(Object other) =>
      other is RemoteTurnArtifact &&
      other.path == path &&
      other.origin == origin &&
      other.turn == turn &&
      other.description == description &&
      other.seq == seq;

  @override
  int get hashCode => Object.hash(path, origin, turn, description, seq);
}

/// 单个轮次的产物分组，按 [anchorSeq] 挂载在对应轮末可见行下方。
@immutable
class RemoteTurnArtifactsGroup {
  const RemoteTurnArtifactsGroup({
    required this.turn,
    required this.anchorSeq,
    required this.files,
  });

  /// 轮次号；缓存截断缺 `turn/start` 且事件无轮次号时为 0。
  final int turn;

  /// 该组应紧贴其后的最新可见事件 seq。
  final int anchorSeq;

  final List<RemoteTurnArtifact> files;

  bool get delivered => files.isNotEmpty && files.first.delivered;

  @override
  bool operator ==(Object other) {
    if (other is! RemoteTurnArtifactsGroup) return false;
    if (other.turn != turn || other.anchorSeq != anchorSeq) return false;
    if (other.files.length != files.length) return false;
    for (int i = 0; i < files.length; i++) {
      if (other.files[i] != files[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(turn, anchorSeq, Object.hashAll(files));
}

final RegExp _kMarkdownLinkRe = RegExp(r'\]\(\s*(?:<([^>\n]+)>|([^)\s]+))');
final RegExp _kCodeFenceOrSpanRe = RegExp(
  r'^ {0,3}(`{3,}|~{3,})[\s\S]*?(?:^ {0,3}\1|(?![\s\S]))|`[^`\n]*`',
  multiLine: true,
);
final RegExp _kDrivePrefixRe = RegExp(r'^[A-Za-z]:[\\/]');
final RegExp _kUrlSchemeRe = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:');

/// 从 Markdown 文本提取本地文件链接目标（跳过代码块与 http/https 外链）。
List<String> extractRemoteLinkedPaths(String text, {String? cwd}) {
  if (!text.contains('](')) return const <String>[];
  final Set<String> out = <String>{};
  final String stripped = text.replaceAll(_kCodeFenceOrSpanRe, ' ');
  for (final RegExpMatch m in _kMarkdownLinkRe.allMatches(stripped)) {
    final String raw = (m.group(1) ?? m.group(2) ?? '').trim();
    final String? resolved = resolveRemoteLocalLink(
      raw,
      cwd: cwd,
      bracketed: m.group(1) != null,
    );
    if (resolved != null) out.add(resolved);
  }
  return out.toList(growable: false);
}

/// 将 Markdown 链接目标解析为本地工作区/电脑路径；外链与锚点返回 null。
String? resolveRemoteLocalLink(
  String rawUrl, {
  String? cwd,
  bool bracketed = false,
}) {
  String target = rawUrl.trim();
  if (target.startsWith('<') && target.endsWith('>')) {
    target = target.substring(1, target.length - 1).trim();
    bracketed = true;
  }
  if (target.isEmpty ||
      target.startsWith('#') ||
      target.startsWith('?') ||
      target.startsWith('//')) {
    return null;
  }
  if (_kDrivePrefixRe.hasMatch(target)) {
    final int cut = target.indexOf(RegExp('[?#]'));
    if (cut >= 0) target = target.substring(0, cut);
    if (!bracketed) {
      try {
        target = Uri.decodeFull(target);
      } on Object {
        // 保持原文。
      }
    }
    return resolveSessionPath(target, cwd: cwd);
  }
  final Uri? uri = Uri.tryParse(target);
  if (uri == null) return null;
  if (uri.hasScheme) {
    if (uri.scheme.toLowerCase() != 'file' ||
        (uri.host.isNotEmpty && uri.host.toLowerCase() != 'localhost') ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort) {
      return null;
    }
  } else if (uri.hasAuthority) {
    return null;
  }
  String decoded;
  try {
    decoded = Uri.decodeComponent(uri.path);
  } on FormatException {
    return null;
  }
  if (decoded.isEmpty) return null;
  // file:///D:/foo/bar.md 解码后开头带斜杠，还原 Windows 盘符路径。
  if (decoded.length >= 3 &&
      decoded.startsWith('/') &&
      _kDrivePrefixRe.hasMatch(decoded.substring(1))) {
    decoded = decoded.substring(1);
    return resolveSessionPath(decoded, cwd: cwd);
  }
  if (_kUrlSchemeRe.hasMatch(decoded)) return null;
  if (!decoded.startsWith('/') &&
      cwd != null &&
      cwd.isNotEmpty &&
      !cwd.startsWith('/')) {
    final String sep = cwd.contains('\\') ? '\\' : '/';
    final String cleanCwd =
        cwd.endsWith('/') || cwd.endsWith('\\')
            ? cwd.substring(0, cwd.length - 1)
            : cwd;
    return '$cleanCwd$sep$decoded';
  }
  return resolveSessionPath(decoded, cwd: cwd);
}

class _TurnArtifactScan {
  final Map<String, ToolCallEvent> calls = <String, ToolCallEvent>{};
  final List<ToolResultEvent> results = <ToolResultEvent>[];
  final List<({String path, int seq})> written = <({String path, int seq})>[];
  String? reply;
  int maxSeq = 0;

  void touchSeq(int seq) {
    if (seq > maxSeq) maxSeq = seq;
  }

  bool mentionsFile(String name) =>
      calls.values.any((ToolCallEvent c) => c.arguments.contains(name)) ||
      results.any((ToolResultEvent r) => r.message.text.contains(name));
}

/// 派生每轮产物分组：
/// - 优先采用 `deliverables/presented`；
/// - 未调 `present` 时，自动从本轮 `write`/`create` 新建交付文件及经印证的回复正文链接派生；
/// - 对挂起提问/审批的未完结轮次与缺失 `turn/start` 的 30 条缓存半截轮同样正常挂载。
List<RemoteTurnArtifactsGroup> deriveRemoteTurnArtifacts({
  required ChatTranscript transcript,
  String? cwd,
}) {
  final String? baseDir = cwd ?? transcript.header?.cwd;
  final Map<int, TurnTrace> traceByTurn = <int, TurnTrace>{
    for (final TurnTrace t in transcript.turns) t.turn: t,
  };
  final Map<int, List<PresentedFile>> deliveredByTurn = presentedByTurn(
    transcript.events,
  );
  final Map<int, _TurnArtifactScan> scans = <int, _TurnArtifactScan>{};

  for (final SessionLogEvent event in transcript.events) {
    switch (event) {
      case ToolCallEvent(:final int turn, :final String callId):
        final _TurnArtifactScan scan = scans.putIfAbsent(
          turn,
          _TurnArtifactScan.new,
        );
        scan.calls[callId] = event;
        scan.touchSeq(event.seq);
      case ToolResultEvent(:final int turn):
        final _TurnArtifactScan scan = scans.putIfAbsent(
          turn,
          _TurnArtifactScan.new,
        );
        scan.touchSeq(event.seq);
        if (event.isError) break;
        scan.results.add(event);
        final ToolCallEvent? call = scan.calls[event.callId];
        if (call != null) {
          final String? created = _createdDeliverablePath(
            call,
            event.meta,
            baseDir,
          );
          if (created != null) {
            scan.written.add((path: created, seq: event.seq));
          }
        }
      case AssistantMessageEvent(:final int turn, :final Message message):
        final _TurnArtifactScan scan = scans.putIfAbsent(
          turn,
          _TurnArtifactScan.new,
        );
        scan.touchSeq(event.seq);
        if (message.text.trim().isNotEmpty) {
          scan.reply = message.text;
        }
      default:
        final List<PresentedFile>? presented = presentedFilesOf(event);
        if (presented != null && presented.isNotEmpty) {
          final _TurnArtifactScan scan = scans.putIfAbsent(
            presented.first.turn,
            _TurnArtifactScan.new,
          );
          scan.touchSeq(event.seq);
        }
    }
  }

  final Set<int> allTurns = <int>{
    ...traceByTurn.keys,
    ...deliveredByTurn.keys,
    ...scans.keys,
  };
  final List<RemoteTurnArtifactsGroup> groups = <RemoteTurnArtifactsGroup>[];

  for (final int turn in allTurns) {
    final TurnTrace? trace = traceByTurn[turn];
    final _TurnArtifactScan? scan = scans[turn];
    final List<PresentedFile>? declared = deliveredByTurn[turn];
    final Map<String, RemoteTurnArtifact> files =
        <String, RemoteTurnArtifact>{};

    if (declared != null && declared.isNotEmpty) {
      for (final PresentedFile f in declared) {
        final String resolved = resolveSessionPath(f.path, cwd: baseDir);
        final String? desc =
            f.description != null && f.description!.trim().isNotEmpty
                ? f.description!.trim()
                : null;
        files[resolved] = RemoteTurnArtifact(
          path: resolved,
          origin: RemoteArtifactOrigin.delivered,
          turn: turn,
          description: desc,
          seq: f.seq,
        );
      }
    } else if (scan != null) {
      // 未调 present：回退从本轮 write/create 及经印证回复链接派生。
      for (final ({String path, int seq}) w in scan.written) {
        if (!isRemoteDeliverablePath(w.path)) continue;
        files.putIfAbsent(
          w.path,
          () => RemoteTurnArtifact(
            path: w.path,
            origin: RemoteArtifactOrigin.written,
            turn: turn,
            seq: w.seq,
          ),
        );
      }
      final String? reply = scan.reply;
      if (reply != null) {
        for (final String linked in extractRemoteLinkedPaths(
          reply,
          cwd: baseDir,
        )) {
          if (!isRemoteDeliverablePath(linked)) continue;
          if (!scan.mentionsFile(remoteArtifactBaseName(linked))) continue;
          files.putIfAbsent(
            linked,
            () => RemoteTurnArtifact(
              path: linked,
              origin: RemoteArtifactOrigin.linked,
              turn: turn,
            ),
          );
        }
      }
    }

    if (files.isEmpty) continue;
    final int anchorSeq =
        trace?.endSeq ??
        (scan != null && scan.maxSeq > 0
            ? scan.maxSeq
            : (declared != null && declared.isNotEmpty
                ? declared.last.seq
                : (trace?.startSeq ?? 0)));
    groups.add(
      RemoteTurnArtifactsGroup(
        turn: turn,
        anchorSeq: anchorSeq,
        files: List<RemoteTurnArtifact>.unmodifiable(files.values),
      ),
    );
  }

  groups.sort(
    (RemoteTurnArtifactsGroup a, RemoteTurnArtifactsGroup b) {
      final int cmp = a.anchorSeq.compareTo(b.anchorSeq);
      return cmp != 0 ? cmp : a.turn.compareTo(b.turn);
    },
  );
  return List<RemoteTurnArtifactsGroup>.unmodifiable(groups);
}

String? _createdDeliverablePath(
  ToolCallEvent call,
  Object? meta,
  String? cwd,
) {
  final String name = call.name.toLowerCase();
  Map<String, Object?>? args;
  switch (name) {
    case 'write' || 'write_file' || 'create_file':
      if (meta is Map &&
          meta['operation'] != null &&
          meta['operation'] != 'create' &&
          meta['operation'] != 'write') {
        return null;
      }
    case 'str_replace_editor':
      args = call.decodedArguments;
      if (args?['command'] != 'create') return null;
    default:
      return null;
  }
  final Object? recorded = meta is Map ? meta['path'] : null;
  if (recorded is String && recorded.trim().isNotEmpty) {
    return resolveSessionPath(recorded.trim(), cwd: cwd);
  }
  args ??= call.decodedArguments;
  final Object? arg =
      args?['file_path'] ?? args?['path'] ?? args?['filePath'] ?? args?['target_file'];
  if (arg is! String || arg.trim().isEmpty) return null;
  return resolveSessionPath(arg.trim(), cwd: cwd);
}
