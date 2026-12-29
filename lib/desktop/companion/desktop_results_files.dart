import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../local_rpc_types.dart' show RpcValues;
import 'desktop_documents.dart';

enum DesktopResultIssue implements Exception {
  invalidList,
  changed,
  incomplete,
  cancelled,
  unreadable,
}

/// 仅由本次交办的 results.list 构造。id 是不透明的读取凭据，不能拼成路径。
final class DesktopResultFile {
  DesktopResultFile._(
    this._workId,
    this._request,
    this.id,
    this.name,
    this.size,
    this._digest,
  );

  final String _workId, id, name, _digest;
  final int size;
  final Future<RpcValues> Function(String, RpcValues) _request;

  String get _extension => p.extension(name).toLowerCase();
  bool get sheet => _extension == '.xlsx';
  bool get markdown => _extension == '.md' || _extension == '.markdown';
  bool get previewable => sheet || markdown || _extension == '.txt';

  static Future<List<DesktopResultFile>> list(
    String workId,
    Future<RpcValues> Function(String, RpcValues) request,
  ) async {
    if (workId.trim().isEmpty) throw DesktopResultIssue.invalidList;
    final reply = await request('results.list', {'workId': workId});
    final raw = reply['items'];
    if (raw is! List) throw DesktopResultIssue.invalidList;
    final ids = <String>{};
    final names = <String>{};
    final files = <DesktopResultFile>[];
    for (final value in raw) {
      if (value case {
        'id': final String id,
        'name': final String name,
        'size': final int size,
        'sha256': final String digest,
      }) {
        if (id.trim().isEmpty ||
            !ids.add(id) ||
            !_safeName(name) ||
            !names.add(name.toLowerCase()) ||
            size <= 0 ||
            !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(digest)) {
          throw DesktopResultIssue.invalidList;
        }
        files.add(
          DesktopResultFile._(
            workId,
            request,
            id,
            name,
            size,
            digest.toLowerCase(),
          ),
        );
      } else {
        throw DesktopResultIssue.invalidList;
      }
    }
    return List.unmodifiable(files);
  }

  static bool _safeName(String name) =>
      name.isNotEmpty &&
      name.length <= 255 &&
      name == name.trim() &&
      !name.endsWith('.') &&
      !name.contains(
        RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'),
      ) &&
      !RegExp(
        r'^(con|conin\$|conout\$|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])$',
        caseSensitive: false,
      ).hasMatch(name.split('.').first.trimRight());

  Stream<Uint8List> _chunks(bool Function() active) async* {
    var offset = 0;
    while (offset < size) {
      if (!active()) throw DesktopResultIssue.cancelled;
      final length = math.min(32768, size - offset);
      final result = await _request('results.read', {
        'workId': _workId,
        'fileId': id,
        'offset': offset,
        'length': length,
      });
      if (!active()) throw DesktopResultIssue.cancelled;
      final data = result['data'];
      if (data is! String ||
          data.isEmpty ||
          data.length > (length + 2) ~/ 3 * 4) {
        throw DesktopResultIssue.incomplete;
      }
      final Uint8List bytes;
      try {
        bytes = base64Decode(data);
      } on FormatException {
        throw DesktopResultIssue.incomplete;
      }
      if (bytes.isEmpty || bytes.length > length) {
        throw DesktopResultIssue.incomplete;
      }
      offset += bytes.length;
      yield bytes;
    }
  }

  Future<void> _receive(
    bool Function() active,
    FutureOr<void> Function(Uint8List) write,
  ) async {
    final digest = await sha256
        .bind(
          _chunks(active).asyncMap((bytes) async {
            await write(bytes);
            return bytes;
          }),
        )
        .single;
    if (digest.toString() != _digest) throw DesktopResultIssue.incomplete;
    if (!active()) throw DesktopResultIssue.cancelled;
    // 最后一段在途时也可能换版。旧清单和旧字节即使彼此相符也不能继续使用。
    final current = await list(_workId, _request);
    if (!active()) throw DesktopResultIssue.cancelled;
    if (!current.any(
      (f) =>
          f.id == id &&
          f.name == name &&
          f.size == size &&
          f._digest == _digest,
    )) {
      throw DesktopResultIssue.changed;
    }
  }

  Future<String> preview({required bool Function() active}) async {
    if (!previewable || size > (sheet ? 8 : 1) * 1024 * 1024) {
      throw DesktopResultIssue.unreadable;
    }
    try {
      if (sheet) return await _temporary(active, DesktopDocuments.read);
      // 文稿只在内存中解码。与 DesktopDocuments 的 UTF-8 文本边界一致。
      final buffer = BytesBuilder(copy: false);
      await _receive(active, buffer.add);
      final text = utf8.decode(buffer.takeBytes());
      if (text.contains('\x00')) throw DesktopResultIssue.unreadable;
      return text;
    } on FormatException {
      throw DesktopResultIssue.unreadable;
    }
  }

  Future<T> _temporary<T>(
    bool Function() active,
    Future<T> Function(File file) use,
  ) async {
    if (!active()) throw DesktopResultIssue.cancelled;
    final temp = await Directory.systemTemp.createTemp('ling-results-');
    final file = File(
      p.join(temp.path, sheet ? 'current.xlsx' : 'current.bin'),
    );
    var created = false;
    try {
      await file.create(exclusive: true);
      created = true;
      final handle = await file.open(mode: FileMode.append);
      try {
        await _receive(active, (bytes) async {
          await handle.writeFrom(bytes);
        });
        await handle.flush();
      } finally {
        await handle.close();
      }
      await _verify(file);
      if (!active()) throw DesktopResultIssue.cancelled;
      return await use(file);
    } finally {
      try {
        if (created && await file.exists()) await file.delete();
      } finally {
        await temp.delete();
      }
    }
  }

  Future<void> _verify(File file) async {
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() != size ||
        (await sha256.bind(file.openRead()).single).toString() != _digest) {
      throw DesktopResultIssue.incomplete;
    }
  }

  /// 选定目录后重新从服务取文件，绝不从渲染过的文本重建原件。
  Future<String> saveTo(
    Directory folder, {
    required bool Function() active,
  }) async {
    final path = folder.path;
    Future<void> checkFolder() async {
      if (!p.isAbsolute(path) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.directory ||
          !p.equals(await folder.resolveSymbolicLinks(), path)) {
        throw const FileSystemException('无法确认所选目录');
      }
    }

    await checkFolder();
    return _temporary(active, (file) async {
      await checkFolder();
      final stem = p.basenameWithoutExtension(name);
      final extension = p.extension(name);
      for (var n = 0; n < 1000; n++) {
        if (!active()) throw DesktopResultIssue.cancelled;
        final candidate = n == 0 ? name : '$stem ($n)$extension';
        if (!_safeName(candidate)) break;
        final target = File(p.join(path, candidate));
        try {
          await target.create(exclusive: true);
        } on PathExistsException {
          continue;
        }
        await _publish(file, target);
        return candidate;
      }
      throw const FileSystemException('没有可用的文件名');
    });
  }

  Future<void> _publish(File source, File target) async {
    Future<bool> regular() async =>
        await FileSystemEntity.type(target.path, followLinks: false) ==
            FileSystemEntityType.file &&
        p.equals(await target.resolveSymbolicLinks(), target.path);

    if (!await regular()) throw const FileSystemException('目标已改变');
    // 独占新建之后只追加，禁止以截断或替换模式打开用户目录下的路径。
    final handle = await target.open(mode: FileMode.append);
    var started = false;
    try {
      try {
        if (await handle.length() != 0) {
          throw const FileSystemException('目标已改变');
        }
        started = true;
        await for (final bytes in source.openRead()) {
          await handle.writeFrom(bytes);
        }
        await handle.flush();
      } finally {
        await handle.close();
      }
      await _verify(target);
    } catch (_) {
      if (started && await regular()) {
        final length = await target.length();
        if (length <= size &&
            await sha256.bind(target.openRead()).single ==
                await sha256.bind(source.openRead(0, length)).single) {
          await target.delete();
        }
      }
      rethrow;
    }
  }
}
