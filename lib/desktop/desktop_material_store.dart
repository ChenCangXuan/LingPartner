import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../data/db/databases.dart';
import '../data/repositories/attachment_refs_repository.dart';
import '../data/repositories/file_library_repository.dart'
    show FileLibrarySource;
import 'desktop_note_file.dart';
import 'desktop_note_material.dart';
import 'local_rpc.dart';
import 'storage_root.dart';

part 'desktop_library_upload.dart';
part 'desktop_collection_store.dart';

/// 本轮由用户选中的一份原件。只存在于进程内，不接受模型给出的路径。
final class DesktopMaterialInput {
  const DesktopMaterialInput({
    required this.slot,
    required this.name,
    required this.mime,
    required this.bytes,
    required this.saveToLibrary,
    required this.inserted,
  });

  final int slot;
  final String name;
  final String mime;
  final Uint8List bytes;
  final bool saveToLibrary;
  final bool inserted;
}

/// 同一轮中的独立提案可共享原件编号。每份提案仍有自己的暂存和确认。
final class DesktopMaterialReservations {
  final _ids = <String, Future<String>>{};
}

final class DesktopPreparedNoteMaterials {
  const DesktopPreparedNoteMaterials({
    required this.materials,
    required this.bySlot,
  });

  final List<DesktopNoteMaterial> materials;
  final Map<int, String> bySlot;
}

/// 电脑侧资料原件仓储。资料库行和正文附件共用同一份私有原件，不暴露路径。
final class DesktopMaterialStore {
  DesktopMaterialStore(this._storage, this._db)
    : _refs = AttachmentRefsRepository(_db);

  static const noteSource = FileLibrarySource.desktopNote;
  static const librarySource = FileLibrarySource.desktopChat;
  static const manualSource = FileLibrarySource.desktopManual;
  // 工作区索引、聊天原件、笔记专属附件不因写入同一张表就成为收藏。
  static const collectionSources = FileLibrarySource.visible;
  final _incoming = _LibraryUpload();
  static final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _hashPattern = RegExp(r'^[a-f0-9]{64}$');
  static final _stagePattern = RegExp(r'^incoming-[a-f0-9-]{36}\.bin$');

  final DesktopStorage _storage;
  final RecordsDatabase _db;
  final AttachmentRefsRepository _refs;
  ({String id, String hash, int version, Uint8List bytes})? _download;

  RecordsDatabase get database => _db;

  Future<DesktopPreparedNoteMaterials> prepareForNote(
    List<DesktopMaterialInput> inputs, {
    DesktopMaterialReservations? reservations,
  }) async {
    if (inputs.isEmpty || inputs.length > DesktopNoteFile.maxCount) {
      throw LocalRpcError.invalidParams;
    }
    final slots = <int>{};
    final groups = <String, _MaterialGroup>{};
    var total = 0;
    for (final input in inputs) {
      if (input.slot < 1 ||
          !slots.add(input.slot) ||
          input.bytes.isEmpty ||
          input.bytes.length > DesktopNoteFile.maxBytes ||
          input.mime.length > 128 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(input.mime) ||
          (!input.saveToLibrary && !input.inserted)) {
        throw LocalRpcError.invalidParams;
      }
      DesktopNoteFile.parse({
            'id': 'incoming',
            'name': input.name,
            'size': input.bytes.length,
            'sha256': sha256.convert(input.bytes).toString(),
          }) ??
          (throw LocalRpcError.invalidParams);
      final digest = sha256.convert(input.bytes).toString();
      final group = groups.putIfAbsent(
        digest,
        () => _MaterialGroup(
          digest: digest,
          name: input.name,
          mime: input.mime,
          bytes: input.bytes,
        ),
      );
      group.slots.add(input.slot);
      group.saveToLibrary = group.saveToLibrary || input.saveToLibrary;
      group.inserted = group.inserted || input.inserted;
    }
    for (final group in groups.values) {
      total += group.bytes.length;
      if (total > DesktopNoteFile.maxBytes) throw LocalRpcError.tooLarge;
    }

    final materials = <DesktopNoteMaterial>[];
    final bySlot = <int, String>{};
    try {
      for (final group in groups.values) {
        final existing = await _existingFor(group.digest, group.bytes.length);
        late String id;
        late String name;
        late bool reused;
        String? stage;
        Future<String> reserveId() {
          Future<String> allocate() async => group.saveToLibrary
              ? _newLibraryId(group.digest)
              : 'note_${const Uuid().v4().replaceAll('-', '')}';
          return reservations?._ids.putIfAbsent(group.digest, allocate) ??
              allocate();
        }

        if (group.saveToLibrary) {
          if (existing.library case final row?) {
            id = row.id;
            name = _displayName(row);
            reused = true;
          } else if (existing.note case final row?) {
            // 仅在笔记内用过的原件被用户明确要求收藏时，原地转为资料库行。
            id = row.id;
            name = group.name;
            reused = false;
          } else {
            id = await reserveId();
            name = group.name;
            reused = false;
            stage = await _stage(group.bytes);
          }
        } else {
          if (existing.library case final row?) {
            id = row.id;
            name = _displayName(row);
            reused = true;
          } else if (existing.note case final row?) {
            id = row.id;
            name = _displayName(row);
            reused = true;
          } else {
            id = await reserveId();
            name = group.name;
            reused = false;
            stage = await _stage(group.bytes);
          }
        }
        final material = DesktopNoteMaterial(
          attachment: DesktopNoteFile(
            id,
            name,
            group.bytes.length,
            group.digest,
          ),
          mime: group.mime,
          stage: stage,
          saveToLibrary: group.saveToLibrary,
          reused: reused,
          inserted: group.inserted,
        );
        if (!DesktopNoteMaterial.validList([material.wire])) {
          throw LocalRpcError.invalidParams;
        }
        materials.add(material);
        for (final slot in group.slots) {
          bySlot[slot] = id;
        }
      }
      return DesktopPreparedNoteMaterials(
        materials: List.unmodifiable(materials),
        bySlot: Map.unmodifiable(bySlot),
      );
    } catch (_) {
      await discardStages(materials);
      rethrow;
    }
  }

  /// 先检查本次决定依赖的原件。失败时尚未确认，也没有可重放的写入。
  /// 真正写入时仍需重新核对，不能信任提前读取的文件。
  Future<void> checkPending(List<DesktopNoteMaterial> materials) async {
    for (final material in materials) {
      final row = await _row(material.id);
      if (row != null) {
        await _verifyExisting(row, material);
      } else {
        await _verifiedStage(material);
      }
    }
  }

  Future<void> _verifyExisting(
    FileLibraryEntryV2Row row,
    DesktopNoteMaterial material,
  ) async {
    if ((!collectionSources.contains(row.source) && row.source != noteSource) ||
        row.deletedAt != null ||
        row.contentSha256 != material.hash ||
        row.originalFileSize != material.size) {
      throw LocalRpcError.conflict;
    }
    final bytes = await _readVerified(row);
    if (bytes == null) throw LocalRpcError.unavailable;
  }

  Future<Uint8List> _verifiedStage(DesktopNoteMaterial material) async {
    if (material.reused || material.stage == null) {
      throw LocalRpcError.unavailable;
    }
    final stage = _sessionFile(material.stage!);
    final staged = await _readVerifiedPath(stage, material.size, material.hash);
    if (staged == null) throw LocalRpcError.unavailable;
    return staged;
  }

  Future<void> commit({
    required String? noteId,
    required List<DesktopNoteMaterial> materials,
    required List<File> added,
    DateTime Function()? clock,
    bool chatCollection = false,
  }) async {
    final source = noteId != null || chatCollection
        ? librarySource
        : manualSource;
    if ((noteId != null && chatCollection) ||
        (noteId != null && !_idPattern.hasMatch(noteId)) ||
        (noteId == null &&
            materials.any((m) => m.inserted || !m.saveToLibrary)) ||
        !DesktopNoteMaterial.validList([
          for (final material in materials) material.wire,
        ])) {
      throw LocalRpcError.invalidParams;
    }
    for (final material in materials) {
      final now = (clock?.call() ?? DateTime.now()).toUtc();
      var row = await _row(material.id);
      if (row != null) {
        await _verifyExisting(row, material);
        if (row.source == noteSource && material.saveToLibrary) {
          final existingId = row.id;
          final nextVersion = row.version + 1;
          await (_db.update(
            _db.fileLibraryEntriesV2,
          )..where((t) => t.id.equals(existingId))).write(
            FileLibraryEntriesV2Companion(
              title: Value(material.name),
              originalFileName: Value(material.name),
              source: Value(source),
              version: Value(nextVersion),
              updatedAt: Value(now),
            ),
          );
          row = await _row(existingId);
        }
      } else {
        if (material.reused || material.stage == null) {
          throw LocalRpcError.unavailable;
        }
        final live = await _rowsForDigest(material.hash);
        if (material.saveToLibrary
            ? live.any((item) => item.source != noteSource)
            : live.isNotEmpty) {
          throw LocalRpcError.conflict;
        }
        final staged = await _verifiedStage(material);
        // 软删除的资料仍拥有原有路径。新编号另存，避免以后清理旧行误删新原件。
        final name = material.saveToLibrary
            ? 'material-${material.id == 'mat_${material.hash}' ? material.hash : material.id}.bin'
            : 'note-${material.id}.bin';
        final target = _storage.managedFile('attachments', [name]);
        if (await FileSystemEntity.type(target.path, followLinks: false) ==
            FileSystemEntityType.file) {
          if (await _readVerifiedPath(target, material.size, material.hash) ==
              null) {
            throw LocalRpcError.conflict;
          }
        } else {
          await target.create(exclusive: true);
          added.add(target);
          await target.writeAsBytes(staged, flush: true);
          if (await _readVerifiedPath(target, material.size, material.hash) ==
              null) {
            throw LocalRpcError.failed;
          }
        }
        await _db
            .into(_db.fileLibraryEntriesV2)
            .insert(
              FileLibraryEntriesV2Companion.insert(
                id: material.id,
                title: material.name,
                fileType: Value(_fileType(material.name, material.mime)),
                contentSha256: material.hash,
                originalFileName: Value(material.name),
                originalFileUri: Value('attachments/$name'),
                originalFileSize: Value(material.size),
                thumbnailMime: Value(
                  material.mime.startsWith('image/') ? material.mime : '',
                ),
                source: Value(material.saveToLibrary ? source : noteSource),
                createdAt: now,
                updatedAt: now,
              ),
            );
        row = await _row(material.id);
        if (row == null) throw LocalRpcError.failed;
      }
      if (material.inserted &&
          !await _refs.attach(recordId: noteId!, attachmentId: material.id)) {
        throw LocalRpcError.failed;
      }
    }
    _download = null;
  }

  Future<void> discardStages(Iterable<DesktopNoteMaterial> materials) async {
    for (final material in materials) {
      final stage = material.stage;
      if (stage == null || !_stagePattern.hasMatch(stage)) continue;
      try {
        final file = _storage.managedFile('attachments', [stage]);
        if (await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await file.delete();
        }
      } on Object {
        // 阶段文件只用于本次未提交草稿；清理失败不覆盖原错误。
      }
    }
  }

  Future<RpcValues> handle(String method, RpcValues params) async {
    if (method == 'library.add') return _incoming.add(this, params);
    if (method == 'library.list') return _list(params);
    if (method == 'library.open') return _open(params);
    throw LocalRpcError.forbidden;
  }

  Future<RpcValues> _list(RpcValues params) async {
    final cursor = params['cursor'] ?? 0;
    final limit = params['limit'] ?? 20;
    if (cursor is! int ||
        cursor < 0 ||
        limit is! int ||
        limit < 1 ||
        limit > 200 ||
        const {'cursor', 'limit'}.containsAll(params.keys) == false) {
      throw LocalRpcError.invalidParams;
    }
    final rows =
        await (_db.select(_db.fileLibraryEntriesV2)
              ..where(
                (t) => t.deletedAt.isNull() & t.source.isIn(collectionSources),
              )
              ..orderBy([
                (t) => OrderingTerm.desc(t.updatedAt),
                (t) => OrderingTerm.asc(t.id),
              ])
              ..limit(limit + 1, offset: cursor))
            .get();
    final visible = rows.take(limit).toList(growable: false);
    return {
      'items': [
        for (final row in visible)
          if (_idPattern.hasMatch(row.id))
            {
              'attachmentId': row.id,
              'name': _displayName(row),
              'fileType': row.fileType,
              'size': row.originalFileSize,
              'sha256': row.contentSha256,
              'updatedAt': row.updatedAt.millisecondsSinceEpoch,
            },
      ],
      if (rows.length > limit) 'cursor': cursor + limit,
    };
  }

  Future<RpcValues> _open(RpcValues params) async {
    final id = params['attachmentId'];
    final offset = params['offset'];
    final length = params['length'];
    if (id is! String ||
        !_idPattern.hasMatch(id) ||
        offset is! int ||
        offset < 0 ||
        length is! int ||
        length < 1 ||
        length > DesktopNoteFile.chunkSize ||
        params.keys.any(
          (key) => !const {'attachmentId', 'offset', 'length'}.contains(key),
        )) {
      throw LocalRpcError.invalidParams;
    }
    final row = await _row(id);
    if (row == null ||
        row.deletedAt != null ||
        !collectionSources.contains(row.source)) {
      throw LocalRpcError.denied;
    }
    final cached = _download;
    final Uint8List bytes;
    if (cached != null &&
        cached.id == row.id &&
        cached.hash == row.contentSha256 &&
        cached.version == row.version) {
      bytes = cached.bytes;
    } else {
      final read = await _readVerified(row);
      if (read == null) throw LocalRpcError.unavailable;
      bytes = read;
      _download = (
        id: row.id,
        hash: row.contentSha256,
        version: row.version,
        bytes: bytes,
      );
    }
    if (offset >= bytes.length) throw LocalRpcError.invalidParams;
    final end = (offset + length).clamp(offset, bytes.length);
    return {
      'offset': offset,
      'eof': end == bytes.length,
      'chunkBase64': base64Encode(Uint8List.sublistView(bytes, offset, end)),
    };
  }

  Future<Uint8List?> readForNote(FileLibraryEntryV2Row row) =>
      _readVerified(row);

  Future<String> _stage(Uint8List bytes) async {
    final name = 'incoming-${const Uuid().v4()}.bin';
    final file = _storage.managedFile('attachments', [name]);
    await file.create(exclusive: true);
    try {
      await file.writeAsBytes(bytes, flush: true);
      final expected = sha256.convert(bytes).toString();
      if (await _readVerifiedPath(file, bytes.length, expected) == null) {
        throw LocalRpcError.failed;
      }
      return name;
    } catch (_) {
      try {
        await file.delete();
      } on Object {
        // 让原错误返回。
      }
      rethrow;
    }
  }

  Future<({FileLibraryEntryV2Row? library, FileLibraryEntryV2Row? note})>
  _existingFor(String digest, int size) async {
    final rows = await _rowsForDigest(digest);
    FileLibraryEntryV2Row? note;
    for (final row in rows) {
      final bytes = await _readVerified(row);
      if (bytes == null || bytes.length != size) {
        if (row.source != noteSource) throw LocalRpcError.unavailable;
        continue;
      }
      if (row.source == noteSource) {
        note ??= row;
      } else {
        return (library: row, note: null);
      }
    }
    return (library: null, note: note);
  }

  Future<List<FileLibraryEntryV2Row>> _rowsForDigest(String digest) =>
      (_db.select(_db.fileLibraryEntriesV2)..where(
            (t) =>
                t.contentSha256.equals(digest) &
                t.deletedAt.isNull() &
                t.source.isIn({...collectionSources, noteSource}),
          ))
          .get();

  Future<FileLibraryEntryV2Row?> _row(String id) => (_db.select(
    _db.fileLibraryEntriesV2,
  )..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<String> _newLibraryId(String digest) async {
    var id = 'mat_$digest';
    if (await _row(id) == null) return id;
    for (var attempt = 0; attempt < 8; attempt++) {
      id =
          'mat_${digest.substring(0, 40)}_'
          '${const Uuid().v4().replaceAll('-', '').substring(0, 12)}';
      if (await _row(id) == null) return id;
    }
    throw LocalRpcError.conflict;
  }

  String _displayName(FileLibraryEntryV2Row row) =>
      row.originalFileName.isEmpty ? row.title : row.originalFileName;

  File? _managedFile(FileLibraryEntryV2Row row) {
    final uri = row.originalFileUri;
    final relative = uri.startsWith('attachments/');
    if (!relative && !p.isAbsolute(uri)) return null;
    final name = relative
        ? uri.substring('attachments/'.length)
        : p.basename(uri);
    if (name.isEmpty ||
        name != p.basename(name) ||
        name.endsWith('.') ||
        name.endsWith(' ') ||
        RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name)) {
      return null;
    }
    if (row.source == noteSource && name != 'note-${row.id}.bin') {
      return null;
    }
    try {
      final file = _storage.managedFile('attachments', [name]);
      // 旧版绝对路径必须逐一对应本库真实受管原件，绝不按同名文件猜测。
      if (!relative && !p.equals(file.path, uri)) return null;
      return file;
    } on StorageFailure {
      return null;
    }
  }

  File _sessionFile(String name) {
    if (!_stagePattern.hasMatch(name)) throw LocalRpcError.invalidParams;
    return _storage.managedFile('attachments', [name]);
  }

  Future<Uint8List?> _readVerified(FileLibraryEntryV2Row row) async {
    if (!_idPattern.hasMatch(row.id) ||
        row.deletedAt != null ||
        row.archiveStatus != 'hot' ||
        row.originalFileSize < 1 ||
        row.originalFileSize > DesktopNoteFile.maxBytes ||
        !_hashPattern.hasMatch(row.contentSha256)) {
      return null;
    }
    final file = _managedFile(row);
    if (file == null) return null;
    return _readVerifiedPath(file, row.originalFileSize, row.contentSha256);
  }

  Future<Uint8List?> _readVerifiedPath(
    File file,
    int size,
    String digest,
  ) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length != size || sha256.convert(bytes).toString() != digest) {
        return null;
      }
      return bytes;
    } on FileSystemException {
      return null;
    } on StorageFailure {
      return null;
    }
  }

  static String _fileType(String name, String mime) {
    final lower = name.toLowerCase();
    final type = mime.toLowerCase();
    if (type == 'application/pdf' || lower.endsWith('.pdf')) return 'pdf';
    if (type.startsWith('image/') ||
        RegExp(r'\.(png|jpe?g|webp|gif|bmp|heic|heif)$').hasMatch(lower)) {
      return 'image';
    }
    if (type == 'text/html' ||
        lower.endsWith('.html') ||
        lower.endsWith('.htm')) {
      return 'html';
    }
    return 'other';
  }
}

final class _MaterialGroup {
  _MaterialGroup({
    required this.digest,
    required this.name,
    required this.mime,
    required this.bytes,
  });

  final String digest, name, mime;
  final Uint8List bytes;
  final Set<int> slots = {};
  bool saveToLibrary = false;
  bool inserted = false;
}
