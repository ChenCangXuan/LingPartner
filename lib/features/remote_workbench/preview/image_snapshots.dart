/// 128 MiB SHA-256 内容寻址历史轮次图片快照库（总方案 §2.1 #4）。
///
/// 按 `(host, sessionId, turn, path)` 冻结每轮首次读到的图片字节：
/// 第 3 轮在电脑上覆写同名 `plot.png` 后，上翻第 1 轮卡片依然看到第 1 轮原图；
/// 超出 128 MiB 预算时按 LRU 淘汰并落 tombstone（永不静默重拉今天的新图顶替旧轮）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

class ImageSnapshotMissing implements Exception {
  const ImageSnapshotMissing();

  @override
  String toString() => 'ImageSnapshotMissing';
}

class ImageSnapshotTooLarge implements Exception {
  const ImageSnapshotTooLarge();

  @override
  String toString() => 'ImageSnapshotTooLarge';
}

/// 按 `(host, sessionId, turn, path)` 冻结历史图片的 SHA-256 内容寻址存储。
class ImageSnapshots {
  ImageSnapshots({
    Future<Directory> Function()? root,
    int maxBytes = kDefaultMaxBytes,
  }) : _root = root ?? getApplicationSupportDirectory,
       _maxBytes = maxBytes {
    if (maxBytes < 0) throw ArgumentError.value(maxBytes, 'maxBytes');
  }

  /// 默认 128 MiB 全局预算。
  static const int kDefaultMaxBytes = 128 * 1024 * 1024;
  static const int kDefaultSingleImageMaxBytes = 20 * 1024 * 1024;

  static final ImageSnapshots shared = ImageSnapshots();

  final Future<Directory> Function() _root;
  final int _maxBytes;
  final Map<String, Future<File>> _pending = <String, Future<File>>{};

  static final Map<String, Future<void>> _tails = <String, Future<void>>{};
  static final Map<String, _SnapshotIndex> _indexes =
      <String, _SnapshotIndex>{};
  static final Set<String> _touched = <String>{};
  static final Map<String, int> _queued = <String, int>{};
  static final RegExp _digestPattern = RegExp(r'^[a-f0-9]{64}$');

  @visibleForTesting
  static void forgetHeldIndexes() {
    _indexes.clear();
    _touched.clear();
  }

  static Future<T> _exclusive<T>(String dir, Future<T> Function() action) {
    _queued[dir] = (_queued[dir] ?? 0) + 1;
    final Future<T> result = (_tails[dir] ?? Future<void>.value()).then((
      _,
    ) async {
      try {
        return await action();
      } finally {
        if (_queued[dir] == 1) await _writeTouches(dir);
      }
    });
    late final Future<void> tail;
    void release() {
      final int left = _queued[dir]! - 1;
      if (left == 0) {
        _queued.remove(dir);
      } else {
        _queued[dir] = left;
      }
      if (identical(_tails[dir], tail)) _tails.remove(dir);
    }

    tail = result.then<void>(
      (_) => release(),
      onError: (Object _, StackTrace _) => release(),
    );
    _tails[dir] = tail;
    return result;
  }

  static Future<_SnapshotIndex> _indexOf(String dir) async =>
      _indexes[dir] ??= await _readIndex(Directory(dir));

  static void _forget(String dir) {
    _indexes.remove(dir);
    _touched.remove(dir);
  }

  static Future<void> _writeTouches(String dir) async {
    if (!_touched.contains(dir)) return;
    final _SnapshotIndex? index = _indexes[dir];
    if (index == null) {
      _touched.remove(dir);
      return;
    }
    try {
      await _write(dir, index);
    } on Object {
      // 访问顺序落盘失败不影响已命中图片本身。
    }
  }

  static Future<void> _write(String dir, _SnapshotIndex index) async {
    await _saveIndex(Directory(dir), index);
    _touched.remove(dir);
  }

  /// 获取或首次冻结 `(host, sessionId, turn, path)` 对应的原图文件。
  Future<File> get({
    required String host,
    required String sessionId,
    required int turn,
    required String path,
    required Future<Uint8List> Function() load,
    int maxBytes = kDefaultSingleImageMaxBytes,
  }) {
    if (maxBytes < 0) throw ArgumentError.value(maxBytes, 'maxBytes');
    final String scope = _identity(<Object>[host, sessionId]);
    final String key = _identity(<Object>[turn, path]);
    final String pendingKey = '$scope/$key/$maxBytes';
    final Future<File>? pending = _pending[pendingKey];
    if (pending != null) return pending;
    late final Future<File> result;
    void forget() {
      if (identical(_pending[pendingKey], result)) _pending.remove(pendingKey);
    }

    result = _get(scope, key, load, maxBytes);
    _pending[pendingKey] = result;
    result.then<void>(
      (_) => forget(),
      onError: (Object _, StackTrace _) => forget(),
    );
    return result;
  }

  Future<File> _get(
    String scope,
    String key,
    Future<Uint8List> Function() load,
    int maxBytes,
  ) async {
    final Directory directory = await _directory();
    final String held = await directory.resolveSymbolicLinks();
    final File? cached = await _exclusive(
      held,
      () async => _find(
        held,
        directory,
        await _indexOf(held),
        scope,
        key,
        maxBytes,
      ),
    );
    if (cached != null) return cached;

    final Uint8List bytes = await load();
    final String? content = bytes.length > maxBytes || bytes.length > _maxBytes
        ? null
        : await _contentHash(bytes);
    return _exclusive(held, () async {
      final _SnapshotIndex index = await _indexOf(held);
      final File? raced = await _find(
        held,
        directory,
        index,
        scope,
        key,
        maxBytes,
      );
      if (raced != null) return raced;
      if (content == null) throw const ImageSnapshotTooLarge();
      final File target = _contentFile(directory, content);
      if (!await target.exists()) await _writeAtomic(target, bytes);
      try {
        index.references.putIfAbsent(scope, () => <String, String?>{})[key] =
            content;
        _touch(index, content);
        await _commit(held, directory, index);
      } catch (_) {
        _forget(held);
        rethrow;
      }
      return target;
    });
  }

  static Future<File?> _find(
    String held,
    Directory directory,
    _SnapshotIndex index,
    String scope,
    String key,
    int maxBytes,
  ) async {
    final Map<String, String?>? references = index.references[scope];
    if (references == null || !references.containsKey(key)) return null;
    final String? digest = references[key];
    if (digest == null) throw const ImageSnapshotMissing();
    final File file = _contentFile(directory, digest);
    if (!await file.exists()) throw const ImageSnapshotMissing();
    if (await file.length() > maxBytes) throw const ImageSnapshotTooLarge();
    _touch(index, digest);
    _touched.add(held);
    return file;
  }

  static void _touch(_SnapshotIndex index, String content) {
    int clock = 0;
    for (final int tick in index.accessed.values) {
      if (tick > clock) clock = tick;
    }
    index.accessed[content] = clock + 1;
  }

  /// 清理某会话下全部图片快照引用并回收无引用孤儿内容文件。
  Future<void> removeSession(String host, String sessionId) async {
    final Directory directory = await _directory();
    final String scope = _identity(<Object>[host, sessionId]);
    final String held = await directory.resolveSymbolicLinks();
    await _exclusive(held, () async {
      final _SnapshotIndex index = await _indexOf(held);
      final List<File> discarded = <File>[];
      try {
        index.references.remove(scope);
        final Set<String> retained = <String>{
          for (final Map<String, String?> refs in index.references.values)
            for (final String? digest in refs.values) ?digest,
        };
        index.accessed.removeWhere(
          (String digest, int _) => !retained.contains(digest),
        );
        await for (final FileSystemEntity entry in _contentDirectory(
          directory,
        ).list(followLinks: false)) {
          if (entry is File &&
              !retained.contains(entry.uri.pathSegments.last)) {
            discarded.add(entry);
          }
        }
        await _write(held, index);
      } catch (_) {
        _forget(held);
        rethrow;
      }
      for (final File file in discarded) {
        if (await file.exists()) await file.delete();
      }
    });
  }

  Future<Directory> _directory() async {
    final Directory dir = Directory('${(await _root()).path}/image-snapshots');
    await _contentDirectory(dir).create(recursive: true);
    return dir;
  }

  static String _identity(List<Object> parts) =>
      sha256.convert(utf8.encode(jsonEncode(parts))).toString();

  static Directory _contentDirectory(Directory directory) =>
      Directory('${directory.path}/contents');

  static File _contentFile(Directory directory, String digest) =>
      File('${directory.path}/contents/$digest');

  static Future<_SnapshotIndex> _readIndex(Directory directory) async {
    final File file = File('${directory.path}/index.json');
    if (!await file.exists()) {
      return _SnapshotIndex(
        <String, Map<String, String?>>{},
        <String, int>{},
      );
    }
    final Map<String, dynamic> data =
        jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (data['version'] != 1) {
      throw const FormatException('Unknown image snapshot index');
    }
    final Map<String, Map<String, String?>> references =
        (data['references'] as Map<String, dynamic>).map(
          (String scope, dynamic entries) => MapEntry<String, Map<String, String?>>(
            scope,
            (entries as Map<String, dynamic>).map((String key, dynamic digest) {
              if (digest != null &&
                  (digest is! String || !_digestPattern.hasMatch(digest))) {
                throw const FormatException('Invalid image snapshot digest');
              }
              return MapEntry<String, String?>(key, digest as String?);
            }),
          ),
        );
    final Map<String, int> accessed = (data['accessed'] as Map<String, dynamic>)
        .map((String digest, dynamic tick) => MapEntry<String, int>(digest, tick as int));
    return _SnapshotIndex(references, accessed);
  }

  static Future<void> _saveIndex(Directory directory, _SnapshotIndex index) =>
      _writeAtomic(
        File('${directory.path}/index.json'),
        utf8.encode(
          jsonEncode(<String, Object?>{
            'version': 1,
            'references': index.references,
            'accessed': index.accessed,
          }),
        ),
      );

  Future<void> _commit(
    String held,
    Directory directory,
    _SnapshotIndex index,
  ) async {
    final List<({File file, String digest, int bytes})> contents =
        <({File file, String digest, int bytes})>[];
    int total = 0;
    await for (final FileSystemEntity entry in _contentDirectory(
      directory,
    ).list(followLinks: false)) {
      if (entry is! File) continue;
      final String digest = entry.uri.pathSegments.last;
      if (!_digestPattern.hasMatch(digest)) continue;
      final int bytes = await entry.length();
      total += bytes;
      contents.add((file: entry, digest: digest, bytes: bytes));
    }
    contents.sort(
      (
        ({File file, String digest, int bytes}) a,
        ({File file, String digest, int bytes}) b,
      ) => (index.accessed[a.digest] ?? 0).compareTo(
        index.accessed[b.digest] ?? 0,
      ),
    );
    final List<File> discarded = <File>[];
    for (final ({File file, String digest, int bytes}) entry in contents) {
      if (total <= _maxBytes) break;
      total -= entry.bytes;
      discarded.add(entry.file);
      index.accessed.remove(entry.digest);
      for (final Map<String, String?> refs in index.references.values) {
        for (final String key in refs.keys) {
          if (refs[key] == entry.digest) refs[key] = null;
        }
      }
    }
    await _write(held, index);
    for (final File file in discarded) {
      if (await file.exists()) await file.delete();
    }
  }

  static Future<void> _writeAtomic(File file, List<int> bytes) async {
    final File staging = File(
      '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await staging.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await staging.rename(file.path);
    } finally {
      if (await staging.exists()) await staging.delete();
    }
  }
}

FutureOr<String> _contentHash(Uint8List bytes) => bytes.length > 256 * 1024
    ? Isolate.run(() => sha256.convert(bytes).toString())
    : sha256.convert(bytes).toString();

class _SnapshotIndex {
  _SnapshotIndex(this.references, this.accessed);

  final Map<String, Map<String, String?>> references;
  final Map<String, int> accessed;
}
