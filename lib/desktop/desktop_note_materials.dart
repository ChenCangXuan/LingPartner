part of 'desktop_notes.dart';

extension DesktopNotesMaterials on DesktopNotes {
  Future<RpcValues> _handleLibraryMaterial(
    String method,
    RpcValues params,
  ) async {
    _active++;
    try {
      return await _materials.handle(method, params);
    } finally {
      _active--;
      if (_active == 0) _idle?.complete();
    }
  }

  /// 仅由已核实归属的电脑伙伴计划调用。文件和引用在同一次记录事务里提交。
  Future<RpcValues> saveMaterialNote({
    required LocalRpcIdentity caller,
    required String noteId,
    required String operationId,
    required String title,
    required String text,
    required List<DesktopNoteMaterial> materials,
    DateTime Function()? clock,
  }) async {
    if (caller.channel != _channel ||
        caller.user != _storage.userId ||
        !DesktopNoteMaterial.validList([
          for (final material in materials) material.wire,
        ])) {
      throw LocalRpcError.denied;
    }
    _active++;
    try {
      if (!await _notes.readGate.canRead(noteId)) {
        throw LocalRpcError.denied;
      }
      final added = <File>[];
      try {
        return await _db.transaction(
          () => _saveNoteTransaction(
            {
              'operationId': operationId,
              'noteId': noteId,
              'expectedVersion': 0,
              'title': title,
              'text': text,
            },
            added,
            materials: materials,
            clock: clock,
          ),
        );
      } catch (_) {
        for (final file in added) {
          try {
            final managed = _storage.managedFile('attachments', [
              p.basename(file.path),
            ]);
            if (await managed.exists()) await managed.delete();
          } on Object {
            // 不覆盖事务失败。
          }
        }
        rethrow;
      }
    } finally {
      _active--;
      if (_active == 0) _idle?.complete();
    }
  }

  Future<RpcValues> _saveNoteTransaction(
    RpcValues params,
    List<File> added, {
    List<DesktopNoteMaterial>? materials,
    DateTime Function()? clock,
  }) async {
    final id = params['noteId'] as String;
    final op = params['operationId'] as String;
    final version = params['expectedVersion'] as int;
    final title = (params['title'] as String?)?.trim() ?? '';
    final body = params['text'] as String;
    if (title.isEmpty || title.length > 256) {
      throw LocalRpcError.invalidParams;
    }
    final payload = jsonEncode([
      id,
      version + 1,
      title,
      body,
      if (params.containsKey('assets')) params['assets'],
      if (materials != null)
        [for (final material in materials) material.publicWire],
    ]);
    if (utf8.encode(payload).length > 48 * 1024) {
      throw LocalRpcError.tooLarge;
    }
    final hash = sha256.convert(utf8.encode(payload)).toString();
    final key = 'plan:desktop-note-$op:0';
    final receipt = <String, Object?>{
      'operationId': op,
      'receiptId': op,
      'noteId': id,
      'version': version + 1,
    };
    final ledger = _db.writeLedgerRecords;
    final prior = await (_db.select(
      ledger,
    )..where((row) => row.operationId.equals(key))).getSingleOrNull();
    if (prior != null) {
      if (prior.status != 'committed' ||
          prior.readBackHash != hash ||
          prior.recordIdsJson != jsonEncode([id])) {
        throw LocalRpcError.conflict;
      }
      return receipt;
    }
    final existing = await (_db.select(
      _db.recordsV2,
    )..where((row) => row.id.equals(id))).getSingleOrNull();
    if (existing != null &&
        (existing.typeKey != 'note' ||
            existing.source == 'seed' ||
            existing.deletedAt != null)) {
      throw LocalRpcError.denied;
    }
    if ((existing?.version ?? 0) != version) throw LocalRpcError.conflict;
    final changes = materials == null
        ? await _files.prepare(params, existing?.content ?? '')
        : null;
    final outcome = existing == null
        ? await _notes.createRecord(
            typeKey: 'note',
            title: title,
            content: body,
            kind: 'memo',
            id: id,
          )
        : await _notes.updateRecord(
            id,
            title: title,
            content: body,
            baseVersion: version,
          );
    if (!outcome.ok) {
      if (outcome.code == 'version-conflict') throw LocalRpcError.conflict;
      if (outcome.code == 'must-read-first') throw LocalRpcError.denied;
      throw LocalRpcError.failed;
    }
    final value = await _notes.readRecord(id);
    if (value == null ||
        value.version != version + 1 ||
        value.title != title ||
        value.content != body) {
      throw LocalRpcError.failed;
    }
    if (materials != null) {
      await _materials.commit(
        noteId: id,
        materials: materials,
        added: added,
        clock: clock,
      );
    } else {
      await _files.commit(id, changes!, added);
    }
    await _db
        .into(ledger)
        .insert(
          WriteLedgerRecordsCompanion.insert(
            operationId: key,
            status: 'committed',
            recordIdsJson: jsonEncode([id]),
            readBackHash: Value(hash),
            at: DateTime.now().toUtc().toIso8601String(),
          ),
        );
    return receipt;
  }
}

Future<Uint8List> _readNoteAttachmentBytes(
  _DesktopNoteAttachments owner,
  FileLibraryEntryV2Row row,
  DesktopNoteFile file,
) async {
  late final Uint8List bytes;
  if (row.source == _DesktopNoteAttachments._source) {
    final uri = row.originalFileUri;
    final name = p.basename(uri);
    try {
      final source = owner.storage.managedFile('attachments', [name]);
      if ((uri != 'attachments/$name' && !p.equals(uri, source.path)) ||
          name != 'note-${file.id}.bin' ||
          await source.length() != file.size) {
        throw LocalRpcError.unavailable;
      }
      bytes = await source.readAsBytes();
    } on FileSystemException {
      throw LocalRpcError.unavailable;
    } on StorageFailure {
      throw LocalRpcError.unavailable;
    }
  } else {
    final managed = await owner.materialStore.readForNote(row);
    if (managed == null) throw LocalRpcError.unavailable;
    bytes = managed;
  }
  if (!file.matches(bytes)) throw LocalRpcError.unavailable;
  return bytes;
}
