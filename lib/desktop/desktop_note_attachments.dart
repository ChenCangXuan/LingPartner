part of 'desktop_notes.dart';

typedef _NoteFileChanges = ({
  Set<String> removed,
  Map<DesktopNoteFile, Uint8List> originals,
});

/// 草稿分块只留在当前窗口的内存里。note.save 的事务决定原件和关联是否生效。
final class _DesktopNoteAttachments {
  _DesktopNoteAttachments(this.storage, this.db)
    : refs = AttachmentRefsRepository(db),
      materialStore = DesktopMaterialStore(storage, db);

  final DesktopStorage storage;
  final RecordsDatabase db;
  final AttachmentRefsRepository refs;
  final DesktopMaterialStore materialStore;
  static const _source = 'desktop-note';
  final _pending = <String, BytesBuilder>{};
  (String, String)? _upload;
  Timer? _expiry;
  ({String noteId, int version, FileLibraryEntryV2Row row, Uint8List bytes})?
  _download;

  void clear() {
    _expiry?.cancel();
    _upload = null;
    _pending.clear();
    _download = null;
  }

  void _expire() {
    _expiry?.cancel();
    _expiry = Timer(const Duration(minutes: 2), clear);
  }

  Future<bool> hasFiles(String id) async =>
      (await (db.select(db.attachmentRefs)
            ..where((t) => t.recordId.equals(id))
            ..limit(1))
          .getSingleOrNull()) !=
      null;

  Future<RpcValues> stage(RpcValues params) async {
    final upload = (params['noteId'] as String, params['uploadId'] as String);
    final id = params['attachmentId'] as String;
    final offset = params['offset'] as int;
    final Uint8List bytes;
    try {
      bytes = base64Decode(params['data'] as String);
    } on FormatException {
      throw LocalRpcError.invalidParams;
    }
    if (bytes.isEmpty || bytes.length > DesktopNoteFile.chunkSize) {
      throw LocalRpcError.invalidParams;
    }
    if (_upload != upload) {
      if (offset != 0) throw LocalRpcError.conflict;
      clear();
      _upload = upload;
    }
    if (offset == 0) _pending.remove(id);
    if ((_pending[id]?.length ?? 0) != offset) throw LocalRpcError.conflict;
    if ((!_pending.containsKey(id) &&
            _pending.length >= DesktopNoteFile.maxCount) ||
        _pending.values.fold<int>(bytes.length, (n, b) => n + b.length) >
            DesktopNoteFile.maxBytes) {
      throw LocalRpcError.tooLarge;
    }
    _expire();
    final buffer = _pending.putIfAbsent(id, () => BytesBuilder(copy: false));
    buffer.add(bytes);
    return {'received': buffer.length};
  }

  Future<RpcValues> saving(Future<RpcValues> Function(List<File>) save) async {
    final added = <File>[];
    try {
      return await save(added);
    } catch (_) {
      // 仅回收本次独占创建、事务未提交的文件。
      for (final file in added) {
        try {
          storage.managedFile('attachments', [
            p.basename(file.path),
          ]).deleteSync();
        } on Object {
          // 不覆盖原保存错误，也不会把没有关联的文件提供给窗口。
        }
      }
      rethrow;
    } finally {
      clear();
    }
  }

  Future<_NoteFileChanges> prepare(RpcValues params, String before) async {
    final noteId = params['noteId'] as String;
    final body = params['text'] as String;
    final raw = params['assets'];
    final staged = _upload == (noteId, params['operationId']);
    if (params.containsKey('assets') &&
        (!staged || !DesktopNoteFile.validList(raw))) {
      throw LocalRpcError.invalidParams;
    }
    final picked = [
      for (final item in (raw as List? ?? const []))
        DesktopNoteFile.parse(item)!,
    ];
    if (staged && _pending.length != picked.length) {
      throw LocalRpcError.invalidParams;
    }
    final removed = <String>{};
    final originals = <DesktopNoteFile, Uint8List>{};
    final changes = (removed: removed, originals: originals);
    if (picked.isEmpty && before == body) return changes;
    final old = await refs.listFor(noteId);
    if (old.isEmpty && picked.isEmpty) return changes;

    // 只认明确指向原件的链接。正文里的路径、同名文件和展示用别名不能授权。
    final now = PortableNoteAttachment.referenceIds(body);
    if (old.isNotEmpty && before != body) {
      final was = PortableNoteAttachment.referenceIds(before);
      final dropped = old
          .where((id) => was.contains(id) && !now.contains(id))
          .toList();
      if (dropped.isNotEmpty) {
        // 仅解除本篇的正文关联。手动收藏和伙伴代存的原件仍属于用户。
        removed.addAll(dropped);
      }
    }
    if (picked.isNotEmpty &&
        old.length - removed.length + picked.length >
            DesktopNoteFile.maxCount) {
      throw LocalRpcError.tooLarge;
    }

    for (final item in picked) {
      final bytes = _pending[item.id]?.takeBytes();
      if (!now.contains(item.id) || bytes == null || !item.matches(bytes)) {
        throw LocalRpcError.invalidParams;
      }
      originals[item] = bytes;
    }
    for (final item in originals.keys) {
      final file = storage.managedFile('attachments', ['note-${item.id}.bin']);
      if (file.existsSync() || await _row(item.id) != null) {
        throw LocalRpcError.conflict;
      }
    }
    return changes;
  }

  Future<void> commit(
    String noteId,
    _NoteFileChanges changes,
    List<File> added,
  ) async {
    // 移除正文引用只摘关联，保留原件和旧篇末资料。
    for (final id in changes.removed) {
      await refs.detach(recordId: noteId, attachmentId: id);
    }
    for (final entry in changes.originals.entries) {
      final item = entry.key;
      final bytes = entry.value;
      final name = 'note-${item.id}.bin';
      final file = storage.managedFile('attachments', [name]);
      await file.create(exclusive: true);
      added.add(file);
      await file.writeAsBytes(bytes, flush: true);
      final stored = storage.managedFile('attachments', [name]);
      if (await stored.length() != item.size ||
          (await sha256.bind(stored.openRead()).single).toString() !=
              item.hash) {
        throw LocalRpcError.failed;
      }
      final time = DateTime.now();
      await db
          .into(db.fileLibraryEntriesV2)
          .insert(
            FileLibraryEntriesV2Companion.insert(
              id: item.id,
              title: item.name,
              originalFileName: Value(item.name),
              originalFileUri: Value('attachments/$name'),
              originalFileSize: Value(item.size),
              contentSha256: item.hash,
              fileType: Value(item.kind),
              source: const Value(_source),
              createdAt: time,
              updatedAt: time,
            ),
          );
      if (!await refs.attach(recordId: noteId, attachmentId: item.id)) {
        throw LocalRpcError.failed;
      }
    }
  }

  Future<FileLibraryEntryV2Row?> _row(String id) => (db.select(
    db.fileLibraryEntriesV2,
  )..where((t) => t.id.equals(id))).getSingleOrNull();

  DesktopNoteFile _metadata(String id, FileLibraryEntryV2Row? row) {
    final unknown = DesktopNoteFile(id, '原件不可用', 0, '');
    if (row == null || row.deletedAt != null) return unknown;
    final item = DesktopNoteFile(
      id,
      row.originalFileName.isEmpty ? row.title : row.originalFileName,
      row.originalFileSize,
      row.contentSha256.toLowerCase(),
    );
    return DesktopNoteFile.parse(item.wire) ?? unknown;
  }

  Future<RpcValues> fetch(
    RecordRepository notes,
    String method,
    RpcValues params,
  ) async {
    final noteId = params['noteId'] as String;
    final note = await (db.select(
      db.recordsV2,
    )..where((t) => t.id.equals(noteId))).getSingleOrNull();
    if (note == null ||
        note.deletedAt != null ||
        note.typeKey != 'note' ||
        note.source == 'seed' ||
        !await notes.readGate.canRead(noteId, row: note)) {
      throw LocalRpcError.denied;
    }
    if (note.version != params['expectedVersion']) throw LocalRpcError.conflict;
    if (method == 'note.assets.list') {
      final ids = await refs.listFor(noteId);
      if (ids.length > DesktopNoteFile.maxCount) throw LocalRpcError.tooLarge;
      final rows = ids.isEmpty
          ? <FileLibraryEntryV2Row>[]
          : await (db.select(
              db.fileLibraryEntriesV2,
            )..where((t) => t.id.isIn(ids))).get();
      final byId = {for (final row in rows) row.id: row};
      return {
        'noteId': noteId,
        'version': note.version,
        'assets': [for (final id in ids) _metadata(id, byId[id]).wire],
      };
    }
    final id = params['attachmentId'] as String;
    final ref =
        await (db.select(db.attachmentRefs)..where(
              (t) => t.recordId.equals(noteId) & t.attachmentId.equals(id),
            ))
            .getSingleOrNull();
    if (ref == null) throw LocalRpcError.denied;
    final row = await _row(id);
    final file = _metadata(id, row);
    if (row == null ||
        row.deletedAt != null ||
        file.hash.isEmpty ||
        file.hash != params['digest']) {
      throw LocalRpcError.denied;
    }
    final offset = params['offset'] as int;
    if (offset < 0 || offset >= file.size) throw LocalRpcError.invalidParams;
    if (row.archiveStatus != 'hot' || file.size > DesktopNoteFile.maxBytes) {
      throw LocalRpcError.unavailable;
    }
    // 即便数据库记录仍在，也只读本库受管理的原件。不得按正文、外部 URI 或同名文件补取。
    final cached = _download;
    final Uint8List bytes;
    if (offset > 0 &&
        cached != null &&
        cached.noteId == noteId &&
        cached.version == note.version &&
        cached.row == row) {
      bytes = cached.bytes;
    } else {
      bytes = await _readNoteAttachmentBytes(this, row, file);
    }
    final end = (offset + (params['length'] as int)).clamp(
      offset,
      bytes.length,
    );
    final eof = end == bytes.length;
    _download = eof
        ? null
        : (noteId: noteId, version: note.version, row: row, bytes: bytes);
    if (!eof) _expire();
    return {
      'offset': offset,
      'eof': eof,
      'chunkBase64': base64Encode(Uint8List.sublistView(bytes, offset, end)),
    };
  }
}
