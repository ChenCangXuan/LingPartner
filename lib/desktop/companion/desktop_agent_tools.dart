/// 负责人实际使用工具的运行层。
///
/// 只在本件已授权的工作区根内读写：每次调用重新核对根的真实身份，拒绝绝对
/// 路径、上级跳转和链接，并把每次结果按调用编号回给模型。工具失败是模型可见
/// 的结果，不中断整轮；授权或工作区变化则直接停止，不把旧范围当成新授权。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../router/model_client.dart';
import '../storage_root.dart';
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_observation_models.dart';
import '../workspaces/workspace_root_registry.dart';
import 'desktop_assignment.dart';

typedef DesktopAgentToolFactory = Future<DesktopAgentTools?> Function(
  String workId,
);

typedef DesktopToolGuard = Future<void> Function();

final class DesktopToolScope {
  const DesktopToolScope({
    required this.rootId,
    required this.label,
    required this.path,
    required this.identityDigest,
  });

  final String rootId;
  final String label;
  final String path;
  final String identityDigest;
}

final class DesktopToolTrace {
  const DesktopToolTrace({
    required this.label,
    required this.ok,
    this.written,
    this.version,
  });
  final String? written, version;

  final String label;
  final bool ok;
}

/// 用户可见的工具执行失败。消息可直接展示，不包含本机路径或原始异常。
final class DesktopToolFailure implements Exception {
  const DesktopToolFailure(this.message);

  final String message;
}

final class DesktopAgentRun {
  const DesktopAgentRun({required this.text, required this.traces});

  final String text;
  final List<DesktopToolTrace> traces;
}

/// 从本件关联的工作区解析出可用的工具范围。未关联授权目录时返回 null。
final class DesktopAgentToolProvider {
  DesktopAgentToolProvider({required this._storage, required this._assignment});

  final DesktopStorage _storage;
  final DesktopAssignment _assignment;
  final FileSystemWorkspaceBackend _backend = FileSystemWorkspaceBackend();
  static final _folder = RegExp(r'^w_[0-9a-f]{24}$');

  Future<DesktopAgentTools?> forWork(
    String workId, {
    bool readOnly = false,
  }) async {
    final link = await _assignment.describe(workId);
    final ref = link['workspaceId'];
    if (ref is! String || !_folder.hasMatch(ref)) return null;
    final records = DesktopWorkspaceRegistry.open(_storage).load();
    final record = records[ref];
    if (record == null) return null;
    final WorkspaceRootInspection inspection;
    try {
      inspection = await _backend.inspectRoot(record.path);
    } on Object {
      // 目录被移走或换了真实身份时不开工具，保留普通对话，不用旧范围猜文件。
      return null;
    }
    if (inspection.identityDigest != record.identityDigest) return null;
    return DesktopAgentTools(
      scope: DesktopToolScope(
        rootId: record.rootId,
        label: workspaceRootLabel(record, records.values),
        path: inspection.canonicalPath,
        identityDigest: inspection.identityDigest,
      ),
      readOnly: readOnly,
      backend: _backend,
    );
  }
}

final class DesktopAgentTools {
  DesktopAgentTools({
    required this.scope,
    FileSystemWorkspaceBackend? backend,
    this.readOnly = false,
    this.maxReadBytes = 4 << 20,
    this.maxWriteBytes = 512 << 10,
  }) : _backend = backend ?? FileSystemWorkspaceBackend();

  final DesktopToolScope scope;
  // 复核、讨论等只读场景不暴露写工具；写请求仍会显式失败而不是静默忽略。
  final bool readOnly;
  final int maxReadBytes;
  final int maxWriteBytes;
  final FileSystemWorkspaceBackend _backend;

  static const int _defaultLines = 400;
  static const int _maxLines = 600;
  static const int _maxChars = 24000;

  /// 同一工作区的只读视图。复核和讨论只能核查，不暴露写工具。
  DesktopAgentTools readOnlyView() => DesktopAgentTools(
    scope: scope,
    backend: _backend,
    readOnly: true,
    maxReadBytes: maxReadBytes,
    maxWriteBytes: maxWriteBytes,
  );

  List<Map<String, Object?>> get specs => <Map<String, Object?>>[
    {
      'type': 'function',
      'function': {
        'name': 'workspace_list',
        'description':
            '列出本件已授权工作区内的文件和目录，最多两级、200 项。'
            '只能使用相对位置；不要猜未列出的文件。',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string', 'description': '相对目录，省略或传入 . 表示工作区根。'},
          },
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'workspace_read',
        'description':
            '按行读取本件工作区内一个文本文件，返回内容版本号。'
            '长文件用 startLine 和 lineCount 分段读取。',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string', 'description': '工作区内的相对文件位置。'},
            'startLine': {'type': 'integer', 'description': '从第几行开始，默认 1。'},
            'lineCount': {
              'type': 'integer',
              'description': '读取多少行，默认 400，最多 600。',
            },
          },
          'required': ['path'],
        },
      },
    },
    if (!readOnly)
      {
        'type': 'function',
        'function': {
          'name': 'workspace_write',
          'description':
              '改写本件工作区内一个文本文件的完整内容。'
              '改写前必须先读到同一版本；新建文件时 expectedVersion 留空。'
              '只改用户指定的范围，不改其他文件。',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string', 'description': '工作区内的相对文件位置。'},
              'text': {'type': 'string', 'description': '写入后的完整文件内容。'},
              'expectedVersion': {
                'type': 'string',
                'description': '读取时返回的版本号；新建文件时省略。',
              },
            },
            'required': ['path', 'text'],
          },
        },
      },
  ];

  /// 执行一次工具调用。参数或文件错误以 JSON 返回给模型，授权变化直接抛出。
  Future<String> invoke(
    String name,
    String argumentsJson, {
    DesktopToolGuard? guard,
  }) async {
    await guard?.call();
    await _verifyRoot();
    final Map<String, Object?> args;
    try {
      final raw = jsonDecode(
        argumentsJson.trim().isEmpty ? '{}' : argumentsJson,
      );
      if (raw is! Map) throw const FormatException();
      args = raw.map((key, value) => MapEntry(key.toString(), value));
    } on FormatException {
      return _json(const {'ok': false, 'error': 'bad_arguments'});
    }
    if (name == 'workspace_write' && readOnly) {
      return _json(const {
        'ok': false,
        'error': 'read_only',
        'message': '这次只允许只读核查，没有改动文件。',
      });
    }
    try {
      final result = switch (name) {
        'workspace_list' => await _list(args),
        'workspace_read' => await _read(args),
        'workspace_write' => await _write(args, guard),
        _ => throw const _BadToolInput('unknown_tool', '没有这个工具。'),
      };
      return _json({'ok': true, ...result});
    } on _BadToolInput catch (error) {
      return _json({
        'ok': false,
        'error': error.code,
        'message': error.message,
      });
    } on _VersionConflict catch (error) {
      return _json({
        'ok': false,
        'error': 'version_conflict',
        'currentVersion': error.current,
        'message': '文件已经变化，请重新读取同一文件后再改。',
      });
    } on FileSystemException {
      return _json(const {
        'ok': false,
        'error': 'io_failed',
        'message': '文件暂时无法访问，没有把它当成已完成。',
      });
    }
  }

  Future<void> _verifyRoot() async {
    final WorkspaceRootInspection inspection;
    try {
      inspection = await _backend.inspectRoot(scope.path);
    } on Object {
      throw const DesktopToolFailure('工作区目录已不可用，已停止工具执行。');
    }
    if (inspection.identityDigest != scope.identityDigest ||
        !p.equals(inspection.canonicalPath, scope.path)) {
      throw const DesktopToolFailure('工作区目录已经变化，已停止工具执行，请重新选定工作区。');
    }
  }

  Future<Map<String, Object?>> _list(Map<String, Object?> args) async {
    final rel = _relative(args['path'], allowRoot: true);
    final dirPath = rel.isEmpty ? scope.path : _directoryPath(rel);
    final entities = <Map<String, Object?>>[];
    final pending = <(String, int)>[(dirPath, 0)];
    var truncated = false;
    while (pending.isNotEmpty && entities.length < 200) {
      final (dir, depth) = pending.removeAt(0);
      List<FileSystemEntity> children;
      try {
        children = await Directory(dir).list(followLinks: false).toList();
      } on FileSystemException {
        throw const _BadToolInput('unreadable', '这个目录暂时无法读取。');
      }
      children.sort(
        (a, b) => p
            .basename(a.path)
            .toLowerCase()
            .compareTo(p.basename(b.path).toLowerCase()),
      );
      for (final child in children) {
        final type = FileSystemEntity.typeSync(child.path, followLinks: false);
        if (type == FileSystemEntityType.link) continue;
        final relative = p
            .relative(child.path, from: scope.path)
            .replaceAll('\\', '/');
        if (relative == '..' || relative.startsWith('../')) continue;
        if (type == FileSystemEntityType.directory) {
          entities.add({'path': relative, 'directory': true});
          if (depth + 1 < 2) {
            pending.add((child.path, depth + 1));
          } else {
            truncated = true;
          }
        } else if (type == FileSystemEntityType.file) {
          if (isTransientWorkspaceFile(relative)) continue;
          final stat = await child.stat();
          entities.add({
            'path': relative,
            'size': stat.size,
            'modifiedAt': stat.modified.toUtc().toIso8601String(),
          });
        }
        if (entities.length >= 200) {
          truncated = true;
          break;
        }
      }
    }
    return {
      'path': rel.isEmpty ? '.' : rel,
      'entries': entities,
      'truncated': truncated,
    };
  }

  Future<Map<String, Object?>> _read(Map<String, Object?> args) async {
    final rel = _relative(args['path']);
    if (rel.isEmpty) {
      throw const _BadToolInput('not_a_file', '这里不是可读取的文件。');
    }
    final target = _filePath(rel);
    if (!p.isWithin(scope.path, File(target).resolveSymbolicLinksSync())) {
      throw const _BadToolInput('path_outside_scope', '这个位置不在本件工作区内。');
    }
    final file = File(target);
    final size = await file.length();
    if (size > maxReadBytes) {
      throw const _BadToolInput('too_large', '文件超过可读取的大小上限。');
    }
    final bytes = await file.readAsBytes();
    final String decoded;
    try {
      decoded = utf8.decode(bytes);
    } on FormatException {
      throw const _BadToolInput('not_text', '这个文件不是可读取的文本。');
    }
    final lines = decoded
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    final start = _bounded(args['startLine'], 1, lines.length, 1);
    final count = _bounded(args['lineCount'], 1, _maxLines, _defaultLines);
    var text = lines.skip(start - 1).take(count).join('\n');
    var clipped = false;
    if (text.length > _maxChars) {
      text = text.substring(0, _maxChars);
      clipped = true;
    }
    return {
      'path': rel,
      'version': sha256.convert(bytes).toString(),
      'size': bytes.length,
      'totalLines': lines.length,
      'startLine': start,
      'text': text,
      'truncated': clipped || start - 1 + count < lines.length,
    };
  }

  Future<Map<String, Object?>> _write(
    Map<String, Object?> args,
    DesktopToolGuard? guard,
  ) async {
    final rel = _relative(args['path']);
    if (rel.isEmpty) {
      throw const _BadToolInput('not_a_file', '这里不是可写入的文件。');
    }
    final text = args['text'];
    if (text is! String) {
      throw const _BadToolInput('bad_arguments', '缺少要写入的正文。');
    }
    if (text.length > maxWriteBytes ||
        utf8.encode(text).length > maxWriteBytes) {
      throw const _BadToolInput('too_large', '要写入的内容超过大小上限。');
    }
    final expected = args['expectedVersion'];
    if (expected != null && expected is! String) {
      throw const _BadToolInput('bad_arguments', '版本号格式不对。');
    }
    final target = _filePath(rel, writing: true);
    final type = FileSystemEntity.typeSync(target, followLinks: false);
    final bool created;
    String? previous;
    if (type == FileSystemEntityType.notFound) {
      if (expected is String && expected.isNotEmpty) {
        throw const _BadToolInput('version_conflict', '文件不存在，不能按已有版本改写。');
      }
      final parent = Directory(p.dirname(target));
      if (!await parent.exists()) {
        throw const _BadToolInput('parent_missing', '上级目录不存在。');
      }
      final realParent = parent.resolveSymbolicLinksSync();
      if (!p.equals(scope.path, realParent) &&
          !p.isWithin(scope.path, realParent)) {
        throw const _BadToolInput('path_outside_scope', '这个位置不在本件工作区内。');
      }
      created = true;
    } else if (type == FileSystemEntityType.file) {
      if (expected is! String || expected.isEmpty) {
        throw const _BadToolInput('expected_version_required', '改写前必须先读到同一版本。');
      }
      if (await File(target).length() > maxWriteBytes) {
        throw const _BadToolInput('too_large', '原件过大，不能直接改写。');
      }
      final bytes = await File(target).readAsBytes();
      previous = sha256.convert(bytes).toString();
      if (previous != expected) throw _VersionConflict(previous);
      if (!p.isWithin(scope.path, File(target).resolveSymbolicLinksSync())) {
        throw const _BadToolInput('path_outside_scope', '这个位置不在本件工作区内。');
      }
      created = false;
    } else {
      throw const _BadToolInput('not_a_file', '这里不是可写入的文件。');
    }
    await guard?.call();
    await _verifyRoot();
    final temp = File('$target.${Random.secure().nextInt(1 << 32)}.lingtmp');
    await temp.create(exclusive: true);
    try {
      await temp.writeAsString(text, flush: true);
      await guard?.call();
      await _verifyRoot();
      // Recheck in the same turn as the rename, after the last authorization.
      final checked = _filePath(rel, writing: true);
      final currentType = FileSystemEntity.typeSync(
        checked,
        followLinks: false,
      );
      if (created) {
        if (currentType != FileSystemEntityType.notFound) {
          throw const _BadToolInput('version_conflict', '同名文件已经存在，请先读取。');
        }
      } else {
        if (currentType != FileSystemEntityType.file ||
            File(checked).lengthSync() > maxWriteBytes) {
          throw const _BadToolInput('version_conflict', '原件已变化，请重新读取。');
        }
        final actual = sha256
            .convert(File(checked).readAsBytesSync())
            .toString();
        if (actual != previous) throw _VersionConflict(actual);
      }
      temp.renameSync(checked);
    } finally {
      if (await temp.exists()) {
        await temp.delete();
      }
    }
    final written = await File(target).readAsBytes();
    return {
      'path': rel,
      'version': sha256.convert(written).toString(),
      'previousVersion': previous,
      'created': created,
      'size': written.length,
    };
  }

  String _relative(Object? value, {bool allowRoot = false}) {
    if (value == null) {
      if (allowRoot) return '';
      throw const _BadToolInput('bad_arguments', '缺少文件位置。');
    }
    if (value is! String) {
      throw const _BadToolInput('bad_arguments', '文件位置格式不对。');
    }
    final text = value.trim().replaceAll('\\', '/');
    if (text.isEmpty || text == '.') {
      if (allowRoot) return '';
      throw const _BadToolInput('not_a_file', '这里不是可读取的文件。');
    }
    if (text.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(text)) {
      throw const _BadToolInput('path_outside_scope', '只能使用工作区内的相对位置。');
    }
    final parts = <String>[];
    for (final part in text.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        throw const _BadToolInput('path_outside_scope', '不能跳出本件工作区。');
      }
      parts.add(part);
    }
    return parts.join('/');
  }

  String _directoryPath(String rel) {
    var current = scope.path;
    for (final part in rel.split('/')) {
      current = p.join(current, part);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const _BadToolInput('path_outside_scope', '不能访问链接或目录联接。');
      }
      if (type != FileSystemEntityType.directory) {
        throw const _BadToolInput('not_a_directory', '这里不是目录。');
      }
    }
    final target = p.normalize(current);
    if (!p.isWithin(scope.path, target)) {
      throw const _BadToolInput('path_outside_scope', '这个位置不在本件工作区内。');
    }
    return target;
  }

  String _filePath(String rel, {bool writing = false}) {
    var current = scope.path;
    final parts = rel.split('/');
    for (var index = 0; index < parts.length; index++) {
      current = p.join(current, parts[index]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const _BadToolInput('path_outside_scope', '不能访问链接或目录联接。');
      }
      final last = index == parts.length - 1;
      if (!last && type != FileSystemEntityType.directory) {
        throw const _BadToolInput('path_missing', '路径中的目录不存在。');
      }
      if (last &&
          type != FileSystemEntityType.file &&
          !(writing && type == FileSystemEntityType.notFound)) {
        throw const _BadToolInput('not_a_file', '这里不是文件。');
      }
    }
    final target = p.normalize(current);
    if (!p.isWithin(scope.path, target)) {
      throw const _BadToolInput('path_outside_scope', '这个位置不在本件工作区内。');
    }
    return target;
  }

  static int _bounded(Object? value, int min, int max, int fallback) {
    if (value is! int) return fallback;
    if (value < min) return min;
    if (value > max) return max;
    return value;
  }

  static String _json(Map<String, Object?> value) => jsonEncode(value);
}

final class _BadToolInput implements Exception {
  const _BadToolInput(this.code, this.message);

  final String code;
  final String message;
}

final class _VersionConflict implements Exception {
  const _VersionConflict(this.current);

  final String current;
}

/// 在授权范围内跑完一次真实的工具对话。
///
/// 每次模型请求和每次工具调用前都走 guard；工作暂停、改派或授权撤销时立即
/// 抛出，不执行剩余调用，也不把半截结果当成完成。
Future<DesktopAgentRun> runDesktopAgentLoop({
  required RouterModelClient model,
  required List<ModelMessage> messages,
  required DesktopAgentTools tools,
  required DesktopToolGuard guard,
  ModelCancellation? cancellation,
  int maxRounds = 6,
  int maxToolCalls = 12,
}) async {
  final conversation = List<ModelMessage>.of(messages);
  final traces = <DesktopToolTrace>[];
  var calls = 0;
  for (var round = 0; round < maxRounds; round++) {
    await guard();
    if (cancellation?.isCancelled == true) {
      throw const DesktopToolFailure('这次执行已停止。');
    }
    final response = await model.complete(
      ModelRequest(
        messages: conversation,
        tools: tools.specs,
        cancellation: cancellation,
        beforeDispatch: guard,
      ),
    );
    if (response.interrupted) {
      throw const DesktopToolFailure('回答中断了，没有把这次当成完成。');
    }
    if (!response.wantsTools) {
      final text = response.content.trim();
      if (text.isEmpty) {
        throw const DesktopToolFailure('没有收到可用的答复。');
      }
      final reason = response.finishReason;
      if (reason != null && reason != 'stop' && reason != 'end_turn') {
        throw const DesktopToolFailure('答复没有完整结束，请缩小范围后再试。');
      }
      return DesktopAgentRun(text: text, traces: List.unmodifiable(traces));
    }
    calls += response.toolCalls.length;
    if (calls > maxToolCalls) {
      throw const DesktopToolFailure('这一步要用到的工具太多，已停下。请缩小范围再试。');
    }
    conversation.add(
      ModelMessage.assistant(response.content, toolCalls: response.toolCalls),
    );
    for (final call in response.toolCalls) {
      if (cancellation?.isCancelled == true) {
        throw const DesktopToolFailure('这次执行已停止。');
      }
      final encoded = await tools.invoke(
        call.name,
        call.argumentsJson,
        guard: guard,
      );
      conversation.add(ModelMessage.tool(call.id, encoded));
      traces.add(desktopToolTrace(call.name, call.argumentsJson, encoded));
    }
  }
  throw const DesktopToolFailure('工具轮次超过上限，已停下。请把要做的事拆小后再试。');
}

DesktopToolTrace desktopToolTrace(
  String name,
  String argumentsJson,
  String resultJson,
) {
  Map<String, Object?>? args;
  Map<String, Object?>? result;
  try {
    final raw = jsonDecode(argumentsJson);
    if (raw is Map) args = raw.map((k, v) => MapEntry(k.toString(), v));
  } on Object {
    args = null;
  }
  try {
    final raw = jsonDecode(resultJson);
    if (raw is Map) result = raw.map((k, v) => MapEntry(k.toString(), v));
  } on Object {
    result = null;
  }
  final rawPath = args?['path'];
  final targetPath = rawPath is String ? rawPath.trim() : '';
  final target = targetPath.isEmpty || targetPath == '.' ? '目录' : targetPath;
  final ok = result?['ok'] == true;
  final label = switch (name) {
    'workspace_list' => '查看 $target',
    'workspace_read' => '读取 $target',
    'workspace_write' when ok && result?['created'] == true => '新建 $target',
    'workspace_write' => '修改 $target',
    _ => '工具 $name',
  };
  return DesktopToolTrace(
    label: label,
    ok: ok,
    written: ok && name == 'workspace_write' ? targetPath : null,
    version: result?['version'] as String?,
  );
}

/// 把实际发生的工具调用附在答复末尾，避免模型只说做了而用户无法核对。
String desktopToolEvidence(List<DesktopToolTrace> traces) {
  if (traces.isEmpty) return '';
  final done = <String>[];
  final failed = <String>[];
  for (final trace in traces) {
    final bucket = trace.ok ? done : failed;
    if (!bucket.contains(trace.label)) bucket.add(trace.label);
  }
  final buffer = StringBuffer('\n\n这次实际用到：');
  if (done.isNotEmpty) buffer.write(done.take(8).join('、'));
  if (failed.isNotEmpty) {
    if (done.isNotEmpty) buffer.write('；');
    buffer.write('未完成：${failed.take(4).join('、')}');
  }
  buffer.write('。');
  return buffer.toString();
}
