import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/work/work_types.dart';
import '../data/db/work_links.dart' show SourceKey;
import 'work_original_store.dart';

final Map<String, _SerialQueue> _serialQueues = {};

final class _SerialQueue {
  Future<void> tail = Future<void>.value();
  int pending = 0;
}

final class WorkOriginalFiles {
  WorkOriginalFiles(this.rootPath);

  final String rootPath;

  static Future<String> prepareRoot(String filesDir) async {
    final files = p.normalize(p.absolute(filesDir));
    await Directory(files).create(recursive: true);
    final filesReal = p.normalize(
      await Directory(files).resolveSymbolicLinks(),
    );
    final candidate = p.normalize(p.join(files, 'file_library'));
    await Directory(candidate).create(recursive: true);
    final root = p.normalize(await Directory(candidate).resolveSymbolicLinks());
    if (!p.isWithin(filesReal, root)) {
      throw const WorkOriginalException('outside-private-storage');
    }
    return root;
  }

  static String carryPathKey(String originalRef, int targetRev) => sha256
      .convert(utf8.encode(jsonEncode([originalRef, targetRev])))
      .toString();

  static String carryRef(
    String originalRef,
    int targetRev,
    String basisRef,
    String authorizedBy,
  ) =>
      'wc_${sha256.convert(utf8.encode(jsonEncode([originalRef, targetRev, basisRef, authorizedBy]))).toString()}';

  static String mintRef({
    required WorkKey work,
    required String partId,
    required String materialId,
    required int version,
    required String owner,
    required String producer,
    required SourceKey source,
  }) =>
      'wo_${sha256.convert(utf8.encode(jsonEncode([work.scope.account, work.scope.persona, work.workId, partId, materialId, version, owner, producer, source.provider, source.account, source.device, source.service]))).toString()}';

  Future<String?> privateRootRealPath() async {
    try {
      final type = await FileSystemEntity.type(rootPath, followLinks: false);
      if (type != FileSystemEntityType.directory) return null;
      final real = p.normalize(
        await Directory(rootPath).resolveSymbolicLinks(),
      );
      return real == p.normalize(p.absolute(rootPath)) ? real : null;
    } on FileSystemException {
      return null;
    }
  }

  bool isWithinRoot(String root, String candidate) {
    final normalizedRoot = p.normalize(p.absolute(root));
    final normalizedCandidate = p.normalize(p.absolute(candidate));
    return normalizedCandidate != normalizedRoot &&
        p.isWithin(normalizedRoot, normalizedCandidate);
  }

  Future<File?> resolveExisting(String candidate) async {
    try {
      final root = await privateRootRealPath();
      if (root == null) return null;
      final file = await File(candidate).resolveSymbolicLinks();
      if (!isWithinRoot(root, file)) return null;
      return File(file);
    } on FileSystemException {
      return null;
    }
  }

  Future<File?> resolveRelative(String relative) async {
    if (!isSafeStorageName(relative)) return null;
    final root = await privateRootRealPath();
    if (root == null) return null;
    final candidate = p.normalize(p.join(root, relative));
    if (!isWithinRoot(root, candidate)) return null;
    return resolveExisting(candidate);
  }

  Future<File?> resolveLibraryUri(String uri) async {
    final raw = uri.trim();
    if (raw.isEmpty ||
        raw.startsWith('content://') ||
        raw.startsWith('file://')) {
      return null;
    }
    final root = await privateRootRealPath();
    if (root == null) return null;
    final candidate = p.normalize(p.isAbsolute(raw) ? raw : p.join(root, raw));
    if (!isWithinRoot(root, candidate)) return null;
    return resolveExisting(candidate);
  }

  Future<Uint8List?> readBytes(File file) async {
    try {
      if (!await file.exists()) return null;
      return await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  Future<void> publishBytes(String storagePath, Uint8List bytes) async {
    if (!isSafeStorageName(storagePath)) {
      throw const WorkOriginalException('unreadable');
    }
    final root = await privateRootRealPath();
    if (root == null) {
      throw const WorkOriginalException('outside-private-storage');
    }
    final targetPath = p.normalize(p.join(root, storagePath));
    if (!isWithinRoot(root, targetPath)) {
      throw const WorkOriginalException('outside-private-storage');
    }
    final target = File(targetPath);
    final digest = sha256.convert(bytes).toString();
    await _withTargetLock(target, () async {
      await _sweepAbandonedTemporaries(target);
      final type = await FileSystemEntity.type(targetPath, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        throw const WorkOriginalException('storage-unavailable');
      }
      if (type == FileSystemEntityType.file) {
        final currentBytes = await target.readAsBytes();
        if (currentBytes.length == bytes.length &&
            sha256.convert(currentBytes).toString() == digest) {
          return;
        }
      }
      final temporary = await _createOwnTemporary(targetPath);
      if (temporary == null) {
        throw const WorkOriginalException('storage-unavailable');
      }
      try {
        final handle = await temporary.open(mode: FileMode.write);
        try {
          await handle.writeFrom(bytes);
          await handle.flush();
        } finally {
          await handle.close();
        }
        if (await _isTrustedDirectory(target.parent.path) == null) {
          throw const WorkOriginalException('outside-private-storage');
        }
        await temporary.rename(targetPath);
      } finally {
        await _deleteQuietly(temporary);
      }
    });
  }

  Future<bool> createExclusiveJson(
    String path,
    Map<String, Object?> data, {
    bool replaceUnreadable = false,
  }) async {
    final target = File(path);
    final directory = target.parent;
    await directory.create(recursive: true);
    if (await _isTrustedDirectory(directory.path) == null) {
      throw const WorkOriginalException('outside-private-storage');
    }
    var created = false;
    await _withTargetLock(target, () async {
      await _sweepAbandonedTemporaries(target);
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        throw const WorkOriginalException('storage-unavailable');
      }
      if (type != FileSystemEntityType.notFound &&
          (!replaceUnreadable || !await hasInvalidJson(path))) {
        return;
      }
      final temporary = await _createOwnTemporary(path);
      if (temporary == null) {
        throw const WorkOriginalException('storage-unavailable');
      }
      try {
        final handle = await temporary.open(mode: FileMode.write);
        try {
          await handle.writeString(jsonEncode(data));
          await handle.flush();
        } finally {
          await handle.close();
        }
        if (await _isTrustedDirectory(directory.path) == null) {
          throw const WorkOriginalException('outside-private-storage');
        }
        await temporary.rename(path);
        created = true;
      } finally {
        await _deleteQuietly(temporary);
      }
    });
    return created;
  }

  Future<Map<String, dynamic>?> readJson(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    final real = await resolveExisting(path);
    if (real == null) return null;
    try {
      final decoded = jsonDecode(await real.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      return decoded;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<bool> hasInvalidJson(String path) async {
    if (!await File(path).exists()) return false;
    final real = await resolveExisting(path);
    if (real == null) return true;
    try {
      jsonDecode(await real.readAsString());
      return false;
    } on FormatException {
      return true;
    } on FileSystemException {
      return true;
    }
  }

  Future<void> serialize(String key, Future<void> Function() action) async {
    final queueKey = p.normalize(p.absolute(key));
    final queue = _serialQueues[queueKey] ??= _SerialQueue();
    queue.pending++;
    final previous = queue.tail;
    final gate = Completer<void>();
    queue.tail = previous.then((_) => gate.future);
    try {
      await previous;
      await action();
    } finally {
      gate.complete();
      queue.pending--;
      if (queue.pending == 0 && identical(_serialQueues[queueKey], queue)) {
        _serialQueues.remove(queueKey);
      }
    }
  }

  static String _temporaryName(String target) {
    final suffix = List.generate(
      16,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return '$target.$suffix.private.tmp';
  }

  Future<void> _withTargetLock(
    File target,
    Future<void> Function() action,
  ) async {
    final lockPath = '${target.path}.private.lock';
    if (await FileSystemEntity.type(lockPath, followLinks: false) ==
        FileSystemEntityType.directory) {
      throw const WorkOriginalException('storage-unavailable');
    }
    await serialize(target.path, () async {
      RandomAccessFile? lock;
      var locked = false;
      try {
        final RandomAccessFile handle;
        try {
          handle = await File(lockPath).open(mode: FileMode.append);
        } on FileSystemException {
          throw const WorkOriginalException('storage-unavailable');
        }
        lock = handle;
        try {
          await handle.lock(FileLock.blockingExclusive);
          locked = true;
        } on FileSystemException {
          throw const WorkOriginalException('storage-unavailable');
        }
        try {
          await action();
        } on FileSystemException {
          throw const WorkOriginalException('storage-unavailable');
        }
      } finally {
        if (locked) {
          try {
            await lock?.unlock();
          } on FileSystemException {
            // Closing the handle releases the lock for this publisher.
          }
        }
        try {
          await lock?.close();
        } on FileSystemException {
          // Nothing remains to release for this publish attempt.
        }
      }
    });
  }

  Future<File?> _createOwnTemporary(String targetPath) async {
    for (var attempt = 0; attempt < 8; attempt++) {
      final candidate = File(_temporaryName(targetPath));
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }

  Future<void> _sweepAbandonedTemporaries(File target) async {
    final base = p.basename(target.path);
    try {
      await for (final entity in target.parent.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!_isTemporaryOf(p.basename(entity.path), base)) continue;
        await _deleteQuietly(entity);
      }
    } on FileSystemException {
      // Sweeping leftovers never blocks the current publish.
    }
  }

  /// Matches only leftovers of [base]: the legacy name and the current
  /// `base.<32 hex>.private.tmp` form. Another target's temporary never
  /// matches, so it is left to its own owner.
  static bool _isTemporaryOf(String name, String base) {
    const suffix = '.private.tmp';
    if (name.length <= suffix.length || !name.endsWith(suffix)) return false;
    final stem = name.substring(0, name.length - suffix.length);
    if (stem == base) return true;
    if (!stem.startsWith('$base.')) return false;
    return RegExp(
      r'^[0-9a-f]{32}$',
    ).hasMatch(stem.substring(base.length + 1));
  }

  Future<String?> _isTrustedDirectory(String candidate) async {
    try {
      final root = await privateRootRealPath();
      if (root == null) return null;
      final real = p.normalize(
        await Directory(candidate).resolveSymbolicLinks(),
      );
      return real == root || p.isWithin(root, real) ? real : null;
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // The caller keeps the typed write or publish failure.
    }
  }

  static bool isSafeStorageName(String value) {
    if (value.isEmpty || value == '.' || value == '..') return false;
    if (p.isAbsolute(value)) return false;
    if (value.contains('/') || value.contains('\\')) return false;
    return p.basename(value) == value;
  }
}
