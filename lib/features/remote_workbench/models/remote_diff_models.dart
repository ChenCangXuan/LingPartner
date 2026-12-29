/// 远控工具差异对比、涉改文件聚合与会话导出格式模型。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show immutable;

/// 从工具结果中提取的差异行。
enum RemoteDiffLineKind { context, added, removed, hunk }

@immutable
class RemoteDiffLine {
  const RemoteDiffLine({required this.kind, required this.text});

  final RemoteDiffLineKind kind;
  final String text;
}

/// 工具改动对比摘要。
@immutable
class RemoteDiffBlock {
  const RemoteDiffBlock({required this.lines, this.filePath});

  final String? filePath;
  final List<RemoteDiffLine> lines;
}

/// 被 `smart_compact.v2` 截断的工具事件元信息，供按需单帧直取完整内容使用。
@immutable
class RemoteTruncationInfo {
  const RemoteTruncationInfo({
    required this.seq,
    this.fullBytes,
    this.isResult = true,
  });

  /// 宿主事件日志中的真实 `seq`（结果截断对应 `ToolResultEvent.seq`）。
  final int seq;

  /// 原始未截断事件近似字节数（来自 `_dshpFullBytes`）。
  final int? fullBytes;

  /// 是否为工具结果截断（false 表示工具参数截断）。
  final bool isResult;
}

/// 从 [ChatTranscript] 原始事件日志中检测某条工具卡片是否带有 `_dshpTruncated` 截断标记。
RemoteTruncationInfo? extractToolTruncationInfo(
  ChatTranscript transcript,
  ToolChatItem item,
) {
  for (final SessionLogEvent event in transcript.events) {
    if (event is ToolResultEvent && event.callId == item.callId) {
      if (event.data['_dshpTruncated'] == true) {
        final Object? rawBytes = event.data['_dshpFullBytes'];
        return RemoteTruncationInfo(
          seq: event.seq,
          fullBytes: rawBytes is num ? rawBytes.toInt() : null,
          isResult: true,
        );
      }
    }
  }
  for (final SessionLogEvent event in transcript.events) {
    final bool isMatchingCall =
        (event is ToolCallEvent && event.callId == item.callId) ||
        (event is AssistantMessageEvent &&
            event.message.toolCalls.any((ToolCallPart c) => c.id == item.callId));
    if (isMatchingCall && event.data['_dshpTruncated'] == true) {
      final Object? rawBytes = event.data['_dshpFullBytes'];
      return RemoteTruncationInfo(
        seq: event.seq,
        fullBytes: rawBytes is num ? rawBytes.toInt() : null,
        isResult: false,
      );
    }
  }
  if (item.meta is Map && (item.meta! as Map)['_dshpTruncated'] == true) {
    final int? seq = item.seq;
    if (seq != null) {
      final Object? rawBytes = (item.meta! as Map)['_dshpFullBytes'];
      return RemoteTruncationInfo(
        seq: seq,
        fullBytes: rawBytes is num ? rawBytes.toInt() : null,
        isResult: true,
      );
    }
  }
  return null;
}

/// 将截断原文大小格式化为可读中文体积（如 `12 KB`、`1.4 MB`）。
String? formatTruncationBytes(int? bytes) {
  if (bytes == null || bytes <= 0) return null;
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(bytes < 10 * 1024 ? 1 : 0)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 尝试从 `ToolChatItem.meta`（含 `meta.diffs[]` 多文件数组与新建/删除单边文本）或结果文本解析全部行级 Diff。
List<RemoteDiffBlock> extractRemoteDiffs(Object? meta, String resultText) {
  final List<RemoteDiffBlock> out = <RemoteDiffBlock>[];
  if (meta is Map) {
    final Object? diffsObj = meta['diffs'];
    if (diffsObj is List && diffsObj.isNotEmpty) {
      for (final Object? entry in diffsObj) {
        if (entry is Map) {
          final RemoteDiffBlock? block = _extractDiffFromMap(entry);
          if (block != null) out.add(block);
        }
      }
      if (out.isNotEmpty) return out;
    }
    final RemoteDiffBlock? single = _extractDiffFromMap(meta);
    if (single != null) return <RemoteDiffBlock>[single];
  }
  if (resultText.contains('\n@@ ') || resultText.startsWith('@@ ')) {
    final RemoteDiffBlock? fromText = _parseUnifiedDiff(resultText, null);
    if (fromText != null) return <RemoteDiffBlock>[fromText];
  }
  return const <RemoteDiffBlock>[];
}

RemoteDiffBlock? _extractDiffFromMap(Map<Object?, Object?> map) {
  String? filePath;
  final Object? pathObj = map['path'] ?? map['filePath'] ?? map['file'];
  if (pathObj is String && pathObj.trim().isNotEmpty) {
    filePath = pathObj.trim();
  }
  final Object? diffObj =
      map['hunk'] ?? map['diff'] ?? map['patch'] ?? map['unifiedDiff'];
  if (diffObj is String && diffObj.trim().isNotEmpty) {
    return _parseUnifiedDiff(diffObj, filePath);
  }
  final Object? oldObj = map['oldText'];
  final Object? newObj = map['newText'];
  final bool hasOld = oldObj is String;
  final bool hasNew = newObj is String;
  if (hasOld || hasNew) {
    final List<RemoteDiffLine> lines = <RemoteDiffLine>[];
    if (hasOld && oldObj.isNotEmpty) {
      for (final String l in oldObj.split('\n')) {
        lines.add(RemoteDiffLine(kind: RemoteDiffLineKind.removed, text: '- $l'));
      }
    }
    if (hasNew && newObj.isNotEmpty) {
      for (final String l in newObj.split('\n')) {
        lines.add(RemoteDiffLine(kind: RemoteDiffLineKind.added, text: '+ $l'));
      }
    }
    if (lines.isNotEmpty) {
      return RemoteDiffBlock(filePath: filePath, lines: lines);
    }
  }
  return null;
}

RemoteDiffBlock? _parseUnifiedDiff(String rawDiff, String? initialPath) {
  if (rawDiff.trim().isEmpty) return null;
  String? filePath = initialPath;
  final List<RemoteDiffLine> parsed = <RemoteDiffLine>[];
  for (final String line in rawDiff.split('\n')) {
    if (line.startsWith('+++ ') && filePath == null) {
      final String candidate = line.substring(4).trim();
      if (candidate.isNotEmpty && candidate != '/dev/null') {
        filePath = candidate.replaceFirst(RegExp(r'^[ab]/'), '');
      }
      continue;
    }
    if (line.startsWith('--- ')) continue;
    if (line.startsWith('@@')) {
      parsed.add(RemoteDiffLine(kind: RemoteDiffLineKind.hunk, text: line));
    } else if (line.startsWith('+')) {
      parsed.add(RemoteDiffLine(kind: RemoteDiffLineKind.added, text: line));
    } else if (line.startsWith('-')) {
      parsed.add(RemoteDiffLine(kind: RemoteDiffLineKind.removed, text: line));
    } else {
      parsed.add(RemoteDiffLine(kind: RemoteDiffLineKind.context, text: line));
    }
  }
  if (parsed.isEmpty) return null;
  return RemoteDiffBlock(filePath: filePath, lines: parsed);
}

/// 尝试从 `ToolChatItem.meta` 或结果文本解析首个行级 Diff（兼容单文件调用方）。
RemoteDiffBlock? extractRemoteDiff(Object? meta, String resultText) {
  final List<RemoteDiffBlock> blocks = extractRemoteDiffs(meta, resultText);
  return blocks.isEmpty ? null : blocks.first;
}

/// 涉改文件聚合视图（V1.6-W5 会话详情-改动，W2-B 扩展双列行号与轮次改动卡）。
@immutable
class RemoteChangedFile {
  const RemoteChangedFile({
    required this.filePath,
    required this.blocks,
    required this.addedLines,
    required this.removedLines,
    this.created = false,
  });

  final String filePath;
  final List<RemoteDiffBlock> blocks;
  final int addedLines;
  final int removedLines;
  final bool created;

  String get fileName {
    final int cut = filePath.lastIndexOf(RegExp(r'[/\\]'));
    return cut < 0 ? filePath : filePath.substring(cut + 1);
  }

  String get directory {
    final int cut = filePath.lastIndexOf(RegExp(r'[/\\]'));
    return cut <= 0 ? '' : filePath.substring(0, cut);
  }

  /// 拼接统一 diff 补丁文本（供一键复制补丁）。
  String get patch {
    final StringBuffer sb = StringBuffer()
      ..writeln('--- a/$filePath')
      ..writeln('+++ b/$filePath');
    for (final RemoteDiffBlock b in blocks) {
      for (final RemoteDiffLine l in b.lines) {
        sb.writeln(l.text);
      }
    }
    return sb.toString().trimRight();
  }
}

/// 带双列旧/新行号的差异行（供多文件横滑双列行号 Diff 页使用）。
@immutable
class RemoteNumberedDiffRow {
  const RemoteNumberedDiffRow({
    required this.kind,
    required this.text,
    this.oldLine,
    this.newLine,
  });

  final RemoteDiffLineKind kind;
  final String text;
  final int? oldLine;
  final int? newLine;
}

final RegExp _kHunkHeaderRe = RegExp(
  r'^@@\s*-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s*@@',
);

/// 将单个 [RemoteChangedFile] 的全部块展开为带双列旧/新行号的行序列。
List<RemoteNumberedDiffRow> buildRemoteNumberedDiffRows(
  RemoteChangedFile file,
) {
  final List<RemoteNumberedDiffRow> out = <RemoteNumberedDiffRow>[];
  for (final RemoteDiffBlock block in file.blocks) {
    int? oldNo;
    int? newNo;
    bool hasExplicitHunk = false;
    for (final RemoteDiffLine line in block.lines) {
      if (line.kind == RemoteDiffLineKind.hunk) {
        hasExplicitHunk = true;
        final RegExpMatch? m = _kHunkHeaderRe.firstMatch(line.text.trim());
        if (m != null) {
          oldNo = int.tryParse(m.group(1)!);
          newNo = int.tryParse(m.group(2)!);
        }
        out.add(
          RemoteNumberedDiffRow(
            kind: RemoteDiffLineKind.hunk,
            text: line.text,
          ),
        );
        continue;
      }
      if (!hasExplicitHunk && oldNo == null && newNo == null) {
        oldNo = file.created ? null : 1;
        newNo = 1;
      }
      final String body =
          (line.text.startsWith('+') ||
                  line.text.startsWith('-') ||
                  line.text.startsWith(' '))
              ? line.text.substring(1)
              : line.text;
      switch (line.kind) {
        case RemoteDiffLineKind.added:
          out.add(
            RemoteNumberedDiffRow(
              kind: RemoteDiffLineKind.added,
              text: body,
              newLine: newNo,
            ),
          );
          if (newNo != null) newNo += 1;
        case RemoteDiffLineKind.removed:
          out.add(
            RemoteNumberedDiffRow(
              kind: RemoteDiffLineKind.removed,
              text: body,
              oldLine: oldNo,
            ),
          );
          if (oldNo != null) oldNo += 1;
        case RemoteDiffLineKind.context:
          out.add(
            RemoteNumberedDiffRow(
              kind: RemoteDiffLineKind.context,
              text: body,
              oldLine: oldNo,
              newLine: newNo,
            ),
          );
          if (oldNo != null) oldNo += 1;
          if (newNo != null) newNo += 1;
        case RemoteDiffLineKind.hunk:
          break;
      }
    }
  }
  return out;
}

/// 从一组工具调用中聚合涉改文件列表（用于单轮改动卡 `ChangeCard`）。
List<RemoteChangedFile> extractChangedFilesFromTools(
  Iterable<ToolChatItem> tools,
) {
  final Map<String, List<RemoteDiffBlock>> byPath =
      <String, List<RemoteDiffBlock>>{};
  final Set<String> createdPaths = <String>{};
  int unnamedIndex = 0;
  for (final ToolChatItem item in tools) {
    final List<RemoteDiffBlock> blocks = extractRemoteDiffs(
      item.meta,
      item.resultText,
    );
    final bool metaCreated =
        item.meta is Map && (item.meta! as Map)['operation'] == 'create';
    for (final RemoteDiffBlock block in blocks) {
      final String key =
          (block.filePath != null && block.filePath!.trim().isNotEmpty)
          ? block.filePath!.trim()
          : '改动片段 ${++unnamedIndex}';
      byPath.putIfAbsent(key, () => <RemoteDiffBlock>[]).add(block);
      if (metaCreated) {
        createdPaths.add(key);
      } else if (item.meta is Map &&
          (item.meta! as Map)['oldText'] == null &&
          (item.meta! as Map)['newText'] is String) {
        createdPaths.add(key);
      }
    }
  }
  final List<RemoteChangedFile> out = <RemoteChangedFile>[];
  for (final MapEntry<String, List<RemoteDiffBlock>> entry in byPath.entries) {
    int added = 0;
    int removed = 0;
    for (final RemoteDiffBlock b in entry.value) {
      for (final RemoteDiffLine l in b.lines) {
        if (l.kind == RemoteDiffLineKind.added) added++;
        if (l.kind == RemoteDiffLineKind.removed) removed++;
      }
    }
    out.add(
      RemoteChangedFile(
        filePath: entry.key,
        blocks: List<RemoteDiffBlock>.unmodifiable(entry.value),
        addedLines: added,
        removedLines: removed,
        created: createdPaths.contains(entry.key) || (removed == 0 && added > 0),
      ),
    );
  }
  return List<RemoteChangedFile>.unmodifiable(out);
}

/// 从 [ChatTranscript] 的所有工具结果中聚合涉改文件列表与增删行统计。
List<RemoteChangedFile> extractSessionChangedFiles(ChatTranscript transcript) =>
    extractChangedFilesFromTools(transcript.items.whereType<ToolChatItem>());

/// 提取工具调用指向的主要文件路径（供工具详情头一键「预览」使用）。
String? extractRemoteToolTargetPath({
  required String arguments,
  Object? meta,
  String? resultText,
  String? cwd,
}) {
  if (meta is Map) {
    final Object? diffs = meta['diffs'];
    if (diffs is List && diffs.isNotEmpty && diffs.first is Map) {
      final Object? p =
          (diffs.first as Map)['path'] ?? (diffs.first as Map)['filePath'];
      if (p is String && p.trim().isNotEmpty) {
        return resolveSessionPath(p.trim(), cwd: cwd);
      }
    }
    final Object? direct = meta['path'] ?? meta['filePath'] ?? meta['file'];
    if (direct is String && direct.trim().isNotEmpty) {
      return resolveSessionPath(direct.trim(), cwd: cwd);
    }
  }
  final String trimmed = arguments.trim();
  if (trimmed.startsWith('{')) {
    try {
      final Object? decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        for (final String key in const <String>[
          'path',
          'file_path',
          'filePath',
          'target_file',
          'image_path',
          'imagePath',
          'filename',
          'file',
        ]) {
          final Object? value = decoded[key];
          if (value is String && value.trim().isNotEmpty) {
            return resolveSessionPath(value.trim(), cwd: cwd);
          }
        }
      }
    } on Object {
      // 流式半截 JSON 时静默忽略。
    }
  }
  if (resultText != null) {
    final RemoteDiffBlock? first = extractRemoteDiff(meta, resultText);
    if (first?.filePath != null && first!.filePath!.trim().isNotEmpty) {
      return resolveSessionPath(first.filePath!.trim(), cwd: cwd);
    }
  }
  return null;
}

/// 判断路径是否为电脑端 `officeToPdf/render` 支持转换预览的 Office 文档。
bool isOfficePreviewablePath(String path) {
  final String lower = path.trim().toLowerCase();
  return lower.endsWith('.doc') ||
      lower.endsWith('.docx') ||
      lower.endsWith('.xls') ||
      lower.endsWith('.xlsx') ||
      lower.endsWith('.ppt') ||
      lower.endsWith('.pptx');
}

/// 将 [ChatTranscript] 导出为可读 Markdown 文本。
String formatTranscriptMarkdown(String title, ChatTranscript transcript) {
  final StringBuffer sb = StringBuffer()
    ..writeln('# $title')
    ..writeln();
  for (final ChatItem item in transcript.items) {
    switch (item) {
      case UserChatItem(:final text):
        sb
          ..writeln('## 我')
          ..writeln()
          ..writeln(text)
          ..writeln();
      case AssistantChatItem(:final text, :final reasoning):
        sb
          ..writeln('## 电脑端助手')
          ..writeln();
        if (reasoning.trim().isNotEmpty) {
          sb
            ..writeln('<details><summary>思考过程</summary>')
            ..writeln()
            ..writeln(reasoning.trim())
            ..writeln()
            ..writeln('</details>')
            ..writeln();
        }
        if (text.trim().isNotEmpty) {
          sb
            ..writeln(text.trim())
            ..writeln();
        }
      case ToolChatItem(:final name, :final resultText, :final status):
        sb
          ..writeln('### 工具：$name${status == ToolStatus.failed ? '（失败）' : ''}')
          ..writeln();
        if (resultText.trim().isNotEmpty) {
          sb
            ..writeln('```text')
            ..writeln(resultText.trim())
            ..writeln('```')
            ..writeln();
        }
      case NoticeChatItem(:final kind, :final text):
        sb
          ..writeln('> [$kind] $text')
          ..writeln();
    }
  }
  return sb.toString().trimRight();
}

/// 将 [ChatTranscript] 导出为结构化 JSON 文本。
String formatTranscriptJson(
  String sessionId,
  String title,
  ChatTranscript transcript,
) {
  final List<Map<String, Object?>> items = <Map<String, Object?>>[];
  for (final ChatItem item in transcript.items) {
    switch (item) {
      case UserChatItem(:final seq, :final time, :final text):
        items.add(<String, Object?>{
          'role': 'user',
          'seq': seq,
          'time': time.toUtc().toIso8601String(),
          'text': text,
        });
      case AssistantChatItem(
        :final id,
        :final seq,
        :final text,
        :final reasoning,
      ):
        items.add(<String, Object?>{
          'role': 'assistant',
          'id': id,
          'seq': seq,
          'reasoning': reasoning,
          'text': text,
        });
      case ToolChatItem(
        :final callId,
        :final name,
        :final arguments,
        :final resultText,
        :final status,
      ):
        items.add(<String, Object?>{
          'role': 'tool',
          'callId': callId,
          'name': name,
          'arguments': arguments,
          'result': resultText,
          'isError': status == ToolStatus.failed,
        });
      case NoticeChatItem(:final kind, :final text):
        items.add(<String, Object?>{
          'role': 'notice',
          'kind': kind,
          'text': text,
        });
    }
  }
  return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
    'sessionId': sessionId,
    'title': title,
    'exportedAt': DateTime.now().toUtc().toIso8601String(),
    'items': items,
  });
}
