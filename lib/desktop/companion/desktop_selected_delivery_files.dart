import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../local_rpc_types.dart';
import 'desktop_author.dart' show desktopOutputsMatch;
import 'desktop_documents.dart';

const desktopSelectedChunkSize = 32768;
const _mib = 1024 * 1024;

final class DesktopSelectionIssue implements Exception {
  const DesktopSelectionIssue(this.message);
  final String message;
}

/// 确认页与后台使用相同的文件清单。原件路径仅留在窗口。
final class DesktopSelectedFile {
  const DesktopSelectedFile(this.name, this.size, this.digest);

  final String name, digest;
  final int size;

  bool get previewable => const {
    '.xlsx',
    '.md',
    '.markdown',
    '.txt',
  }.contains(p.extension(name).toLowerCase());

  RpcValues toRpc() => {'name': name, 'size': size, 'sha256': digest};

  static List<DesktopSelectedFile> parse(Object? raw, String requestText) {
    if (raw is! List) throw LocalRpcError.invalidParams;
    final files = <DesktopSelectedFile>[];
    for (final item in raw) {
      if (item is! RpcValues || item.length != 3) {
        throw LocalRpcError.invalidParams;
      }
      final name = item['name'];
      final size = item['size'];
      final digest = item['sha256'];
      if (name is! String ||
          size is! int ||
          digest is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        throw LocalRpcError.invalidParams;
      }
      files.add(DesktopSelectedFile(name, size, digest));
    }
    _check(requestText, [for (final file in files) (file.name, file.size)]);
    return files;
  }

  static void _check(String requestText, List<(String, int)> files) {
    if (files.isEmpty || files.length > 8) {
      throw const DesktopSelectionIssue('请为这一版选择 1 到 8 份成品。');
    }
    final names = <String>{};
    for (final (name, size) in files) {
      if (name.isEmpty ||
          name != name.trim() ||
          name.endsWith('.') ||
          utf8.encode(name).length > 255 ||
          RegExp(
            r'[\\/:*?"<>|\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]|%[0-9a-fA-F]{2}',
          ).hasMatch(name) ||
          RegExp(
            r'^(con|conin\$|conout\$|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])$',
            caseSensitive: false,
          ).hasMatch(name.split('.').first.trimRight())) {
        throw const DesktopSelectionIssue('有文件名无法保存，请改用简短的文件名后重选。');
      }
      if (!names.add(name.toLowerCase())) {
        throw DesktopSelectionIssue('有两份文件同名，请先为“$name”改名。');
      }
      if (size < 1 || size > 8 * _mib) {
        throw DesktopSelectionIssue('“$name”需要有内容，且不能超过 8 MiB。');
      }
      if (size > _mib &&
          const {
            '.md',
            '.markdown',
            '.txt',
          }.contains(p.extension(name).toLowerCase())) {
        throw DesktopSelectionIssue('“$name”超过文稿预览上限，请将每份文稿控制在 1 MiB 内。');
      }
    }
    if (!desktopOutputsMatch(requestText, names, selected: true)) {
      throw const DesktopSelectionIssue('所选文件的份数或格式与本版要求不符，请核对后重选。');
    }
  }
}

/// 只在桌面窗口运行。打开确认页时锁定内容摘要，用户采纳后再分段发送。
final class DesktopSelectedFiles {
  DesktopSelectedFiles._(this._sources, this.files);

  final List<File> _sources;
  final List<DesktopSelectedFile> files;

  static Future<DesktopSelectedFiles> inspect(
    List<String> paths,
    String requestText,
  ) async {
    final sources = paths.map(File.new).toList(growable: false);
    final entries = <(String, int)>[];
    for (final file in sources) {
      await _regular(file);
      entries.add((p.basename(file.path), await file.length()));
    }
    DesktopSelectedFile._check(requestText, entries);
    final files = <DesktopSelectedFile>[];
    for (final (index, file) in sources.indexed) {
      final (name, size) = entries[index];
      final digest = await sha256.bind(file.openRead(0, size)).single;
      files.add(DesktopSelectedFile(name, size, digest.toString()));
    }
    return DesktopSelectedFiles._(sources, List.unmodifiable(files));
  }

  static Future<void> _regular(File file) async {
    if (!p.isAbsolute(file.path) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const DesktopSelectionIssue('请选择本机已保存的文件。');
    }
  }

  Future<String> preview(int index) async {
    final source = _sources[index];
    final file = files[index];
    if (!file.previewable) throw const DesktopSelectionIssue('这份文件暂时无法预览。');
    await _regular(source);
    final reader = await source.open();
    try {
      if (await reader.length() != file.size) throw _changed;
      final bytes = await reader.read(file.size);
      if (bytes.length != file.size ||
          await reader.length() != file.size ||
          sha256.convert(bytes).toString() != file.digest) {
        throw _changed;
      }
      return await DesktopDocuments.readVerifiedLocal(bytes, path: file.name);
    } finally {
      await reader.close();
    }
  }

  Future<String> review({
    required String workId,
    required int version,
    required int revision,
    required Future<RpcValues> Function(String, RpcValues) request,
    required bool Function() active,
  }) async {
    if (!canReview) throw const DesktopSelectionIssue('请选择合计不超过 24 KiB 的短文稿。');
    return _transfer(
      workId: workId,
      version: version,
      revision: revision,
      request: request,
      active: active,
      progress: (_, _) {},
      reviewOnly: true,
    );
  }

  bool get canReview =>
      files.isNotEmpty &&
      files.every(
        (file) => const {
          '.md',
          '.markdown',
          '.txt',
        }.contains(p.extension(file.name).toLowerCase()),
      ) &&
      files.fold<int>(0, (n, file) => n + file.size) <= 24 * 1024;

  Future<void> adopt({
    required String workId,
    required int version,
    required int revision,
    required Future<RpcValues> Function(String, RpcValues) request,
    required bool Function() active,
    required void Function(int sent, int total) progress,
  }) async {
    await _transfer(
      workId: workId,
      version: version,
      revision: revision,
      request: request,
      active: active,
      progress: progress,
      reviewOnly: false,
    );
  }

  Future<String> _transfer({
    required bool reviewOnly,
    required String workId,
    required int version,
    required int revision,
    required Future<RpcValues> Function(String, RpcValues) request,
    required bool Function() active,
    required void Function(int sent, int total) progress,
  }) async {
    final id = const Uuid().v4();
    final common = {
      'workId': workId,
      'operationId': id,
      'expectedVersion': version,
    };
    final total = files.fold<int>(0, (n, f) => n + f.size);
    var sent = 0;
    var committing = false;

    void checkActive() {
      if (!active()) throw const DesktopSelectionIssue('已取消。');
    }

    Future<RpcValues> send(String step, [RpcValues extra = const {}]) async {
      checkActive();
      final result = await request('selected.$step', {...common, ...extra});
      if (result['operationId'] != id ||
          result['receiptId'] != id ||
          (step != 'adopt' && result['version'] != version)) {
        throw LocalRpcError.invalidResult;
      }
      return result;
    }

    try {
      final begin = await send('begin', {
        'files': [for (final file in files) file.toRpc()],
      });
      if (begin['count'] != files.length || begin['rev'] != revision) {
        throw LocalRpcError.invalidResult;
      }
      for (final (index, file) in files.indexed) {
        checkActive();
        final source = _sources[index];
        await _regular(source);
        final handle = await source.open();
        try {
          var offset = 0;
          while (offset < file.size) {
            checkActive();
            final length = math.min(
              desktopSelectedChunkSize,
              file.size - offset,
            );
            final bytes = await handle.read(length);
            if (bytes.length != length) throw _changed;
            final reply = await send('chunk', {
              'index': index,
              'offset': offset,
              'data': base64Encode(bytes),
            });
            offset += length;
            if (reply['index'] != index || reply['offset'] != offset) {
              throw LocalRpcError.invalidResult;
            }
            sent += length;
            progress(sent, total);
          }
          if (await handle.length() != file.size) throw _changed;
        } finally {
          await handle.close();
        }
      }
      checkActive();
      if (reviewOnly) {
        var status = await send('review');
        while (status['state'] == 'pending') {
          checkActive();
          await Future<void>.delayed(const Duration(milliseconds: 350));
          status = await send('opinion');
        }
        checkActive();
        if (status['rev'] != revision) throw LocalRpcError.conflict;
        if (status['state'] == 'failed' && status['issue'] is String) {
          throw DesktopSelectionIssue(status['issue'] as String);
        }
        final text = status['opinion'];
        if (status['state'] != 'ready' ||
            text is! String ||
            text.trim().isEmpty) {
          throw LocalRpcError.invalidResult;
        }
        // Only show advice for the exact bytes the person selected.
        for (var i = 0; i < files.length; i++) {
          await preview(i);
        }
        final current = await request('work.read', {'workId': workId});
        if (current['version'] != version ||
            current['rev'] != revision ||
            current['workId'] != workId ||
            current['stage'] != 'open') {
          throw LocalRpcError.conflict;
        }
        checkActive();
        return text;
      }
      committing = true;
      final done = await send('adopt');
      final latest = done['version'];
      if (latest is! int ||
          latest <= version ||
          done['rev'] != revision ||
          done['count'] != files.length) {
        throw LocalRpcError.invalidResult;
      }
      return '';
    } finally {
      if (!committing) {
        try {
          await request('selected.cancel', common);
        } catch (_) {
          // 窗口断开时，未采纳的内容只在后台内存中短暂保留。
        }
      }
    }
  }

  static const _changed = DesktopSelectionIssue('所选文件有变化，请重新选择。');
}
