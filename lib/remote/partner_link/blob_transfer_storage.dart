part of 'blob_transfer.dart';

const String _kBlobManagedMarker = 'blob_transfer_v1';

String _scopeDirName(String scope) =>
    'scope_${sha256.convert(utf8.encode(scope)).toString().substring(0, 16)}';

String _blobKeyName(String blobId) {
  final String safe = blobId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  final String suffix = sha256
      .convert(utf8.encode(blobId))
      .toString()
      .substring(0, 8);
  final String base = safe.length > 48 ? safe.substring(0, 48) : safe;
  return '${base}_$suffix';
}

/// 暂存区的持久化进度。
final class _BlobProgress {
  _BlobProgress({
    required this.manifest,
    required this.status,
    required this.code,
    required this.createdAtMs,
    required this.updatedAtMs,
    this.expiresAtMs,
    Set<int> invalidChunks = const <int>{},
  }) : invalidChunks = <int>{...invalidChunks};

  BlobManifest manifest;
  String status;
  BlobTransferCode code;
  final int createdAtMs;
  int updatedAtMs;
  final int? expiresAtMs;
  final Set<int> invalidChunks;

  bool get isComplete => status == 'complete';

  bool get isFailed =>
      status == 'failed' || code == BlobTransferCode.digestMismatch;

  bool get isCancelled => status == 'cancelled';

  Map<String, Object?> toJson() => <String, Object?>{
    'managedBy': _kBlobManagedMarker,
    'manifest': manifest.toJson(),
    'status': status,
    'code': code.name,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    if (expiresAtMs != null) 'expiresAtMs': expiresAtMs,
    if (invalidChunks.isNotEmpty)
      'invalidChunks': <int>[...invalidChunks]..sort(),
  };

  static _BlobProgress? tryParse(Object? raw) {
    if (raw is! Map) return null;
    if (raw['managedBy'] != _kBlobManagedMarker) return null;
    final BlobManifest? manifest = BlobManifest.tryFromJson(raw['manifest']);
    if (manifest == null) return null;
    final Object? created = raw['createdAtMs'];
    final Object? updated = raw['updatedAtMs'];
    final Object? status = raw['status'];
    final Object? codeRaw = raw['code'];
    if (created is! int || updated is! int || status is! String) return null;
    BlobTransferCode code = BlobTransferCode.ok;
    if (codeRaw is String) {
      for (final BlobTransferCode item in BlobTransferCode.values) {
        if (item.name == codeRaw) {
          code = item;
          break;
        }
      }
    }
    final Set<int> invalid = <int>{};
    final Object? rawInvalid = raw['invalidChunks'];
    if (rawInvalid is List) {
      for (final Object? item in rawInvalid) {
        if (item is int && item >= 0) invalid.add(item);
      }
    }
    return _BlobProgress(
      manifest: manifest,
      status: status,
      code: code,
      createdAtMs: created,
      updatedAtMs: updated,
      expiresAtMs: raw['expiresAtMs'] is int
          ? raw['expiresAtMs'] as int
          : manifest.expiresAtMs,
      invalidChunks: invalid,
    );
  }
}

/// 受管原件的本地存储布局。
///
/// 所有路径都由 `scope` 与 `blobId` 派生，不采信外部传入的文件名或路径。
final class _BlobStorage {
  _BlobStorage(this.root);

  final Directory root;

  Directory get _originals => Directory(p.join(root.path, 'originals'));
  Directory get _previews => Directory(p.join(root.path, 'previews'));
  Directory get _staging => Directory(p.join(root.path, 'staging'));
  Directory get _records => Directory(p.join(root.path, 'records'));
  Directory get _retention => Directory(p.join(root.path, 'retention'));

  File originalFile(String scope, String blobId) => File(
    p.join(
      _originals.path,
      _scopeDirName(scope),
      '${_blobKeyName(blobId)}.bin',
    ),
  );

  File previewFile(String scope, String blobId) => File(
    p.join(_previews.path, _scopeDirName(scope), '${_blobKeyName(blobId)}.bin'),
  );

  File finalFile(String scope, BlobManifest manifest) =>
      manifest.role == BlobRole.preview
      ? previewFile(scope, manifest.blobId)
      : originalFile(scope, manifest.blobId);

  File recordFile(String scope, String blobId) => File(
    p.join(_records.path, _scopeDirName(scope), '${_blobKeyName(blobId)}.json'),
  );

  Directory stagingDir(String scope, String blobId) => Directory(
    p.join(_staging.path, _scopeDirName(scope), _blobKeyName(blobId)),
  );

  File progressFile(String scope, String blobId) =>
      File(p.join(stagingDir(scope, blobId).path, 'progress.json'));

  File blockFile(String scope, String blobId, int offset) =>
      File(p.join(stagingDir(scope, blobId).path, 'block_$offset.part'));

  File get referencesFile => File(p.join(_retention.path, 'references.json'));

  Future<Map<String, Object?>?> _readJson(File file) async {
    try {
      if (!await file.exists()) return null;
      final Object? decoded = jsonDecode(await file.readAsString());
      return decoded is Map ? _stringKeyedMap(decoded) : null;
    } on Object {
      return null;
    }
  }

  Future<void> _writeJsonAtomic(File target, Map<String, Object?> json) async {
    await target.parent.create(recursive: true);
    final File temp = File('${target.path}.tmp');
    await temp.writeAsString(jsonEncode(json), flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await temp.rename(target.path);
  }

  Future<_BlobProgress?> readProgress(String scope, String blobId) async =>
      _BlobProgress.tryParse(await _readJson(progressFile(scope, blobId)));

  Future<_BlobProgress?> readRecord(String scope, String blobId) async =>
      _BlobProgress.tryParse(await _readJson(recordFile(scope, blobId)));

  Future<void> writeProgress(
    String scope,
    String blobId,
    _BlobProgress progress,
  ) => _writeJsonAtomic(progressFile(scope, blobId), progress.toJson());

  Future<void> writeRecord(
    String scope,
    BlobManifest manifest, {
    required int nowMs,
  }) async {
    final _BlobProgress record = _BlobProgress(
      manifest: manifest.withReceivedRanges(
        manifest.length == 0
            ? const <BlobRange>[]
            : <BlobRange>[BlobRange(0, manifest.length)],
      ),
      status: 'complete',
      code: BlobTransferCode.ok,
      createdAtMs: manifest.createdAtMs ?? nowMs,
      updatedAtMs: nowMs,
      expiresAtMs: manifest.expiresAtMs,
    );
    await _writeJsonAtomic(recordFile(scope, manifest.blobId), record.toJson());
  }

  Future<void> deleteStaging(String scope, String blobId) async {
    final Directory dir = stagingDir(scope, blobId);
    if (!_isWithin(_staging, dir)) return;
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } on Object {
      // 清理失败不改变已经核实的入库结果。
    }
  }

  Future<List<({int offset, File file})>> blocks(
    String scope,
    String blobId,
  ) async {
    final Directory dir = stagingDir(scope, blobId);
    final List<({int offset, File file})> out = <({int offset, File file})>[];
    if (!await dir.exists()) return out;
    await for (final FileSystemEntity entity in dir.list()) {
      if (entity is! File) continue;
      final String name = p.basename(entity.path);
      final RegExpMatch? match = RegExp(r'^block_(\d+)\.part$')
          .firstMatch(name);
      if (match == null) continue;
      final int? offset = int.tryParse(match.group(1)!);
      if (offset == null) continue;
      if (!_isWithin(dir, entity)) continue;
      out.add((offset: offset, file: entity));
    }
    out.sort((a, b) => a.offset.compareTo(b.offset));
    return out;
  }

  Future<void> writeBlock({
    required String scope,
    required String blobId,
    required int offset,
    required Uint8List bytes,
  }) async {
    final File file = blockFile(scope, blobId, offset);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<int> stagingBytes({String? excludePath}) async {
    if (!await _staging.exists()) return 0;
    int total = 0;
    await for (final FileSystemEntity entity in _staging.list(
      recursive: true,
    )) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.part')) continue;
      if (excludePath != null && p.equals(entity.path, excludePath)) continue;
      try {
        total += await entity.length();
      } on Object {
        // 正在变动的临时块不阻塞统计。
      }
    }
    return total;
  }

  /// 按块偏移拼出完整临时文件；不覆盖正式文件。
  Future<File?> assemble(String scope, BlobManifest manifest) async {
    final Directory dir = stagingDir(scope, manifest.blobId);
    final List<({int offset, File file})> parts = await blocks(
      scope,
      manifest.blobId,
    );
    if (manifest.length > 0 && parts.isEmpty) return null;
    final File assembled = File(p.join(dir.path, 'assembling.tmp'));
    final IOSink sink = assembled.openWrite();
    int cursor = 0;
    try {
      for (final ({int offset, File file}) part in parts) {
        final Uint8List bytes = await part.file.readAsBytes();
        if (bytes.isEmpty) continue;
        if (part.offset > cursor) {
          await sink.flush();
          await sink.close();
          if (await assembled.exists()) await assembled.delete();
          return null;
        }
        final int skip = cursor - part.offset;
        if (skip >= bytes.length) continue;
        final Uint8List tail = skip <= 0
            ? bytes
            : Uint8List.sublistView(bytes, skip);
        sink.add(tail);
        cursor = part.offset + bytes.length;
      }
      await sink.flush();
      await sink.close();
    } on Object {
      try {
        await sink.close();
      } on Object {
        // 忽略关闭时的次级异常。
      }
      if (await assembled.exists()) await assembled.delete();
      rethrow;
    }
    if (cursor != manifest.length) {
      if (await assembled.exists()) await assembled.delete();
      return null;
    }
    return assembled;
  }

  Future<bool> verifyFile(File file, BlobManifest manifest) async {
    if (!await file.exists()) return false;
    final int length = await file.length();
    if (length != manifest.length) return false;
    final BlobManifest actual = await buildBlobManifestFromFile(
      blobId: manifest.blobId,
      mediaType: manifest.mediaType,
      file: file,
      scope: manifest.scope,
      fileName: manifest.fileName,
      chunkSize: manifest.chunkSize,
      role: manifest.role,
      restricted: manifest.restricted,
    );
    if (actual.digest != manifest.digest) return false;
    if (manifest.chunkDigests.isNotEmpty &&
        !_sameDigestLists(actual.chunkDigests, manifest.chunkDigests)) {
      return false;
    }
    return true;
  }

  /// 核实完毕后才把临时文件原子移动到正式路径。
  Future<BlobTransferCode> publish(
    String scope,
    BlobManifest manifest,
    File assembled, {
    required int nowMs,
  }) async {
    final File destination = finalFile(scope, manifest);
    await destination.parent.create(recursive: true);
    if (await destination.exists()) {
      final bool existingGood = await verifyFile(destination, manifest);
      if (!existingGood) {
        return BlobTransferCode.digestMismatch;
      }
      if (await assembled.exists()) await assembled.delete();
      await writeRecord(scope, manifest, nowMs: nowMs);
      return BlobTransferCode.ok;
    }
    try {
      await assembled.rename(destination.path);
    } on Object {
      // 目标在检查后被并发写入时，宁可拒绝也不覆盖。
      if (await destination.exists() &&
          await verifyFile(destination, manifest)) {
        if (await assembled.exists()) await assembled.delete();
        return BlobTransferCode.ok;
      }
      return BlobTransferCode.invalid;
    }
    await writeRecord(scope, manifest, nowMs: nowMs);
    return BlobTransferCode.ok;
  }

  Future<void> deleteManagedFile(
    File file, {
    required Directory rootDir,
  }) async {
    if (!await file.exists()) return;
    if (!_isWithin(rootDir, file)) return;
    await file.delete();
  }

  Future<void> deleteFinal(String scope, BlobManifest manifest) async {
    final File file = finalFile(scope, manifest);
    final Directory parent = manifest.role == BlobRole.preview
        ? _previews
        : _originals;
    await deleteManagedFile(file, rootDir: parent);
    final File record = recordFile(scope, manifest.blobId);
    if (await record.exists() && _isWithin(_records, record)) {
      await record.delete();
    }
  }

  Future<List<BlobReference>> loadReferences() async {
    try {
      if (!await referencesFile.exists()) return <BlobReference>[];
      final Object? decoded = jsonDecode(await referencesFile.readAsString());
      final Object? items = decoded is Map ? decoded['items'] : decoded;
      if (items is! List) return <BlobReference>[];
      final List<BlobReference> out = <BlobReference>[];
      for (final Object? item in items) {
        final BlobReference? reference = BlobReference.tryFromJson(item);
        if (reference != null) out.add(reference);
      }
      return out;
    } on Object {
      return <BlobReference>[];
    }
  }

  Future<void> saveReferences(Iterable<BlobReference> references) async {
    await _retention.create(recursive: true);
    await _writeJsonAtomic(referencesFile, <String, Object?>{
      'managedBy': _kBlobManagedMarker,
      'items': <Object?>[
        for (final BlobReference reference in references) reference.toJson(),
      ],
    });
  }

  Future<List<File>> stagingProgressFiles() async {
    if (!await _staging.exists()) return <File>[];
    final List<File> out = <File>[];
    await for (final FileSystemEntity entity in _staging.list(
      recursive: true,
    )) {
      if (entity is! File) continue;
      if (p.basename(entity.path) != 'progress.json') continue;
      if (!_isWithin(_staging, entity)) continue;
      out.add(entity);
    }
    return out;
  }

  bool _isWithin(Directory rootDir, FileSystemEntity entity) {
    final String rootPath = p.normalize(p.absolute(rootDir.path));
    final String target = p.normalize(p.absolute(entity.path));
    return p.equals(rootPath, target) || p.isWithin(rootPath, target);
  }

  bool isManagedStaging(File file) => _isWithin(_staging, file);
}
